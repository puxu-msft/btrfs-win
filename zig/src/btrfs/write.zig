const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const compress = @import("compress.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const cow_mod = @import("btree_cow.zig");
const CowTree = cow_mod.CowTree;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const wb = @import("writeback.zig");
const staged_map_mod = @import("staged_map.zig");
const quota = @import("quota.zig");
const metrics = @import("metrics.zig");
const worker_pool = @import("worker_pool.zig");

const default_file_mode: u32 = c.mode_reg | 0o644;
const default_dir_mode: u32 = c.mode_dir | 0o755;
const max_data_extent: u64 = 8 * 1024 * 1024; // 8 MiB per allocated data extent (16x fewer extent items!)

// Anti-starvation backpressure isolation: small interactive/file writes (<= 64 KiB request on a file with
// <= 256 KiB total buffered bytes) get +16 MiB elastic headroom above `dirty_backpressure_bytes` so streaming
// bulk writers cannot stall concurrent small-file metadata/data workloads, while still capping RAM safely.
const small_write_req_limit: usize = 64 * 1024;
const small_write_file_buffered_limit: usize = 256 * 1024;
const small_write_bp_headroom: usize = 16 * 1024 * 1024;

inline fn effectiveBackpressureLimit(fs: *const FS, req_len: usize, file_buffered_bytes: usize) usize {
    if (req_len <= small_write_req_limit and file_buffered_bytes <= small_write_file_buffered_limit) {
        return fs.dirty_backpressure_bytes +| small_write_bp_headroom;
    }
    return fs.dirty_backpressure_bytes;
}

fn waitBackpressureWbLocked(fs: *FS, bp_limit: usize) !void {
    if (fs.dirty_bytes_total + fs.flushing_bytes_total < bp_limit) return;
    fs.metrics.recordTrigger(.backpressure);
    const bp_t0 = metrics.monotonicNs();
    while (fs.dirty_bytes_total + fs.flushing_bytes_total >= bp_limit and
        fs.hasStickyErrorAtomic() == null and !fs.isReadOnlyAtomic() and !fs.bg_flusher_stop.load(.acquire))
    {
        fs.bg_flusher_kick = true;
        fs.wb_cond.broadcast();
        _ = fs.wb_cond.timedWaitMs(&fs.wb_lock, 100);
    }
    _ = fs.metrics.flushing_wait_ns.fetchAdd(metrics.elapsedNs(bp_t0), .monotonic);
    if (fs.hasStickyErrorAtomic()) |err| return err;
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
}

inline fn maxDirtyFilesLimit(fs: *const FS) usize {
    return @max(fs.staged_max_ops, @as(usize, 256));
}

pub const WriteOpts = struct {
    compress: ?u8 = null, // null => use fs.default_compress
    nocow: bool = false,
    /// True ONLY when `data` lives in `flushing_files` and is guaranteed to outlive Phase-3 `flushPendingDataIO()`.
    borrow_aligned_data: bool = false,
    /// Optional lock-free precomputed compression/checksum batch for this exact sector-aligned run.
    prepared_run: ?*const PreparedRun = null,
};

const PreparedChunk = struct {
    buf_off: usize = 0,
    file_off: u64 = 0,
    uncomp_len: usize = 0,
    is_zero: bool = false,
    heuristic_skipped: bool = false,
    compress_failed: bool = false,
    is_compressed: bool = false,
    comp_buf: ?[]u8 = null,
    comp_disk_len: usize = 0,
    csums: ?[]u8 = null,
    logical_addr: u64 = 0,
    incomp_seg_idx: ?usize = null,
};

const PreparedUncompSeg = struct {
    buf_off: usize,
    file_off: u64,
    len: usize,
    is_zero: bool,
    csums: ?[]u8 = null,
};

const PreparedRunKey = struct {
    subvol_id: u64,
    ino: u64,
    run_idx: usize,
};

const PreparedRun = struct {
    comp_algo: u8,
    with_csum: bool,
    is_nocow: bool,
    uncomp_segs: []PreparedUncompSeg = &.{},
    comp_chunks: []PreparedChunk = &.{},
    incomp_segs: []PreparedUncompSeg = &.{},

    fn deinit(self: *PreparedRun, alloc: std.mem.Allocator) void {
        for (self.uncomp_segs) |s| {
            if (s.csums) |cs| alloc.free(cs);
        }
        if (self.uncomp_segs.len > 0) alloc.free(self.uncomp_segs);
        for (self.comp_chunks) |ch| {
            if (ch.comp_buf) |b| alloc.free(b);
            if (ch.csums) |cs| alloc.free(cs);
        }
        if (self.comp_chunks.len > 0) alloc.free(self.comp_chunks);
        for (self.incomp_segs) |s| {
            if (s.csums) |cs| alloc.free(cs);
        }
        if (self.incomp_segs.len > 0) alloc.free(self.incomp_segs);
        self.* = .{ .comp_algo = 0, .with_csum = false, .is_nocow = false };
    }
};

const PreparedBatch = struct {
    runs: std.AutoHashMapUnmanaged(PreparedRunKey, PreparedRun) = .empty,

    fn deinit(self: *PreparedBatch, alloc: std.mem.Allocator) void {
        var it = self.runs.valueIterator();
        while (it.next()) |r| r.deinit(alloc);
        self.runs.deinit(alloc);
    }
};

fn waitForInFlightCommitLocked(fs: *FS) void {
    while (fs.in_flight_commit_active.load(.acquire) or fs.wb_flush_in_progress.load(.acquire)) {
        fs.lock.unlockExclusive();
        fs.commit_lock.lockExclusive();
        fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
    }
}

pub fn runTxLocked(fs: *FS, do_sync: bool, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    waitForInFlightCommitLocked(fs);
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    // Commit any active staged metadata transaction first so exclusive transactions see coherent committed roots.
    if (fs.staged_tx != null) {
        try flushLockedWithTrigger(fs, false, .staged_meta);
    }
    const t = try Tx.begin(fs);
    defer t.deinit();

    try fn_body(t, ctx);
    try t.commit(do_sync);
    if (do_sync and fs.is_zoned) {
        _ = fs.reclaimEmptyZonedBgsLocked() catch {};
    }
}

pub fn runTx(fs: *FS, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    const do_sync = !fs.writeback_enabled;
    try runTxLocked(fs, do_sync, ctx, fn_body);
}

fn publishStagedOpLocked(fs: *FS, stx: *Tx) !void {
    const node_size: usize = fs.sb.nodesize;
    var puts: std.ArrayList(staged_map_mod.StagedNodeMap.Entry) = .empty;
    defer {
        for (puts.items) |e| e.node.release();
        puts.deinit(fs.allocator);
    }

    // Deduplicate touched node keys and serialize ONLY nodes modified/added in this single op!
    try puts.ensureTotalCapacity(fs.allocator, stx.op_undo.touched_nodes.items.len);
    for (stx.op_undo.touched_nodes.items) |bytenr| {
        const node = stx.dirty_nodes.get(bytenr) orelse continue;
        var dup = false;
        for (puts.items) |existing| {
            if (existing.key == bytenr) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        const blk = try btree.marshalToStagedBlockNode(fs.allocator, node, node_size);
        puts.appendAssumeCapacity(.{ .key = bytenr, .node = blk });
    }

    var next_map = try fs.staged_nodes.withUpdates(fs.allocator, puts.items, stx.op_undo.freed_nodes.items);
    errdefer next_map.deinit();

    // Update staged subvolume root items so readers immediately see the newly staged roots.
    var tit = stx.trees.iterator();
    while (tit.next()) |e| {
        const owner = e.key_ptr.*;
        const ct = e.value_ptr.*;
        if (!ct.dirty) continue;
        const base_ri = fs.subvols.get(owner) orelse continue;
        var staged_ri = base_ri;
        staged_ri.bytenr = ct.root;
        staged_ri.level = ct.level;
        staged_ri.bytes_used = ct.bytes_used;
        staged_ri.generation = stx.gen;
        if (staged_ri.is_v2) {
            staged_ri.generation_v2 = stx.gen;
            staged_ri.ctransid = stx.gen;
        }
        try fs.staged_subvols.put(fs.allocator, owner, staged_ri);
    }

    var old_map = fs.staged_nodes;
    fs.staged_nodes = next_map;
    old_map.deinit();

    // Apply newly queued directory case-cache updates right away so subsequent CI lookups see them.
    for (stx.dir_cache_ops.items[stx.dir_cache_ops_applied..]) |op| {
        if (op.is_add) {
            fs.dirCaseCacheOnAddLocked(op.subvol_id, op.dir_ino, op.name);
        } else {
            fs.dirCaseCacheOnRemoveLocked(op.subvol_id, op.dir_ino, op.name);
        }
    }
    stx.dir_cache_ops_applied = stx.dir_cache_ops.items.len;
    fs.staged_ops += 1;
    fs.has_staged_tx_atomic.store(true, .release);
    _ = fs.dirty_since_ms.cmpxchgStrong(0, ondisk.monotonicMillis(), .acq_rel, .monotonic);
}

/// Runs a pure FS-tree metadata mutation (CreateFile/Mkdir/Unlink/Rename/Symlink/Link/Xattr/Chmod).
/// In SyncMode commits immediately; in Writeback mode coalesces into a staged COW transaction with
/// 64-shard `StagedNodeMap` live read visibility and O(touched) `OpUndo` rollback, flushing automatically
/// when `staged_max_ops`, `staged_max_dirty_nodes`, or `staged_max_delayed_refs` thresholds are reached.
pub fn runMetadataTxLocked(fs: *FS, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (!fs.writeback_enabled or fs.simple_quota_enabled) {
        try runTxLocked(fs, !fs.writeback_enabled, ctx, fn_body);
        return;
    }

    // Ensure metadata free-space headroom before staging onto an existing staged_tx so an op won't
    // need a mid-op chunk allocation (which cannot be undone incrementally without discarding prior ops).
    if (fs.staged_tx != null) {
        if (fs.space) |sp| {
            if (sp.freeBytesForType(c.block_group_metadata) < 2 * 1024 * 1024) {
                try flushLockedWithTrigger(fs, false, .staged_meta);
            }
        }
    }

    if (fs.staged_tx == null) {
        fs.staged_tx = try Tx.begin(fs);
        fs.staged_ops = 0;
    }
    const stx = fs.staged_tx.?;

    try stx.beginOpUndo();
    fn_body(stx, ctx) catch |err| {
        const ok = stx.rollbackOpUndo();
        if (!ok) {
            if (fs.staged_ops == 0) {
                fs.clearStagedStateLocked(true);
            } else {
                fs.setForcedReadOnlyFmt("staged metadata op rollback overflow ({s})", .{@errorName(err)});
                fs.recordWriteErrorLocked(err);
            }
        }
        return err;
    };
    stx.commitOpUndo();

    publishStagedOpLocked(fs, stx) catch |err| {
        // OOM publishing into StagedNodeMap: flush staged_tx synchronously to commit acknowledged state cleanly.
        flushLockedWithTrigger(fs, false, .staged_meta) catch |ferr| {
            fs.recordWriteErrorLocked(ferr);
            return ferr;
        };
        return err;
    };

    if (fs.staged_ops >= fs.staged_max_ops or
        stx.dirty_nodes.count() >= fs.staged_max_dirty_nodes or
        stx.delayed_refs.items.len >= fs.staged_max_delayed_refs)
    {
        if (fs.async_writeback_enabled and
            fs.staged_ops < fs.staged_max_ops * 2 and
            stx.dirty_nodes.count() < fs.staged_max_dirty_nodes * 2 and
            stx.delayed_refs.items.len < fs.staged_max_delayed_refs * 2)
        {
            fs.wb_lock.lockExclusive();
            fs.bg_flusher_kick = true;
            fs.wb_cond.broadcast();
            fs.wb_lock.unlockExclusive();
        } else {
            try flushLockedWithTrigger(fs, false, .staged_meta);
        }
    }
}

pub fn runMetadataTx(fs: *FS, ctx: anytype, comptime fn_body: fn (*Tx, @TypeOf(ctx)) anyerror!void) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try runMetadataTxLocked(fs, ctx, fn_body);
}

fn preseedNewRegularFileLocked(fs: *FS, subvol_id: u64, ino: u64, inode: ondisk.InodeItem) void {
    if (!fs.writeback_enabled or fs.simple_quota_enabled or fs.isReadOnlyAtomic()) return;
    if (inode.isDir() or (inode.flags & c.inode_ro_verity) != 0) return;
    const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
    fs.wb_lock.lockExclusive();
    defer fs.wb_lock.unlockExclusive();
    if (fs.dirty_files.count() >= maxDirtyFilesLimit(fs)) return;
    if (fs.dirty_files.contains(key) or fs.flushing_files.contains(key)) return;
    fs.dirty_files.put(fs.allocator, key, wb.DirtyFile.initWithInode(subvol_id, ino, inode, 0)) catch return;
    fs.dirty_count_atomic.store(fs.dirty_files.count(), .release);
}

fn isTimespecGe(a: ondisk.Timespec, b: ondisk.Timespec) bool {
    return a.sec > b.sec or (a.sec == b.sec and a.nsec >= b.nsec);
}

/// Refreshes cached `base_inode` inside `dirty_files` after an in-place metadata mutation (rename/link/xattr/unlink)
/// while preserving any buffered data runs and explicit metadata overrides. Also advances buffered `df.ctime`
/// whenever `fresh.ctime >= df.ctime` so an earlier write's ctime never overwrites a later metadata change!
/// Caller holds `fs.lock` exclusively.
fn refreshDirtyBaseInodeLocked(fs: *FS, subvol_id: u64, ino: u64, fresh: ondisk.InodeItem) void {
    if (fs.dirty_count_atomic.load(.acquire) == 0) return;
    fs.wb_lock.lockExclusive();
    defer fs.wb_lock.unlockExclusive();
    if (fs.dirty_files.getPtr(.{ .subvol_id = subvol_id, .ino = ino })) |df| {
        df.base_inode = fresh;
        df.has_base_inode = true;
        if (df.ctime) |cur_ct| {
            // A subsequent in-place metadata op (rename/link/unlink/xattr) occurred AFTER the buffered state,
            // so advance ctime whenever fresh.ctime >= cur_ct (or when cur_ct was auto-generated).
            if (!df.ctime_explicit or isTimespecGe(fresh.ctime, cur_ct)) {
                if (isTimespecGe(fresh.ctime, cur_ct)) {
                    df.ctime = fresh.ctime;
                    df.ctime_explicit = false;
                }
            }
        }
    }
}

fn getOrCreateDirtyFileWbLocked(fs: *FS, subvol_id: u64, ino: u64, disk_inode: ondisk.InodeItem) !*wb.DirtyFile {
    const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
    const gop = try fs.dirty_files.getOrPut(fs.allocator, key);
    if (!gop.found_existing) {
        if (fs.flushing_files.getPtr(key)) |fl| {
            gop.value_ptr.* = wb.DirtyFile.initLayeredAfterFlushing(fl, ondisk.monotonicMillis());
        } else {
            gop.value_ptr.* = wb.DirtyFile.initWithInode(subvol_id, ino, disk_inode, ondisk.monotonicMillis());
        }
    }
    return gop.value_ptr;
}

fn maybeAutoFlushLocked(fs: *FS) !void {
    fs.wb_lock.lockShared();
    const dirty_bytes = fs.dirty_bytes_total;
    const dirty_cnt = fs.dirty_files.count();
    fs.wb_lock.unlockShared();

    if (dirty_bytes >= fs.dirty_threshold_bytes or dirty_cnt >= maxDirtyFilesLimit(fs)) {
        if (fs.async_writeback_enabled) {
            fs.wb_lock.lockExclusive();
            fs.bg_flusher_kick = true;
            fs.wb_cond.broadcast();
            fs.wb_lock.unlockExclusive();
        } else {
            try flushLockedWithTrigger(fs, false, .threshold);
        }
    }
}

/// Background double-buffered flusher loop: wakes on threshold kick, timer interval, or shutdown.
pub fn backgroundFlusherLoop(fs: *FS) void {
    while (true) {
        var trigger: metrics.WritebackTrigger = .timer;
        var should_flush = false;

        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();

            while (!fs.bg_flusher_stop.load(.acquire)) {
                const now_ms = ondisk.monotonicMillis();
                const since = fs.dirty_since_ms.load(.acquire);
                const has_work = fs.dirty_files.count() > 0 or fs.has_staged_tx_atomic.load(.acquire);
                const aged = has_work and since != 0 and now_ms >= since and
                    (now_ms - since) >= fs.flush_interval_ms;

                if (fs.bg_flusher_kick) {
                    fs.bg_flusher_kick = false;
                    if (has_work) {
                        trigger = if (fs.dirty_bytes_total + fs.flushing_bytes_total >= fs.dirty_backpressure_bytes)
                            .backpressure
                        else
                            .threshold;
                        should_flush = true;
                        break;
                    }
                } else if (aged) {
                    trigger = .timer;
                    should_flush = true;
                    break;
                }

                const wait_ms: u32 = if (has_work and fs.flush_interval_ms > 0)
                    @intCast(@min(fs.flush_interval_ms, @as(u64, 250)))
                else
                    250;
                _ = fs.wb_cond.timedWaitMs(&fs.wb_lock, wait_ms);
            }
            if (fs.bg_flusher_stop.load(.acquire)) return;
        }

        if (should_flush) {
            flushWithTrigger(fs, false, trigger) catch {};
        }
    }
}

/// Commits all buffered writeback DirtyFiles in a single atomic COW transaction.
pub fn flush(fs: *FS, do_sync: bool) !void {
    return flushWithTrigger(fs, do_sync, .explicit_flush);
}

pub fn flushWithTrigger(fs: *FS, do_sync: bool, trigger: metrics.WritebackTrigger) !void {
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();

    // Phase 0 (microsecond fs.lock -> wb_lock): serialize against any active `flushLockedWithTrigger`
    // before claiming `flushing_files` and publishing `wb_flush_in_progress`, then release `fs.lock`
    // immediately so Phase-1 parallel compression & SIMD checksums run completely outside `fs.lock`!
    var batch_bytes: usize = 0;
    var batch_files: usize = 0;
    var swapped_dirty = false;
    var default_comp: u8 = c.compress_none;
    var max_inline: u64 = 0;
    var has_staged_at_swap = false;
    {
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();

        try fs.checkStickyErrorLocked();
        if (fs.isReadOnlyAtomic()) return;

        has_staged_at_swap = fs.staged_tx != null;
        default_comp = fs.default_compress;
        max_inline = fs.maxInlineSize();

        const w_t0 = metrics.monotonicNs();
        fs.wb_lock.lockExclusive();
        const w_dt = metrics.elapsedNs(w_t0);
        if (w_dt > 0) _ = fs.metrics.wb_lock_wait_ns.fetchAdd(w_dt, .monotonic);
        defer fs.wb_lock.unlockExclusive();

        if (fs.dirty_files.count() > 0 and !has_staged_at_swap) {
            var any_non_pristine = false;
            var pit = fs.dirty_files.valueIterator();
            while (pit.next()) |df| {
                if (!df.isPristine()) {
                    any_non_pristine = true;
                    break;
                }
            }
            if (!any_non_pristine) {
                var pit2 = fs.dirty_files.valueIterator();
                while (pit2.next()) |df| df.deinit(fs.allocator);
                fs.dirty_files.clearRetainingCapacity();
                fs.dirty_count_atomic.store(0, .release);
                fs.dirty_since_ms.store(0, .release);
            }
        }

        if (fs.dirty_files.count() == 0 and !has_staged_at_swap) {
            if (do_sync) {
                fs.syncAllDevices() catch |err| {
                    fs.recordWriteErrorLocked(err);
                    return err;
                };
                if (fs.space) |sp| sp.onDevicesSynced();
            }
            return;
        }

        if (fs.dirty_files.count() > 0) {
            std.debug.assert(fs.flushing_files.count() == 0);
            std.mem.swap(std.AutoHashMapUnmanaged(wb.FileKey, wb.DirtyFile), &fs.dirty_files, &fs.flushing_files);
            batch_bytes = fs.dirty_bytes_total;
            batch_files = fs.flushing_files.count();
            fs.flushing_bytes_total = batch_bytes;
            fs.flushing_bytes_atomic.store(batch_bytes, .release);
            fs.flushing_count_atomic.store(batch_files, .release);
            fs.flushing_active = true;
            fs.dirty_bytes_total = 0;
            fs.dirty_bytes_atomic.store(0, .release);
            fs.dirty_count_atomic.store(0, .release);
            swapped_dirty = true;
        }
        fs.dirty_since_ms.store(0, .release);
        fs.wb_flush_in_progress.store(true, .release);
    }
    defer fs.wb_flush_in_progress.store(false, .release);

    // Phase 1 (COMPLETELY OUTSIDE fs.lock!): run parallel 4 KiB entropy micro-probe, Zstd/Zlib/LZO
    // compression (reusing resident worker ZSTD_CCtx), and parallel SIMD sector checksums!
    var prepared: PreparedBatch = .{};
    defer prepared.deinit(fs.allocator);

    if (swapped_dirty) {
        prepareDirtyBatchOutsideLock(fs, &prepared, default_comp, max_inline) catch |err| {
            fs.lock.lockExclusive();
            defer fs.lock.unlockExclusive();
            rollbackFlushingFilesOnError(fs, swapped_dirty, err);
            return err;
        };
    }

    // Phase 2..4: reacquire fs.lock for short B-tree registration & convergence, then release fs.lock
    // for Phase-3 disk I/O + barriers inside `commitDecoupled`, keeping `flushing_files` & `prepared`
    // alive until the entire commit finishes!
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();

    if (fs.hasStickyErrorAtomic()) |err| {
        rollbackFlushingFilesOnError(fs, swapped_dirty, err);
        return err;
    }
    if (fs.isReadOnlyAtomic()) {
        if (swapped_dirty) rollbackFlushingFilesOnError(fs, swapped_dirty, fs_mod.FsError.ReadOnlyFs);
        return;
    }

    if (!swapped_dirty and fs.staged_tx == null) {
        if (do_sync) {
            fs.syncAllDevices() catch |err| {
                fs.recordWriteErrorLocked(err);
                return err;
            };
            if (fs.space) |sp| sp.onDevicesSynced();
        }
        return;
    }

    fs.metrics.recordTrigger(trigger);
    _ = fs.metrics.batch_bytes_total.fetchAdd(batch_bytes, .monotonic);
    _ = fs.metrics.batch_files_total.fetchAdd(batch_files, .monotonic);

    flushFlushingMapInnerLocked(
        fs,
        do_sync,
        trigger,
        batch_bytes,
        batch_files,
        true,
        if (swapped_dirty) &prepared else null,
    ) catch |err| {
        rollbackFlushingFilesOnError(fs, swapped_dirty, err);
        return err;
    };

    finalizeFlushingFilesOnSuccess(fs, swapped_dirty);
    if (do_sync and fs.is_zoned) {
        _ = fs.reclaimEmptyZonedBgsLocked() catch {};
    }
}

pub fn flushLocked(fs: *FS, do_sync: bool) !void {
    return flushLockedWithTrigger(fs, do_sync, .explicit_flush);
}

pub fn flushLockedWithTrigger(fs: *FS, do_sync: bool, trigger: metrics.WritebackTrigger) !void {
    waitForInFlightCommitLocked(fs);
    return flushLockedWithTriggerEx(fs, do_sync, trigger, false);
}

fn prepareDirtyBatchOutsideLock(
    fs: *FS,
    batch: *PreparedBatch,
    default_compress: u8,
    max_inline: u64,
) !void {
    const sector_size: u64 = fs.sb.sectorsize;
    const ss_usize: usize = @intCast(sector_size);
    const csum_type = fs.sb.csum_type;
    const csum_sz = try csum.csumSize(csum_type);
    const max_ext_usize: usize = @intCast(max_data_extent);

    var fit = fs.flushing_files.iterator();
    while (fit.next()) |entry| {
        const fk = entry.key_ptr.*;
        const df = entry.value_ptr;
        if (df.isPristine() or df.runs.items.len == 0) continue;
        if (df.virtual_size <= max_inline) continue;

        const base_flags: u64 = if (df.has_base_inode) df.base_inode.flags else 0;
        if ((base_flags & c.inode_ro_verity) != 0) continue;

        const is_nocow = (base_flags & c.inode_nodatacow) != 0;
        const is_nodatasum = (base_flags & c.inode_nodatasum) != 0;
        const with_csum = !is_nodatasum;
        const comp_algo: u8 = if ((base_flags & (c.inode_nocompress | c.inode_nodatacow)) != 0)
            c.compress_none
        else
            default_compress;
        if (comp_algo != c.compress_none and df.virtual_size <= sector_size) continue;

        for (df.runs.items, 0..) |run, run_idx| {
            const data = run.data.items;
            if (data.len < ss_usize) continue;
            if ((run.offset % sector_size) != 0 or (data.len % ss_usize) != 0) continue;

            var pr: PreparedRun = .{
                .comp_algo = comp_algo,
                .with_csum = with_csum,
                .is_nocow = is_nocow,
            };
            errdefer pr.deinit(fs.allocator);

            if (comp_algo == c.compress_none) {
                const num_segs = (data.len + max_ext_usize - 1) / max_ext_usize;
                const segs = try fs.allocator.alloc(PreparedUncompSeg, num_segs);
                for (segs) |*s| s.* = .{ .buf_off = 0, .file_off = 0, .len = 0, .is_zero = false, .csums = null };
                pr.uncomp_segs = segs;

                var pos: usize = 0;
                var seg_i: usize = 0;
                while (pos < data.len) : (seg_i += 1) {
                    const seg_len = @min(max_ext_usize, data.len - pos);
                    const slice = data[pos .. pos + seg_len];
                    const is_zero = !is_nocow and @import("simd_bytes.zig").allZero(slice);
                    var cs_opt: ?[]u8 = null;
                    if (!is_zero and with_csum) {
                        const ct0 = metrics.monotonicNs();
                        const cs_buf = try fs.allocator.alloc(u8, (seg_len / ss_usize) * csum_sz);
                        errdefer fs.allocator.free(cs_buf);
                        try csum.computeSectorCsumsParallel(csum_type, slice, ss_usize, cs_buf);
                        const cdt = metrics.elapsedNs(ct0);
                        _ = fs.metrics.csum_ns.fetchAdd(cdt, .monotonic);
                        _ = fs.metrics.csum_bytes.fetchAdd(seg_len, .monotonic);
                        cs_opt = cs_buf;
                    }
                    segs[seg_i] = .{
                        .buf_off = pos,
                        .file_off = run.offset + @as(u64, pos),
                        .len = seg_len,
                        .is_zero = is_zero,
                        .csums = cs_opt,
                    };
                    pos += seg_len;
                }
            } else {
                const step: usize = compress.max_compressed_extent_bytes;
                const num_chunks = (data.len + step - 1) / step;
                const chunks = try fs.allocator.alloc(PreparedChunk, num_chunks);
                for (chunks) |*ch| ch.* = .{};
                pr.comp_chunks = chunks;

                runParallelCompressChunks(
                    fs,
                    data,
                    run.offset,
                    chunks,
                    comp_algo,
                    ss_usize,
                    csum_type,
                    csum_sz,
                    with_csum,
                    is_nocow,
                );

                // Count and precompute parallel checksums for merged incompressible runs (up to 8 MiB each).
                var incomp_count: usize = 0;
                var ci: usize = 0;
                while (ci < num_chunks) {
                    if (chunks[ci].is_zero or chunks[ci].is_compressed) {
                        ci += 1;
                        continue;
                    }
                    var rlen = chunks[ci].uncomp_len;
                    var nj = ci + 1;
                    while (nj < num_chunks and !chunks[nj].is_compressed and !chunks[nj].is_zero and
                        rlen + chunks[nj].uncomp_len <= max_ext_usize)
                    {
                        rlen += chunks[nj].uncomp_len;
                        nj += 1;
                    }
                    incomp_count += 1;
                    ci = nj;
                }

                if (incomp_count > 0) {
                    const isegs = try fs.allocator.alloc(PreparedUncompSeg, incomp_count);
                    for (isegs) |*s| s.* = .{ .buf_off = 0, .file_off = 0, .len = 0, .is_zero = false, .csums = null };
                    pr.incomp_segs = isegs;

                    var s_idx: usize = 0;
                    ci = 0;
                    while (ci < num_chunks) {
                        if (chunks[ci].is_zero or chunks[ci].is_compressed) {
                            ci += 1;
                            continue;
                        }
                        const run_buf_off = chunks[ci].buf_off;
                        const run_file_off = chunks[ci].file_off;
                        var rlen = chunks[ci].uncomp_len;
                        var nj = ci + 1;
                        while (nj < num_chunks and !chunks[nj].is_compressed and !chunks[nj].is_zero and
                            rlen + chunks[nj].uncomp_len <= max_ext_usize)
                        {
                            rlen += chunks[nj].uncomp_len;
                            nj += 1;
                        }
                        var cs_opt: ?[]u8 = null;
                        if (with_csum) {
                            const ct0 = metrics.monotonicNs();
                            const cs_buf = try fs.allocator.alloc(u8, (rlen / ss_usize) * csum_sz);
                            errdefer fs.allocator.free(cs_buf);
                            try csum.computeSectorCsumsParallel(csum_type, data[run_buf_off .. run_buf_off + rlen], ss_usize, cs_buf);
                            const cdt = metrics.elapsedNs(ct0);
                            _ = fs.metrics.csum_ns.fetchAdd(cdt, .monotonic);
                            _ = fs.metrics.csum_bytes.fetchAdd(rlen, .monotonic);
                            cs_opt = cs_buf;
                        }
                        chunks[ci].incomp_seg_idx = s_idx;
                        isegs[s_idx] = .{
                            .buf_off = run_buf_off,
                            .file_off = run_file_off,
                            .len = rlen,
                            .is_zero = false,
                            .csums = cs_opt,
                        };
                        s_idx += 1;
                        ci = nj;
                    }
                }
            }

            try batch.runs.put(fs.allocator, .{ .subvol_id = fk.subvol_id, .ino = fk.ino, .run_idx = run_idx }, pr);
        }
    }
}

