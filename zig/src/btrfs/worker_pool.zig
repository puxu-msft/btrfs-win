const std = @import("std");
const blockdev = @import("../blockdev.zig");
const compress = @import("compress.zig");

/// Maximum worker slots (slot 0 = calling thread, slots 1..7 = resident OS worker threads).
pub const max_workers: usize = 8;

const TaskFn = *const fn (ctx: *anyopaque, worker_slot: usize, start: usize, end: usize) void;

const AlignedCompressSlot = struct {
    ctx: compress.ThreadCompressCtx align(64) = .{},
};

/// Process-wide, zero-heap-allocation resident worker pool with per-worker reusable `ZSTD_CCtx`.
/// - Eliminates per-commit / per-extent OS thread spawn/join and ZSTD_CCtx alloc/free overhead.
/// - All state resides in static storage so `std.testing.allocator` reports zero leaks.
/// - Non-reentrant / non-blocking contention fallback: if another thread already holds the pool
///   (e.g. 8 concurrent reader threads saturating all cores), callers execute inline immediately
///   with zero lock waiting and zero deadlock risk.
const WorkerPool = struct {
    init_lock: blockdev.RwLock = .{},
    initialized: std.atomic.Value(bool) = .init(false),
    num_workers: usize = 1, // total lanes including calling thread (1..max_workers)

    dispatch_busy: std.atomic.Value(bool) = .init(false),

    job_lock: blockdev.RwLock = .{},
    job_cv: blockdev.CondVar = .{},
    done_cv: blockdev.CondVar = .{},

    job_gen: u64 = 0,
    job_fn: ?TaskFn = null,
    job_ctx: ?*anyopaque = null,
    job_total_items: usize = 0,
    job_per_worker: usize = 0,
    job_active_workers: usize = 0, // total participating lanes including caller
    job_pending_bg: std.atomic.Value(usize) = .init(0),

    threads: [max_workers - 1]?std.Thread = @splat(null),
    compress_slots: [max_workers]AlignedCompressSlot = @splat(.{}),

    fn ensureInit(self: *WorkerPool) usize {
        if (self.initialized.load(.acquire)) return self.num_workers;
        self.init_lock.lockExclusive();
        defer self.init_lock.unlockExclusive();
        if (self.initialized.load(.acquire)) return self.num_workers;

        const cpu_cnt = std.Thread.getCpuCount() catch 1;
        const target = @min(@max(cpu_cnt, @as(usize, 1)), max_workers);
        var spawned: usize = 0;
        for (0..(target - 1)) |bg_idx| {
            const slot = bg_idx + 1;
            if (std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, workerMain, .{ self, slot })) |th| {
                self.threads[bg_idx] = th;
                spawned += 1;
            } else |_| {
                break;
            }
        }
        self.num_workers = 1 + spawned;
        self.initialized.store(true, .release);
        return self.num_workers;
    }

    fn workerMain(self: *WorkerPool, slot: usize) void {
        var seen_gen: u64 = 0;
        while (true) {
            var fn_ptr: TaskFn = undefined;
            var ctx_ptr: *anyopaque = undefined;
            var s_idx: usize = 0;
            var e_idx: usize = 0;
            var run_work = false;

            {
                self.job_lock.lockExclusive();
                while (self.job_gen == seen_gen) {
                    self.job_cv.wait(&self.job_lock);
                }
                seen_gen = self.job_gen;
                if (slot < self.job_active_workers) {
                    const start = slot * self.job_per_worker;
                    if (start < self.job_total_items) {
                        fn_ptr = self.job_fn.?;
                        ctx_ptr = self.job_ctx.?;
                        s_idx = start;
                        e_idx = @min(self.job_total_items, start + self.job_per_worker);
                        run_work = true;
                    }
                }
                self.job_lock.unlockExclusive();
            }

            if (run_work) {
                fn_ptr(ctx_ptr, slot, s_idx, e_idx);
                if (self.job_pending_bg.fetchSub(1, .acq_rel) == 1) {
                    self.job_lock.lockExclusive();
                    self.done_cv.signal();
                    self.job_lock.unlockExclusive();
                }
            }
        }
    }
};

var g_pool: WorkerPool = .{};

/// Returns the resident reusable `ThreadCompressCtx` for a worker slot owned by the current
/// `parallelFor` dispatch (`worker_slot < max_workers`). Returns null for unpooled inline fallback.
pub inline fn compressCtxForSlot(worker_slot: usize) ?*compress.ThreadCompressCtx {
    if (worker_slot >= max_workers) return null;
    return &g_pool.compress_slots[worker_slot].ctx;
}

/// Sentinel passed to `run_fn` when executing inline without acquiring the resident pool.
pub const inline_unpooled_slot: usize = max_workers;