fn rollbackFlushingFilesOnError(fs: *FS, swapped_dirty: bool, err: anyerror) void {
    // Publish sticky error FIRST (atomically!) BEFORE waking any waiting writers so woken threads
    // immediately observe the failure instead of admitting new writes!
    fs.recordWriteErrorLocked(err);

    if (swapped_dirty) {
        // Zero-loss rollback: preserve every acknowledged byte in flushing_files UNDER newer dirty_files!
        fs.wb_lock.lockExclusive();
        if (fs.dirty_files.count() == 0) {
            // Fast zero-allocation infallible swap when no concurrent writes raced with the failed flush.
            std.mem.swap(std.AutoHashMapUnmanaged(wb.FileKey, wb.DirtyFile), &fs.dirty_files, &fs.flushing_files);
            fs.dirty_bytes_total = fs.flushing_bytes_total;
            fs.dirty_bytes_atomic.store(fs.dirty_bytes_total, .release);
            fs.dirty_count_atomic.store(fs.dirty_files.count(), .release);
            fs.flushing_bytes_total = 0;
            fs.flushing_bytes_atomic.store(0, .release);
            fs.flushing_count_atomic.store(0, .release);
            fs.flushing_active = false;
        } else {
            const MergedItem = struct { key: wb.FileKey, df: wb.DirtyFile };
            var merged_list: std.ArrayList(MergedItem) = .empty;
            var rollback_ok = true;

            fs.dirty_files.ensureUnusedCapacity(fs.allocator, fs.flushing_files.count()) catch {
                rollback_ok = false;
            };
            if (rollback_ok) {
                var fit = fs.flushing_files.iterator();
                while (fit.next()) |entry| {
                    const fk = entry.key_ptr.*;
                    if (fs.dirty_files.getPtr(fk)) |new_df| {
                        const combined = new_df.buildMergedOlderUnderSelf(fs.allocator, entry.value_ptr) catch {
                            rollback_ok = false;
                            break;
                        };
                        merged_list.append(fs.allocator, .{ .key = fk, .df = combined }) catch {
                            var c_drop = combined;
                            c_drop.deinit(fs.allocator);
                            rollback_ok = false;
                            break;
                        };
                    }
                }
            }

            if (rollback_ok) {
                for (merged_list.items) |mi| {
                    const existing = fs.dirty_files.getPtr(mi.key).?;
                    const old_b = existing.buffered_bytes;
                    existing.deinit(fs.allocator);
                    existing.* = mi.df;
                    const delta: isize = @as(isize, @intCast(mi.df.buffered_bytes)) - @as(isize, @intCast(old_b));
                    fs.applyDirtyDeltaWbLocked(delta);
                    if (fs.flushing_files.fetchRemove(mi.key)) |old_kv| {
                        var old_fl = old_kv.value;
                        old_fl.deinit(fs.allocator);
                    }
                }
                merged_list.deinit(fs.allocator);

                var fit2 = fs.flushing_files.iterator();
                while (fit2.next()) |entry| {
                    const b = entry.value_ptr.buffered_bytes;
                    fs.dirty_files.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
                    fs.applyDirtyDeltaWbLocked(@intCast(b));
                }
                fs.flushing_files.clearRetainingCapacity();
                fs.flushing_bytes_total = 0;
                fs.flushing_bytes_atomic.store(0, .release);
                fs.flushing_count_atomic.store(0, .release);
                fs.flushing_active = false;
            } else {
                for (merged_list.items) |*mi| mi.df.deinit(fs.allocator);
                merged_list.deinit(fs.allocator);
                fs.setForcedReadOnlyFmt("writeback rollback OOM; preserving dirty & flushing layers", .{});
                fs.flushing_active = false;
            }
        }
        fs.wb_cond.broadcast();
        fs.wb_lock.unlockExclusive();
    } else {
        fs.wb_lock.lockExclusive();
        fs.wb_cond.broadcast();
        fs.wb_lock.unlockExclusive();
    }
}

fn finalizeFlushingFilesOnSuccess(fs: *FS, swapped_dirty: bool) void {
    if (!swapped_dirty) return;
    fs.wb_lock.lockExclusive();
    var fit = fs.flushing_files.valueIterator();
    while (fit.next()) |df| df.deinitWithPool(fs.allocator, &fs.wb_buf_pool);
    fs.flushing_files.clearRetainingCapacity();
    fs.flushing_bytes_total = 0;
    fs.flushing_bytes_atomic.store(0, .release);
    fs.flushing_count_atomic.store(0, .release);
    fs.flushing_active = false;
    fs.wb_cond.broadcast();
    fs.wb_lock.unlockExclusive();
}

fn flushLockedWithTriggerEx(fs: *FS, do_sync: bool, trigger: metrics.WritebackTrigger, decouple_fs_lock: bool) !void {
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return;

    const has_staged = fs.staged_tx != null;

    var batch_bytes: usize = 0;
    var batch_files: usize = 0;
    var swapped_dirty = false;
    {
        const w_t0 = metrics.monotonicNs();
        fs.wb_lock.lockExclusive();
        const w_dt = metrics.elapsedNs(w_t0);
        if (w_dt > 0) _ = fs.metrics.wb_lock_wait_ns.fetchAdd(w_dt, .monotonic);
        defer fs.wb_lock.unlockExclusive();

        if (fs.dirty_files.count() > 0 and !has_staged) {
            var any_non_pristine = false;
            var pit = fs.dirty_files.valueIterator();
            while (pit.next()) |df| {
                if (!df.isPristine()) {
                    any_non_pristine = true;
                    break;
                }
            }
            if (!any_non_pristine) {
                var pit2 = fs.dirty_files.valueIterator();
                while (pit2.next()) |df| df.deinit(fs.allocator);
                fs.dirty_files.clearRetainingCapacity();
                fs.dirty_count_atomic.store(0, .release);
                fs.dirty_since_ms.store(0, .release);
            }
        }

        if (fs.dirty_files.count() == 0 and !has_staged) {
            if (do_sync) {
                fs.syncAllDevices() catch |err| {
                    fs.recordWriteErrorLocked(err);
                    return err;
                };
                if (fs.space) |sp| sp.onDevicesSynced();
            }
            return;
        }

        if (fs.dirty_files.count() > 0) {
            std.debug.assert(fs.flushing_files.count() == 0);
            std.mem.swap(std.AutoHashMapUnmanaged(wb.FileKey, wb.DirtyFile), &fs.dirty_files, &fs.flushing_files);
            batch_bytes = fs.dirty_bytes_total;
            batch_files = fs.flushing_files.count();
            fs.flushing_bytes_total = batch_bytes;
            fs.flushing_bytes_atomic.store(batch_bytes, .release);
            fs.flushing_count_atomic.store(batch_files, .release);
            fs.flushing_active = true;
            fs.dirty_bytes_total = 0;
            fs.dirty_bytes_atomic.store(0, .release);
            fs.dirty_count_atomic.store(0, .release);
            swapped_dirty = true;
        }
        fs.dirty_since_ms.store(0, .release);
    }

    fs.metrics.recordTrigger(trigger);
    _ = fs.metrics.batch_bytes_total.fetchAdd(batch_bytes, .monotonic);
    _ = fs.metrics.batch_files_total.fetchAdd(batch_files, .monotonic);

    flushFlushingMapInnerLocked(fs, do_sync, trigger, batch_bytes, batch_files, decouple_fs_lock, null) catch |err| {
        rollbackFlushingFilesOnError(fs, swapped_dirty, err);
        return err;
    };

    finalizeFlushingFilesOnSuccess(fs, swapped_dirty);
    if (do_sync and fs.is_zoned) {
        _ = fs.reclaimEmptyZonedBgsLocked() catch {};
    }
}

fn flushFlushingMapInnerLocked(
    fs: *FS,
    do_sync: bool,
    trigger: metrics.WritebackTrigger,
    batch_bytes: usize,
    batch_files: usize,
    decouple_fs_lock: bool,
    prepared_batch: ?*const PreparedBatch,
) !void {
    var keys: std.ArrayList(wb.FileKey) = .empty;
    defer keys.deinit(fs.allocator);
    if (fs.flushing_files.count() > 0) {
        try keys.ensureTotalCapacity(fs.allocator, fs.flushing_files.count());
        var kit = fs.flushing_files.keyIterator();
        while (kit.next()) |k| keys.appendAssumeCapacity(k.*);
        std.mem.sort(wb.FileKey, keys.items, {}, struct {
            fn lt(_: void, a: wb.FileKey, b: wb.FileKey) bool {
                if (a.subvol_id != b.subvol_id) return a.subvol_id < b.subvol_id;
                return a.ino < b.ino;
            }
        }.lt);
    }

    const using_staged = (fs.staged_tx != null);
    const had_staged_ops = fs.staged_ops;
    const t = if (fs.staged_tx) |stx| stx else try Tx.begin(fs);
    defer {
        if (using_staged and !t.commit_state.isPublished()) {
            if (had_staged_ops > 0) {
                fs.setForcedReadOnlyFmt("staged metadata commit failed at gen {d}", .{t.gen});
                fs.staged_tx = null;
            } else {
                fs.clearStagedStateLocked(false);
            }
        }
        t.deinit();
    }
    t.is_dirty_flush = true;
    t.defer_data_io = decouple_fs_lock;
    t.trigger = trigger;
    t.batch_dirty_bytes = batch_bytes;
    t.batch_files = batch_files;

    const now = ondisk.Timespec.nowUtc();
    for (keys.items) |fk| {
        const df = fs.flushing_files.getPtr(fk) orelse continue;
        if (df.isPristine()) continue;
        const fs_tree = try t.tree(df.subvol_id);

        const in_hit = (try fs_tree.get(.{ .objectid = df.ino, .key_type = c.inode_item_key, .offset = 0 })) orelse continue;
        in_hit.deinit();

        if (df.min_disk_size < df.committed_size) {
            try truncateInodeTx(t, df.subvol_id, fs_tree, df.ino, df.min_disk_size, now);
        }

        for (df.runs.items, 0..) |run, run_idx| {
            if (run.data.items.len == 0) continue;
            const prep_run = if (prepared_batch) |pb|
                pb.runs.getPtr(.{ .subvol_id = fk.subvol_id, .ino = fk.ino, .run_idx = run_idx })
            else
                null;
            try writeInodeDataTxWithOpts(t, df.subvol_id, fs_tree, df.ino, run.data.items, run.offset, now, .{
                .borrow_aligned_data = decouple_fs_lock,
                .prepared_run = prep_run,
            });
        }

        var cur_inode = try getInodeTx(fs_tree, df.ino);
        if (df.size_dirty and cur_inode.size != df.virtual_size) {
            try truncateInodeTx(t, df.subvol_id, fs_tree, df.ino, df.virtual_size, now);
            cur_inode = try getInodeTx(fs_tree, df.ino);
        }

        if (df.atime != null or df.mtime != null or df.ctime != null or df.perm != null) {
            if (df.atime) |at| cur_inode.atime = at;
            if (df.mtime) |mt| cur_inode.mtime = mt;
            if (df.ctime) |ct_val| {
                // Explicit setBasicByIno/setTimes ctime MUST be honored even if older than live inode ctime.
                // Auto-generated data-write ctime must NOT regress a newer in-place metadata op's ctime!
                if (df.ctime_explicit or isTimespecGe(ct_val, cur_inode.ctime)) {
                    cur_inode.ctime = ct_val;
                }
            }
            if (df.perm) |perm| cur_inode.mode = (cur_inode.mode & c.mode_type_mask) | (perm & 0o7777);
            cur_inode.transid = t.gen;
            cur_inode.sequence += 1;
            const in_bytes = cur_inode.toBytes();
            try fs_tree.put(.{ .objectid = df.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }

    const durability = tx_mod.CommitDurability.fromBool(do_sync);
    if (decouple_fs_lock) {
        try t.commitDecoupled(durability);
    } else {
        try t.commitLocked(durability);
    }
}

// --- Public Write Operations ---

pub fn createFile(fs: *FS, p: []const u8, mode: u32) !void {
    _ = try createFileReturningStat(fs, p, mode);
}

pub fn createFileReturningStat(fs: *FS, p: []const u8, mode_in: u32) !fs_mod.StatInfo {
    return createFileReturningStatWithOwner(fs, p, mode_in, 0, 0);
}

pub fn createFileReturningStatWithOwner(fs: *FS, p: []const u8, mode_in: u32, uid: u32, gid: u32) !fs_mod.StatInfo {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    var out_sv: u64 = 0;
    var out_ino: u64 = 0;
    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, p: []const u8, mode: u32, uid: u32, gid: u32, out_sv: *u64, out_ino: *u64, out_inode: *ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = fs.default_subvol,
        .p = p,
        .mode = mode,
        .uid = uid,
        .gid = gid,
        .out_sv = &out_sv,
        .out_ino = &out_ino,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDirWithOwner(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now, ctx.uid, ctx.gid);
            ctx.out_sv.* = parent.parent.subvol_id;
            ctx.out_ino.* = created.ino;
            ctx.out_inode.* = created.inode;
        }
    }.exec);
    preseedNewRegularFileLocked(fs, out_sv, out_ino, out_inode);
    return fs_mod.statInfoFromInode(out_sv, out_ino, out_inode);
}

pub fn writeFile(fs: *FS, p: []const u8, data: []const u8, mode: u32) !void {
    return writeFileInSubvol(fs, fs.defaultSubvolId(), p, data, mode);
}

/// Writes `data` to `p` with explicit per-write compression algorithm and/or NOCOW flags.
pub fn writeFileWithOptions(fs: *FS, p: []const u8, data: []const u8, mode_in: u32, opts: WriteOpts) !void {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));
    const subvol_id = fs.defaultSubvolId();

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    // Flush any pending writeback state first so explicit CLI/API writes are immediately durable and consistent.
    if (fs.dirty_count_atomic.load(.acquire) > 0) try flushLocked(fs, false);

    const Ctx = struct { subvol_id: u64, p: []const u8, data: []const u8, mode: u32, opts: WriteOpts };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .p = p, .data = data, .mode = mode, .opts = opts }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var ino: u64 = 0;
            var existed = false;
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name)) |di| {
                if (di.location.key_type == c.root_item_key or di.file_type == c.ft_dir) {
                    return fs_mod.FsError.IsDir;
                }
                ino = di.location.objectid;
                const cur_in = try getInodeTx(fs_tree, ino);
                if ((cur_in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
                existed = true;
            } else {
                const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
                ino = created.ino;
            }

            if (ctx.opts.nocow) {
                if (t.fs.is_zoned) return fs_mod.FsError.Unsupported;
                var in = try getInodeTx(fs_tree, ino);
                if (!existed or in.size == 0) {
                    in.flags |= c.inode_nodatacow | c.inode_nodatasum;
                    in.transid = t.gen;
                    in.sequence += 1;
                    const in_b = in.toBytes();
                    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
                } else if ((in.flags & c.inode_nodatacow) == 0) {
                    // Existing file was not NOCOW: truncate to 0 first so new extents are NOCOW/NODATASUM cleanly.
                    try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, 0, now);
                    in = try getInodeTx(fs_tree, ino);
                    in.flags |= c.inode_nodatacow | c.inode_nodatasum;
                    in.transid = t.gen;
                    in.sequence += 1;
                    const in_b = in.toBytes();
                    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
                }
                // Existing NOCOW file: write over [0..data.len) in-place (falling back to COW if shared) then trim tail!
                if (ctx.data.len > 0) {
                    try writeInodeDataTxWithOpts(t, parent.parent.subvol_id, fs_tree, ino, ctx.data, 0, now, .{ .compress = c.compress_none, .nocow = true });
                }
                const after_in = try getInodeTx(fs_tree, ino);
                if (after_in.size != ctx.data.len) {
                    try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, ctx.data.len, now);
                }
                return;
            }

            if (existed) {
                try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, 0, now);
            }
            if (ctx.data.len > 0) {
                try writeInodeDataTxWithOpts(t, parent.parent.subvol_id, fs_tree, ino, ctx.data, 0, now, ctx.opts);
            }
        }
    }.exec);
}

pub fn writeFileInSubvol(fs: *FS, subvol_id: u64, p: []const u8, data: []const u8, mode_in: u32) !void {
    const mode = if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777));

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    if (fs.writeback_enabled) {
        var target_subvol: u64 = subvol_id;
        var target_ino: u64 = 0;
        var disk_inode: ondisk.InodeItem = .{};

        if (fs.resolvePathLocked(fs.allocator, subvol_id, p)) |res_val| {
            var res = res_val;
            defer res.deinit(fs.allocator);
            if (res.item.isDir()) return fs_mod.FsError.IsDir;
            if ((res.item.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
            target_subvol = res.subvol_id;
            target_ino = res.ino;
            try fs.checkSubvolWritableLocked(target_subvol);
            disk_inode = try fs.getInodeLocked(target_subvol, target_ino);
            const q_delta = quota.estimateWriteQuotaDeltaLocked(fs, target_subvol, target_ino, 0, data.len);
            try quota.checkQuotaLimitLocked(fs, null, target_subvol, q_delta);
        } else |err| {
            if (err != fs_mod.FsError.NotFound) return err;
            var created_subvol: u64 = 0;
            var created_ino: u64 = 0;
            var created_inode: ondisk.InodeItem = .{};
            const Ctx = struct {
                subvol_id: u64,
                p: []const u8,
                mode: u32,
                data_len: usize,
                out_sv: *u64,
                out_ino: *u64,
                out_in: *ondisk.InodeItem,
            };
            try runMetadataTxLocked(fs, Ctx{
                .subvol_id = subvol_id,
                .p = p,
                .mode = mode,
                .data_len = data.len,
                .out_sv = &created_subvol,
                .out_ino = &created_ino,
                .out_in = &created_inode,
            }, struct {
                fn exec(t: *Tx, ctx: Ctx) anyerror!void {
                    const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
                    try t.fs.checkSubvolWritableLocked(parent.parent.subvol_id);
                    try quota.checkQuotaLimitLocked(t.fs, t, parent.parent.subvol_id, alloc_mod.alignUp(ctx.data_len, t.fs.sb.sectorsize));
                    const fs_tree = try t.tree(parent.parent.subvol_id);
                    const now = ondisk.Timespec.nowUtc();
                    const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
                    ctx.out_sv.* = parent.parent.subvol_id;
                    ctx.out_ino.* = created.ino;
                    ctx.out_in.* = created.inode;
                }
            }.exec);
            target_subvol = created_subvol;
            target_ino = created_ino;
            disk_inode = created_inode;
        }

        const now = ondisk.Timespec.nowUtc();
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            const df = try getOrCreateDirtyFileWbLocked(fs, target_subvol, target_ino, disk_inode);
            const d1 = df.truncate(fs.allocator, 0, now);
            fs.applyDirtyDeltaWbLocked(d1);
            if (data.len > 0) {
                const d2 = try df.writeWithPool(fs.allocator, &fs.wb_buf_pool, 0, data, now);
                fs.applyDirtyDeltaWbLocked(d2);
            }
        }
        try maybeAutoFlushLocked(fs);
        return;
    }

    const Ctx = struct { subvol_id: u64, p: []const u8, data: []const u8, mode: u32 };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .p = p, .data = data, .mode = mode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var ino: u64 = 0;
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name)) |di| {
                if (di.location.key_type == c.root_item_key or di.file_type == c.ft_dir) {
                    return fs_mod.FsError.IsDir;
                }
                ino = di.location.objectid;
                const cur_in = try getInodeTx(fs_tree, ino);
                if ((cur_in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
                try truncateInodeTx(t, parent.parent.subvol_id, fs_tree, ino, 0, now);
            } else {
                const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_reg_file, now);
                ino = created.ino;
            }
            if (ctx.data.len > 0) {
                try writeInodeDataTx(t, parent.parent.subvol_id, fs_tree, ino, ctx.data, 0, now);
            }
        }
    }.exec);
}

pub fn writeAt(fs: *FS, p: []const u8, data: []const u8, off: u64) !usize {
    return writeAtInSubvol(fs, fs.defaultSubvolId(), p, data, off);
}

pub fn writeAtInSubvol(fs: *FS, subvol_id: u64, p: []const u8, data: []const u8, off: u64) !usize {
    if (data.len == 0) return 0;

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.item.isDir()) return fs_mod.FsError.IsDir;
    if ((r.item.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

    if (fs.writeback_enabled) {
        try fs.checkSubvolWritableLocked(r.subvol_id);
        const q_delta = quota.estimateWriteQuotaDeltaLocked(fs, r.subvol_id, r.ino, off, data.len);
        try quota.checkQuotaLimitLocked(fs, null, r.subvol_id, q_delta);
        const disk_inode = try fs.getInodeLocked(r.subvol_id, r.ino);
        const now = ondisk.Timespec.nowUtc();
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            const df = try getOrCreateDirtyFileWbLocked(fs, r.subvol_id, r.ino, disk_inode);
            const delta = try df.writeWithPool(fs.allocator, &fs.wb_buf_pool, off, data, now);
            fs.applyDirtyDeltaWbLocked(delta);
        }
        try maybeAutoFlushLocked(fs);
        return data.len;
    }

    const Ctx = struct { subvol_id: u64, ino: u64, data: []const u8, off: u64 };
    try runTxLocked(fs, true, Ctx{ .subvol_id = r.subvol_id, .ino = r.ino, .data = data, .off = off }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try writeInodeDataTx(t, ctx.subvol_id, fs_tree, ctx.ino, ctx.data, ctx.off, now);
        }
    }.exec);
    return data.len;
}

/// High-speed inode-bound write used directly by WinFsp cbWrite.
/// Double-buffered zero-contention fast path: when writeback is enabled and the inode is already
/// present in `dirty_files` or `flushing_files`, writes complete solely under `wb_lock` without
/// touching `fs.lock` — allowing writers to keep pumping to the SAME inode even while a prior
/// batch is committing to disk! Backpressures smoothly at `dirty_backpressure_bytes` (default 192 MiB).
pub fn writeAtByInoExt(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    data: []const u8,
    off: u64,
    write_to_eof: bool,
    constrained_io: bool,
) !fs_mod.WriteByInoResult {
    if (fs.writeback_enabled and !fs.simple_quota_enabled) {
        const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
        var fast_done = false;
        var fast_res: fs_mod.WriteByInoResult = undefined;
        var need_sync_flush = false;

        // Try ultra-fast wb_lock-only path when file already has a cached base_inode in dirty/flushing.
        // Backpressure admission runs BEFORE buffering new bytes so concurrent writers cannot overshoot the hard cap!
        if (fs.wb_ro_subvol_transition.load(.acquire) == 0 and
            (fs.dirty_count_atomic.load(.acquire) > 0 or fs.flushing_count_atomic.load(.acquire) > 0))
        {
            const wt0 = metrics.monotonicNs();
            fs.wb_lock.lockExclusive();
            const wdt = metrics.elapsedNs(wt0);
            if (wdt > 0) _ = fs.metrics.wb_lock_wait_ns.fetchAdd(wdt, .monotonic);
            defer fs.wb_lock.unlockExclusive();

            while (true) {
                if (fs.hasStickyErrorAtomic()) |err| return err;
                if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

                const existing_df = fs.dirty_files.getPtr(key);
                const existing_fl = fs.flushing_files.getPtr(key);
                const has_cached = fs.wb_ro_subvol_transition.load(.acquire) == 0 and
                    ((existing_df != null and existing_df.?.has_base_inode) or
                        (existing_fl != null and existing_fl.?.has_base_inode));
                if (!has_cached) break;

                const cur_vsize: u64 = if (existing_df) |d| d.virtual_size else existing_fl.?.virtual_size;
                var write_off = off;
                if (write_to_eof) write_off = cur_vsize;
                var req_len: usize = data.len;
                if (constrained_io) {
                    if (write_off >= cur_vsize) {
                        var base_zero = if (existing_df) |d| d.base_inode else existing_fl.?.base_inode;
                        base_zero.size = cur_vsize;
                        return .{ .written = 0, .stat = fs_mod.statInfoFromInode(subvol_id, ino, base_zero) };
                    }
                    if (write_off + req_len > cur_vsize) {
                        req_len = @intCast(cur_vsize - write_off);
                    }
                }

                // Pre-admission backpressure gate BEFORE buffering new bytes!
                if (req_len > 0 and fs.async_writeback_enabled) {
                    const prev_buffered = (if (existing_df) |d| d.buffered_bytes else 0) +
                        (if (existing_fl) |fl| fl.buffered_bytes else 0);
                    const bp_limit = effectiveBackpressureLimit(fs, req_len, prev_buffered +| req_len);
                    if (fs.dirty_bytes_total + fs.flushing_bytes_total >= bp_limit) {
                        try waitBackpressureWbLocked(fs, bp_limit);
                        // Re-inspect dirty/flushing after waking (a flush may have completed while parked).
                        continue;
                    }
                }

                const df = if (existing_df) |d| d else blk: {
                    const gop = try fs.dirty_files.getOrPut(fs.allocator, key);
                    gop.value_ptr.* = wb.DirtyFile.initLayeredAfterFlushing(existing_fl.?, ondisk.monotonicMillis());
                    break :blk gop.value_ptr;
                };
                var base = df.base_inode;
                if ((base.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
                if (base.isDir()) return fs_mod.FsError.IsDir;

                if (req_len > 0) {
                    const now = ondisk.Timespec.nowUtc();
                    const delta = try df.writeWithPool(fs.allocator, &fs.wb_buf_pool, write_off, data[0..req_len], now);
                    fs.applyDirtyDeltaWbLocked(delta);
                }

                base.size = df.virtual_size;
                if (df.atime) |at| base.atime = at;
                if (df.mtime) |mt| base.mtime = mt;
                if (df.ctime) |ct_val| base.ctime = ct_val;
                if (df.perm) |p| base.mode = (base.mode & c.mode_type_mask) | (p & 0o7777);
                fast_res = .{ .written = req_len, .stat = fs_mod.statInfoFromInode(subvol_id, ino, base) };
                fast_done = true;

                const hit_threshold = fs.dirty_bytes_total >= fs.dirty_threshold_bytes or fs.dirty_files.count() >= maxDirtyFilesLimit(fs);
                if (fs.async_writeback_enabled) {
                    if (hit_threshold) {
                        fs.bg_flusher_kick = true;
                        fs.wb_cond.broadcast();
                    }
                } else if (hit_threshold) {
                    need_sync_flush = true;
                }
                break;
            }
        }
        if (fast_done) {
            if (need_sync_flush) try flushWithTrigger(fs, false, .threshold);
            return fast_res;
        }

        // Cold path (first write to this inode): keep fs.lock (shared) held across wb_lock acquisition,
        // pre-admission backpressure check, DirtyFile installation, and EOF offset resolution.
        // If backpressured, drop fs.lock BEFORE waiting and re-validate inode state on retry!
        var res_stat: fs_mod.StatInfo = undefined;
        var req_len: usize = data.len;
        while (true) {
            fs.lock.lockShared();
            var fs_locked = true;
            defer if (fs_locked) fs.lock.unlockShared();

            try fs.checkSubvolWritableLocked(subvol_id);
            const disk_inode = try fs.getInodeLocked(subvol_id, ino);
            if (disk_inode.isDir()) return fs_mod.FsError.IsDir;
            if ((disk_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

            const wt0 = metrics.monotonicNs();
            fs.wb_lock.lockExclusive();
            const wdt = metrics.elapsedNs(wt0);
            if (wdt > 0) _ = fs.metrics.wb_lock_wait_ns.fetchAdd(wdt, .monotonic);
            defer fs.wb_lock.unlockExclusive();

            if (fs.hasStickyErrorAtomic()) |err| return err;
            if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

            const existing_df = fs.dirty_files.getPtr(key);
            const existing_fl = if (fs.flushing_files.count() > 0) fs.flushing_files.getPtr(key) else null;
            const cur_vsize: u64 = if (existing_df) |d| d.virtual_size else if (existing_fl) |fl| fl.virtual_size else disk_inode.size;
            var write_off = off;
            if (write_to_eof) write_off = cur_vsize;
            req_len = data.len;
            if (constrained_io) {
                if (write_off >= cur_vsize) {
                    var eff = disk_inode;
                    eff.size = cur_vsize;
                    return .{ .written = 0, .stat = fs_mod.statInfoFromInode(subvol_id, ino, eff) };
                }
                if (write_off + req_len > cur_vsize) {
                    req_len = @intCast(cur_vsize - write_off);
                }
            }

            if (req_len > 0 and fs.async_writeback_enabled) {
                const prev_buffered = (if (existing_df) |d| d.buffered_bytes else 0) +
                    (if (existing_fl) |fl| fl.buffered_bytes else 0);
                const bp_limit = effectiveBackpressureLimit(fs, req_len, prev_buffered +| req_len);
                if (fs.dirty_bytes_total + fs.flushing_bytes_total >= bp_limit) {
                    // Drop fs.lock BEFORE sleeping on wb_cond so background flusher never deadlocks,
                    // then retry the loop to re-validate subvol/inode state cleanly!
                    fs.lock.unlockShared();
                    fs_locked = false;
                    try waitBackpressureWbLocked(fs, bp_limit);
                    continue;
                }
            }

            const df = try getOrCreateDirtyFileWbLocked(fs, subvol_id, ino, disk_inode);
            if (req_len > 0) {
                const now = ondisk.Timespec.nowUtc();
                const delta = try df.writeWithPool(fs.allocator, &fs.wb_buf_pool, write_off, data[0..req_len], now);
                fs.applyDirtyDeltaWbLocked(delta);
            }
            var updated = disk_inode;
            updated.size = df.virtual_size;
            if (df.atime) |at| updated.atime = at;
            if (df.mtime) |mt| updated.mtime = mt;
            if (df.ctime) |ct_val| updated.ctime = ct_val;
            if (df.perm) |p| updated.mode = (updated.mode & c.mode_type_mask) | (p & 0o7777);
            res_stat = fs_mod.statInfoFromInode(subvol_id, ino, updated);

            const hit_threshold = fs.dirty_bytes_total >= fs.dirty_threshold_bytes or fs.dirty_files.count() >= maxDirtyFilesLimit(fs);
            if (fs.async_writeback_enabled) {
                if (hit_threshold) {
                    fs.bg_flusher_kick = true;
                    fs.wb_cond.broadcast();
                }
            } else if (hit_threshold) {
                need_sync_flush = true;
            }
            break;
        }
        if (need_sync_flush) try flushWithTrigger(fs, false, .threshold);
        return .{ .written = req_len, .stat = res_stat };
    }

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    const disk_inode = try fs.getInodeLocked(subvol_id, ino);
    if (disk_inode.isDir()) return fs_mod.FsError.IsDir;
    if ((disk_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

    var eff_inode = disk_inode;
    fs.applyDirtyToInodeLocked(subvol_id, ino, &eff_inode);

    var write_off = off;
    if (write_to_eof) write_off = eff_inode.size;
    var req_len: usize = data.len;
    if (constrained_io) {
        if (write_off >= eff_inode.size) {
            return .{ .written = 0, .stat = fs_mod.statInfoFromInode(subvol_id, ino, eff_inode) };
        }
        if (write_off + req_len > eff_inode.size) {
            req_len = @intCast(eff_inode.size - write_off);
        }
    }
    if (req_len == 0) {
        return .{ .written = 0, .stat = fs_mod.statInfoFromInode(subvol_id, ino, eff_inode) };
    }

    const slice = data[0..req_len];
    if (fs.writeback_enabled) {
        try fs.checkSubvolWritableLocked(subvol_id);
        const q_delta = quota.estimateWriteQuotaDeltaLocked(fs, subvol_id, ino, write_off, slice.len);
        try quota.checkQuotaLimitLocked(fs, null, subvol_id, q_delta);
        const now = ondisk.Timespec.nowUtc();
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            const df = try getOrCreateDirtyFileWbLocked(fs, subvol_id, ino, disk_inode);
            const delta = try df.writeWithPool(fs.allocator, &fs.wb_buf_pool, write_off, slice, now);
            fs.applyDirtyDeltaWbLocked(delta);
        }

        var updated = disk_inode;
        fs.applyDirtyToInodeLocked(subvol_id, ino, &updated);
        const res_stat = fs_mod.statInfoFromInode(subvol_id, ino, updated);

        try maybeAutoFlushLocked(fs);
        return .{ .written = req_len, .stat = res_stat };
    }

    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, ino: u64, data: []const u8, off: u64, out: *ondisk.InodeItem };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .ino = ino, .data = slice, .off = write_off, .out = &out_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try writeInodeDataTx(t, ctx.subvol_id, fs_tree, ctx.ino, ctx.data, ctx.off, now);
            ctx.out.* = try getInodeTx(fs_tree, ctx.ino);
        }
    }.exec);
    return .{ .written = req_len, .stat = fs_mod.statInfoFromInode(subvol_id, ino, out_inode) };
}

pub fn truncate(fs: *FS, p: []const u8, size: u64) !void {
    return truncateInSubvol(fs, fs.defaultSubvolId(), p, size);
}

pub fn truncateInSubvol(fs: *FS, subvol_id: u64, p: []const u8, size: u64) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.item.isDir()) return fs_mod.FsError.IsDir;

    _ = try truncateByInoLocked(fs, r.subvol_id, r.ino, size, false);
}

pub fn truncateByIno(fs: *FS, subvol_id: u64, ino: u64, new_size: u64, set_alloc_only: bool) !fs_mod.StatInfo {
    if (fs.writeback_enabled and !fs.simple_quota_enabled) {
        const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
        // Ultra-fast wb_lock-only path when inode already has cached base_inode in dirty/flushing (0 fs.lock!).
        if (fs.wb_ro_subvol_transition.load(.acquire) == 0 and
            (fs.dirty_count_atomic.load(.acquire) > 0 or fs.flushing_count_atomic.load(.acquire) > 0))
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            if (fs.hasStickyErrorAtomic()) |err| return err;
            if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

            const existing_df = fs.dirty_files.getPtr(key);
            const existing_fl = fs.flushing_files.getPtr(key);
            const has_cached = fs.wb_ro_subvol_transition.load(.acquire) == 0 and
                ((existing_df != null and existing_df.?.has_base_inode) or
                    (existing_fl != null and existing_fl.?.has_base_inode));
            if (has_cached) {
                const cur_ref = existing_df orelse existing_fl.?;
                var base = cur_ref.base_inode;
                if (base.isDir()) return fs_mod.FsError.IsDir;
                if ((base.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

                if (set_alloc_only and new_size >= cur_ref.virtual_size) {
                    base.size = cur_ref.virtual_size;
                    if (cur_ref.atime) |at| base.atime = at;
                    if (cur_ref.mtime) |mt| base.mtime = mt;
                    if (cur_ref.ctime) |ct_val| base.ctime = ct_val;
                    if (cur_ref.perm) |p| base.mode = (base.mode & c.mode_type_mask) | (p & 0o7777);
                    return fs_mod.statInfoFromInode(subvol_id, ino, base);
                }

                const df = if (existing_df) |d| d else blk: {
                    const gop = try fs.dirty_files.getOrPut(fs.allocator, key);
                    gop.value_ptr.* = wb.DirtyFile.initLayeredAfterFlushing(existing_fl.?, ondisk.monotonicMillis());
                    break :blk gop.value_ptr;
                };
                const now = ondisk.Timespec.nowUtc();
                const delta = df.truncate(fs.allocator, new_size, now);
                fs.applyDirtyDeltaWbLocked(delta);

                base.size = df.virtual_size;
                if (df.atime) |at| base.atime = at;
                if (df.mtime) |mt| base.mtime = mt;
                if (df.ctime) |ct_val| base.ctime = ct_val;
                if (df.perm) |p| base.mode = (base.mode & c.mode_type_mask) | (p & 0o7777);
                return fs_mod.statInfoFromInode(subvol_id, ino, base);
            }
        }

        // Cold path: hold fs.lock (SHARED, never exclusive!) across wb_lock acquisition (strict fs.lock -> wb_lock order).
        fs.lock.lockShared();
        defer fs.lock.unlockShared();
        try fs.checkSubvolWritableLocked(subvol_id);
        const disk_inode = try fs.getInodeLocked(subvol_id, ino);
        if (disk_inode.isDir()) return fs_mod.FsError.IsDir;
        if ((disk_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

        fs.wb_lock.lockExclusive();
        defer fs.wb_lock.unlockExclusive();
        if (fs.hasStickyErrorAtomic()) |err| return err;
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        if (set_alloc_only) {
            var cur_size = disk_inode.size;
            if (fs.dirty_files.getPtr(key)) |d| {
                cur_size = d.virtual_size;
            } else if (fs.flushing_files.getPtr(key)) |fl| {
                cur_size = fl.virtual_size;
            }
            if (new_size >= cur_size) {
                var eff = disk_inode;
                eff.size = cur_size;
                return fs_mod.statInfoFromInode(subvol_id, ino, eff);
            }
        }

        const df = try getOrCreateDirtyFileWbLocked(fs, subvol_id, ino, disk_inode);
        const now = ondisk.Timespec.nowUtc();
        const delta = df.truncate(fs.allocator, new_size, now);
        fs.applyDirtyDeltaWbLocked(delta);
        var updated = disk_inode;
        updated.size = df.virtual_size;
        if (df.atime) |at| updated.atime = at;
        if (df.mtime) |mt| updated.mtime = mt;
        if (df.ctime) |ct_val| updated.ctime = ct_val;
        if (df.perm) |p| updated.mode = (updated.mode & c.mode_type_mask) | (p & 0o7777);
        return fs_mod.statInfoFromInode(subvol_id, ino, updated);
    }

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    return truncateByInoLocked(fs, subvol_id, ino, new_size, set_alloc_only);
}

fn truncateByInoLocked(fs: *FS, subvol_id: u64, ino: u64, new_size: u64, set_alloc_only: bool) !fs_mod.StatInfo {
    try fs.checkSubvolWritableLocked(subvol_id);
    const disk_inode = try fs.getInodeLocked(subvol_id, ino);
    if (disk_inode.isDir()) return fs_mod.FsError.IsDir;
    if ((disk_inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

    var eff_inode = disk_inode;
    fs.applyDirtyToInodeLocked(subvol_id, ino, &eff_inode);

    if (set_alloc_only and new_size >= eff_inode.size) {
        return fs_mod.statInfoFromInode(subvol_id, ino, eff_inode);
    }

    if (fs.writeback_enabled) {
        const now = ondisk.Timespec.nowUtc();
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            const df = try getOrCreateDirtyFileWbLocked(fs, subvol_id, ino, disk_inode);
            const delta = df.truncate(fs.allocator, new_size, now);
            fs.applyDirtyDeltaWbLocked(delta);
        }
        var updated = disk_inode;
        fs.applyDirtyToInodeLocked(subvol_id, ino, &updated);
        return fs_mod.statInfoFromInode(subvol_id, ino, updated);
    }

    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, ino: u64, size: u64, out: *ondisk.InodeItem };
    try runTxLocked(fs, true, Ctx{ .subvol_id = subvol_id, .ino = ino, .size = new_size, .out = &out_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try truncateInodeTx(t, ctx.subvol_id, fs_tree, ctx.ino, ctx.size, now);
            ctx.out.* = try getInodeTx(fs_tree, ctx.ino);
        }
    }.exec);
    return fs_mod.statInfoFromInode(subvol_id, ino, out_inode);
}

pub fn mkdir(fs: *FS, p: []const u8, mode: u32) !void {
    _ = try mkdirReturningStat(fs, p, mode);
}

pub fn mkdirReturningStat(fs: *FS, p: []const u8, mode_in: u32) !fs_mod.StatInfo {
    return mkdirReturningStatWithOwner(fs, p, mode_in, 0, 0);
}

pub fn mkdirReturningStatWithOwner(fs: *FS, p: []const u8, mode_in: u32, uid: u32, gid: u32) !fs_mod.StatInfo {
    const mode = if (mode_in == 0) default_dir_mode else (c.mode_dir | (mode_in & 0o7777));
    var out_stat: fs_mod.StatInfo = .{};
    const Ctx = struct { subvol_id: u64, p: []const u8, mode: u32, uid: u32, gid: u32, out: *fs_mod.StatInfo };
    try runMetadataTx(fs, Ctx{ .subvol_id = fs.defaultSubvolId(), .p = p, .mode = mode, .uid = uid, .gid = gid, .out = &out_stat }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDirWithOwner(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, c.ft_dir, now, ctx.uid, ctx.gid);
            ctx.out.* = fs_mod.statInfoFromInode(parent.parent.subvol_id, created.ino, created.inode);
        }
    }.exec);
    return out_stat;
}

pub fn symlink(fs: *FS, target: []const u8, link_path: []const u8) !void {
    return symlinkInSubvol(fs, fs.defaultSubvolId(), target, link_path);
}

pub fn symlinkInSubvol(fs: *FS, subvol_id: u64, target: []const u8, link_path: []const u8) !void {
    if (target.len >= @min(fs.superblock().sectorsize, @as(u32, 4096))) return fs_mod.FsError.InvalidPath;
    const Ctx = struct { subvol_id: u64, target: []const u8, link_path: []const u8 };
    try runMetadataTx(fs, Ctx{ .subvol_id = subvol_id, .target = target, .link_path = link_path }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.link_path);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDir(t, fs_tree, parent.parent.ino, parent.name, c.mode_symlink | 0o777, c.ft_symlink, now);
            const ino = created.ino;
            const fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = ctx.target.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = ctx.target,
            };
            const fe_bytes = try fe.marshal(t.allocator);
            try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            var in = try getInodeTx(fs_tree, ino);
            in.size = ctx.target.len;
            in.nbytes = ctx.target.len;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

pub fn remove(fs: *FS, p: []const u8) !void {
    return removeInSubvol(fs, fs.defaultSubvolId(), p);
}

pub fn removeInSubvol(fs: *FS, subvol_id: u64, p: []const u8) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    const Ctx = struct { subvol_id: u64, p: []const u8 };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .p = p }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.subvol_id, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try unlinkInDirTx(t, parent.parent.subvol_id, fs_tree, parent.parent.ino, parent.name, now);
        }
    }.exec);
}

/// Creates a hard link `new_link_path` pointing to existing non-directory `existing_path` within the same subvolume.
pub fn link(fs: *FS, existing_path: []const u8, new_link_path: []const u8) !void {
    return linkInSubvol(fs, fs.defaultSubvolId(), existing_path, new_link_path);
}

pub fn linkInSubvol(fs: *FS, subvol_id: u64, existing_path: []const u8, new_link_path: []const u8) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    var upd_sv: u64 = 0;
    var upd_ino: u64 = 0;
    var upd_inode: ondisk.InodeItem = .{};
    const Ctx = struct {
        subvol_id: u64,
        existing_path: []const u8,
        new_link_path: []const u8,
        upd_sv: *u64,
        upd_ino: *u64,
        upd_inode: *ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = subvol_id,
        .existing_path = existing_path,
        .new_link_path = new_link_path,
        .upd_sv = &upd_sv,
        .upd_ino = &upd_ino,
        .upd_inode = &upd_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const src = try resolvePathTx(t, ctx.subvol_id, ctx.existing_path);
            if (src.is_empty_subvol_stub) return fs_mod.FsError.Unsupported;
            if (src.item.isDir()) return fs_mod.FsError.IsDir;

            const dst_parent = try resolveParent(t, ctx.subvol_id, ctx.new_link_path);
            if (dst_parent.parent.subvol_id != src.subvol_id) return fs_mod.FsError.Unsupported;

            const fs_tree = try t.tree(src.subvol_id);
            if (try lookupInDirTx(t, fs_tree, dst_parent.parent.ino, dst_parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }

            const now = ondisk.Timespec.nowUtc();
            var inode = try getInodeTx(fs_tree, src.ino);
            const ftype: u8 = if (inode.isSymlink()) c.ft_symlink else c.ft_reg_file;

            try attachDirEntryTx(t, fs_tree, dst_parent.parent.ino, dst_parent.name, src.ino, ftype, now);

            inode.nlink += 1;
            inode.ctime = now;
            inode.transid = t.gen;
            inode.sequence += 1;
            const in_bytes = inode.toBytes();
            try fs_tree.put(.{ .objectid = src.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.upd_sv.* = src.subvol_id;
            ctx.upd_ino.* = src.ino;
            ctx.upd_inode.* = inode;
        }
    }.exec);
    if (upd_ino != 0) refreshDirtyBaseInodeLocked(fs, upd_sv, upd_ino, upd_inode);
}

pub const EaOp = struct {
    name: []const u8, // NT EA name without "user." prefix
    value: []const u8, // empty => delete EA
};

pub const SetBasicWithDosResult = struct {
    stat: fs_mod.StatInfo,
    xattr_meta: fs_mod.XattrMeta,
};

const ads_mod = @import("ads.zig");

pub fn setXattrTx(t: *Tx, fs_tree: *CowTree, ino: u64, name: []const u8, value: []const u8) !void {
    const xkey: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(name),
    };
    var list: std.ArrayList(ondisk.DirItem) = .empty;
    var replaced = false;
    if (try fs_tree.get(xkey)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
        for (existing) |e| {
            if (std.mem.eql(u8, e.name, name)) {
                try list.append(t.allocator, .{
                    .location = .{},
                    .transid = t.gen,
                    .data_len = @intCast(value.len),
                    .name_len = @intCast(name.len),
                    .file_type = c.ft_xattr,
                    .name = name,
                    .data = value,
                });
                replaced = true;
            } else {
                try list.append(t.allocator, e);
            }
        }
    }
    if (!replaced) {
        try list.append(t.allocator, .{
            .location = .{},
            .transid = t.gen,
            .data_len = @intCast(value.len),
            .name_len = @intCast(name.len),
            .file_type = c.ft_xattr,
            .name = name,
            .data = value,
        });
    }

    const marshaled = try ondisk.DirItem.marshalAll(t.allocator, list.items);
    if (c.item_size + marshaled.len > fs_tree.maxLeafPayload()) return fs_mod.FsError.NoSpace;
    try fs_tree.put(xkey, marshaled);
}

pub fn removeXattrTx(t: *Tx, fs_tree: *CowTree, ino: u64, name: []const u8) !bool {
    const xkey: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(name),
    };
    const hit = (try fs_tree.get(xkey)) orelse return false;
    const raw = blk: {
        defer hit.deinit();
        break :blk try t.allocator.dupe(u8, hit.data);
    };
    const existing = try ondisk.DirItem.parseAll(t.allocator, raw);

    var remaining: std.ArrayList(ondisk.DirItem) = .empty;
    var found = false;
    for (existing) |e| {
        if (!found and std.mem.eql(u8, e.name, name)) {
            found = true;
        } else {
            try remaining.append(t.allocator, e);
        }
    }
    if (!found) return false;

    if (remaining.items.len == 0) {
        _ = try fs_tree.delete(xkey);
    } else {
        const marshaled = try ondisk.DirItem.marshalAll(t.allocator, remaining.items);
        try fs_tree.put(xkey, marshaled);
    }
    return true;
}

pub const CreateFullResult = struct {
    stat: fs_mod.StatInfo,
    xattr_meta: fs_mod.XattrMeta,
};

pub const UnlinkResult = struct {
    subvol_id: u64 = 0,
    ino: u64 = 0,
    became_orphan: bool = false,
};

pub const RenameOrphanResult = struct {
    replaced: bool = false,
    replaced_subvol: u64 = 0,
    replaced_ino: u64 = 0,
    became_orphan: bool = false,
};

pub fn isInternalEaName(ea_name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(ea_name, "DOSATTRIB")) return true;
    if (std.ascii.eqlIgnoreCase(ea_name, "casesensitive")) return true;
    if (ea_name.len >= 4 and std.ascii.eqlIgnoreCase(ea_name[0..4], "ads.")) return true;
    return false;
}

fn applyEaOpsTx(t: *Tx, fs_tree: *CowTree, ino: u64, ops: []const EaOp, replace_existing: bool) !bool {
    if (ops.len == 0) return false;
    if (t.fs.ads_layout == .winbtrfs) {
        var existing_key: ?[]u8 = null;
        var existing_blob: ?[]u8 = null;
        const ScanEaCtx = struct {
            alloc: std.mem.Allocator,
            key: *?[]u8,
            blob: *?[]u8,
            fn onItem(sctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const dis = try ondisk.DirItem.parseAll(sctx.alloc, item.data);
                for (dis) |di| {
                    if (std.ascii.eqlIgnoreCase(di.name, ads_mod.xattr_winbtrfs_ea)) {
                        sctx.key.* = try sctx.alloc.dupe(u8, di.name);
                        sctx.blob.* = try sctx.alloc.dupe(u8, di.data);
                    }
                }
            }
        };
        var sctx: ScanEaCtx = .{ .alloc = t.allocator, .key = &existing_key, .blob = &existing_blob };
        try fs_tree.scanRange(
            .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = 0 },
            .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
            &sctx,
            ScanEaCtx.onItem,
        );

        var merged: std.ArrayList(ads_mod.PackedEaItem) = .empty;
        if (!replace_existing) {
            if (existing_blob) |eb| {
                if (ads_mod.parsePackedEaBlob(t.allocator, eb)) |prev| {
                    try merged.appendSlice(t.allocator, prev);
                } else |_| {}
            }
        }

        for (ops) |op| {
            if (op.name.len == 0 or op.name.len > 250) return fs_mod.FsError.InvalidPath;
            for (op.name) |ch| {
                if (ch == 0 or ch == '\\' or ch == '/') return fs_mod.FsError.InvalidPath;
            }
            var found_idx: ?usize = null;
            for (merged.items, 0..) |it, idx| {
                if (std.ascii.eqlIgnoreCase(it.name, op.name)) {
                    found_idx = idx;
                    break;
                }
            }
            if (op.value.len == 0) {
                if (found_idx) |fi| _ = merged.orderedRemove(fi);
            } else if (found_idx) |fi| {
                merged.items[fi].value = try t.allocator.dupe(u8, op.value);
                merged.items[fi].flags = 0;
            } else {
                const up_name = try t.allocator.alloc(u8, op.name.len);
                for (op.name, 0..) |ch, ci| up_name[ci] = std.ascii.toUpper(ch);
                try merged.append(t.allocator, .{
                    .name = up_name,
                    .value = try t.allocator.dupe(u8, op.value),
                    .flags = 0,
                });
            }
        }

        if (merged.items.len == 0) {
            if (existing_key) |ek| {
                _ = try removeXattrTx(t, fs_tree, ino, ek);
                return true;
            }
            return false;
        }
        const blob = try ads_mod.serializePackedEaBlob(t.allocator, merged.items);
        if (existing_key) |ek| {
            if (!std.mem.eql(u8, ek, ads_mod.xattr_winbtrfs_ea)) {
                _ = try removeXattrTx(t, fs_tree, ino, ek);
            }
        }
        try setXattrTx(t, fs_tree, ino, ads_mod.xattr_winbtrfs_ea, blob);
        return true;
    }

    var existing_names: std.ArrayList([]u8) = .empty;
    const ScanCtx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList([]u8),
        fn onItem(sctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const dis = try ondisk.DirItem.parseAll(sctx.alloc, item.data);
            for (dis) |di| {
                try sctx.list.append(sctx.alloc, try sctx.alloc.dupe(u8, di.name));
            }
        }
    };
    var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &existing_names };
    try fs_tree.scanRange(
        .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = 0 },
        .{ .objectid = ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );

    var modified = false;
    for (ops) |op| {
        if (op.name.len == 0 or isInternalEaName(op.name)) continue;

        var matches: std.ArrayList(usize) = .empty;
        for (existing_names.items, 0..) |en, idx| {
            if (en.len > 5 and std.mem.startsWith(u8, en, "user.") and
                std.ascii.eqlIgnoreCase(en[5..], op.name))
            {
                try matches.append(t.allocator, idx);
            }
        }

        if (op.value.len == 0) {
            var mi = matches.items.len;
            while (mi > 0) {
                mi -= 1;
                const idx = matches.items[mi];
                _ = try removeXattrTx(t, fs_tree, ino, existing_names.items[idx]);
                _ = existing_names.orderedRemove(idx);
                modified = true;
            }
        } else if (matches.items.len > 0) {
            const keep_idx = matches.items[0];
            const keep_name = existing_names.items[keep_idx];
            try setXattrTx(t, fs_tree, ino, keep_name, op.value);
            var mi = matches.items.len;
            while (mi > 1) {
                mi -= 1;
                const idx = matches.items[mi];
                _ = try removeXattrTx(t, fs_tree, ino, existing_names.items[idx]);
                _ = existing_names.orderedRemove(idx);
            }
            modified = true;
        } else {
            const full_name = try t.allocator.alloc(u8, 5 + op.name.len);
            @memcpy(full_name[0..5], "user.");
            for (op.name, 0..) |ch, ci| {
                full_name[5 + ci] = std.ascii.toUpper(ch);
            }
            try setXattrTx(t, fs_tree, ino, full_name, op.value);
            try existing_names.append(t.allocator, full_name);
            modified = true;
        }
    }
    return modified;
}

/// Applies a batch of NT Extended Attribute mutations (`SetEa` / `CreateEx`) on `(subvol_id, ino)` in one atomic COW tx.
/// Rules:
/// - Maps NT EA `FOO` <-> Btrfs `user.FOO`.
/// - ASCII case-insensitive match against existing `user.*` xattrs; newly created keys are stored upper-cased (`user.UPPER`).
/// - Hides/protects `user.DOSATTRIB` and `user.ads.*` (silently skipped).
/// - `value.len == 0` removes any case-insensitive matching `user.*` xattr.
pub fn applyEaBatchByIno(fs: *FS, subvol_id: u64, ino: u64, ops: []const EaOp) !fs_mod.XattrMeta {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (ops.len == 0) return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);

    var upd_inode: ?ondisk.InodeItem = null;
    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        ops: []const EaOp,
        upd_inode: *?ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .ino = ino, .ops = ops, .upd_inode = &upd_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            if (try applyEaOpsTx(t, fs_tree, ctx.ino, ctx.ops, false)) {
                var in = try getInodeTx(fs_tree, ctx.ino);
                in.ctime = now;
                in.transid = t.gen;
                in.sequence += 1;
                const in_bytes = in.toBytes();
                try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
                ctx.upd_inode.* = in;
            }
        }
    }.exec);
    if (upd_inode) |fresh| refreshDirtyBaseInodeLocked(fs, subvol_id, ino, fresh);

    return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
}