/// Executes `run_fn(ctx, worker_slot, start, end)` across `[0, total_items)` using the resident
/// worker pool when beneficial and idle, falling back to zero-overhead inline execution otherwise.
pub fn parallelFor(
    total_items: usize,
    min_items_per_worker: usize,
    ctx: anytype,
    comptime run_fn: fn (@TypeOf(ctx), usize, usize, usize) void,
) void {
    if (total_items == 0) return;
    const step = @max(min_items_per_worker, @as(usize, 1));
    if (total_items <= step) {
        run_fn(ctx, inline_unpooled_slot, 0, total_items);
        return;
    }

    const avail = g_pool.ensureInit();
    const desired = @min(avail, (total_items + step - 1) / step);
    if (desired <= 1) {
        run_fn(ctx, inline_unpooled_slot, 0, total_items);
        return;
    }

    // Try acquiring the pool dispatch slot without blocking; concurrent callers run inline to avoid deadlock/oversubscription.
    if (g_pool.dispatch_busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        run_fn(ctx, inline_unpooled_slot, 0, total_items);
        return;
    }
    defer g_pool.dispatch_busy.store(false, .release);

    const per_worker = (total_items + desired - 1) / desired;
    const actual_workers = (total_items + per_worker - 1) / per_worker;
    if (actual_workers <= 1) {
        run_fn(ctx, 0, 0, total_items);
        return;
    }

    const CtxT = @TypeOf(ctx);
    var local_ctx = ctx;
    const Adapter = struct {
        fn invoke(raw: *anyopaque, slot: usize, s: usize, e: usize) void {
            const typed: *CtxT = @ptrCast(@alignCast(raw));
            run_fn(typed.*, slot, s, e);
        }
    };

    const bg_count = actual_workers - 1;
    g_pool.job_pending_bg.store(bg_count, .release);
    {
        g_pool.job_lock.lockExclusive();
        g_pool.job_fn = Adapter.invoke;
        g_pool.job_ctx = @ptrCast(&local_ctx);
        g_pool.job_total_items = total_items;
        g_pool.job_per_worker = per_worker;
        g_pool.job_active_workers = actual_workers;
        g_pool.job_gen +%= 1;
        g_pool.job_cv.broadcast();
        g_pool.job_lock.unlockExclusive();
    }

    // Calling thread executes chunk 0 on slot 0.
    const e0 = @min(total_items, per_worker);
    run_fn(local_ctx, 0, 0, e0);

    // Wait for all background workers to complete before returning (local_ctx stays live on stack until done).
    if (g_pool.job_pending_bg.load(.acquire) > 0) {
        g_pool.job_lock.lockExclusive();
        while (g_pool.job_pending_bg.load(.acquire) > 0) {
            g_pool.done_cv.wait(&g_pool.job_lock);
        }
        g_pool.job_lock.unlockExclusive();
    }
}

test "WorkerPool parallelFor correctness, concurrent contention fallback, and reusable ZSTD_CCtx" {
    const N: usize = 512;
    var out: [N]u64 = @splat(0);

    const FillCtx = struct {
        buf: []u64,
        fn run(c: @This(), _: usize, s: usize, e: usize) void {
            for (s..e) |i| c.buf[i] = @as(u64, i) * 17 + 3;
        }
    };
    parallelFor(N, 16, FillCtx{ .buf = &out }, FillCtx.run);
    for (out, 0..) |v, i| {
        try std.testing.expectEqual(@as(u64, i) * 17 + 3, v);
    }

    // Repeated dispatches after workers are parked (catches Linux FUTEX_WAKE single-waiter bugs).
    for (0..8) |round| {
        @memset(&out, 0);
        parallelFor(N, 16, FillCtx{ .buf = &out }, FillCtx.run);
        for (out, 0..) |v, i| {
            try std.testing.expectEqual(@as(u64, i) * 17 + 3, v);
        }
        _ = round;
    }

    // Exercise concurrent contention (multiple threads calling parallelFor simultaneously must never deadlock).
    var ok_count: std.atomic.Value(usize) = .init(0);
    const Contender = struct {
        ok: *std.atomic.Value(usize),
        fn run(c: @This()) void {
            var local: [256]u64 = @splat(0);
            for (0..8) |_| {
                parallelFor(local.len, 8, FillCtx{ .buf = &local }, FillCtx.run);
                for (local, 0..) |v, i| {
                    if (v != @as(u64, i) * 17 + 3) return;
                }
            }
            _ = c.ok.fetchAdd(1, .acq_rel);
        }
    };
    var ths: [4]std.Thread = undefined;
    for (&ths) |*th| th.* = try std.Thread.spawn(.{}, Contender.run, .{Contender{ .ok = &ok_count }});
    for (ths) |th| th.join();
    try std.testing.expectEqual(@as(usize, 4), ok_count.load(.acquire));

    // Verify per-slot reusable ZSTD_CCtx compresses accurately across multiple calls.
    var src: [16384]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i % 29);
    var dst: [16384]u8 = undefined;
    const CompTestCtx = struct {
        src: []const u8,
        dst: []u8,
        ok: *std.atomic.Value(usize),
        fn run(c: @This(), slot: usize, s: usize, e: usize) void {
            var local_ctx: ?compress.ThreadCompressCtx = null;
            defer if (local_ctx) |*lc| lc.deinit();
            const ctx_ptr: *compress.ThreadCompressCtx = compressCtxForSlot(slot) orelse blk: {
                local_ctx = compress.ThreadCompressCtx.init();
                break :blk &local_ctx.?;
            };
            var tmp: [16384]u8 = undefined;
            for (s..e) |_| {
                const n = compress.tryCompressExtentInto(ctx_ptr, std.testing.allocator, 3, c.src, 4096, &tmp) orelse return;
                if (n == 0 or n >= c.src.len) return;
            }
            _ = c.ok.fetchAdd(e - s, .acq_rel);
        }
    };
    var comp_ok: std.atomic.Value(usize) = .init(0);
    parallelFor(16, 1, CompTestCtx{ .src = &src, .dst = &dst, .ok = &comp_ok }, CompTestCtx.run);
    try std.testing.expectEqual(@as(usize, 16), comp_ok.load(.acquire));
}