pub fn setXattrByIno(fs: *FS, subvol_id: u64, ino: u64, name: []const u8, value: []const u8) !void {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var upd_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, ino: u64, name: []const u8, value: []const u8, upd_inode: *ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .ino = ino, .name = name, .value = value, .upd_inode = &upd_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            try setXattrTx(t, fs_tree, ctx.ino, ctx.name, ctx.value);
            var in = try getInodeTx(fs_tree, ctx.ino);
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.upd_inode.* = in;
        }
    }.exec);
    refreshDirtyBaseInodeLocked(fs, subvol_id, ino, upd_inode);
}

pub fn removeXattrByIno(fs: *FS, subvol_id: u64, ino: u64, name: []const u8) !bool {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var removed = false;
    var upd_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, ino: u64, name: []const u8, removed: *bool, upd_inode: *ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .ino = ino, .name = name, .removed = &removed, .upd_inode = &upd_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const now = ondisk.Timespec.nowUtc();
            ctx.removed.* = try removeXattrTx(t, fs_tree, ctx.ino, ctx.name);
            if (ctx.removed.*) {
                var in = try getInodeTx(fs_tree, ctx.ino);
                in.ctime = now;
                in.transid = t.gen;
                in.sequence += 1;
                const in_bytes = in.toBytes();
                try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
                ctx.upd_inode.* = in;
            }
        }
    }.exec);
    if (removed) refreshDirtyBaseInodeLocked(fs, subvol_id, ino, upd_inode);
    return removed;
}

pub fn chownByIno(fs: *FS, subvol_id: u64, ino: u64, new_uid: ?u32, new_gid: ?u32) !void {
    if (new_uid == null and new_gid == null) return;
    if (ino == c.empty_subvol_dir_objectid) return fs_mod.FsError.ReadOnlyFs;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var upd_inode: ?ondisk.InodeItem = null;
    const Ctx = struct { subvol_id: u64, ino: u64, uid: ?u32, gid: ?u32, upd_inode: *?ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .ino = ino, .uid = new_uid, .gid = new_gid, .upd_inode = &upd_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            var changed = false;
            if (ctx.uid) |u| {
                if (in.uid != u) {
                    in.uid = u;
                    changed = true;
                }
            }
            if (ctx.gid) |g| {
                if (in.gid != g) {
                    in.gid = g;
                    changed = true;
                }
            }
            if (!changed) return;
            in.ctime = ondisk.Timespec.nowUtc();
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.upd_inode.* = in;
        }
    }.exec);
    if (upd_inode) |fresh| refreshDirtyBaseInodeLocked(fs, subvol_id, ino, fresh);
}

fn readDirNamesTx(t: *Tx, fs_tree: *CowTree, dir_ino: u64) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    const ScanCtx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList([]u8),
        fn onItem(sctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const dis = try ondisk.DirItem.parseAll(sctx.alloc, item.data);
            for (dis) |di| {
                try sctx.list.append(sctx.alloc, try sctx.alloc.dupe(u8, di.name));
            }
        }
    };
    var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &list };
    try fs_tree.scanRange(
        .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = 0 },
        .{ .objectid = dir_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    return list.items;
}

fn hasCaseCollision(alloc: std.mem.Allocator, names: []const []const u8) !bool {
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (names) |nm| {
        const lower = try alloc.alloc(u8, nm.len);
        for (nm, 0..) |ch, i| lower[i] = std.ascii.toLower(ch);
        if (seen.get(lower)) |prev| {
            if (!std.mem.eql(u8, prev, nm)) return true;
        } else {
            try seen.put(alloc, lower, nm);
        }
    }
    return false;
}

fn setDirCaseSensitiveTx(t: *Tx, subvol_id: u64, ino: u64, enable: bool, out_inode: *?ondisk.InodeItem) !void {
    const fs_tree = try t.tree(subvol_id);
    var in = try getInodeTx(fs_tree, ino);
    if (!in.isDir()) return fs_mod.FsError.NotDir;

    const key: ondisk.DiskKey = .{
        .objectid = ino,
        .key_type = c.xattr_item_key,
        .offset = csum.nameHash(ads_mod.xattr_winbtrfs_case_sensitive),
    };
    var has_xattr = false;
    var currently_enabled = false;
    if (try fs_tree.get(key)) |hit| {
        const raw_copy = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const dis = try ondisk.DirItem.parseAll(t.allocator, raw_copy);
        for (dis) |di| {
            if (std.mem.eql(u8, di.name, ads_mod.xattr_winbtrfs_case_sensitive)) {
                has_xattr = true;
                currently_enabled = (di.data.len == 1 and di.data[0] == '1');
                break;
            }
        }
    }

    if (enable) {
        if (currently_enabled) return;
        const names = try readDirNamesTx(t, fs_tree, ino);
        if (names.len > 0) return fs_mod.FsError.NotEmpty;
        try setXattrTx(t, fs_tree, ino, ads_mod.xattr_winbtrfs_case_sensitive, "1");
    } else {
        const names = try readDirNamesTx(t, fs_tree, ino);
        if (try hasCaseCollision(t.allocator, names)) return fs_mod.FsError.AlreadyExists;
        if (!has_xattr) return;
        _ = try removeXattrTx(t, fs_tree, ino, ads_mod.xattr_winbtrfs_case_sensitive);
    }

    in.ctime = ondisk.Timespec.nowUtc();
    in.transid = t.gen;
    in.sequence += 1;
    const in_bytes = in.toBytes();
    try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
    out_inode.* = in;
}

pub fn setDirCaseSensitiveByIno(fs: *FS, subvol_id: u64, ino: u64, enable: bool) !void {
    if (ino == c.empty_subvol_dir_objectid) return fs_mod.FsError.ReadOnlyFs;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var upd_inode: ?ondisk.InodeItem = null;
    const Ctx = struct { subvol_id: u64, ino: u64, enable: bool, upd_inode: *?ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .ino = ino, .enable = enable, .upd_inode = &upd_inode }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            try setDirCaseSensitiveTx(t, ctx.subvol_id, ctx.ino, ctx.enable, ctx.upd_inode);
        }
    }.exec);
    if (upd_inode) |fresh| refreshDirtyBaseInodeLocked(fs, subvol_id, ino, fresh);
}

pub fn setDirCaseSensitiveInSubvol(fs: *FS, subvol_id: u64, p: []const u8, enable: bool) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var upd_sv: u64 = 0;
    var upd_ino: u64 = 0;
    var upd_inode: ?ondisk.InodeItem = null;
    const Ctx = struct { subvol_id: u64, p: []const u8, enable: bool, upd_sv: *u64, upd_ino: *u64, upd_inode: *?ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = subvol_id,
        .p = p,
        .enable = enable,
        .upd_sv = &upd_sv,
        .upd_ino = &upd_ino,
        .upd_inode = &upd_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const r = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (!r.item.isDir()) return fs_mod.FsError.NotDir;
            if (r.is_empty_subvol_stub or r.ino == c.empty_subvol_dir_objectid) return fs_mod.FsError.ReadOnlyFs;
            ctx.upd_sv.* = r.subvol_id;
            ctx.upd_ino.* = r.ino;
            try setDirCaseSensitiveTx(t, r.subvol_id, r.ino, ctx.enable, ctx.upd_inode);
        }
    }.exec);
    if (upd_inode) |fresh| refreshDirtyBaseInodeLocked(fs, upd_sv, upd_ino, fresh);
}

pub fn setDirCaseSensitive(fs: *FS, p: []const u8, enable: bool) !void {
    return setDirCaseSensitiveInSubvol(fs, fs.defaultSubvolId(), p, enable);
}

/// Atomically creates a Btrfs symlink inode together with its inline target and optional
/// `user.btrfs_win.dir_symlink`, `user.DOSATTRIB`, and `security.NTACL` in ONE COW transaction
/// (used by WinFsp `cbCreateEx` when `ExtraBufferIsReparsePoint != 0`, ZIG-WIN-REPARSE-CREATE).
pub fn createSymlinkFull(
    fs: *FS,
    target_path: []const u8,
    symlink_target: []const u8,
    is_dir_symlink: bool,
    dos_attrib: ?u32,
    acl_bytes: ?[]const u8,
) !CreateFullResult {
    return createSymlinkFullWithOwner(fs, target_path, symlink_target, is_dir_symlink, dos_attrib, acl_bytes, 0, 0);
}

pub fn createSymlinkFullWithOwner(
    fs: *FS,
    target_path: []const u8,
    symlink_target: []const u8,
    is_dir_symlink: bool,
    dos_attrib: ?u32,
    acl_bytes: ?[]const u8,
    uid: u32,
    gid: u32,
) !CreateFullResult {
    if (symlink_target.len == 0 or symlink_target.len >= @min(fs.superblock().sectorsize, @as(u32, 4096))) {
        return fs_mod.FsError.InvalidPath;
    }
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var eff_dos: ?u32 = dos_attrib;
    if (is_dir_symlink) {
        eff_dos = (eff_dos orelse 0) | 0x10;
    }
    var dos_buf: [16]u8 = undefined;
    const dos_str_opt: ?[]const u8 = if (eff_dos) |da| fs_mod.formatDosAttrib(da, &dos_buf) else null;

    var out_subvol: u64 = 0;
    var out_ino: u64 = 0;
    var out_inode: ondisk.InodeItem = .{};

    const Ctx = struct {
        start_sv: u64,
        p: []const u8,
        target: []const u8,
        dos_str: ?[]const u8,
        acl_bytes: ?[]const u8,
        uid: u32,
        gid: u32,
        out_sv: *u64,
        out_ino: *u64,
        out_inode: *ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{
        .start_sv = fs.default_subvol,
        .p = target_path,
        .target = symlink_target,
        .dos_str = dos_str_opt,
        .acl_bytes = acl_bytes,
        .uid = uid,
        .gid = gid,
        .out_sv = &out_subvol,
        .out_ino = &out_ino,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.start_sv, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDirWithOwner(t, fs_tree, parent.parent.ino, parent.name, c.mode_symlink | 0o777, c.ft_symlink, now, ctx.uid, ctx.gid);
            const ino = created.ino;

            const fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = ctx.target.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = ctx.target,
                .num_bytes = ctx.target.len,
            };
            const fe_bytes = try fe.marshal(t.allocator);
            try fs_tree.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            var in = created.inode;
            in.size = ctx.target.len;
            in.nbytes = ctx.target.len;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);

            if (ctx.dos_str) |ds| {
                try setXattrTx(t, fs_tree, ino, "user.DOSATTRIB", ds);
            }
            if (ctx.acl_bytes) |acl| {
                try setXattrTx(t, fs_tree, ino, "security.NTACL", acl);
            }

            ctx.out_sv.* = parent.parent.subvol_id;
            ctx.out_ino.* = ino;
            ctx.out_inode.* = in;
        }
    }.exec);

    return .{
        .stat = fs_mod.statInfoFromInode(out_subvol, out_ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(out_subvol, out_ino, false),
    };
}

/// Atomically creates a file or directory together with optional `user.DOSATTRIB`, initial NT EAs,
/// and optional `security.NTACL` in ONE COW transaction so any failure leaves zero half-created files!
pub fn createInodeFull(
    fs: *FS,
    target_path: []const u8,
    mode_in: u32,
    is_dir: bool,
    dos_attrib: ?u32,
    ea_ops: []const EaOp,
    acl_bytes: ?[]const u8,
) !CreateFullResult {
    return createInodeFullWithOwner(fs, target_path, mode_in, is_dir, dos_attrib, ea_ops, acl_bytes, 0, 0);
}

pub fn createInodeFullWithOwner(
    fs: *FS,
    target_path: []const u8,
    mode_in: u32,
    is_dir: bool,
    dos_attrib: ?u32,
    ea_ops: []const EaOp,
    acl_bytes: ?[]const u8,
    uid: u32,
    gid: u32,
) !CreateFullResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    const mode: u32 = if (is_dir)
        (if (mode_in == 0) default_dir_mode else (c.mode_dir | (mode_in & 0o7777)))
    else
        (if (mode_in == 0) default_file_mode else (c.mode_reg | (mode_in & 0o7777)));
    const ftype: u8 = if (is_dir) c.ft_dir else c.ft_reg_file;

    var dos_buf: [16]u8 = undefined;
    const dos_str_opt: ?[]const u8 = if (dos_attrib) |da| fs_mod.formatDosAttrib(da, &dos_buf) else null;

    var out_subvol: u64 = 0;
    var out_ino: u64 = 0;
    var out_inode: ondisk.InodeItem = .{};

    const Ctx = struct {
        start_sv: u64,
        p: []const u8,
        mode: u32,
        ftype: u8,
        dos_str: ?[]const u8,
        ea_ops: []const EaOp,
        acl_bytes: ?[]const u8,
        uid: u32,
        gid: u32,
        out_sv: *u64,
        out_ino: *u64,
        out_inode: *ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{
        .start_sv = fs.default_subvol,
        .p = target_path,
        .mode = mode,
        .ftype = ftype,
        .dos_str = dos_str_opt,
        .ea_ops = ea_ops,
        .acl_bytes = acl_bytes,
        .uid = uid,
        .gid = gid,
        .out_sv = &out_subvol,
        .out_ino = &out_ino,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.start_sv, ctx.p);
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name) != null) {
                return fs_mod.FsError.AlreadyExists;
            }
            const now = ondisk.Timespec.nowUtc();
            const created = try createInodeInDirWithOwner(t, fs_tree, parent.parent.ino, parent.name, ctx.mode, ctx.ftype, now, ctx.uid, ctx.gid);
            if (ctx.dos_str) |ds| {
                try setXattrTx(t, fs_tree, created.ino, "user.DOSATTRIB", ds);
            }
            if (ctx.acl_bytes) |acl| {
                try setXattrTx(t, fs_tree, created.ino, "security.NTACL", acl);
            }
            if (ctx.ea_ops.len > 0) {
                _ = try applyEaOpsTx(t, fs_tree, created.ino, ctx.ea_ops, true);
            }
            ctx.out_sv.* = parent.parent.subvol_id;
            ctx.out_ino.* = created.ino;
            ctx.out_inode.* = created.inode;
        }
    }.exec);

    if (!is_dir) {
        preseedNewRegularFileLocked(fs, out_subvol, out_ino, out_inode);
    }
    return .{
        .stat = fs_mod.statInfoFromInode(out_subvol, out_ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(out_subvol, out_ino, false),
    };
}

/// Atomically overwrites an existing file (truncate to 0 + optional mode/DOSATTRIB + optional replacement EAs)
/// in ONE COW transaction while preserving `user.DOSATTRIB`, `user.ads.*`, and `security.NTACL`.
pub fn overwriteInodeFull(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    new_perm: ?u32,
    dos_attrib: ?u32,
    ea_ops: ?[]const EaOp,
) !SetBasicWithDosResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_count_atomic.load(.acquire) > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    var dos_buf: [16]u8 = undefined;
    const dos_str_opt: ?[]const u8 = if (dos_attrib) |da| fs_mod.formatDosAttrib(da, &dos_buf) else null;
    var out_inode: ondisk.InodeItem = .{};

    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        new_perm: ?u32,
        dos_str: ?[]const u8,
        ea_ops: ?[]const EaOp,
        out_inode: *ondisk.InodeItem,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .subvol_id = subvol_id,
        .ino = ino,
        .new_perm = new_perm,
        .dos_str = dos_str_opt,
        .ea_ops = ea_ops,
        .out_inode = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const cur = try getInodeTx(fs_tree, ctx.ino);
            if (cur.isDir()) return fs_mod.FsError.IsDir;
            if ((cur.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

            const now = ondisk.Timespec.nowUtc();
            try truncateInodeTx(t, ctx.subvol_id, fs_tree, ctx.ino, 0, now);

            if (ctx.dos_str) |ds| {
                try setXattrTx(t, fs_tree, ctx.ino, "user.DOSATTRIB", ds);
            }

            if (ctx.ea_ops) |ops| {
                if (t.fs.ads_layout == .winbtrfs) {
                    _ = try applyEaOpsTx(t, fs_tree, ctx.ino, ops, true);
                } else {
                    // Replace only regular user.* NT EAs while preserving user.DOSATTRIB, user.ads.*, and security.NTACL!
                    var old_ea_names: std.ArrayList([]u8) = .empty;
                    const ScanCtx = struct {
                        alloc: std.mem.Allocator,
                        list: *std.ArrayList([]u8),
                        fn onItem(sctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                            const dis = try ondisk.DirItem.parseAll(sctx.alloc, item.data);
                            for (dis) |di| {
                                if (di.name.len > 5 and std.mem.startsWith(u8, di.name, "user.") and !isInternalEaName(di.name[5..])) {
                                    try sctx.list.append(sctx.alloc, try sctx.alloc.dupe(u8, di.name));
                                }
                            }
                        }
                    };
                    var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &old_ea_names };
                    try fs_tree.scanRange(
                        .{ .objectid = ctx.ino, .key_type = c.xattr_item_key, .offset = 0 },
                        .{ .objectid = ctx.ino, .key_type = c.xattr_item_key, .offset = std.math.maxInt(u64) },
                        &sctx,
                        ScanCtx.onItem,
                    );
                    for (old_ea_names.items) |nm| {
                        _ = try removeXattrTx(t, fs_tree, ctx.ino, nm);
                    }
                    _ = try applyEaOpsTx(t, fs_tree, ctx.ino, ops, false);
                }
            }

            var in = try getInodeTx(fs_tree, ctx.ino);
            if (ctx.new_perm) |p| {
                in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
            }
            in.mtime = now;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_b = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
            ctx.out_inode.* = in;
        }
    }.exec);

    return .{
        .stat = fs_mod.statInfoFromInode(subvol_id, ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(subvol_id, ino, false),
    };
}

fn updateDirEntryFileTypeTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, child_ino: u64, new_ft: u8) !void {
    const di_key: ondisk.DiskKey = .{ .objectid = parent_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    if (try ct.get(di_key)) |hit| {
        const raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const list = try ondisk.DirItem.parseAll(t.allocator, raw);
        var updated: std.ArrayList(ondisk.DirItem) = .empty;
        for (list) |e| {
            var item = e;
            if (std.mem.eql(u8, e.name, name) and e.location.objectid == child_ino) {
                item.file_type = new_ft;
            }
            try updated.append(t.allocator, item);
        }
        const bytes = try ondisk.DirItem.marshalAll(t.allocator, updated.items);
        try ct.put(di_key, bytes);
    }

    // Also update matching DIR_INDEX entry's file_type.
    const IdxScan = struct {
        alloc: std.mem.Allocator,
        name: []const u8,
        child_ino: u64,
        found_key: ?ondisk.DiskKey = null,
        found_item: ?ondisk.DirItem = null,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            const dis = try ondisk.DirItem.parseAll(ctx.alloc, item.data);
            for (dis) |di| {
                if (std.mem.eql(u8, di.name, ctx.name) and di.location.objectid == ctx.child_ino) {
                    var copy = di;
                    copy.name = try ctx.alloc.dupe(u8, di.name);
                    ctx.found_key = item.key;
                    ctx.found_item = copy;
                    return fs_mod.ScanError.StopScan;
                }
            }
        }
    };
    var sctx: IdxScan = .{ .alloc = t.allocator, .name = name, .child_ino = child_ino };
    try ct.scanRange(
        .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = 0 },
        .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
        &sctx,
        IdxScan.onItem,
    );
    if (sctx.found_key) |fk| {
        var fi = sctx.found_item.?;
        fi.file_type = new_ft;
        const ib = try ondisk.DirItem.marshalAll(t.allocator, &.{fi});
        try ct.put(fk, ib);
    }
}

/// Converts an empty file, empty directory, or existing symlink into a Btrfs symlink pointing to `target`.
/// Strictly rejects non-empty regular files and non-empty directories to prevent data loss.
pub fn convertInodeToSymlink(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    link_path: []const u8,
    target: []const u8,
    mark_dir_symlink: bool,
) !fs_mod.XattrMeta {
    if (target.len == 0 or target.len >= @min(fs.superblock().sectorsize, @as(u32, 4096))) {
        return fs_mod.FsError.InvalidPath;
    }
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_count_atomic.load(.acquire) > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct {
        start_sv: u64,
        subvol_id: u64,
        ino: u64,
        link_path: []const u8,
        target: []const u8,
        mark_dir: bool,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .subvol_id = subvol_id,
        .ino = ino,
        .link_path = link_path,
        .target = target,
        .mark_dir = mark_dir_symlink,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if ((in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;

            if (in.isRegular()) {
                // Strictly reject converting a non-empty regular file into a symlink!
                if (in.size > 0) return fs_mod.FsError.NotEmpty;
                const exts = try listInodeExtentsTx(t, fs_tree, ctx.ino);
                if (exts.items.len > 0) return fs_mod.FsError.NotEmpty;
            } else if (in.isDir()) {
                const EmptyCtx = struct {
                    has_child: bool = false,
                    fn onItem(ectx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                        ectx.has_child = true;
                        return fs_mod.ScanError.StopScan;
                    }
                };
                var ectx: EmptyCtx = .{};
                try fs_tree.scanRange(
                    .{ .objectid = ctx.ino, .key_type = c.dir_index_key, .offset = 0 },
                    .{ .objectid = ctx.ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
                    &ectx,
                    EmptyCtx.onItem,
                );
                if (ectx.has_child) return fs_mod.FsError.NotEmpty;
            } else if (!in.isSymlink()) {
                return fs_mod.FsError.Unsupported;
            }

            const now = ondisk.Timespec.nowUtc();
            // Remove any prior inline symlink extent.
            const old_exts = try listInodeExtentsTx(t, fs_tree, ctx.ino);
            for (old_exts.items) |ofe| {
                _ = try fs_tree.delete(.{ .objectid = ctx.ino, .key_type = c.extent_data_key, .offset = ofe.file_offset });
            }

            const inline_fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = ctx.target.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = ctx.target,
                .num_bytes = ctx.target.len,
            };
            const fe_bytes = try inline_fe.marshal(t.allocator);
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            const was_dir = in.isDir();
            in.mode = c.mode_symlink | 0o777;
            in.size = ctx.target.len;
            in.nbytes = ctx.target.len;
            in.mtime = now;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_b = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);

            if (ctx.mark_dir or was_dir) {
                // Persist FILE_ATTRIBUTE_DIRECTORY (0x10) in user.DOSATTRIB so Windows preserves dir symlink flag.
                const xmeta = t.fs.queryXattrMetaByInoLocked(ctx.subvol_id, ctx.ino, false);
                var dos_val: u32 = if (xmeta.has_dos_attrib) xmeta.dos_attrib else 0;
                dos_val |= 0x10;
                var dos_buf: [16]u8 = undefined;
                try setXattrTx(t, fs_tree, ctx.ino, "user.DOSATTRIB", fs_mod.formatDosAttrib(dos_val, &dos_buf));
            }

            if (resolveParent(t, ctx.start_sv, ctx.link_path)) |parent| {
                if (parent.parent.subvol_id == ctx.subvol_id) {
                    try updateDirEntryFileTypeTx(t, fs_tree, parent.parent.ino, parent.name, ctx.ino, c.ft_symlink);
                }
            } else |_| {}
        }
    }.exec);

    return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
}

/// Clears symlink reparse data on `(subvol_id, ino)` restoring it to an empty file or empty directory.
pub fn clearSymlinkReparse(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    link_path: []const u8,
    restore_as_dir: bool,
) !fs_mod.XattrMeta {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_count_atomic.load(.acquire) > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct {
        start_sv: u64,
        subvol_id: u64,
        ino: u64,
        link_path: []const u8,
        restore_as_dir: bool,
    };
    try runTxLocked(fs, do_sync, Ctx{
        .start_sv = fs.default_subvol,
        .subvol_id = subvol_id,
        .ino = ino,
        .link_path = link_path,
        .restore_as_dir = restore_as_dir,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if (!in.isSymlink()) return fs_mod.FsError.NotSymlink;

            const old_exts = try listInodeExtentsTx(t, fs_tree, ctx.ino);
            for (old_exts.items) |ofe| {
                _ = try fs_tree.delete(.{ .objectid = ctx.ino, .key_type = c.extent_data_key, .offset = ofe.file_offset });
            }

            const now = ondisk.Timespec.nowUtc();
            in.mode = if (ctx.restore_as_dir) (c.mode_dir | 0o755) else (c.mode_reg | 0o644);
            in.size = 0;
            in.nbytes = 0;
            in.mtime = now;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_b = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);

            const new_ft: u8 = if (ctx.restore_as_dir) c.ft_dir else c.ft_reg_file;
            if (resolveParent(t, ctx.start_sv, ctx.link_path)) |parent| {
                if (parent.parent.subvol_id == ctx.subvol_id) {
                    try updateDirEntryFileTypeTx(t, fs_tree, parent.parent.ino, parent.name, ctx.ino, new_ft);
                }
            } else |_| {}
        }
    }.exec);

    return fs.queryXattrMetaByInoLocked(subvol_id, ino, false);
}

fn unlinkInDirKeepOrphanTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    parent_ino: u64,
    name: []const u8,
    now: ondisk.Timespec,
    keep_orphan_if_last_link: bool,
) !UnlinkResult {
    const di = (try lookupInDirTx(t, ct, parent_ino, name)) orelse return fs_mod.FsError.NotFound;
    if (di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
    const child_ino = di.location.objectid;
    var child_inode = try getInodeTx(ct, child_ino);

    if (child_inode.isDir()) {
        const EmptyCtx = struct {
            has_child: bool = false,
            fn onItem(ctx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                ctx.has_child = true;
                return fs_mod.ScanError.StopScan;
            }
        };
        var ectx: EmptyCtx = .{};
        try ct.scanRange(
            .{ .objectid = child_ino, .key_type = c.dir_index_key, .offset = 0 },
            .{ .objectid = child_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
            &ectx,
            EmptyCtx.onItem,
        );
        if (ectx.has_child) return fs_mod.FsError.NotEmpty;
    }

    _ = try detachDirEntryTx(t, ct, parent_ino, name, now);

    if (child_inode.nlink > 1) {
        child_inode.nlink -= 1;
        child_inode.ctime = now;
        child_inode.transid = t.gen;
        child_inode.sequence += 1;
        const c_bytes = child_inode.toBytes();
        try ct.put(.{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 }, &c_bytes);
        return .{ .subvol_id = subvol_id, .ino = child_ino, .became_orphan = false };
    }

    if (keep_orphan_if_last_link and !child_inode.isDir()) {
        // POSIX unlink-while-open: keep inode + extents alive as an orphan until last handle Close!
        child_inode.nlink = 0;
        child_inode.ctime = now;
        child_inode.transid = t.gen;
        child_inode.sequence += 1;
        const c_bytes = child_inode.toBytes();
        try ct.put(.{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 }, &c_bytes);
        try ct.put(.{ .objectid = c.orphan_objectid, .key_type = c.orphan_item_key, .offset = child_ino }, &.{});
        return .{ .subvol_id = subvol_id, .ino = child_ino, .became_orphan = true };
    }

    t.fs.dropDirtyFileLocked(subvol_id, child_ino);
    try deleteInodeItemsTx(t, subvol_id, ct, child_ino);
    return .{ .subvol_id = subvol_id, .ino = child_ino, .became_orphan = false };
}

fn deleteInodeItemsTx(t: *Tx, subvol_id: u64, ct: *CowTree, child_ino: u64) !void {
    _ = try ct.delete(.{ .objectid = c.orphan_objectid, .key_type = c.orphan_item_key, .offset = child_ino });

    var to_delete: std.ArrayList(ondisk.DiskKey) = .empty;
    const ScanCtx = struct {
        tx: *Tx,
        subvol_id: u64,
        child_ino: u64,
        keys: *std.ArrayList(ondisk.DiskKey),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            try ctx.keys.append(ctx.tx.allocator, item.key);
            if (item.key.key_type == c.extent_data_key) {
                const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                    try ctx.tx.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, ctx.subvol_id, ctx.child_ino, fe.file_offset -% fe.offset);
                }
            }
        }
    };
    var sctx: ScanCtx = .{ .tx = t, .subvol_id = subvol_id, .child_ino = child_ino, .keys = &to_delete };
    try ct.scanRange(
        .{ .objectid = child_ino, .key_type = 0, .offset = 0 },
        .{ .objectid = child_ino, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    for (to_delete.items) |k| {
        _ = try ct.delete(k);
    }
}

/// Unlinks exact path `p`; when `keep_orphan_if_last_link` is true and the last link of a non-directory
/// is removed, retains the inode as a Btrfs orphan (`nlink=0` + `ORPHAN_ITEM`) until `purgeOrphanInode`.
pub fn unlinkPathKeepOrphan(fs: *FS, p: []const u8, keep_orphan_if_last_link: bool) !UnlinkResult {
    return unlinkPathKeepOrphanExpected(fs, p, null, null, keep_orphan_if_last_link);
}

/// ZIG-WIN-NAME-IDENTITY: Same as `unlinkPathKeepOrphan`, additionally verifying inside the COW transaction
/// that `p` currently resolves to `(expected_subvol, expected_ino)` before detaching the directory entry!
pub fn unlinkPathKeepOrphanExpected(
    fs: *FS,
    p: []const u8,
    expected_subvol: ?u64,
    expected_ino: ?u64,
    keep_orphan_if_last_link: bool,
) !UnlinkResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var res: UnlinkResult = .{};
    const Ctx = struct {
        start_sv: u64,
        p: []const u8,
        exp_sv: ?u64,
        exp_ino: ?u64,
        keep_orphan: bool,
        out: *UnlinkResult,
    };
    try runMetadataTxLocked(fs, Ctx{
        .start_sv = fs.default_subvol,
        .p = p,
        .exp_sv = expected_subvol,
        .exp_ino = expected_ino,
        .keep_orphan = keep_orphan_if_last_link,
        .out = &res,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const parent = try resolveParent(t, ctx.start_sv, ctx.p);
            if (ctx.exp_sv) |esv| {
                if (parent.parent.subvol_id != esv) return fs_mod.FsError.NotFound;
            }
            const fs_tree = try t.tree(parent.parent.subvol_id);
            if (ctx.exp_ino) |eino| {
                const di = (try lookupInDirTx(t, fs_tree, parent.parent.ino, parent.name)) orelse return fs_mod.FsError.NotFound;
                if (di.location.key_type != c.inode_item_key or di.location.objectid != eino) {
                    return fs_mod.FsError.NotFound;
                }
            }
            const now = ondisk.Timespec.nowUtc();
            ctx.out.* = try unlinkInDirKeepOrphanTx(t, parent.parent.subvol_id, fs_tree, parent.parent.ino, parent.name, now, ctx.keep_orphan);
        }
    }.exec);
    if (res.ino != 0) {
        if (fs.getInodeLocked(res.subvol_id, res.ino)) |u_in| {
            refreshDirtyBaseInodeLocked(fs, res.subvol_id, res.ino, u_in);
        } else |_| {}
    }
    return res;
}

/// Permanently removes a previously unlinked orphan inode and reclaims all its data extents (called on last handle Close).
/// ZIG-WIN-RENAME-VICTIM: Strictly verifies BOTH `ORPHAN_ITEM` existence AND `inode.nlink == 0` inside the transaction
/// BEFORE dropping dirty data or deleting the inode, so a still-linked inode can NEVER be falsely purged!
pub fn purgeOrphanInode(fs: *FS, subvol_id: u64, ino: u64) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    const Ctx = struct { subvol_id: u64, ino: u64 };
    try runMetadataTxLocked(fs, Ctx{ .subvol_id = subvol_id, .ino = ino }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            const orphan_hit = (try fs_tree.get(.{
                .objectid = c.orphan_objectid,
                .key_type = c.orphan_item_key,
                .offset = ctx.ino,
            })) orelse return;
            orphan_hit.deinit();

            const cur_in = getInodeTx(fs_tree, ctx.ino) catch return;
            if (cur_in.nlink != 0) {
                // Defensive: inode still has live directory link(s) -> remove stale orphan item only, NEVER delete inode!
                _ = try fs_tree.delete(.{
                    .objectid = c.orphan_objectid,
                    .key_type = c.orphan_item_key,
                    .offset = ctx.ino,
                });
                return;
            }
            t.fs.dropDirtyFileLocked(ctx.subvol_id, ctx.ino);
            try deleteInodeItemsTx(t, ctx.subvol_id, fs_tree, ctx.ino);
        }
    }.exec);
}

/// POSIX rename supporting overwriting an open destination file by retaining the replaced victim as an orphan
/// until its last handle closes.
pub fn renameKeepOrphan(fs: *FS, old_path: []const u8, new_path: []const u8, keep_victim_orphan: bool) !RenameOrphanResult {
    return renameKeepOrphanExpected(fs, old_path, new_path, null, null, keep_victim_orphan);
}

/// ZIG-WIN-NAME-IDENTITY: Same as `renameKeepOrphan`, additionally verifying inside the COW transaction
/// that `old_path` currently resolves to `(expected_src_sv, expected_src_ino)` before moving it!
pub fn renameKeepOrphanExpected(
    fs: *FS,
    old_path: []const u8,
    new_path: []const u8,
    expected_src_sv: ?u64,
    expected_src_ino: ?u64,
    keep_victim_orphan: bool,
) !RenameOrphanResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    try fs.checkStickyErrorLocked();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var out_res: RenameOrphanResult = .{};
    var moved_sv: u64 = 0;
    var moved_ino: u64 = 0;
    var moved_inode: ondisk.InodeItem = .{};
    const Ctx = struct {
        start_sv: u64,
        old_path: []const u8,
        new_path: []const u8,
        exp_sv: ?u64,
        exp_ino: ?u64,
        keep_victim: bool,
        out: *RenameOrphanResult,
        moved_sv: *u64,
        moved_ino: *u64,
        moved_inode: *ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{
        .start_sv = fs.default_subvol,
        .old_path = old_path,
        .new_path = new_path,
        .exp_sv = expected_src_sv,
        .exp_ino = expected_src_ino,
        .keep_victim = keep_victim_orphan,
        .out = &out_res,
        .moved_sv = &moved_sv,
        .moved_ino = &moved_ino,
        .moved_inode = &moved_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const old_parent = try resolveParent(t, ctx.start_sv, ctx.old_path);
            const new_parent = try resolveParent(t, ctx.start_sv, ctx.new_path);

            if (old_parent.parent.subvol_id != new_parent.parent.subvol_id) {
                return fs_mod.FsError.Unsupported;
            }
            if (ctx.exp_sv) |esv| {
                if (old_parent.parent.subvol_id != esv) return fs_mod.FsError.NotFound;
            }
            if (old_parent.parent.ino == new_parent.parent.ino and std.mem.eql(u8, old_parent.name, new_parent.name)) {
                return;
            }

            const subvol = old_parent.parent.subvol_id;
            const fs_tree = try t.tree(subvol);

            const src_di = (try lookupInDirTx(t, fs_tree, old_parent.parent.ino, old_parent.name)) orelse return fs_mod.FsError.NotFound;
            if (src_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
            const src_ino = src_di.location.objectid;
            if (ctx.exp_ino) |eino| {
                if (src_ino != eino) return fs_mod.FsError.NotFound;
            }
            const src_ft = src_di.file_type;
            var src_inode = try getInodeTx(fs_tree, src_ino);

            if (src_inode.isDir()) {
                try validateRenameDirAncestryTx(t, subvol, fs_tree, src_ino, new_parent.parent.ino);
            }

            const now = ondisk.Timespec.nowUtc();

            if (try lookupInDirTx(t, fs_tree, new_parent.parent.ino, new_parent.name)) |dst_di| {
                if (dst_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
                const dst_ino = dst_di.location.objectid;
                if (dst_ino == src_ino) return;
                const dst_inode = try getInodeTx(fs_tree, dst_ino);
                if (src_inode.isDir() and !dst_inode.isDir()) return fs_mod.FsError.NotDir;
                if (!src_inode.isDir() and dst_inode.isDir()) return fs_mod.FsError.IsDir;
                const ur = try unlinkInDirKeepOrphanTx(t, subvol, fs_tree, new_parent.parent.ino, new_parent.name, now, ctx.keep_victim);
                ctx.out.* = .{
                    .replaced = true,
                    .replaced_subvol = ur.subvol_id,
                    .replaced_ino = ur.ino,
                    .became_orphan = ur.became_orphan,
                };
            }

            _ = try detachDirEntryTx(t, fs_tree, old_parent.parent.ino, old_parent.name, now);
            try attachDirEntryTx(t, fs_tree, new_parent.parent.ino, new_parent.name, src_ino, src_ft, now);

            src_inode = try getInodeTx(fs_tree, src_ino);
            src_inode.ctime = now;
            src_inode.transid = t.gen;
            src_inode.sequence += 1;
            const in_bytes = src_inode.toBytes();
            try fs_tree.put(.{ .objectid = src_ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.moved_sv.* = subvol;
            ctx.moved_ino.* = src_ino;
            ctx.moved_inode.* = src_inode;
        }
    }.exec);
    if (moved_ino != 0) refreshDirtyBaseInodeLocked(fs, moved_sv, moved_ino, moved_inode);
    if (out_res.replaced and out_res.replaced_ino != 0) {
        if (fs.getInodeLocked(out_res.replaced_subvol, out_res.replaced_ino)) |v_in| {
            refreshDirtyBaseInodeLocked(fs, out_res.replaced_subvol, out_res.replaced_ino, v_in);
        } else |_| {}
    }
    return out_res;
}

/// Atomically updates timestamps, POSIX mode bits, and optional `user.DOSATTRIB` on `(subvol_id, ino)`.
/// When `dos_attrib_update == null`, retains the zero-tx writeback fast path.
pub fn setBasicWithDosAttribByIno(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
    new_perm: ?u32,
    dos_attrib_update: ?u32,
) !SetBasicWithDosResult {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    if (dos_attrib_update == null) {
        const st = try setBasicByInoLocked(fs, subvol_id, ino, atime, mtime, ctime, new_perm);
        return .{
            .stat = st,
            .xattr_meta = fs.queryXattrMetaByInoLocked(subvol_id, ino, false),
        };
    }

    var out_inode: ondisk.InodeItem = .{};
    var dos_buf: [16]u8 = undefined;
    const dos_str = fs_mod.formatDosAttrib(dos_attrib_update.?, &dos_buf);

    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        atime: ?ondisk.Timespec,
        mtime: ?ondisk.Timespec,
        ctime: ?ondisk.Timespec,
        new_perm: ?u32,
        dos_str: []const u8,
        out: *ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = subvol_id,
        .ino = ino,
        .atime = atime,
        .mtime = mtime,
        .ctime = ctime,
        .new_perm = new_perm,
        .dos_str = dos_str,
        .out = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            try setXattrTx(t, fs_tree, ctx.ino, "user.DOSATTRIB", ctx.dos_str);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if (ctx.atime) |at| in.atime = at;
            if (ctx.mtime) |mt| in.mtime = mt;
            if (ctx.ctime) |ct_val| {
                in.ctime = ct_val;
            } else {
                in.ctime = ondisk.Timespec.nowUtc();
            }
            if (ctx.new_perm) |p| {
                in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
            }
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.out.* = in;
        }
    }.exec);

    // Keep any buffered DirtyFile metadata for this inode synchronized with the staged basic info update.
    {
        fs.wb_lock.lockExclusive();
        defer fs.wb_lock.unlockExclusive();
        if (fs.dirty_files.getPtr(.{ .subvol_id = subvol_id, .ino = ino })) |df| {
            df.base_inode = out_inode;
            df.has_base_inode = true;
            if (atime) |at| df.atime = at;
            if (mtime) |mt| df.mtime = mt;
            if (ctime) |ct_val| {
                df.ctime = ct_val;
                df.ctime_explicit = true;
            } else if (df.ctime != null) {
                df.ctime = out_inode.ctime;
                df.ctime_explicit = false;
            }
            if (new_perm) |p| df.perm = p & 0o7777;
            out_inode.size = df.virtual_size;
        }
    }

    return .{
        .stat = fs_mod.statInfoFromInode(subvol_id, ino, out_inode),
        .xattr_meta = fs.queryXattrMetaByInoLocked(subvol_id, ino, false),
    };
}

/// Sets or updates extended attribute `name` = `value` on `p` (stored in XATTR_ITEM with hash-collision chaining).
pub fn setXattr(fs: *FS, p: []const u8, name: []const u8, value: []const u8) !void {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var upd_sv: u64 = 0;
    var upd_ino: u64 = 0;
    var upd_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, p: []const u8, name: []const u8, value: []const u8, upd_sv: *u64, upd_ino: *u64, upd_inode: *ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = fs.default_subvol,
        .p = p,
        .name = name,
        .value = value,
        .upd_sv = &upd_sv,
        .upd_ino = &upd_ino,
        .upd_inode = &upd_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
            const fs_tree = try t.tree(target.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            const xkey: ondisk.DiskKey = .{
                .objectid = target.ino,
                .key_type = c.xattr_item_key,
                .offset = csum.nameHash(ctx.name),
            };
            var list: std.ArrayList(ondisk.DirItem) = .empty;
            var replaced = false;
            if (try fs_tree.get(xkey)) |hit| {
                const raw = blk: {
                    defer hit.deinit();
                    break :blk try t.allocator.dupe(u8, hit.data);
                };
                const existing = try ondisk.DirItem.parseAll(t.allocator, raw);
                for (existing) |e| {
                    if (std.mem.eql(u8, e.name, ctx.name)) {
                        try list.append(t.allocator, .{
                            .location = .{},
                            .transid = t.gen,
                            .data_len = @intCast(ctx.value.len),
                            .name_len = @intCast(ctx.name.len),
                            .file_type = c.ft_xattr,
                            .name = ctx.name,
                            .data = ctx.value,
                        });
                        replaced = true;
                    } else {
                        try list.append(t.allocator, e);
                    }
                }
            }
            if (!replaced) {
                try list.append(t.allocator, .{
                    .location = .{},
                    .transid = t.gen,
                    .data_len = @intCast(ctx.value.len),
                    .name_len = @intCast(ctx.name.len),
                    .file_type = c.ft_xattr,
                    .name = ctx.name,
                    .data = ctx.value,
                });
            }

            const marshaled = try ondisk.DirItem.marshalAll(t.allocator, list.items);
            if (c.item_size + marshaled.len > fs_tree.maxLeafPayload()) return fs_mod.FsError.NoSpace;
            try fs_tree.put(xkey, marshaled);

            var in = try getInodeTx(fs_tree, target.ino);
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.upd_sv.* = target.subvol_id;
            ctx.upd_ino.* = target.ino;
            ctx.upd_inode.* = in;
        }
    }.exec);
    if (upd_ino != 0) refreshDirtyBaseInodeLocked(fs, upd_sv, upd_ino, upd_inode);
}

/// Removes extended attribute `name` from `p` (returns FsError.NotFound if absent).
pub fn removeXattr(fs: *FS, p: []const u8, name: []const u8) !void {
    if (name.len == 0) return fs_mod.FsError.InvalidPath;
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    var upd_sv: u64 = 0;
    var upd_ino: u64 = 0;
    var upd_inode: ondisk.InodeItem = .{};
    const Ctx = struct { subvol_id: u64, p: []const u8, name: []const u8, upd_sv: *u64, upd_ino: *u64, upd_inode: *ondisk.InodeItem };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = fs.default_subvol,
        .p = p,
        .name = name,
        .upd_sv = &upd_sv,
        .upd_ino = &upd_ino,
        .upd_inode = &upd_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
            const fs_tree = try t.tree(target.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            const xkey: ondisk.DiskKey = .{
                .objectid = target.ino,
                .key_type = c.xattr_item_key,
                .offset = csum.nameHash(ctx.name),
            };
            const hit = (try fs_tree.get(xkey)) orelse return fs_mod.FsError.NotFound;
            const raw = blk: {
                defer hit.deinit();
                break :blk try t.allocator.dupe(u8, hit.data);
            };
            const existing = try ondisk.DirItem.parseAll(t.allocator, raw);

            var remaining: std.ArrayList(ondisk.DirItem) = .empty;
            var found = false;
            for (existing) |e| {
                if (!found and std.mem.eql(u8, e.name, ctx.name)) {
                    found = true;
                } else {
                    try remaining.append(t.allocator, e);
                }
            }
            if (!found) return fs_mod.FsError.NotFound;

            if (remaining.items.len == 0) {
                _ = try fs_tree.delete(xkey);
            } else {
                const marshaled = try ondisk.DirItem.marshalAll(t.allocator, remaining.items);
                try fs_tree.put(xkey, marshaled);
            }

            var in = try getInodeTx(fs_tree, target.ino);
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.upd_sv.* = target.subvol_id;
            ctx.upd_ino.* = target.ino;
            ctx.upd_inode.* = in;
        }
    }.exec);
    if (upd_ino != 0) refreshDirtyBaseInodeLocked(fs, upd_sv, upd_ino, upd_inode);
}

/// Applies Btrfs chattr flags (`+C`, `-C`, `+m`, `-m`) to `p`.
/// `+C`/`-C` toggle INODE_NODATACOW|INODE_NODATASUM; `+m`/`-m` toggle INODE_NOCOMPRESS.
pub fn chattr(fs: *FS, p: []const u8, spec: []const u8) !void {
    var set_mask: u64 = 0;
    var clear_mask: u64 = 0;
    var i: usize = 0;
    while (i < spec.len) {
        const op = spec[i];
        if (op != '+' and op != '-') return fs_mod.FsError.InvalidPath;
        i += 1;
        if (i >= spec.len) return fs_mod.FsError.InvalidPath;
        while (i < spec.len and spec[i] != '+' and spec[i] != '-') : (i += 1) {
            const flag_bit: u64 = switch (spec[i]) {
                'C' => c.inode_nodatacow | c.inode_nodatasum,
                'm' => c.inode_nocompress,
                else => return fs_mod.FsError.InvalidPath,
            };
            if (op == '+') {
                set_mask |= flag_bit;
                clear_mask &= ~flag_bit;
            } else {
                clear_mask |= flag_bit;
                set_mask &= ~flag_bit;
            }
        }
    }
    if (set_mask == 0 and clear_mask == 0) return fs_mod.FsError.InvalidPath;

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.is_zoned and (set_mask & c.inode_nodatacow) != 0) return fs_mod.FsError.Unsupported;
    if (fs.dirty_count_atomic.load(.acquire) > 0) try flushLocked(fs, false);
    const do_sync = !fs.writeback_enabled;

    const Ctx = struct { subvol_id: u64, p: []const u8, set_mask: u64, clear_mask: u64 };
    try runTxLocked(fs, do_sync, Ctx{
        .subvol_id = fs.default_subvol,
        .p = p,
        .set_mask = set_mask,
        .clear_mask = clear_mask,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const target = try resolvePathTx(t, ctx.subvol_id, ctx.p);
            if (target.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
            const fs_tree = try t.tree(target.subvol_id);
            const now = ondisk.Timespec.nowUtc();

            var in = try getInodeTx(fs_tree, target.ino);
            if ((in.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
            const old_nodatasum = (in.flags & c.inode_nodatasum) != 0;
            const new_flags = (in.flags | ctx.set_mask) & ~ctx.clear_mask;
            const new_nodatasum = (new_flags & c.inode_nodatasum) != 0;

            // Keep CSUM_TREE strictly consistent with INODE_NODATASUM if toggled on a non-empty regular file!
            // If an extent is shared (via reflink or snapshot), COW it to a private extent with the new csum state
            // so the other sharer's DATASUM/NODATASUM invariant is never broken!
            if (in.isRegular() and (new_flags & (c.inode_nodatacow | c.inode_nodatasum)) != 0) {
                if (try tryGetInlineExtentTx(t, fs_tree, target.ino) != null) {
                    in.flags = new_flags;
                    const promo_delta = try promoteInlineToRegularTx(t, target.subvol_id, fs_tree, target.ino, in);
                    in.nbytes = applyNBytesDelta(in.nbytes, promo_delta);
                }
            }
            if (in.isRegular() and old_nodatasum != new_nodatasum) {
                const exts = try listInodeExtentsTx(t, fs_tree, target.ino);
                const sector_size: u64 = t.fs.sb.sectorsize;
                const csum_sz = try csum.csumSize(t.fs.sb.csum_type);
                const subvol_ri = t.fs.subvols.get(target.subvol_id);
                const last_snap: u64 = if (subvol_ri) |ri| ri.last_snapshot else 0;

                for (exts.items) |fe| {
                    if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0) continue;
                    if (fe.generation == t.gen and new_nodatasum) continue; // freshly promoted without csum above
                    const refs = try t.queryDataExtentRefs(fe.disk_bytenr, fe.disk_num_bytes);
                    const is_shared = (refs > 1) or (fe.generation <= last_snap);
                    if (is_shared) {
                        const raw = try t.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                        try t.fs.readDataRangeLocked(fe.disk_bytenr, raw, {}, null);
                        const orig_off = fe.file_offset -% fe.offset;
                        const new_addr = try t.allocDataExtent(raw, target.subvol_id, target.ino, orig_off, !new_nodatasum);
                        try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, target.subvol_id, target.ino, orig_off);
                        var updated_fe = fe;
                        updated_fe.disk_bytenr = new_addr;
                        updated_fe.generation = t.gen;
                        const feb = try updated_fe.marshal(t.allocator);
                        try fs_tree.put(.{ .objectid = target.ino, .key_type = c.extent_data_key, .offset = fe.file_offset }, feb);
                    } else if (new_nodatasum) {
                        try t.queueCsumRemove(fe.disk_bytenr, fe.disk_bytenr + fe.disk_num_bytes);
                    } else {
                        const raw = try t.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                        try t.fs.readDataRangeLocked(fe.disk_bytenr, raw, {}, null);
                        const num_sectors: usize = @intCast(fe.disk_num_bytes / sector_size);
                        const csums = try t.allocator.alloc(u8, num_sectors * csum_sz);
                        const ss: usize = @intCast(sector_size);
                        for (0..num_sectors) |s| {
                            const sum = try csum.computeCsum(t.fs.sb.csum_type, raw[s * ss .. (s + 1) * ss]);
                            @memcpy(csums[s * csum_sz .. (s + 1) * csum_sz], sum.slice());
                        }
                        try t.queueRawCsumWrite(fe.disk_bytenr, csums);
                    }
                }
            }

            in.flags = new_flags;
            in.ctime = now;
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = target.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        }
    }.exec);
}

pub fn rename(fs: *FS, old_path: []const u8, new_path: []const u8) !void {
    return renameInSubvol(fs, fs.defaultSubvolId(), old_path, new_path);
}

pub fn renameInSubvol(fs: *FS, subvol_id: u64, old_path: []const u8, new_path: []const u8) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    var moved_sv: u64 = 0;
    var moved_ino: u64 = 0;
    var moved_inode: ondisk.InodeItem = .{};
    const Ctx = struct {
        subvol_id: u64,
        old_path: []const u8,
        new_path: []const u8,
        moved_sv: *u64,
        moved_ino: *u64,
        moved_inode: *ondisk.InodeItem,
    };
    try runMetadataTxLocked(fs, Ctx{
        .subvol_id = subvol_id,
        .old_path = old_path,
        .new_path = new_path,
        .moved_sv = &moved_sv,
        .moved_ino = &moved_ino,
        .moved_inode = &moved_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const old_parent = try resolveParent(t, ctx.subvol_id, ctx.old_path);
            const new_parent = try resolveParent(t, ctx.subvol_id, ctx.new_path);

            if (old_parent.parent.subvol_id != new_parent.parent.subvol_id) {
                return fs_mod.FsError.Unsupported;
            }
            if (old_parent.parent.ino == new_parent.parent.ino and std.mem.eql(u8, old_parent.name, new_parent.name)) {
                return;
            }

            const subvol = old_parent.parent.subvol_id;
            const fs_tree = try t.tree(subvol);

            const src_di = (try lookupInDirTx(t, fs_tree, old_parent.parent.ino, old_parent.name)) orelse return fs_mod.FsError.NotFound;
            if (src_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
            const src_ino = src_di.location.objectid;
            const src_ft = src_di.file_type;
            var src_inode = try getInodeTx(fs_tree, src_ino);

            if (src_inode.isDir()) {
                try validateRenameDirAncestryTx(t, subvol, fs_tree, src_ino, new_parent.parent.ino);
            }

            const now = ondisk.Timespec.nowUtc();

            if (try lookupInDirTx(t, fs_tree, new_parent.parent.ino, new_parent.name)) |dst_di| {
                if (dst_di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
                const dst_ino = dst_di.location.objectid;
                if (dst_ino == src_ino) return;
                const dst_inode = try getInodeTx(fs_tree, dst_ino);
                if (src_inode.isDir() and !dst_inode.isDir()) return fs_mod.FsError.NotDir;
                if (!src_inode.isDir() and dst_inode.isDir()) return fs_mod.FsError.IsDir;
                try unlinkInDirTx(t, subvol, fs_tree, new_parent.parent.ino, new_parent.name, now);
            }

            _ = try detachDirEntryTx(t, fs_tree, old_parent.parent.ino, old_parent.name, now);
            try attachDirEntryTx(t, fs_tree, new_parent.parent.ino, new_parent.name, src_ino, src_ft, now);

            src_inode = try getInodeTx(fs_tree, src_ino);
            src_inode.ctime = now;
            src_inode.transid = t.gen;
            src_inode.sequence += 1;
            const in_bytes = src_inode.toBytes();
            try fs_tree.put(.{ .objectid = src_ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.moved_sv.* = subvol;
            ctx.moved_ino.* = src_ino;
            ctx.moved_inode.* = src_inode;
        }
    }.exec);
    if (moved_ino != 0) refreshDirtyBaseInodeLocked(fs, moved_sv, moved_ino, moved_inode);
}

pub fn setTimes(fs: *FS, p: []const u8, atime: ?ondisk.Timespec, mtime: ?ondisk.Timespec, ctime: ?ondisk.Timespec) !void {
    return setTimesInSubvol(fs, fs.defaultSubvolId(), p, atime, mtime, ctime);
}

pub fn setTimesInSubvol(
    fs: *FS,
    subvol_id: u64,
    p: []const u8,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
    _ = try setBasicByInoLocked(fs, r.subvol_id, r.ino, atime, mtime, ctime, null);
}

pub fn chmod(fs: *FS, p: []const u8, perm: u32) !void {
    return chmodInSubvol(fs, fs.defaultSubvolId(), p, perm);
}

pub fn chmodInSubvol(fs: *FS, subvol_id: u64, p: []const u8, perm: u32) !void {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;

    var r = try fs.resolvePathLocked(fs.allocator, subvol_id, p);
    defer r.deinit(fs.allocator);
    if (r.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
    _ = try setBasicByInoLocked(fs, r.subvol_id, r.ino, null, null, null, perm);
}

pub fn setBasicByIno(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
    new_perm: ?u32,
) !fs_mod.StatInfo {
    if (fs.writeback_enabled and !fs.simple_quota_enabled) {
        const key: wb.FileKey = .{ .subvol_id = subvol_id, .ino = ino };
        if (fs.wb_ro_subvol_transition.load(.acquire) == 0 and
            (fs.dirty_count_atomic.load(.acquire) > 0 or fs.flushing_count_atomic.load(.acquire) > 0))
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            if (fs.hasStickyErrorAtomic()) |err| return err;
            if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

            const existing_df = fs.dirty_files.getPtr(key);
            const existing_fl = fs.flushing_files.getPtr(key);
            const has_cached = fs.wb_ro_subvol_transition.load(.acquire) == 0 and
                ((existing_df != null and existing_df.?.has_base_inode) or
                    (existing_fl != null and existing_fl.?.has_base_inode));
            if (has_cached) {
                const df = if (existing_df) |d| d else blk: {
                    const gop = try fs.dirty_files.getOrPut(fs.allocator, key);
                    gop.value_ptr.* = wb.DirtyFile.initLayeredAfterFlushing(existing_fl.?, ondisk.monotonicMillis());
                    break :blk gop.value_ptr;
                };
                if (atime) |at| df.atime = at;
                if (mtime) |mt| df.mtime = mt;
                if (ctime) |ct_val| {
                    df.ctime = ct_val;
                    df.ctime_explicit = true;
                } else if (atime != null or mtime != null or new_perm != null) {
                    df.ctime = ondisk.Timespec.nowUtc();
                    df.ctime_explicit = false;
                }
                if (new_perm) |p| df.perm = p & 0o7777;
                fs.applyDirtyDeltaWbLocked(0);

                var base = df.base_inode;
                base.size = df.virtual_size;
                if (df.atime) |at| base.atime = at;
                if (df.mtime) |mt| base.mtime = mt;
                if (df.ctime) |ct_val| base.ctime = ct_val;
                if (df.perm) |p| base.mode = (base.mode & c.mode_type_mask) | (p & 0o7777);
                return fs_mod.statInfoFromInode(subvol_id, ino, base);
            }
        }

        fs.lock.lockShared();
        defer fs.lock.unlockShared();
        try fs.checkSubvolWritableLocked(subvol_id);
        const disk_inode = try fs.getInodeLocked(subvol_id, ino);

        fs.wb_lock.lockExclusive();
        defer fs.wb_lock.unlockExclusive();
        if (fs.hasStickyErrorAtomic()) |err| return err;
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        const df = try getOrCreateDirtyFileWbLocked(fs, subvol_id, ino, disk_inode);
        if (atime) |at| df.atime = at;
        if (mtime) |mt| df.mtime = mt;
        if (ctime) |ct_val| {
            df.ctime = ct_val;
            df.ctime_explicit = true;
        } else if (atime != null or mtime != null or new_perm != null) {
            df.ctime = ondisk.Timespec.nowUtc();
            df.ctime_explicit = false;
        }
        if (new_perm) |p| df.perm = p & 0o7777;
        fs.applyDirtyDeltaWbLocked(0);

        var updated = disk_inode;
        updated.size = df.virtual_size;
        if (df.atime) |at| updated.atime = at;
        if (df.mtime) |mt| updated.mtime = mt;
        if (df.ctime) |ct_val| updated.ctime = ct_val;
        if (df.perm) |p| updated.mode = (updated.mode & c.mode_type_mask) | (p & 0o7777);
        return fs_mod.statInfoFromInode(subvol_id, ino, updated);
    }

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    return setBasicByInoLocked(fs, subvol_id, ino, atime, mtime, ctime, new_perm);
}

fn setBasicByInoLocked(
    fs: *FS,
    subvol_id: u64,
    ino: u64,
    atime: ?ondisk.Timespec,
    mtime: ?ondisk.Timespec,
    ctime: ?ondisk.Timespec,
    new_perm: ?u32,
) !fs_mod.StatInfo {
    try fs.checkSubvolWritableLocked(subvol_id);
    const disk_inode = try fs.getInodeLocked(subvol_id, ino);

    if (fs.writeback_enabled) {
        {
            fs.wb_lock.lockExclusive();
            defer fs.wb_lock.unlockExclusive();
            const df = try getOrCreateDirtyFileWbLocked(fs, subvol_id, ino, disk_inode);
            if (atime) |at| df.atime = at;
            if (mtime) |mt| df.mtime = mt;
            if (ctime) |ct_val| {
                df.ctime = ct_val;
                df.ctime_explicit = true;
            } else if (atime != null or mtime != null or new_perm != null) {
                df.ctime = ondisk.Timespec.nowUtc();
                df.ctime_explicit = false;
            }
            if (new_perm) |p| df.perm = p & 0o7777;
            fs.applyDirtyDeltaWbLocked(0);
        }

        var updated = disk_inode;
        fs.applyDirtyToInodeLocked(subvol_id, ino, &updated);
        return fs_mod.statInfoFromInode(subvol_id, ino, updated);
    }

    var out_inode: ondisk.InodeItem = .{};
    const Ctx = struct {
        subvol_id: u64,
        ino: u64,
        atime: ?ondisk.Timespec,
        mtime: ?ondisk.Timespec,
        ctime: ?ondisk.Timespec,
        new_perm: ?u32,
        out: *ondisk.InodeItem,
    };
    try runTxLocked(fs, true, Ctx{
        .subvol_id = subvol_id,
        .ino = ino,
        .atime = atime,
        .mtime = mtime,
        .ctime = ctime,
        .new_perm = new_perm,
        .out = &out_inode,
    }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const fs_tree = try t.tree(ctx.subvol_id);
            var in = try getInodeTx(fs_tree, ctx.ino);
            if (ctx.atime) |at| in.atime = at;
            if (ctx.mtime) |mt| in.mtime = mt;
            if (ctx.ctime) |ct_val| {
                in.ctime = ct_val;
            } else {
                in.ctime = ondisk.Timespec.nowUtc();
            }
            if (ctx.new_perm) |p| {
                in.mode = (in.mode & c.mode_type_mask) | (p & 0o7777);
            }
            in.transid = t.gen;
            in.sequence += 1;
            const in_bytes = in.toBytes();
            try fs_tree.put(.{ .objectid = ctx.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            ctx.out.* = in;
        }
    }.exec);
    return fs_mod.statInfoFromInode(subvol_id, ino, out_inode);
}

// --- Internal Tx Helpers (all temporary allocations live inside Tx Arena) ---

pub const ParentLookup = struct {
    parent: fs_mod.ResolvedInode,
    name: []u8,
};

pub fn resolveParent(t: *Tx, start_subvol: u64, p: []const u8) !ParentLookup {
    const parts = try fs_mod.splitPath(t.allocator, p);
    if (parts.items.len == 0) return fs_mod.FsError.InvalidPath;

    const name = try t.allocator.dupe(u8, parts.items[parts.items.len - 1]);

    var parent_path: std.ArrayList(u8) = .empty;
    if (parts.items.len == 1) {
        try parent_path.append(t.allocator, '/');
    } else {
        for (parts.items[0 .. parts.items.len - 1]) |seg| {
            try parent_path.append(t.allocator, '/');
            try parent_path.appendSlice(t.allocator, seg);
        }
    }

    const parent = try resolvePathTx(t, start_subvol, parent_path.items);
    if (!parent.item.isDir()) return fs_mod.FsError.NotDir;
    if (parent.is_empty_subvol_stub) return fs_mod.FsError.ReadOnlyFs;
    return .{ .parent = parent, .name = name };
}

pub fn readOnlyOrActiveTree(t: *Tx, subvol_id: u64) !CowTree {
    if (t.trees.get(subvol_id)) |ct| return ct.*;
    const ri = t.fs.subvols.get(subvol_id) orelse return fs_mod.FsError.NotFound;
    return .{
        .tx = t,
        .owner = subvol_id,
        .root = ri.bytenr,
        .level = ri.level,
        .bytes_used = ri.bytes_used,
    };
}

pub fn resolvePathTx(t: *Tx, start_subvol: u64, p: []const u8) !fs_mod.ResolvedInode {
    const parts = try fs_mod.splitPath(t.allocator, p);

    var cur_subvol = start_subvol;
    const start_ri = t.fs.subvols.get(cur_subvol) orelse return fs_mod.FsError.NotFound;
    var cur_ino = start_ri.root_dirid;
    var cur_name: []const u8 = "/";
    var cur_stub = false;

    for (parts.items) |comp| {
        if (cur_stub) return fs_mod.FsError.NotFound;
        var ct = try readOnlyOrActiveTree(t, cur_subvol);
        const in = try getInodeTx(&ct, cur_ino);
        if (!in.isDir()) return fs_mod.FsError.NotDir;
        const di = (try lookupInDirTx(t, &ct, cur_ino, comp)) orelse return fs_mod.FsError.NotFound;
        if (di.location.key_type == c.root_item_key) {
            const lk: fs_mod.SubvolLinkKey = .{
                .parent_subvol = cur_subvol,
                .dir_id = cur_ino,
                .name = comp,
            };
            if (t.fs.subvol_links.get(lk)) |link_id| {
                if (link_id == di.location.objectid) {
                    const child_sv = t.fs.subvols.get(di.location.objectid) orelse return fs_mod.FsError.NotFound;
                    cur_subvol = di.location.objectid;
                    cur_ino = child_sv.root_dirid;
                    cur_stub = false;
                } else {
                    cur_ino = c.empty_subvol_dir_objectid;
                    cur_stub = true;
                }
            } else {
                cur_ino = c.empty_subvol_dir_objectid;
                cur_stub = true;
            }
        } else if (di.location.objectid == c.empty_subvol_dir_objectid) {
            cur_ino = c.empty_subvol_dir_objectid;
            cur_stub = true;
        } else {
            cur_ino = di.location.objectid;
            cur_stub = false;
        }
        cur_name = comp;
    }

    if (cur_stub) {
        return .{
            .subvol_id = cur_subvol,
            .ino = c.empty_subvol_dir_objectid,
            .name = try t.allocator.dupe(u8, cur_name),
            .item = .{ .mode = c.mode_dir | 0o555, .nlink = 2 },
            .is_empty_subvol_stub = true,
        };
    }

    var ct = try readOnlyOrActiveTree(t, cur_subvol);
    const in = try getInodeTx(&ct, cur_ino);
    return .{
        .subvol_id = cur_subvol,
        .ino = cur_ino,
        .name = try t.allocator.dupe(u8, cur_name),
        .item = in,
    };
}

pub fn getInodeTx(ct: *CowTree, ino: u64) !ondisk.InodeItem {
    const hit = (try ct.get(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 })) orelse return fs_mod.FsError.NotFound;
    defer hit.deinit();
    return ondisk.InodeItem.parse(hit.data);
}

pub fn lookupInDirTx(t: *Tx, ct: *CowTree, dir_ino: u64, name: []const u8) !?ondisk.DirItem {
    const hit = (try ct.get(.{
        .objectid = dir_ino,
        .key_type = c.dir_item_key,
        .offset = csum.nameHash(name),
    })) orelse return null;
    defer hit.deinit();
    const dis = try ondisk.DirItem.parseAll(t.allocator, hit.data);
    for (dis) |di| {
        if (std.mem.eql(u8, di.name, name)) {
            return .{
                .location = di.location,
                .transid = di.transid,
                .data_len = di.data_len,
                .name_len = di.name_len,
                .file_type = di.file_type,
            };
        }
    }
    return null;
}

fn parentOfDirStrictTx(ct: *CowTree, dir_ino: u64) !?u64 {
    const Ctx = struct {
        parent: ?u64 = null,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            ctx.parent = item.key.offset;
            return fs_mod.ScanError.StopScan;
        }
    };
    var ctx: Ctx = .{};
    try ct.scanRange(
        .{ .objectid = dir_ino, .key_type = c.inode_ref_key, .offset = 0 },
        .{ .objectid = dir_ino, .key_type = c.inode_ref_key, .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );
    return ctx.parent;
}

/// ZIG-RENAME-ANCESTRY: Strictly verifies that `dst_parent_ino` is NOT `src_dir_ino` or a descendant
/// of `src_dir_ino` by walking upward all the way to `subvol`'s root directory.
/// Rejects cycles, missing parent refs, read errors, and depth limit exhaustion (never treats exhaustion as safe!).
pub fn validateRenameDirAncestryTx(t: *Tx, subvol: u64, ct: *CowTree, src_dir_ino: u64, dst_parent_ino: u64) !void {
    const sv_ri = t.fs.subvols.get(subvol) orelse return fs_mod.FsError.NotFound;
    const root_dirid = sv_ri.root_dirid;
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var cur = dst_parent_ino;
    const max_depth: usize = 4096;
    var depth: usize = 0;
    while (depth < max_depth) : (depth += 1) {
        if (cur == src_dir_ino) return fs_mod.FsError.InvalidPath;
        if (cur == root_dirid) return;
        if (visited.contains(cur)) return fs_mod.FsError.CorruptFilesystem;
        try visited.put(t.allocator, cur, {});
        const p_ino = (try parentOfDirStrictTx(ct, cur)) orelse return fs_mod.FsError.CorruptFilesystem;
        if (p_ino == cur) return fs_mod.FsError.CorruptFilesystem;
        cur = p_ino;
    }
    return fs_mod.FsError.InvalidPath;
}

/// ZIG-RECEIVE-HOLE: Punches a sparse zero hole in `[off, off + len)` while preserving `inode.size` (FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE).
/// Handles inline extents, unaligned sector edges, shared/compressed/prealloc extents, and explicit hole items when `!incompat_no_holes`.
pub fn punchHoleInodeTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    ino: u64,
    off: u64,
    len: u64,
    now: ondisk.Timespec,
) !void {
    if (len == 0) return;
    var inode = try getInodeTx(ct, ino);
    if (off >= inode.size) return;
    const orig_size = inode.size;
    const end_unclamped = std.math.add(u64, off, len) catch orig_size;
    const hole_end = @min(end_unclamped, orig_size);
    if (hole_end <= off) return;

    const sector_size: u64 = t.fs.sb.sectorsize;

    // 1. Handle inline extent (offset 0) if present.
    if (try ct.get(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 })) |hit| {
        const fe_copy = try ondisk.FileExtent.parse(hit.key.offset, hit.data);
        const inline_dup: ?[]u8 = if (fe_copy.extent_type == c.file_extent_inline)
            try t.allocator.dupe(u8, fe_copy.inline_data)
        else
            null;
        hit.deinit();

        if (inline_dup) |raw_inline| {
            const plain_len: usize = @intCast(fe_copy.ram_bytes);
            var plain = try t.allocator.alloc(u8, plain_len);
            @memset(plain, 0);
            if (fe_copy.compression != c.compress_none) {
                const dec = try compress.decompressExtent(t.allocator, fe_copy.compression, raw_inline, plain_len, @intCast(sector_size));
                @memcpy(plain, dec);
            } else {
                const copy_n = @min(plain.len, raw_inline.len);
                @memcpy(plain[0..copy_n], raw_inline[0..copy_n]);
            }
            const s: usize = @intCast(@min(off, plain.len));
            const e: usize = @intCast(@min(hole_end, plain.len));
            if (e > s) @memset(plain[s..e], 0);

            const punch_algo: u8 = blk: {
                if ((inode.flags & (c.inode_nocompress | c.inode_nodatacow)) != 0) break :blk c.compress_none;
                if (t.fs.default_compress != c.compress_none) break :blk t.fs.default_compress;
                break :blk fe_copy.compression;
            };
            if (try tryBuildInlineExtentTx(t, plain, inode.flags, punch_algo)) |new_fe| {
                const mb = try new_fe.marshal(t.allocator);
                try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, mb);
                inode.nbytes = plain.len;
                inode.transid = t.gen;
                inode.sequence += 1;
                inode.mtime = now;
                inode.ctime = now;
                const ib = inode.toBytes();
                try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &ib);
                return;
            }
            const promo_delta = try promoteInlineToRegularTx(t, subvol_id, ct, ino, inode);
            inode.nbytes = applyNBytesDelta(inode.nbytes, promo_delta);
            const ib_promo = inode.toBytes();
            try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &ib_promo);
        }
    }

    // 2. General extent-based file: zero partial leading/trailing sectors via COW write, and drop/trim
    //    complete sector-aligned extents inside [aligned_start, aligned_end).
    const aligned_start = alloc_mod.alignUp(off, sector_size);
    const aligned_end = (hole_end / sector_size) * sector_size;

    if (aligned_start >= aligned_end) {
        // Entire punch falls inside 1 or 2 partial sectors -> write zeroes preserving `orig_size`.
        const zlen: usize = @intCast(hole_end - off);
        const zeros = try t.allocator.alloc(u8, zlen);
        @memset(zeros, 0);
        try writeInodeDataTx(t, subvol_id, ct, ino, zeros, off, now);
        return;
    }

    if (off < aligned_start) {
        const zlen: usize = @intCast(aligned_start - off);
        const zeros = try t.allocator.alloc(u8, zlen);
        @memset(zeros, 0);
        try writeInodeDataTx(t, subvol_id, ct, ino, zeros, off, now);
    }
    if (hole_end > aligned_end) {
        const zlen: usize = @intCast(hole_end - aligned_end);
        const zeros = try t.allocator.alloc(u8, zlen);
        @memset(zeros, 0);
        try writeInodeDataTx(t, subvol_id, ct, ino, zeros, aligned_end, now);
    }

    // Drop/trim/split every existing extent overlapping [aligned_start, aligned_end).
    var exts: std.ArrayList(ondisk.FileExtent) = .empty;
    if (try ct.searchLower(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_start })) |prev| {
        defer prev.deinit();
        if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
            const fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
            if (fe.file_offset + fe.num_bytes > aligned_start) {
                try exts.append(t.allocator, fe);
            }
        }
    }
    const scan_s = if (exts.items.len == 0) aligned_start else aligned_start + 1;
    if (aligned_end > scan_s) {
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(ondisk.FileExtent),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                try ctx.list.append(ctx.alloc, fe);
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &exts };
        try ct.scanRange(
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = scan_s },
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_end - 1 },
            &sctx,
            ScanCtx.onItem,
        );
    }

    for (exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= aligned_start or ext_start >= aligned_end) continue;
        const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;

        if (ext_start >= aligned_start and ext_end <= aligned_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            if (is_real) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            }
        } else if (ext_start < aligned_start and ext_end <= aligned_end) {
            var trimmed = fe;
            trimmed.generation = t.gen;
            trimmed.num_bytes = aligned_start - ext_start;
            if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
        } else if (ext_start >= aligned_start and ext_end > aligned_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            const delta = aligned_end - ext_start;
            var trimmed = fe;
            trimmed.file_offset = aligned_end;
            trimmed.generation = t.gen;
            trimmed.num_bytes = ext_end - aligned_end;
            if (is_real) {
                trimmed.offset += delta;
            } else {
                trimmed.ram_bytes = trimmed.num_bytes;
            }
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_end }, tb);
        } else {
            var left_fe = fe;
            left_fe.generation = t.gen;
            left_fe.num_bytes = aligned_start - ext_start;
            if (!is_real) left_fe.ram_bytes = left_fe.num_bytes;
            const lb = try left_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, lb);

            var right_fe = fe;
            right_fe.file_offset = aligned_end;
            right_fe.generation = t.gen;
            right_fe.num_bytes = ext_end - aligned_end;
            if (is_real) {
                right_fe.offset += aligned_end - ext_start;
                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            } else {
                right_fe.ram_bytes = right_fe.num_bytes;
            }
            const rb = try right_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = aligned_end }, rb);
        }
    }

    inode = try getInodeTx(ct, ino);
    inode.size = orig_size;
    try ensureExplicitHolesIfNeededTx(t, ct, ino, orig_size);
    inode.nbytes = try computeInodeNBytesTx(t, ct, ino);
    inode.transid = t.gen;
    inode.sequence += 1;
    inode.mtime = now;
    inode.ctime = now;
    const ib = inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &ib);
}

fn allocInodeNumberTx(ct: *CowTree) !u64 {
    const prev = try ct.searchLower(.{
        .objectid = c.last_free_objectid,
        .key_type = std.math.maxInt(u8),
        .offset = std.math.maxInt(u64),
    });
    if (prev) |p| {
        defer p.deinit();
        if (p.key.objectid < c.first_free_objectid) return c.first_free_objectid;
        const next = p.key.objectid + 1;
        if (next > c.last_free_objectid) return fs_mod.FsError.NoSpace;
        return next;
    }
    return c.first_free_objectid;
}

pub fn nextDirIndexTx(ct: *CowTree, dir_ino: u64) !u64 {
    const prev = try ct.searchLower(.{
        .objectid = dir_ino,
        .key_type = c.dir_index_key,
        .offset = std.math.maxInt(u64),
    });
    if (prev) |p| {
        defer p.deinit();
        if (p.key.objectid == dir_ino and p.key.key_type == c.dir_index_key and p.key.offset >= 2) {
            return p.key.offset + 1;
        }
    }
    return 2;
}

pub const CreatedInode = struct {
    ino: u64,
    inode: ondisk.InodeItem,
};

pub fn createInodeInDir(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, mode: u32, ftype: u8, now: ondisk.Timespec) !CreatedInode {
    return createInodeInDirWithOwner(t, ct, parent_ino, name, mode, ftype, now, 0, 0);
}

pub fn createInodeInDirWithOwner(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, mode: u32, ftype: u8, now: ondisk.Timespec, uid: u32, gid: u32) !CreatedInode {
    const ino = try allocInodeNumberTx(ct);
    const parent_in = try getInodeTx(ct, parent_ino);
    var inherited_flags = parent_in.flags & (c.inode_nodatacow | c.inode_nodatasum | c.inode_nocompress);
    if (t.fs.is_zoned) inherited_flags &= ~c.inode_nodatacow;
    const new_inode: ondisk.InodeItem = .{
        .generation = t.gen,
        .transid = t.gen,
        .size = 0,
        .nbytes = 0,
        .nlink = 1,
        .uid = uid,
        .gid = gid,
        .mode = mode,
        .flags = inherited_flags,
        .sequence = 1,
        .atime = now,
        .ctime = now,
        .mtime = now,
        .otime = now,
    };
    const in_bytes = new_inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
    try attachDirEntryTx(t, ct, parent_ino, name, ino, ftype, now);
    return .{ .ino = ino, .inode = new_inode };
}

pub fn attachDirEntryTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, child_ino: u64, ftype: u8, now: ondisk.Timespec) !void {
    const dir_idx = try nextDirIndexTx(ct, parent_ino);
    const di: ondisk.DirItem = .{
        .location = .{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 },
        .transid = t.gen,
        .file_type = ftype,
        .name = name,
    };

    // 1. DIR_ITEM (handling potential CRC32C hash collisions)
    const di_key: ondisk.DiskKey = .{ .objectid = parent_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    var existing_list: std.ArrayList(ondisk.DirItem) = .empty;
    if (try ct.get(di_key)) |hit| {
        const saved_raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing = try ondisk.DirItem.parseAll(t.allocator, saved_raw);
        for (existing) |e| {
            if (std.mem.eql(u8, e.name, name)) return fs_mod.FsError.AlreadyExists;
        }
        try existing_list.appendSlice(t.allocator, existing);
    }
    try existing_list.append(t.allocator, di);
    const di_bytes = try ondisk.DirItem.marshalAll(t.allocator, existing_list.items);
    try ct.put(di_key, di_bytes);

    // 2. DIR_INDEX
    const idx_bytes = try ondisk.DirItem.marshalAll(t.allocator, &.{di});
    try ct.put(.{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = dir_idx }, idx_bytes);

    // 3. INODE_REF (spills to INODE_EXTREF + IncompatExtendedIref when item size exceeds threshold)
    const max_iref_bytes: usize = @min(@as(usize, 2048), ct.maxLeafPayload() / 2 - c.item_size - 64);
    const ref_key: ondisk.DiskKey = .{ .objectid = child_ino, .key_type = c.inode_ref_key, .offset = parent_ino };
    var refs_list: std.ArrayList(ondisk.InodeRef) = .empty;
    if (try ct.get(ref_key)) |hit| {
        const saved_ref_raw = blk: {
            defer hit.deinit();
            break :blk try t.allocator.dupe(u8, hit.data);
        };
        const existing_refs = try ondisk.InodeRef.parseAll(t.allocator, saved_ref_raw);
        try refs_list.appendSlice(t.allocator, existing_refs);
    }
    try refs_list.append(t.allocator, .{ .index = dir_idx, .name = name });
    const ref_bytes = try ondisk.InodeRef.marshalAll(t.allocator, refs_list.items);
    if (ref_bytes.len <= max_iref_bytes) {
        try ct.put(ref_key, ref_bytes);
    } else {
        // Spill into INODE_EXTREF (key: {child_ino, 13, btrfs_extref_hash(parent_ino, name)})
        const ext_key: ondisk.DiskKey = .{
            .objectid = child_ino,
            .key_type = c.inode_extref_key,
            .offset = csum.extrefHash(parent_ino, name),
        };
        var ext_list: std.ArrayList(ondisk.InodeExtRef) = .empty;
        if (try ct.get(ext_key)) |ehit| {
            const raw_ext = blk: {
                defer ehit.deinit();
                break :blk try t.allocator.dupe(u8, ehit.data);
            };
            const existing_ext = try ondisk.InodeExtRef.parseAll(t.allocator, raw_ext);
            try ext_list.appendSlice(t.allocator, existing_ext);
        }
        try ext_list.append(t.allocator, .{
            .parent_objectid = parent_ino,
            .index = dir_idx,
            .name = name,
        });
        const ext_bytes = try ondisk.InodeExtRef.marshalAll(t.allocator, ext_list.items);
        try ct.put(ext_key, ext_bytes);
        t.setIncompatFlag(c.incompat_extended_iref);
    }

    // 4. Update parent directory inode size += 2*name.len
    var parent_inode = try getInodeTx(ct, parent_ino);
    parent_inode.size += 2 * @as(u64, name.len);
    parent_inode.transid = t.gen;
    parent_inode.sequence += 1;
    parent_inode.mtime = now;
    parent_inode.ctime = now;
    const p_bytes = parent_inode.toBytes();
    try ct.put(.{ .objectid = parent_ino, .key_type = c.inode_item_key, .offset = 0 }, &p_bytes);
    try t.recordDirCacheOp(ct.owner, parent_ino, name, true);
}

const DetachedEntry = struct {
    child_ino: u64,
    file_type: u8,
};

pub fn detachDirEntryTx(t: *Tx, ct: *CowTree, parent_ino: u64, name: []const u8, now: ondisk.Timespec) !DetachedEntry {
    const di_key: ondisk.DiskKey = .{ .objectid = parent_ino, .key_type = c.dir_item_key, .offset = csum.nameHash(name) };
    const hit = (try ct.get(di_key)) orelse return fs_mod.FsError.NotFound;
    const raw_copy = blk: {
        defer hit.deinit();
        break :blk try t.allocator.dupe(u8, hit.data);
    };

    const dis = try ondisk.DirItem.parseAll(t.allocator, raw_copy);

    var target: ?ondisk.DirItem = null;
    var remaining: std.ArrayList(ondisk.DirItem) = .empty;
    for (dis) |di| {
        if (target == null and std.mem.eql(u8, di.name, name)) {
            target = di;
        } else {
            try remaining.append(t.allocator, di);
        }
    }
    const tgt = target orelse return fs_mod.FsError.NotFound;
    if (tgt.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
    const child_ino = tgt.location.objectid;

    // 1. Update or delete DIR_ITEM
    if (remaining.items.len == 0) {
        _ = try ct.delete(di_key);
    } else {
        const rem_bytes = try ondisk.DirItem.marshalAll(t.allocator, remaining.items);
        try ct.put(di_key, rem_bytes);
    }

    // 2. Remove from INODE_REF and capture dir_index
    var dir_idx: u64 = 0;
    var found_idx = false;
    const ref_key: ondisk.DiskKey = .{ .objectid = child_ino, .key_type = c.inode_ref_key, .offset = parent_ino };
    if (try ct.get(ref_key)) |ref_hit| {
        const ref_raw = blk: {
            defer ref_hit.deinit();
            break :blk try t.allocator.dupe(u8, ref_hit.data);
        };
        const refs = try ondisk.InodeRef.parseAll(t.allocator, ref_raw);

        var rem_refs: std.ArrayList(ondisk.InodeRef) = .empty;
        for (refs) |r| {
            if (!found_idx and std.mem.eql(u8, r.name, name)) {
                dir_idx = r.index;
                found_idx = true;
            } else {
                try rem_refs.append(t.allocator, r);
            }
        }
        if (found_idx) {
            if (rem_refs.items.len == 0) {
                _ = try ct.delete(ref_key);
            } else {
                const rr_bytes = try ondisk.InodeRef.marshalAll(t.allocator, rem_refs.items);
                try ct.put(ref_key, rr_bytes);
            }
        }
    }

    if (!found_idx) {
        // Check INODE_EXTREF (key: {child_ino, 13, extrefHash(parent_ino, name)})
        const ext_key: ondisk.DiskKey = .{
            .objectid = child_ino,
            .key_type = c.inode_extref_key,
            .offset = csum.extrefHash(parent_ino, name),
        };
        if (try ct.get(ext_key)) |ehit| {
            const raw_ext = blk: {
                defer ehit.deinit();
                break :blk try t.allocator.dupe(u8, ehit.data);
            };
            const ext_refs = try ondisk.InodeExtRef.parseAll(t.allocator, raw_ext);
            var rem_ext: std.ArrayList(ondisk.InodeExtRef) = .empty;
            for (ext_refs) |r| {
                if (!found_idx and r.parent_objectid == parent_ino and std.mem.eql(u8, r.name, name)) {
                    dir_idx = r.index;
                    found_idx = true;
                } else {
                    try rem_ext.append(t.allocator, r);
                }
            }
            if (found_idx) {
                if (rem_ext.items.len == 0) {
                    _ = try ct.delete(ext_key);
                } else {
                    const eb = try ondisk.InodeExtRef.marshalAll(t.allocator, rem_ext.items);
                    try ct.put(ext_key, eb);
                }
            }
        }
    }

    if (!found_idx) {
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            target_name: []const u8,
            found: bool = false,
            idx: u64 = 0,
            fn onItem(ctx: *@This(), it: btree.ConstLeafItem) anyerror!void {
                const list = try ondisk.DirItem.parseAll(ctx.alloc, it.data);
                for (list) |d| {
                    if (std.mem.eql(u8, d.name, ctx.target_name)) {
                        ctx.idx = it.key.offset;
                        ctx.found = true;
                        return fs_mod.ScanError.StopScan;
                    }
                }
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .target_name = name };
        try ct.scanRange(
            .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = 0 },
            .{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );
        if (sctx.found) {
            dir_idx = sctx.idx;
            found_idx = true;
        }
    }

    // 3. Delete DIR_INDEX
    if (found_idx) {
        _ = try ct.delete(.{ .objectid = parent_ino, .key_type = c.dir_index_key, .offset = dir_idx });
    }

    // 4. Update parent directory inode size -= 2*name.len
    var parent_inode = try getInodeTx(ct, parent_ino);
    const delta: u64 = 2 * @as(u64, name.len);
    parent_inode.size = if (parent_inode.size >= delta) parent_inode.size - delta else 0;
    parent_inode.transid = t.gen;
    parent_inode.sequence += 1;
    parent_inode.mtime = now;
    parent_inode.ctime = now;
    const p_bytes = parent_inode.toBytes();
    try ct.put(.{ .objectid = parent_ino, .key_type = c.inode_item_key, .offset = 0 }, &p_bytes);
    try t.recordDirCacheOp(ct.owner, parent_ino, name, false);

    return .{ .child_ino = child_ino, .file_type = tgt.file_type };
}

pub fn unlinkInDirTx(t: *Tx, subvol_id: u64, ct: *CowTree, parent_ino: u64, name: []const u8, now: ondisk.Timespec) !void {
    const di = (try lookupInDirTx(t, ct, parent_ino, name)) orelse return fs_mod.FsError.NotFound;
    if (di.location.key_type == c.root_item_key) return fs_mod.FsError.Unsupported;
    const child_ino = di.location.objectid;
    var child_inode = try getInodeTx(ct, child_ino);

    if (child_inode.isDir()) {
        const EmptyCtx = struct {
            has_child: bool = false,
            fn onItem(ctx: *@This(), _: btree.ConstLeafItem) anyerror!void {
                ctx.has_child = true;
                return fs_mod.ScanError.StopScan;
            }
        };
        var ectx: EmptyCtx = .{};
        try ct.scanRange(
            .{ .objectid = child_ino, .key_type = c.dir_index_key, .offset = 0 },
            .{ .objectid = child_ino, .key_type = c.dir_index_key, .offset = std.math.maxInt(u64) },
            &ectx,
            EmptyCtx.onItem,
        );
        if (ectx.has_child) return fs_mod.FsError.NotEmpty;
    }

    _ = try detachDirEntryTx(t, ct, parent_ino, name, now);

    if (child_inode.nlink > 1) {
        child_inode.nlink -= 1;
        child_inode.ctime = now;
        child_inode.transid = t.gen;
        child_inode.sequence += 1;
        const c_bytes = child_inode.toBytes();
        try ct.put(.{ .objectid = child_ino, .key_type = c.inode_item_key, .offset = 0 }, &c_bytes);
        return;
    }

    // Drop any buffered writeback data for this deleted inode (avoids useless disk writes for ephemeral files!).
    t.fs.dropDirtyFileLocked(subvol_id, child_ino);

    var to_delete: std.ArrayList(ondisk.DiskKey) = .empty;
    const ScanCtx = struct {
        tx: *Tx,
        subvol_id: u64,
        child_ino: u64,
        keys: *std.ArrayList(ondisk.DiskKey),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            try ctx.keys.append(ctx.tx.allocator, item.key);
            if (item.key.key_type == c.extent_data_key) {
                const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                    try ctx.tx.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, ctx.subvol_id, ctx.child_ino, fe.file_offset -% fe.offset);
                }
            }
        }
    };
    var sctx: ScanCtx = .{ .tx = t, .subvol_id = subvol_id, .child_ino = child_ino, .keys = &to_delete };
    try ct.scanRange(
        .{ .objectid = child_ino, .key_type = 0, .offset = 0 },
        .{ .objectid = child_ino, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    for (to_delete.items) |k| {
        _ = try ct.delete(k);
    }
}

pub fn listInodeExtentsTx(t: *Tx, ct: *CowTree, ino: u64) !std.ArrayList(ondisk.FileExtent) {
    var list: std.ArrayList(ondisk.FileExtent) = .empty;
    const ScanCtx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList(ondisk.FileExtent),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
            if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                fe.inline_data = try ctx.alloc.dupe(u8, fe.inline_data);
            }
            try ctx.list.append(ctx.alloc, fe);
        }
    };
    var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &list };
    try ct.scanRange(
        .{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 },
        .{ .objectid = ino, .key_type = c.extent_data_key, .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    return list;
}

fn readInodeRangeTx(t: *Tx, ct: *CowTree, ino: u64, inode: ondisk.InodeItem, off: u64, length: u64) ![]u8 {
    const out = try t.allocator.alloc(u8, @intCast(length));
    @memset(out, 0);
    if (length == 0 or off >= inode.size) return out;

    const end_off = @min(off + length, inode.size);
    const sector_size: u64 = t.fs.sb.sectorsize;
    const verify_csum = (inode.flags & c.inode_nodatasum) == 0;

    var extents: std.ArrayList(ondisk.FileExtent) = .empty;

    if (try ct.searchLower(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = off })) |prev| {
        defer prev.deinit();
        if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
            var fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
            if (fe.file_offset + fe.num_bytes > off) {
                if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                    fe.inline_data = try t.allocator.dupe(u8, fe.inline_data);
                }
                try extents.append(t.allocator, fe);
            }
        }
    }

    const scan_start = if (extents.items.len == 0) off else off + 1;
    if (end_off > scan_start) {
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(ondisk.FileExtent),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                if (fe.extent_type == c.file_extent_inline and fe.inline_data.len > 0) {
                    fe.inline_data = try ctx.alloc.dupe(u8, fe.inline_data);
                }
                try ctx.list.append(ctx.alloc, fe);
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &extents };
        try ct.scanRange(
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = scan_start },
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = end_off - 1 },
            &sctx,
            ScanCtx.onItem,
        );
    }

    const readExtentBuf = struct {
        fn call(tx: *Tx, verify: bool, logical: u64, buf: []u8) !void {
            for (tx.pending_data_io.items) |dw| {
                if (logical >= dw.logical and logical + buf.len <= dw.logical + dw.data.len) {
                    const rel: usize = @intCast(logical - dw.logical);
                    @memcpy(buf, dw.data[rel .. rel + buf.len]);
                    return;
                }
            }
            try tx.fs.readExtentVerifiedLocked(logical, buf, verify);
        }
    }.call;

    for (extents.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= off or ext_start >= end_off) continue;

        const ov_start = @max(ext_start, off);
        const ov_end = @min(ext_end, end_off);
        const dst_slice = out[@intCast(ov_start - off) .. @intCast(ov_end - off)];
        const in_ext_off = ov_start - ext_start;
        const in_ext_len = ov_end - ov_start;

        switch (fe.extent_type) {
            c.file_extent_prealloc => {},
            c.file_extent_inline => {
                if (fe.compression != c.compress_none) {
                    const plain = try compress.decompressExtent(t.allocator, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size));
                    if (in_ext_off < plain.len) {
                        const take = @min(dst_slice.len, plain.len - @as(usize, @intCast(in_ext_off)));
                        @memcpy(dst_slice[0..take], plain[@intCast(in_ext_off) .. @intCast(in_ext_off + take)]);
                    }
                } else if (in_ext_off < fe.inline_data.len) {
                    const take = @min(dst_slice.len, fe.inline_data.len - @as(usize, @intCast(in_ext_off)));
                    @memcpy(dst_slice[0..take], fe.inline_data[@intCast(in_ext_off) .. @intCast(in_ext_off + take)]);
                }
            },
            c.file_extent_reg => {
                if (fe.disk_bytenr == 0) continue;
                if (fe.compression != c.compress_none) {
                    const comp_buf = try t.allocator.alloc(u8, @intCast(fe.disk_num_bytes));
                    try readExtentBuf(t, verify_csum, fe.disk_bytenr, comp_buf);
                    const plain = try compress.decompressExtent(t.allocator, fe.compression, comp_buf, @intCast(fe.ram_bytes), @intCast(sector_size));
                    const s_start = fe.offset + in_ext_off;
                    if (s_start < plain.len) {
                        const s_end = @min(s_start + in_ext_len, plain.len);
                        const take: usize = @intCast(s_end - s_start);
                        @memcpy(dst_slice[0..take], plain[@intCast(s_start)..@intCast(s_end)]);
                    }
                } else {
                    const logical_start = fe.disk_bytenr + fe.offset + in_ext_off;
                    const logical_end = logical_start + in_ext_len;
                    const a_start = (logical_start / sector_size) * sector_size;
                    const a_end = alloc_mod.alignUp(logical_end, sector_size);
                    const buf = try t.allocator.alloc(u8, @intCast(a_end - a_start));
                    try readExtentBuf(t, verify_csum, a_start, buf);
                    const lead: usize = @intCast(logical_start - a_start);
                    @memcpy(dst_slice, buf[lead .. lead + @as(usize, @intCast(in_ext_len))]);
                }
            },
            else => return fs_mod.FsError.CorruptFilesystem,
        }
    }
    return out;
}

pub fn promoteInlineToRegularTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, inode: ondisk.InodeItem) !i64 {
    const hit = (try ct.get(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 })) orelse return 0;
    defer hit.deinit();
    const fe = try ondisk.FileExtent.parse(0, hit.data);
    if (fe.extent_type != c.file_extent_inline) return 0;

    const sector_size: u64 = t.fs.sb.sectorsize;
    const block = try t.allocator.alloc(u8, @intCast(sector_size));
    @memset(block, 0);

    if (fe.compression != c.compress_none) {
        const plain = try compress.decompressExtent(t.allocator, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(sector_size));
        const take = @min(block.len, plain.len);
        @memcpy(block[0..take], plain[0..take]);
    } else {
        const take = @min(block.len, fe.inline_data.len);
        @memcpy(block[0..take], fe.inline_data[0..take]);
    }

    const with_csum = (inode.flags & c.inode_nodatasum) == 0;
    const addr = try t.allocDataExtent(block, subvol_id, ino, 0, with_csum);
    const reg_fe: ondisk.FileExtent = .{
        .file_offset = 0,
        .generation = t.gen,
        .ram_bytes = sector_size,
        .compression = c.compress_none,
        .extent_type = c.file_extent_reg,
        .disk_bytenr = addr,
        .disk_num_bytes = sector_size,
        .offset = 0,
        .num_bytes = sector_size,
    };
    const reg_bytes = try reg_fe.marshal(t.allocator);
    try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, reg_bytes);
    return @as(i64, @intCast(sector_size)) - @as(i64, @intCast(fe.ram_bytes));
}

inline fn extentNBytesContribution(fe: ondisk.FileExtent) u64 {
    return switch (fe.extent_type) {
        c.file_extent_inline => fe.ram_bytes,
        c.file_extent_reg => if (fe.disk_bytenr != 0) fe.num_bytes else 0,
        c.file_extent_prealloc => fe.num_bytes,
        else => 0,
    };
}

inline fn applyNBytesDelta(cur: u64, delta: i64) u64 {
    if (delta >= 0) return cur + @as(u64, @intCast(delta));
    const sub: u64 = @intCast(-delta);
    return if (cur >= sub) cur - sub else 0;
}

/// O(log N) lookup of the highest extent end offset for `ino` (enables O(1) sequential append skip!).
fn getMaxExtentEndTx(ct: *CowTree, ino: u64, has_any: *bool) !u64 {
    has_any.* = false;
    const hit = (try ct.searchLower(.{
        .objectid = ino,
        .key_type = c.extent_data_key,
        .offset = std.math.maxInt(u64),
    })) orelse return 0;
    defer hit.deinit();
    if (hit.key.objectid != ino or hit.key.key_type != c.extent_data_key) return 0;
    has_any.* = true;
    const fe = try ondisk.FileExtent.parse(hit.key.offset, hit.data);
    if (fe.extent_type == c.file_extent_inline) return fe.ram_bytes;
    return fe.file_offset + fe.num_bytes;
}

/// O(log N) probe for an inline extent at offset 0.
fn tryGetInlineExtentTx(t: *Tx, ct: *CowTree, ino: u64) !?ondisk.FileExtent {
    const hit = (try ct.get(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 })) orelse return null;
    defer hit.deinit();
    var fe = try ondisk.FileExtent.parse(0, hit.data);
    if (fe.extent_type != c.file_extent_inline) return null;
    if (fe.inline_data.len > 0) fe.inline_data = try t.allocator.dupe(u8, fe.inline_data);
    return fe;
}

/// Local range scan returning ONLY file extents overlapping `[win_start, win_end)`.
/// Eliminates O(N^2) full-inode extent scans on large files!
fn listOverlappingExtentsTx(t: *Tx, ct: *CowTree, ino: u64, win_start: u64, win_end: u64) !std.ArrayList(ondisk.FileExtent) {
    const t0 = metrics.monotonicNs();
    var out: std.ArrayList(ondisk.FileExtent) = .empty;
    var scanned: u64 = 0;

    // 1. Check the single extent starting <= win_start that may straddle win_start.
    if (try ct.searchLower(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_start })) |prev| {
        defer prev.deinit();
        if (prev.key.objectid == ino and prev.key.key_type == c.extent_data_key) {
            scanned += 1;
            var fe = try ondisk.FileExtent.parse(prev.key.offset, prev.data);
            const ext_end = if (fe.extent_type == c.file_extent_inline) fe.ram_bytes else fe.file_offset + fe.num_bytes;
            if (ext_end > win_start and fe.file_offset < win_end) {
                if (fe.inline_data.len > 0) fe.inline_data = try t.allocator.dupe(u8, fe.inline_data);
                try out.append(t.allocator, fe);
            }
        }
    }

    // 2. Scan extents strictly inside (win_start, win_end - 1].
    if (win_end > win_start + 1) {
        const min_off = win_start + 1;
        const max_off = win_end - 1;
        const Ctx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(ondisk.FileExtent),
            scanned: *u64,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                ctx.scanned.* += 1;
                var fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                if (fe.inline_data.len > 0) fe.inline_data = try ctx.alloc.dupe(u8, fe.inline_data);
                try ctx.list.append(ctx.alloc, fe);
            }
        };
        var sctx: Ctx = .{ .alloc = t.allocator, .list = &out, .scanned = &scanned };
        try ct.scanRange(
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = min_off },
            .{ .objectid = ino, .key_type = c.extent_data_key, .offset = max_off },
            &sctx,
            Ctx.onItem,
        );
    }

    _ = t.fs.metrics.list_extents_ns.fetchAdd(metrics.elapsedNs(t0), .monotonic);
    _ = t.fs.metrics.list_extents_calls.fetchAdd(1, .monotonic);
    _ = t.fs.metrics.list_extents_items_scanned.fetchAdd(scanned, .monotonic);
    return out;
}

/// Trims/splits/deletes extents overlapping `[win_start, win_end)` and returns the signed delta to `inode.nbytes`.
fn trimOverlappingExtentsTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    ino: u64,
    exts: []const ondisk.FileExtent,
    win_start: u64,
    win_end: u64,
) !i64 {
    var delta: i64 = 0;
    for (exts) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_end <= win_start or ext_start >= win_end) continue;

        const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;
        const old_contrib: i64 = @intCast(extentNBytesContribution(fe));

        if (ext_start >= win_start and ext_end <= win_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            if (is_real) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            }
            delta -= old_contrib;
        } else if (ext_start < win_start and ext_end <= win_end) {
            var trimmed = fe;
            trimmed.generation = t.gen;
            trimmed.num_bytes = win_start - ext_start;
            if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
            delta += @as(i64, @intCast(extentNBytesContribution(trimmed))) - old_contrib;
        } else if (ext_start >= win_start and ext_end > win_end) {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
            const skip = win_end - ext_start;
            var trimmed = fe;
            trimmed.file_offset = win_end;
            trimmed.generation = t.gen;
            trimmed.num_bytes = ext_end - win_end;
            if (is_real) {
                trimmed.offset += skip;
            } else {
                trimmed.ram_bytes = trimmed.num_bytes;
            }
            const tb = try trimmed.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, tb);
            delta += @as(i64, @intCast(extentNBytesContribution(trimmed))) - old_contrib;
        } else {
            var left_fe = fe;
            left_fe.generation = t.gen;
            left_fe.num_bytes = win_start - ext_start;
            if (!is_real) left_fe.ram_bytes = left_fe.num_bytes;
            const lb = try left_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, lb);

            var right_fe = fe;
            right_fe.file_offset = win_end;
            right_fe.generation = t.gen;
            right_fe.num_bytes = ext_end - win_end;
            if (is_real) {
                right_fe.offset += win_end - ext_start;
                try t.queueDataRefAdd(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
            } else {
                right_fe.ram_bytes = right_fe.num_bytes;
            }
            const rb = try right_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = win_end }, rb);

            const new_contrib: i64 = @intCast(extentNBytesContribution(left_fe) + extentNBytesContribution(right_fe));
            delta += new_contrib - old_contrib;
        }
    }
    return delta;
}

fn runParallelCompressChunks(
    fs: *FS,
    win_slice: []const u8,
    win_start: u64,
    chunks: []PreparedChunk,
    comp_algo: u8,
    sector_size: usize,
    csum_type: u16,
    csum_sz: usize,
    with_csum: bool,
    is_nocow: bool,
) void {
    const step: usize = compress.max_compressed_extent_bytes;
    const WorkerCtx = struct {
        backing_alloc: std.mem.Allocator,
        win_slice: []const u8,
        win_start: u64,
        chunks: []PreparedChunk,
        algo: u8,
        sector_size: usize,
        csum_type: u16,
        csum_sz: usize,
        with_csum: bool,
        is_nocow: bool,

        fn run(ctx: @This(), worker_slot: usize, start_idx: usize, end_idx: usize) void {
            var fallback_ctx: ?compress.ThreadCompressCtx = null;
            defer if (fallback_ctx) |*fc| fc.deinit();
            const comp_ctx: *compress.ThreadCompressCtx = worker_pool.compressCtxForSlot(worker_slot) orelse blk: {
                fallback_ctx = compress.ThreadCompressCtx.init();
                break :blk &fallback_ctx.?;
            };

            for (start_idx..end_idx) |i| {
                const rel_off = i * step;
                const chunk_len = @min(step, ctx.win_slice.len - rel_off);
                var ch = &ctx.chunks[i];
                ch.buf_off = rel_off;
                ch.file_off = ctx.win_start + @as(u64, rel_off);
                ch.uncomp_len = chunk_len;

                const src = ctx.win_slice[rel_off .. rel_off + chunk_len];
                if (!ctx.is_nocow and @import("simd_bytes.zig").allZero(src)) {
                    ch.is_zero = true;
                    continue;
                }
                if (chunk_len <= ctx.sector_size) continue;

                if (!compress.isLikelyCompressible(src)) {
                    ch.heuristic_skipped = true;
                    continue;
                }

                const comp_buf = ctx.backing_alloc.alloc(u8, chunk_len) catch {
                    ch.compress_failed = true;
                    continue;
                };
                if (compress.tryCompressExtentInto(comp_ctx, ctx.backing_alloc, ctx.algo, src, ctx.sector_size, comp_buf)) |disk_len| {
                    ch.is_compressed = true;
                    ch.comp_buf = comp_buf;
                    ch.comp_disk_len = disk_len;
                    if (ctx.with_csum) {
                        const cs_buf = ctx.backing_alloc.alloc(u8, (disk_len / ctx.sector_size) * ctx.csum_sz) catch {
                            ctx.backing_alloc.free(comp_buf);
                            ch.comp_buf = null;
                            ch.is_compressed = false;
                            ch.compress_failed = true;
                            continue;
                        };
                        csum.computeSectorCsums(ctx.csum_type, comp_buf[0..disk_len], ctx.sector_size, cs_buf) catch {
                            ctx.backing_alloc.free(cs_buf);
                            ctx.backing_alloc.free(comp_buf);
                            ch.comp_buf = null;
                            ch.is_compressed = false;
                            ch.compress_failed = true;
                            continue;
                        };
                        ch.csums = cs_buf;
                    }
                } else {
                    ctx.backing_alloc.free(comp_buf);
                    ch.compress_failed = true;
                }
            }
        }
    };

    const prep_t0 = metrics.monotonicNs();
    worker_pool.parallelFor(chunks.len, 1, WorkerCtx{
        .backing_alloc = fs.allocator,
        .win_slice = win_slice,
        .win_start = win_start,
        .chunks = chunks,
        .algo = comp_algo,
        .sector_size = sector_size,
        .csum_type = csum_type,
        .csum_sz = csum_sz,
        .with_csum = with_csum,
        .is_nocow = is_nocow,
    }, WorkerCtx.run);
    const prep_ns = metrics.elapsedNs(prep_t0);

    var attempts: u64 = 0;
    var hits: u64 = 0;
    var misses: u64 = 0;
    var skips: u64 = 0;
    var in_bytes: u64 = 0;
    var out_bytes: u64 = 0;
    var comp_csum_bytes: u64 = 0;
    for (chunks) |ch| {
        if (ch.heuristic_skipped) {
            skips += 1;
        } else if (ch.is_compressed) {
            attempts += 1;
            hits += 1;
            in_bytes += ch.uncomp_len;
            out_bytes += ch.comp_disk_len;
            if (with_csum) comp_csum_bytes += ch.comp_disk_len;
        } else if (ch.compress_failed) {
            attempts += 1;
            misses += 1;
            in_bytes += ch.uncomp_len;
        }
    }
    if (prep_ns > 0) _ = fs.metrics.compress_ns.fetchAdd(prep_ns, .monotonic);
    if (attempts > 0) _ = fs.metrics.compress_attempts.fetchAdd(attempts, .monotonic);
    if (hits > 0) _ = fs.metrics.compress_hits.fetchAdd(hits, .monotonic);
    if (misses > 0) _ = fs.metrics.compress_misses.fetchAdd(misses, .monotonic);
    if (skips > 0) _ = fs.metrics.compress_heuristic_skips.fetchAdd(skips, .monotonic);
    if (in_bytes > 0) _ = fs.metrics.compress_in_bytes.fetchAdd(in_bytes, .monotonic);
    if (out_bytes > 0) _ = fs.metrics.compress_out_bytes.fetchAdd(out_bytes, .monotonic);
    if (comp_csum_bytes > 0) _ = fs.metrics.csum_bytes.fetchAdd(comp_csum_bytes, .monotonic);
}

fn emitPreparedUncompSegTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    ino: u64,
    win_slice: []const u8,
    seg: PreparedUncompSeg,
    with_csum: bool,
    is_nocow: bool,
    borrow_data: bool,
    csum_sz: usize,
) !u64 {
    if (seg.is_zero) return 0;
    const sector_size: u64 = t.fs.sb.sectorsize;
    const ss_usize: usize = @intCast(sector_size);
    var added_nbytes: u64 = 0;
    var sub_pos: usize = 0;
    while (sub_pos < seg.len) {
        if (sub_pos > 0 and !is_nocow and
            @import("simd_bytes.zig").allZero(win_slice[seg.buf_off + sub_pos .. seg.buf_off + seg.len]))
        {
            // Preserve sparse zero tail after a NoSpace split (matches ordinary emitter semantics).
            break;
        }
        var take: u64 = seg.len - sub_pos;
        const f_off = seg.file_off + sub_pos;
        var addr: u64 = 0;
        while (true) {
            const take_usize: usize = @intCast(take);
            const slice = win_slice[seg.buf_off + sub_pos .. seg.buf_off + sub_pos + take_usize];
            const cs_sub: ?[]const u8 = if (seg.csums) |all_cs|
                all_cs[(sub_pos / ss_usize) * csum_sz .. ((sub_pos + take_usize) / ss_usize) * csum_sz]
            else
                null;
            addr = t.allocDataExtentPrepared(slice, cs_sub, subvol_id, ino, f_off, with_csum, borrow_data) catch |err| {
                if (err == fs_mod.FsError.NoSpace and take > sector_size) {
                    take = alloc_mod.alignUp(take / 2, sector_size);
                    continue;
                }
                return err;
            };
            break;
        }
        const fe: ondisk.FileExtent = .{
            .file_offset = f_off,
            .generation = t.gen,
            .ram_bytes = take,
            .compression = c.compress_none,
            .extent_type = c.file_extent_reg,
            .disk_bytenr = addr,
            .disk_num_bytes = take,
            .offset = 0,
            .num_bytes = take,
        };
        const feb = try fe.marshal(t.allocator);
        try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = f_off }, feb);
        added_nbytes += take;
        sub_pos += @intCast(take);
    }
    return added_nbytes;
}

/// Fast-path emission consuming lock-free precomputed compression & checksums with zero-copy `borrow_data = true`.
fn emitPreparedRegularExtentsTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    ino: u64,
    win_slice: []const u8,
    prep: *const PreparedRun,
    borrow_data: bool,
) !u64 {
    const csum_sz: usize = if (prep.with_csum) try csum.csumSize(t.fs.sb.csum_type) else 0;
    var added_nbytes: u64 = 0;

    if (prep.comp_algo == c.compress_none) {
        for (prep.uncomp_segs) |seg| {
            added_nbytes += try emitPreparedUncompSegTx(t, subvol_id, ct, ino, win_slice, seg, prep.with_csum, prep.is_nocow, borrow_data, csum_sz);
        }
        return added_nbytes;
    }

    const chunks = prep.comp_chunks;
    const max_ext_usize: usize = @intCast(max_data_extent);
    var idx: usize = 0;
    while (idx < chunks.len) {
        const ch = chunks[idx];
        if (ch.is_zero) {
            idx += 1;
            continue;
        }
        if (!ch.is_compressed) {
            const seg = prep.incomp_segs[ch.incomp_seg_idx.?];
            added_nbytes += try emitPreparedUncompSegTx(t, subvol_id, ct, ino, win_slice, seg, prep.with_csum, prep.is_nocow, borrow_data, csum_sz);
            var rlen = ch.uncomp_len;
            var next_idx = idx + 1;
            while (next_idx < chunks.len and !chunks[next_idx].is_compressed and !chunks[next_idx].is_zero and
                rlen + chunks[next_idx].uncomp_len <= max_ext_usize)
            {
                rlen += chunks[next_idx].uncomp_len;
                next_idx += 1;
            }
            idx = next_idx;
            continue;
        }

        const arena_csums: ?[]u8 = if (ch.csums) |cs| try t.allocator.dupe(u8, cs) else null;
        const addr = try t.registerPreparedCompressedExtent(ch.comp_disk_len, prep.comp_algo, arena_csums, subvol_id, ino, ch.file_off);
        const fe: ondisk.FileExtent = .{
            .file_offset = ch.file_off,
            .generation = t.gen,
            .ram_bytes = ch.uncomp_len,
            .compression = prep.comp_algo,
            .extent_type = c.file_extent_reg,
            .disk_bytenr = addr,
            .disk_num_bytes = ch.comp_disk_len,
            .offset = 0,
            .num_bytes = ch.uncomp_len,
        };
        const feb = try fe.marshal(t.allocator);
        try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ch.file_off }, feb);
        if (t.defer_data_io) {
            try t.queueBorrowedDataWrite(addr, ch.comp_buf.?[0..ch.comp_disk_len]);
        } else {
            try t.writeDataLogicalWithMetrics(addr, ch.comp_buf.?[0..ch.comp_disk_len]);
        }
        added_nbytes += ch.uncomp_len;
        idx += 1;
    }

    return added_nbytes;
}

/// Emits regular (uncompressed or parallel-compressed) extents for sector-aligned `win_slice` at `win_start`.
fn emitRegularExtentsTx(
    t: *Tx,
    subvol_id: u64,
    ct: *CowTree,
    ino: u64,
    win_slice: []const u8,
    win_start: u64,
    with_csum: bool,
    is_nocow: bool,
    comp_algo: u8,
    borrow_data: bool,
) !u64 {
    const sector_size: u64 = t.fs.sb.sectorsize;
    const ss_usize: usize = @intCast(sector_size);
    const win_len: u64 = win_slice.len;
    var added_nbytes: u64 = 0;

    if (comp_algo == c.compress_none) {
        var pos: u64 = 0;
        while (pos < win_len) {
            var chunk_len: u64 = @min(max_data_extent, win_len - pos);
            const file_off = win_start + pos;
            const plain_slice = win_slice[@intCast(pos) .. @intCast(pos + chunk_len)];
            if (!is_nocow and @import("simd_bytes.zig").allZero(plain_slice)) {
                pos += chunk_len;
                continue;
            }
            var addr: u64 = 0;
            while (true) {
                addr = t.allocDataExtentExt(win_slice[@intCast(pos) .. @intCast(pos + chunk_len)], subvol_id, ino, file_off, with_csum, borrow_data) catch |err| {
                    if (err == fs_mod.FsError.NoSpace and chunk_len > sector_size) {
                        chunk_len = alloc_mod.alignUp(chunk_len / 2, sector_size);
                        continue;
                    }
                    return err;
                };
                break;
            }
            const fe: ondisk.FileExtent = .{
                .file_offset = file_off,
                .generation = t.gen,
                .ram_bytes = chunk_len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_reg,
                .disk_bytenr = addr,
                .disk_num_bytes = chunk_len,
                .offset = 0,
                .num_bytes = chunk_len,
            };
            const feb = try fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = file_off }, feb);
            added_nbytes += chunk_len;
            pos += chunk_len;
        }
        return added_nbytes;
    }

    // Parallel compressed pipeline over <= 128 KiB chunks backed by resident worker pool + reusable ZSTD_CCtx.
    const step: usize = compress.max_compressed_extent_bytes;
    const num_chunks: usize = (win_slice.len + step - 1) / step;
    const csum_type = t.fs.sb.csum_type;
    const csum_sz: usize = if (with_csum) try csum.csumSize(csum_type) else 0;

    const chunks = try t.fs.allocator.alloc(PreparedChunk, num_chunks);
    for (chunks) |*ch| ch.* = .{};
    defer {
        for (chunks) |*ch| {
            if (ch.comp_buf) |b| t.fs.allocator.free(b);
            if (ch.csums) |cs| t.fs.allocator.free(cs);
        }
        t.fs.allocator.free(chunks);
    }

    runParallelCompressChunks(
        t.fs,
        win_slice,
        win_start,
        chunks,
        comp_algo,
        ss_usize,
        csum_type,
        csum_sz,
        with_csum,
        is_nocow,
    );

    // Emit extents: coalesce consecutive incompressible chunks up to 8 MiB; coalesce adjacent compressed writes up to 4 MiB!
    const max_ext_usize: usize = @intCast(max_data_extent);
    var idx: usize = 0;
    while (idx < num_chunks) {
        if (chunks[idx].is_zero) {
            idx += 1;
            continue;
        }
        if (!chunks[idx].is_compressed) {
            const run_buf_off = chunks[idx].buf_off;
            const run_file_off = chunks[idx].file_off;
            var run_len = chunks[idx].uncomp_len;
            var next_idx = idx + 1;
            while (next_idx < num_chunks and !chunks[next_idx].is_compressed and !chunks[next_idx].is_zero and
                run_len + chunks[next_idx].uncomp_len <= max_ext_usize)
            {
                run_len += chunks[next_idx].uncomp_len;
                next_idx += 1;
            }

            var sub_pos: usize = 0;
            while (sub_pos < run_len) {
                var take: u64 = run_len - sub_pos;
                const f_off = run_file_off + sub_pos;
                var addr: u64 = 0;
                while (true) {
                    addr = t.allocDataExtentExt(win_slice[run_buf_off + sub_pos .. run_buf_off + sub_pos + @as(usize, @intCast(take))], subvol_id, ino, f_off, with_csum, borrow_data) catch |err| {
                        if (err == fs_mod.FsError.NoSpace and take > sector_size) {
                            take = alloc_mod.alignUp(take / 2, sector_size);
                            continue;
                        }
                        return err;
                    };
                    break;
                }
                const fe: ondisk.FileExtent = .{
                    .file_offset = f_off,
                    .generation = t.gen,
                    .ram_bytes = take,
                    .compression = c.compress_none,
                    .extent_type = c.file_extent_reg,
                    .disk_bytenr = addr,
                    .disk_num_bytes = take,
                    .offset = 0,
                    .num_bytes = take,
                };
                const feb = try fe.marshal(t.allocator);
                try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = f_off }, feb);
                added_nbytes += take;
                sub_pos += @intCast(take);
            }
            idx = next_idx;
            continue;
        }

        // Contiguous run of compressed chunks: register extents first, then coalesce adjacent physical writes (up to 4 MiB)!
        var comp_end = idx + 1;
        while (comp_end < num_chunks and chunks[comp_end].is_compressed) : (comp_end += 1) {}

        for (idx..comp_end) |k| {
            var ch = &chunks[k];
            const arena_csums: ?[]u8 = if (ch.csums) |cs| try t.allocator.dupe(u8, cs) else null;
            const addr = try t.registerPreparedCompressedExtent(ch.comp_disk_len, comp_algo, arena_csums, subvol_id, ino, ch.file_off);
            ch.logical_addr = addr;
            const fe: ondisk.FileExtent = .{
                .file_offset = ch.file_off,
                .generation = t.gen,
                .ram_bytes = ch.uncomp_len,
                .compression = comp_algo,
                .extent_type = c.file_extent_reg,
                .disk_bytenr = addr,
                .disk_num_bytes = ch.comp_disk_len,
                .offset = 0,
                .num_bytes = ch.uncomp_len,
            };
            const feb = try fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ch.file_off }, feb);
            added_nbytes += ch.uncomp_len;
        }

        if (t.defer_data_io) {
            for (idx..comp_end) |k| {
                const ch = &chunks[k];
                try t.queueRawDataWrite(ch.logical_addr, ch.comp_buf.?[0..ch.comp_disk_len]);
            }
            idx = comp_end;
            continue;
        }

        const max_coalesced_comp_write: usize = 4 * 1024 * 1024;
        var batch_buf: ?[]u8 = null;
        defer if (batch_buf) |bb| t.fs.allocator.free(bb);

        var p = idx;
        while (p < comp_end) {
            const run_logical = chunks[p].logical_addr;
            const run_chunk = try t.fs.chunks.findChunk(run_logical, chunks[p].comp_disk_len);
            const run_chunk_end = run_chunk.logical + run_chunk.length;
            var run_logical_end = run_logical + chunks[p].comp_disk_len;
            var run_write_bytes = chunks[p].comp_disk_len;
            var q = p + 1;
            while (q < comp_end and
                chunks[q].logical_addr == run_logical_end and
                run_logical_end + chunks[q].comp_disk_len <= run_chunk_end and
                run_write_bytes + chunks[q].comp_disk_len <= max_coalesced_comp_write)
            {
                run_logical_end += chunks[q].comp_disk_len;
                run_write_bytes += chunks[q].comp_disk_len;
                q += 1;
            }

            if (q - p == 1) {
                try t.writeDataLogicalWithMetrics(run_logical, chunks[p].comp_buf.?[0..chunks[p].comp_disk_len]);
            } else {
                if (batch_buf == null or batch_buf.?.len < run_write_bytes) {
                    if (batch_buf) |old| t.fs.allocator.free(old);
                    batch_buf = try t.fs.allocator.alloc(u8, run_write_bytes);
                }
                const dst = batch_buf.?[0..run_write_bytes];
                var d_off: usize = 0;
                for (p..q) |k| {
                    const n = chunks[k].comp_disk_len;
                    @memcpy(dst[d_off .. d_off + n], chunks[k].comp_buf.?[0..n]);
                    d_off += n;
                }
                try t.writeDataLogicalWithMetrics(run_logical, dst);
            }
            p = q;
        }

        idx = comp_end;
    }

    return added_nbytes;
}

fn tryBuildInlineExtentTx(
    t: *Tx,
    plain: []const u8,
    inode_flags: u64,
    compress_algo_in: u8,
) !?ondisk.FileExtent {
    if (plain.len == 0 or (inode_flags & c.inode_nodatacow) != 0) return null;
    const plain_len: u64 = plain.len;
    const max_inline = t.fs.maxInlineSize();
    const sector_size: u64 = t.fs.sb.sectorsize;
    const comp_algo: u8 = if ((inode_flags & c.inode_nocompress) != 0)
        c.compress_none
    else
        compress_algo_in;

    if (comp_algo != c.compress_none and plain.len > 1 and plain_len <= sector_size) {
        const ct0 = metrics.monotonicNs();
        const comp_opt = try compress.tryCompressInline(t.allocator, comp_algo, plain, @intCast(sector_size), @intCast(max_inline));
        const cdt = metrics.elapsedNs(ct0);
        if (cdt > 0) _ = t.fs.metrics.compress_ns.fetchAdd(cdt, .monotonic);
        _ = t.fs.metrics.compress_attempts.fetchAdd(1, .monotonic);
        _ = t.fs.metrics.compress_in_bytes.fetchAdd(plain.len, .monotonic);
        if (comp_opt) |comp| {
            _ = t.fs.metrics.compress_hits.fetchAdd(1, .monotonic);
            _ = t.fs.metrics.compress_inline_hits.fetchAdd(1, .monotonic);
            _ = t.fs.metrics.compress_out_bytes.fetchAdd(comp.len, .monotonic);
            if (comp_algo == c.compress_zstd) {
                t.setIncompatFlag(c.incompat_compress_zstd);
            } else if (comp_algo == c.compress_lzo) {
                t.setIncompatFlag(c.incompat_compress_lzo);
            }
            return .{
                .file_offset = 0,
                .generation = t.gen,
                .ram_bytes = plain_len,
                .compression = comp_algo,
                .extent_type = c.file_extent_inline,
                .inline_data = comp,
            };
        }
        _ = t.fs.metrics.compress_misses.fetchAdd(1, .monotonic);
    }

    if (plain_len <= max_inline) {
        return .{
            .file_offset = 0,
            .generation = t.gen,
            .ram_bytes = plain_len,
            .compression = c.compress_none,
            .extent_type = c.file_extent_inline,
            .inline_data = plain,
        };
    }
    return null;
}

pub fn writeInodeDataTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, data: []const u8, off: u64, now: ondisk.Timespec) !void {
    return writeInodeDataTxWithOpts(t, subvol_id, ct, ino, data, off, now, .{});
}

pub fn writeInodeDataTxWithOpts(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, data: []const u8, off: u64, now: ondisk.Timespec, opts: WriteOpts) !void {
    var inode = try getInodeTx(ct, ino);
    if ((inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
    const old_size = inode.size;
    var cur_nbytes = inode.nbytes;
    const new_size = @max(old_size, off + data.len);
    const max_inline = t.fs.maxInlineSize();
    const sector_size: u64 = t.fs.sb.sectorsize;
    const is_nocow = !t.fs.is_zoned and (inode.flags & c.inode_nodatacow) != 0;
    const is_nodatasum = (inode.flags & c.inode_nodatasum) != 0;

    // Effective compression algorithm (respects INODE_NOCOMPRESS and INODE_NODATACOW).
    var comp_algo: u8 = opts.compress orelse t.fs.default_compress;
    if ((inode.flags & (c.inode_nocompress | c.inode_nodatacow)) != 0) {
        comp_algo = c.compress_none;
    }

    var has_any_extent = false;
    var max_existing_end = try getMaxExtentEndTx(ct, ino, &has_any_extent);
    const inline_fe_opt = if (has_any_extent) try tryGetInlineExtentTx(t, ct, ino) else null;
    const has_inline = inline_fe_opt != null;

    const can_attempt_inline = !is_nocow and new_size > 0 and (!has_any_extent or has_inline) and
        (new_size <= max_inline or (comp_algo != c.compress_none and new_size <= sector_size));
    if (can_attempt_inline) {
        const buf = try t.allocator.alloc(u8, @intCast(new_size));
        @memset(buf, 0);
        if (inline_fe_opt) |ex| {
            if (ex.compression != c.compress_none) {
                const plain = try compress.decompressExtent(t.allocator, ex.compression, ex.inline_data, @intCast(ex.ram_bytes), @intCast(sector_size));
                const take = @min(buf.len, plain.len);
                @memcpy(buf[0..take], plain[0..take]);
            } else {
                const take = @min(buf.len, ex.inline_data.len);
                @memcpy(buf[0..take], ex.inline_data[0..take]);
            }
        }
        @memcpy(buf[@intCast(off) .. @intCast(off + data.len)], data);

        if (try tryBuildInlineExtentTx(t, buf, inode.flags, comp_algo)) |inline_fe| {
            const fe_bytes = try inline_fe.marshal(t.allocator);
            try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, fe_bytes);

            inode.size = new_size;
            inode.nbytes = new_size;
            inode.transid = t.gen;
            inode.sequence += 1;
            inode.mtime = now;
            inode.ctime = now;
            const in_bytes = inode.toBytes();
            try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            return;
        }
    }

    if (has_inline) {
        const promo_delta = try promoteInlineToRegularTx(t, subvol_id, ct, ino, inode);
        cur_nbytes = applyNBytesDelta(cur_nbytes, promo_delta);
        if (sector_size > max_existing_end) max_existing_end = sector_size;
    }

    const win_start = (off / sector_size) * sector_size;
    const win_end = alloc_mod.alignUp(off + data.len, sector_size);
    const win_len = win_end - win_start;

    // Sequential append O(1) skip: when writing strictly at/after max_existing_end, zero overlapping extents exist!
    var overlapping: std.ArrayList(ondisk.FileExtent) = .empty;
    if (win_start >= max_existing_end) {
        _ = t.fs.metrics.append_fast_path_hits.fetchAdd(1, .monotonic);
    } else {
        overlapping = try listOverlappingExtentsTx(t, ct, ino, win_start, win_end);
    }

    // Zero-copy fast path when write is already sector-aligned!
    const aligned_write = (win_start == off and win_end == off + data.len);
    const win_slice: []const u8 = if (aligned_write) data else blk: {
        const win_buf = try t.allocator.alloc(u8, @intCast(win_len));
        @memset(win_buf, 0);
        if (win_start < off) {
            const head = try readInodeRangeTx(t, ct, ino, inode, win_start, sector_size);
            @memcpy(win_buf[0..@intCast(sector_size)], head);
        }
        if (off + data.len < win_end) {
            const tail_start = win_end - sector_size;
            const tail = try readInodeRangeTx(t, ct, ino, inode, tail_start, sector_size);
            @memcpy(win_buf[@intCast(tail_start - win_start)..], tail);
        }
        @memcpy(win_buf[@intCast(off - win_start) .. @intCast(off - win_start + data.len)], data);
        break :blk win_buf;
    };

    // True NOCOW in-place overwrite fast path:
    // Allowed ONLY when inode has INODE_NODATACOW|INODE_NODATASUM AND every overlapping extent covering
    // [win_start, win_end) is regular, uncompressed, created AFTER the subvol's last_snapshot, AND unshared (refs == 1).
    if (is_nocow and is_nodatasum and overlapping.items.len > 0) {
        const subvol_ri = t.fs.subvols.get(subvol_id);
        const last_snap: u64 = if (subvol_ri) |ri| ri.last_snapshot else 0;
        var covered = win_start;
        var can_inplace = true;
        for (overlapping.items) |fe| {
            const ext_start = fe.file_offset;
            const ext_end = fe.file_offset + fe.num_bytes;
            if (ext_end <= covered) continue;
            if (ext_start > covered) {
                can_inplace = false;
                break;
            }
            if (fe.extent_type != c.file_extent_reg or fe.disk_bytenr == 0 or fe.compression != c.compress_none) {
                can_inplace = false;
                break;
            }
            if (fe.generation <= last_snap) {
                can_inplace = false;
                break;
            }
            const ext_key: ondisk.DiskKey = .{ .objectid = ino, .key_type = c.extent_data_key, .offset = fe.file_offset };
            if (!try ct.isKeyPathUnshared(ext_key)) {
                can_inplace = false;
                break;
            }
            const refs = try t.queryDataExtentRefs(fe.disk_bytenr, fe.disk_num_bytes);
            if (refs != 1) {
                can_inplace = false;
                break;
            }
            covered = @min(ext_end, win_end);
            if (covered >= win_end) break;
        }
        if (can_inplace and covered >= win_end) {
            for (overlapping.items) |fe| {
                const ext_start = fe.file_offset;
                const ext_end = fe.file_offset + fe.num_bytes;
                if (ext_end <= win_start or ext_start >= win_end) continue;
                const ov_start = @max(ext_start, win_start);
                const ov_end = @min(ext_end, win_end);
                const logical = fe.disk_bytenr + fe.offset + (ov_start - ext_start);
                const src_slice = win_slice[@intCast(ov_start - win_start) .. @intCast(ov_end - win_start)];
                try t.queueRawDataWrite(logical, src_slice);
            }
            inode.size = new_size;
            inode.nbytes = cur_nbytes;
            inode.transid = t.gen;
            inode.sequence += 1;
            inode.mtime = now;
            inode.ctime = now;
            const in_bytes = inode.toBytes();
            try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
            return;
        }
    }

    // Local trim/split/delete of overlapping extents + incremental nbytes delta.
    if (overlapping.items.len > 0) {
        const trim_delta = try trimOverlappingExtentsTx(t, subvol_id, ct, ino, overlapping.items, win_start, win_end);
        cur_nbytes = applyNBytesDelta(cur_nbytes, trim_delta);
    }

    // Emit new extents (consume lock-free precomputed batch when valid, or fall back to resident-pool online compute).
    const can_borrow = t.defer_data_io and opts.borrow_aligned_data and aligned_write;
    const added_nbytes: u64 = if (aligned_write and opts.prepared_run != null and
        opts.prepared_run.?.comp_algo == comp_algo and
        opts.prepared_run.?.with_csum == !is_nodatasum and
        opts.prepared_run.?.is_nocow == is_nocow)
        try emitPreparedRegularExtentsTx(t, subvol_id, ct, ino, win_slice, opts.prepared_run.?, can_borrow)
    else
        try emitRegularExtentsTx(t, subvol_id, ct, ino, win_slice, win_start, !is_nodatasum, is_nocow, comp_algo, can_borrow);
    cur_nbytes += added_nbytes;

    inode.size = new_size;
    // Fill explicit holes ONLY in the touched/grown range [min(old_size, win_start), new_size) when NO_HOLES is unset!
    const hole_start = @min(old_size, win_start);
    try ensureExplicitHolesForRangeTx(t, ct, ino, hole_start, @max(new_size, win_end));
    inode.nbytes = cur_nbytes;
    inode.transid = t.gen;
    inode.sequence += 1;
    inode.mtime = now;
    inode.ctime = now;
    const in_bytes = inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
}

pub fn truncateInodeTx(t: *Tx, subvol_id: u64, ct: *CowTree, ino: u64, new_size: u64, now: ondisk.Timespec) !void {
    var inode = try getInodeTx(ct, ino);
    if ((inode.flags & c.inode_ro_verity) != 0) return fs_mod.FsError.ReadOnlyFs;
    const old_size = inode.size;
    if (new_size == old_size) return;

    const sector_size: u64 = t.fs.sb.sectorsize;
    var cur_nbytes = inode.nbytes;

    if (new_size == 0) {
        const exts = try listInodeExtentsTx(t, ct, ino);
        for (exts.items) |fe| {
            _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = fe.file_offset });
            if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, fe.file_offset -% fe.offset);
            }
        }
        inode.size = 0;
        inode.nbytes = 0;
        inode.transid = t.gen;
        inode.sequence += 1;
        inode.mtime = now;
        inode.ctime = now;
        const in_bytes = inode.toBytes();
        try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
        return;
    }

    if (try tryGetInlineExtentTx(t, ct, ino)) |ex| {
        const max_inline = t.fs.maxInlineSize();
        const trunc_algo: u8 = blk: {
            if ((inode.flags & (c.inode_nocompress | c.inode_nodatacow)) != 0) break :blk c.compress_none;
            if (t.fs.default_compress != c.compress_none) break :blk t.fs.default_compress;
            break :blk ex.compression;
        };
        if (new_size <= max_inline or (trunc_algo != c.compress_none and new_size <= sector_size)) {
            const buf = try t.allocator.alloc(u8, @intCast(new_size));
            @memset(buf, 0);
            if (ex.compression != c.compress_none) {
                const plain = try compress.decompressExtent(t.allocator, ex.compression, ex.inline_data, @intCast(ex.ram_bytes), @intCast(sector_size));
                const take = @min(buf.len, plain.len);
                @memcpy(buf[0..take], plain[0..take]);
            } else {
                const take = @min(buf.len, ex.inline_data.len);
                @memcpy(buf[0..take], ex.inline_data[0..take]);
            }
            if (try tryBuildInlineExtentTx(t, buf, inode.flags, trunc_algo)) |fe| {
                const feb = try fe.marshal(t.allocator);
                try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = 0 }, feb);

                inode.size = new_size;
                inode.nbytes = new_size;
                inode.transid = t.gen;
                inode.sequence += 1;
                inode.mtime = now;
                inode.ctime = now;
                const in_bytes = inode.toBytes();
                try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
                return;
            }
        }
        const promo_delta = try promoteInlineToRegularTx(t, subvol_id, ct, ino, inode);
        cur_nbytes = applyNBytesDelta(cur_nbytes, promo_delta);
        inode.nbytes = cur_nbytes;
        const in_b = inode.toBytes();
        try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
    }

    if (new_size < old_size) {
        const keep_end = alloc_mod.alignUp(new_size, sector_size);
        if (new_size % sector_size != 0) {
            const zeros = try t.allocator.alloc(u8, @intCast(keep_end - new_size));
            @memset(zeros, 0);
            try writeInodeDataTx(t, subvol_id, ct, ino, zeros, new_size, now);
            inode = try getInodeTx(ct, ino);
            cur_nbytes = inode.nbytes;
        }

        // Local range scan ONLY over [keep_end, maxInt) instead of full-file scan!
        const tail_exts = try listOverlappingExtentsTx(t, ct, ino, keep_end, std.math.maxInt(u64));
        for (tail_exts.items) |fe| {
            const ext_start = fe.file_offset;
            const ext_end = fe.file_offset + fe.num_bytes;
            const is_real = (fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0;
            const old_contrib: i64 = @intCast(extentNBytesContribution(fe));
            if (ext_start >= keep_end) {
                _ = try ct.delete(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start });
                if (is_real) {
                    try t.queueDataFree(fe.disk_bytenr, fe.disk_num_bytes, subvol_id, ino, ext_start -% fe.offset);
                }
                cur_nbytes = applyNBytesDelta(cur_nbytes, -old_contrib);
            } else if (ext_end > keep_end) {
                var trimmed = fe;
                trimmed.generation = t.gen;
                trimmed.num_bytes = keep_end - ext_start;
                if (!is_real) trimmed.ram_bytes = trimmed.num_bytes;
                const tb = try trimmed.marshal(t.allocator);
                try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = ext_start }, tb);
                const new_contrib: i64 = @intCast(extentNBytesContribution(trimmed));
                cur_nbytes = applyNBytesDelta(cur_nbytes, new_contrib - old_contrib);
            }
        }
    } else if (new_size > old_size) {
        try ensureExplicitHolesForRangeTx(t, ct, ino, old_size, new_size);
    }

    inode.size = new_size;
    inode.nbytes = cur_nbytes;
    inode.transid = t.gen;
    inode.sequence += 1;
    inode.mtime = now;
    inode.ctime = now;
    const in_bytes = inode.toBytes();
    try ct.put(.{ .objectid = ino, .key_type = c.inode_item_key, .offset = 0 }, &in_bytes);
}

/// Local explicit-hole filler scanning ONLY `[alignDown(range_start), alignUp(range_end))` when NO_HOLES is unset.
pub fn ensureExplicitHolesForRangeTx(t: *Tx, ct: *CowTree, ino: u64, range_start: u64, range_end: u64) !void {
    if ((t.fs.sb.incompat_flags & c.incompat_no_holes) != 0 or range_end == 0) return;
    const sector_size: u64 = t.fs.sb.sectorsize;
    const win_start = (range_start / sector_size) * sector_size;
    const win_end = alloc_mod.alignUp(range_end, sector_size);
    if (win_end <= win_start) return;

    const exts = try listOverlappingExtentsTx(t, ct, ino, win_start, win_end);
    if (exts.items.len == 1 and exts.items[0].extent_type == c.file_extent_inline) return;

    var cur = win_start;
    for (exts.items) |fe| {
        const ext_start = fe.file_offset;
        const ext_end = fe.file_offset + fe.num_bytes;
        if (ext_start > cur) {
            const gap = @min(ext_start, win_end) - cur;
            if (gap > 0) {
                const hole: ondisk.FileExtent = .{
                    .file_offset = cur,
                    .generation = t.gen,
                    .ram_bytes = gap,
                    .compression = c.compress_none,
                    .extent_type = c.file_extent_reg,
                    .disk_bytenr = 0,
                    .num_bytes = gap,
                };
                const hb = try hole.marshal(t.allocator);
                try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = cur }, hb);
            }
        }
        if (ext_end > cur) cur = ext_end;
        if (cur >= win_end) break;
    }
    if (cur < win_end) {
        const gap = win_end - cur;
        const hole: ondisk.FileExtent = .{
            .file_offset = cur,
            .generation = t.gen,
            .ram_bytes = gap,
            .compression = c.compress_none,
            .extent_type = c.file_extent_reg,
            .disk_bytenr = 0,
            .num_bytes = gap,
        };
        const hb = try hole.marshal(t.allocator);
        try ct.put(.{ .objectid = ino, .key_type = c.extent_data_key, .offset = cur }, hb);
    }
}

pub fn ensureExplicitHolesIfNeededTx(t: *Tx, ct: *CowTree, ino: u64, file_size: u64) !void {
    return ensureExplicitHolesForRangeTx(t, ct, ino, 0, file_size);
}

pub fn computeInodeNBytesTx(t: *Tx, ct: *CowTree, ino: u64) !u64 {
    const exts = try listInodeExtentsTx(t, ct, ino);
    var total: u64 = 0;
    for (exts.items) |fe| {
        switch (fe.extent_type) {
            c.file_extent_inline => total += fe.ram_bytes,
            c.file_extent_reg => {
                if (fe.disk_bytenr != 0) total += fe.num_bytes;
            },
            c.file_extent_prealloc => total += fe.num_bytes,
            else => {},
        }
    }
    return total;
}
