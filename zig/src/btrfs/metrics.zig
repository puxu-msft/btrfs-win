const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const compress = @import("compress.zig");
const csum = @import("csum.zig");

/// Monotonic high-resolution timestamp in nanoseconds (zero heap allocation, cross-platform).
pub fn monotonicNs() u64 {
    if (comptime builtin.os.tag == .windows) {
        const K32 = struct {
            var freq: std.atomic.Value(u64) = .init(0);
            extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
            extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) i32;
        };
        var f = K32.freq.load(.monotonic);
        if (f == 0) {
            var raw_f: i64 = 1;
            _ = K32.QueryPerformanceFrequency(&raw_f);
            f = if (raw_f > 0) @intCast(raw_f) else 10_000_000;
            K32.freq.store(f, .monotonic);
        }
        var cnt: i64 = 0;
        _ = K32.QueryPerformanceCounter(&cnt);
        if (cnt <= 0) return 0;
        const u_cnt: u128 = @intCast(cnt);
        return @intCast((u_cnt * 1_000_000_000) / @as(u128, f));
    } else if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        const s: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
        const ns: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
        return s * 1_000_000_000 + ns;
    } else {
        return ondisk.monotonicMillis() * 1_000_000;
    }
}

pub inline fn elapsedNs(start_ns: u64) u64 {
    const now = monotonicNs();
    return if (now >= start_ns) now - start_ns else 0;
}

pub inline fn nsToUs(ns: u64) u64 {
    return ns / 1_000;
}

pub inline fn nsToMsF64(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn currentProcessId() u32 {
    if (comptime builtin.os.tag == .windows) {
        const K32 = struct {
            extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
        };
        return K32.GetCurrentProcessId();
    } else if (comptime builtin.os.tag == .linux) {
        const pid = std.os.linux.getpid();
        return if (pid > 0) @intCast(pid) else 0;
    } else {
        return 0;
    }
}

pub const ProcessMemoryStats = struct {
    working_set_bytes: u64 = 0,
    peak_working_set_bytes: u64 = 0,
    private_bytes: u64 = 0,
    pagefile_bytes: u64 = 0,
};

pub fn queryProcessMemory() ProcessMemoryStats {
    if (comptime builtin.os.tag == .windows) {
        const PROCESS_MEMORY_COUNTERS_EX = extern struct {
            cb: u32 = @sizeOf(@This()),
            page_fault_count: u32 = 0,
            peak_working_set_size: usize = 0,
            working_set_size: usize = 0,
            quota_peak_paged_pool_usage: usize = 0,
            quota_paged_pool_usage: usize = 0,
            quota_peak_non_paged_pool_usage: usize = 0,
            quota_non_paged_pool_usage: usize = 0,
            pagefile_usage: usize = 0,
            peak_pagefile_usage: usize = 0,
            private_usage: usize = 0,
        };
        const K32 = struct {
            extern "kernel32" fn GetCurrentProcess() callconv(.winapi) std.os.windows.HANDLE;
            extern "kernel32" fn K32GetProcessMemoryInfo(
                process: std.os.windows.HANDLE,
                counters: *PROCESS_MEMORY_COUNTERS_EX,
                cb: u32,
            ) callconv(.winapi) i32;
        };
        var pmc: PROCESS_MEMORY_COUNTERS_EX = .{};
        if (K32.K32GetProcessMemoryInfo(K32.GetCurrentProcess(), &pmc, @sizeOf(PROCESS_MEMORY_COUNTERS_EX)) != 0) {
            return .{
                .working_set_bytes = pmc.working_set_size,
                .peak_working_set_bytes = pmc.peak_working_set_size,
                .private_bytes = pmc.private_usage,
                .pagefile_bytes = pmc.pagefile_usage,
            };
        }
    }
    return .{};
}

/// Formats UTC ISO-8601 timestamp `YYYY-MM-DDTHH:MM:SS.ffffffZ` into caller buffer (zero allocation).
pub fn formatUtcIso8601(buf: *[32]u8) []const u8 {
    const ts = ondisk.Timespec.nowUtc();
    const secs: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
    const usec: u64 = @as(u64, ts.nsec) / 1000;
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
        usec,
    }) catch "1970-01-01T00:00:00.000000Z";
}

// --- Layer 2: Deployment / Instance Tuning Profiles ---

pub const file_info_timeout_infinite: u32 = 0xFFFFFFFF;

pub const PostSbSyncMode = enum {
    on_flush,
    always,

    pub fn parse(raw: []const u8) !PostSbSyncMode {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(s, "on-flush")) return .on_flush;
        if (std.ascii.eqlIgnoreCase(s, "always")) return .always;
        return error.InvalidPostSbSync;
    }

    pub fn name(self: PostSbSyncMode) []const u8 {
        return switch (self) {
            .on_flush => "on-flush",
            .always => "always",
        };
    }
};

pub const TuningProfile = enum {
    default,
    hdd,
    ssd,
    low_mem,

    pub fn parse(raw: []const u8) !TuningProfile {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (s.len == 0 or std.ascii.eqlIgnoreCase(s, "default") or std.ascii.eqlIgnoreCase(s, "balanced")) return .default;
        if (std.ascii.eqlIgnoreCase(s, "hdd")) return .hdd;
        if (std.ascii.eqlIgnoreCase(s, "ssd") or std.ascii.eqlIgnoreCase(s, "nvme")) return .ssd;
        if (std.ascii.eqlIgnoreCase(s, "low-mem") or std.ascii.eqlIgnoreCase(s, "lowmem") or std.ascii.eqlIgnoreCase(s, "low_mem")) return .low_mem;
        return error.InvalidProfile;
    }

    pub fn name(self: TuningProfile) []const u8 {
        return switch (self) {
            .default => "default",
            .hdd => "hdd",
            .ssd => "ssd",
            .low_mem => "low-mem",
        };
    }
};

pub const TuningPreset = struct {
    profile: TuningProfile,
    dirty_flush_threshold_bytes: usize,
    dirty_backpressure_bytes: usize,
    background_flush_interval_ms: u64,
    node_cache_capacity: usize,
    compressed_extent_cache_bytes: usize,
    staged_max_ops: usize,
    staged_max_dirty_nodes: usize,
    staged_max_delayed_refs: usize,
    file_info_timeout_ms: ?u32,
    dir_case_cache_max_dirs: usize,
    dir_case_cache_max_entries: usize,
};

pub fn getTuningPreset(profile: TuningProfile) TuningPreset {
    return switch (profile) {
        .hdd => .{
            .profile = .hdd,
            .dirty_flush_threshold_bytes = 128 * 1024 * 1024,
            .dirty_backpressure_bytes = 384 * 1024 * 1024,
            .background_flush_interval_ms = 15000,
            .node_cache_capacity = 32768,
            .compressed_extent_cache_bytes = 128 * 1024 * 1024,
            .staged_max_ops = 8192,
            .staged_max_dirty_nodes = 1024,
            .staged_max_delayed_refs = 4096,
            .file_info_timeout_ms = null,
            .dir_case_cache_max_dirs = 2048,
            .dir_case_cache_max_entries = 524_288,
        },
        .ssd => .{
            .profile = .ssd,
            .dirty_flush_threshold_bytes = 32 * 1024 * 1024,
            .dirty_backpressure_bytes = 128 * 1024 * 1024,
            .background_flush_interval_ms = 2000,
            .node_cache_capacity = 16384,
            .compressed_extent_cache_bytes = 64 * 1024 * 1024,
            .staged_max_ops = 4096,
            .staged_max_dirty_nodes = 512,
            .staged_max_delayed_refs = 2048,
            .file_info_timeout_ms = null,
            .dir_case_cache_max_dirs = 1024,
            .dir_case_cache_max_entries = 262_144,
        },
        .low_mem => .{
            .profile = .low_mem,
            .dirty_flush_threshold_bytes = 16 * 1024 * 1024,
            .dirty_backpressure_bytes = 48 * 1024 * 1024,
            .background_flush_interval_ms = 3000,
            .node_cache_capacity = 4096,
            .compressed_extent_cache_bytes = 16 * 1024 * 1024,
            .staged_max_ops = 1024,
            .staged_max_dirty_nodes = 128,
            .staged_max_delayed_refs = 512,
            .file_info_timeout_ms = 5000,
            .dir_case_cache_max_dirs = 256,
            .dir_case_cache_max_entries = 32_768,
        },
        .default => .{
            .profile = .default,
            .dirty_flush_threshold_bytes = 64 * 1024 * 1024,
            .dirty_backpressure_bytes = 192 * 1024 * 1024,
            .background_flush_interval_ms = 5000,
            .node_cache_capacity = 16384,
            .compressed_extent_cache_bytes = 64 * 1024 * 1024,
            .staged_max_ops = 4096,
            .staged_max_dirty_nodes = 512,
            .staged_max_delayed_refs = 2048,
            .file_info_timeout_ms = null,
            .dir_case_cache_max_dirs = 1024,
            .dir_case_cache_max_entries = 262_144,
        },
    };
}

pub const TuningOverrides = struct {
    profile: TuningProfile = .default,
    dirty_mb: u32 = 0,
    backpressure_mb: u32 = 0,
    /// 0 = inherit profile preset; < 0 (e.g. -1) = explicitly disable periodic background flusher; > 0 = explicit ms.
    flush_interval_ms: i64 = 0,
    node_cache_nodes: usize = 0,
    comp_cache_mb: u32 = 0,
    staged_max_ops: usize = 0,
    staged_max_dirty_nodes: usize = 0,
    staged_max_delayed_refs: usize = 0,
    file_info_timeout_ms: ?u32 = null,
    case_cache_dirs: usize = 0,
    case_cache_entries: usize = 0,
};

pub const ResolvedTuning = struct {
    profile: TuningProfile,
    dirty_threshold_bytes: usize,
    dirty_backpressure_bytes: usize,
    flush_interval_ms: u64,
    node_cache_entries: usize,
    comp_cache_bytes: usize,
    staged_max_ops: usize,
    staged_max_dirty_nodes: usize,
    staged_max_delayed_refs: usize,
    file_info_timeout_ms: ?u32,
    dir_case_cache_max_dirs: usize,
    dir_case_cache_max_entries: usize,
};

/// Resolves effective tuning following strict precedence: explicit override > profile preset > general default.
pub fn resolveTuning(ov: TuningOverrides) ResolvedTuning {
    const preset = getTuningPreset(ov.profile);
    const dirty_bytes: usize = if (ov.dirty_mb > 0)
        @as(usize, ov.dirty_mb) * 1024 * 1024
    else
        preset.dirty_flush_threshold_bytes;

    const bp_bytes: usize = if (ov.backpressure_mb > 0)
        @as(usize, ov.backpressure_mb) * 1024 * 1024
    else if (ov.dirty_mb > 0)
        @max(dirty_bytes * 3, preset.dirty_backpressure_bytes)
    else
        preset.dirty_backpressure_bytes;

    return .{
        .profile = preset.profile,
        .dirty_threshold_bytes = dirty_bytes,
        .dirty_backpressure_bytes = bp_bytes,
        .flush_interval_ms = if (ov.flush_interval_ms < 0)
            0
        else if (ov.flush_interval_ms > 0)
            @intCast(ov.flush_interval_ms)
        else
            preset.background_flush_interval_ms,
        .node_cache_entries = if (ov.node_cache_nodes > 0) ov.node_cache_nodes else preset.node_cache_capacity,
        .comp_cache_bytes = if (ov.comp_cache_mb > 0)
            @as(usize, ov.comp_cache_mb) * 1024 * 1024
        else
            preset.compressed_extent_cache_bytes,
        .staged_max_ops = if (ov.staged_max_ops > 0) ov.staged_max_ops else preset.staged_max_ops,
        .staged_max_dirty_nodes = if (ov.staged_max_dirty_nodes > 0) ov.staged_max_dirty_nodes else preset.staged_max_dirty_nodes,
        .staged_max_delayed_refs = if (ov.staged_max_delayed_refs > 0) ov.staged_max_delayed_refs else preset.staged_max_delayed_refs,
        .file_info_timeout_ms = ov.file_info_timeout_ms orelse preset.file_info_timeout_ms,
        .dir_case_cache_max_dirs = if (ov.case_cache_dirs > 0) ov.case_cache_dirs else preset.dir_case_cache_max_dirs,
        .dir_case_cache_max_entries = if (ov.case_cache_entries > 0) ov.case_cache_entries else preset.dir_case_cache_max_entries,
    };
}

pub fn parseFileInfoTimeoutMs(raw: []const u8) !u32 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(s, "infinite") or std.ascii.eqlIgnoreCase(s, "inf") or std.mem.eql(u8, s, "-1")) {
        return file_info_timeout_infinite;
    }
    return std.fmt.parseInt(u32, s, 10) catch return error.InvalidArguments;
}

// --- Layer 3: Zero-Allocation Lock-Free Latency Histogram & Atomic Metrics ---

pub const LatencyHistogramSnapshot = struct {
    le_1ms: u64 = 0,
    le_10ms: u64 = 0,
    le_50ms: u64 = 0,
    le_250ms: u64 = 0,
    le_1s: u64 = 0,
    gt_1s: u64 = 0,
    max_us: u64 = 0,

    pub fn totalCount(self: LatencyHistogramSnapshot) u64 {
        return self.le_1ms + self.le_10ms + self.le_50ms + self.le_250ms + self.le_1s + self.gt_1s;
    }

    pub fn merge(a: LatencyHistogramSnapshot, b: LatencyHistogramSnapshot) LatencyHistogramSnapshot {
        return .{
            .le_1ms = a.le_1ms + b.le_1ms,
            .le_10ms = a.le_10ms + b.le_10ms,
            .le_50ms = a.le_50ms + b.le_50ms,
            .le_250ms = a.le_250ms + b.le_250ms,
            .le_1s = a.le_1s + b.le_1s,
            .gt_1s = a.gt_1s + b.gt_1s,
            .max_us = @max(a.max_us, b.max_us),
        };
    }
};

/// Cacheline-aligned zero-allocation lock-free latency histogram.
pub const LatencyHistogram = struct {
    le_1ms: std.atomic.Value(u64) align(64) = .init(0),
    le_10ms: std.atomic.Value(u64) = .init(0),
    le_50ms: std.atomic.Value(u64) = .init(0),
    le_250ms: std.atomic.Value(u64) = .init(0),
    le_1s: std.atomic.Value(u64) = .init(0),
    gt_1s: std.atomic.Value(u64) = .init(0),
    max_ns: std.atomic.Value(u64) = .init(0),

    pub inline fn recordNs(self: *LatencyHistogram, ns: u64) void {
        if (ns <= 1_000_000) {
            _ = self.le_1ms.fetchAdd(1, .monotonic);
        } else if (ns <= 10_000_000) {
            _ = self.le_10ms.fetchAdd(1, .monotonic);
        } else if (ns <= 50_000_000) {
            _ = self.le_50ms.fetchAdd(1, .monotonic);
        } else if (ns <= 250_000_000) {
            _ = self.le_250ms.fetchAdd(1, .monotonic);
        } else if (ns <= 1_000_000_000) {
            _ = self.le_1s.fetchAdd(1, .monotonic);
        } else {
            _ = self.gt_1s.fetchAdd(1, .monotonic);
        }

        var cur = self.max_ns.load(.monotonic);
        while (ns > cur) {
            if (self.max_ns.cmpxchgWeak(cur, ns, .monotonic, .monotonic)) |prev| {
                cur = prev;
            } else {
                break;
            }
        }
    }

    pub fn snapshot(self: *const LatencyHistogram) LatencyHistogramSnapshot {
        return .{
            .le_1ms = self.le_1ms.load(.monotonic),
            .le_10ms = self.le_10ms.load(.monotonic),
            .le_50ms = self.le_50ms.load(.monotonic),
            .le_250ms = self.le_250ms.load(.monotonic),
            .le_1s = self.le_1s.load(.monotonic),
            .gt_1s = self.gt_1s.load(.monotonic),
            .max_us = self.max_ns.load(.monotonic) / 1_000,
        };
    }
};

pub const WritebackTrigger = enum {
    threshold,
    backpressure,
    timer,
    winfsp_flush,
    explicit_flush,
    staged_meta,
    unmount,

    pub fn label(self: WritebackTrigger) []const u8 {
        return switch (self) {
            .threshold => "Threshold",
            .backpressure => "Backpressure",
            .timer => "Timer",
            .winfsp_flush => "WinFspFlush",
            .explicit_flush => "ExplicitFlush",
            .staged_meta => "StagedMeta",
            .unmount => "Unmount",
        };
    }
};

/// Zero-allocation atomic metrics for VhdxDevice (64B cacheline-separated hot write/read/sync groups).
pub const VhdxMetrics = struct {
    write_calls: std.atomic.Value(u64) align(64) = .init(0),
    write_bytes: std.atomic.Value(u64) = .init(0),
    read_calls: std.atomic.Value(u64) align(64) = .init(0),
    read_bytes: std.atomic.Value(u64) = .init(0),
    blocks_allocated: std.atomic.Value(u64) align(64) = .init(0),
    set_length_ns: std.atomic.Value(u64) = .init(0),
    alloc_flush_ns: std.atomic.Value(u64) = .init(0),
    bat_flush_ns: std.atomic.Value(u64) = .init(0),
    bat_entries_published: std.atomic.Value(u64) = .init(0),
    bat_batch_flushes: std.atomic.Value(u64) = .init(0),
    sync_calls: std.atomic.Value(u64) = .init(0),
    sync_ns: std.atomic.Value(u64) = .init(0),
    rwlock_wait_ns: std.atomic.Value(u64) = .init(0),
    sync_latency: LatencyHistogram align(64) = .{},
};

pub const SpaceAllocSource = enum(u8) {
    uninitialized = 0,
    free_space_tree = 1,
    extent_tree = 2,
    extent_tree_fallback = 3,

    pub fn name(self: SpaceAllocSource) []const u8 {
        return switch (self) {
            .uninitialized => "uninitialized",
            .free_space_tree => "free_space_tree",
            .extent_tree => "extent_tree",
            .extent_tree_fallback => "extent_tree_fallback",
        };
    }
};

/// Zero-allocation atomic metrics for Btrfs FS writeback, commit sub-stages, compression, and startup.
pub const BtrfsMetrics = struct {
    start_ns: u64 = 0,

    // Writeback triggers & lock waits (cacheline 1)
    trigger_threshold: std.atomic.Value(u64) align(64) = .init(0),
    trigger_backpressure: std.atomic.Value(u64) = .init(0),
    trigger_timer: std.atomic.Value(u64) = .init(0),
    trigger_winfsp_flush: std.atomic.Value(u64) = .init(0),
    trigger_explicit_flush: std.atomic.Value(u64) = .init(0),
    trigger_staged_meta: std.atomic.Value(u64) = .init(0),
    trigger_unmount: std.atomic.Value(u64) = .init(0),
    commits_total: std.atomic.Value(u64) = .init(0),

    // Batch totals & waits (cacheline 2)
    batch_bytes_total: std.atomic.Value(u64) align(64) = .init(0),
    batch_files_total: std.atomic.Value(u64) = .init(0),
    wb_lock_wait_ns: std.atomic.Value(u64) = .init(0),
    flushing_wait_ns: std.atomic.Value(u64) = .init(0),

    // Commit sub-stage timings & counters (cacheline 3+)
    list_extents_ns: std.atomic.Value(u64) align(64) = .init(0),
    list_extents_calls: std.atomic.Value(u64) = .init(0),
    list_extents_items_scanned: std.atomic.Value(u64) = .init(0),
    append_fast_path_hits: std.atomic.Value(u64) = .init(0),

    compress_ns: std.atomic.Value(u64) align(64) = .init(0),
    compress_attempts: std.atomic.Value(u64) = .init(0),
    compress_hits: std.atomic.Value(u64) = .init(0),
    compress_inline_hits: std.atomic.Value(u64) = .init(0),
    compress_misses: std.atomic.Value(u64) = .init(0),
    compress_heuristic_skips: std.atomic.Value(u64) = .init(0),
    compress_in_bytes: std.atomic.Value(u64) = .init(0),
    compress_out_bytes: std.atomic.Value(u64) = .init(0),

    csum_ns: std.atomic.Value(u64) align(64) = .init(0),
    csum_bytes: std.atomic.Value(u64) = .init(0),
    data_write_ns: std.atomic.Value(u64) = .init(0),
    data_write_calls: std.atomic.Value(u64) = .init(0),
    data_write_bytes: std.atomic.Value(u64) = .init(0),

    btree_converge_ns: std.atomic.Value(u64) align(64) = .init(0),
    btree_dirty_nodes_total: std.atomic.Value(u64) = .init(0),
    btree_delayed_refs_total: std.atomic.Value(u64) = .init(0),
    btree_csum_items_total: std.atomic.Value(u64) = .init(0),
    tree_write_ns: std.atomic.Value(u64) = .init(0),
    pre_sb_sync_ns: std.atomic.Value(u64) = .init(0),
    sb_write_ns: std.atomic.Value(u64) = .init(0),
    post_sb_sync_ns: std.atomic.Value(u64) = .init(0),
    post_sb_sync_skipped: std.atomic.Value(u64) = .init(0),

    commit_total_latency: LatencyHistogram align(64) = .{},
    pre_sb_sync_latency: LatencyHistogram align(64) = .{},

    // Read-path breakdown observability (dedicated cacheline to avoid false sharing with writeback metrics)
    read_csum_lookup_ns: std.atomic.Value(u64) align(64) = .init(0),
    read_dev_io_ns: std.atomic.Value(u64) = .init(0),
    read_verify_ns: std.atomic.Value(u64) = .init(0),

    // Startup & allocator initialization observability
    vhdx_open_ns: std.atomic.Value(u64) align(64) = .init(0),
    chunk_tree_load_ns: std.atomic.Value(u64) = .init(0),
    root_tree_load_ns: std.atomic.Value(u64) = .init(0),
    space_alloc_init_ns: std.atomic.Value(u64) = .init(0),
    space_alloc_source: std.atomic.Value(u8) = .init(@intFromEnum(SpaceAllocSource.uninitialized)),
    space_alloc_nodes_read: std.atomic.Value(u64) = .init(0),
    space_alloc_bg_count: std.atomic.Value(u64) = .init(0),

    // Online maintenance observability (cold path only, zero hot-path overhead)
    maint_scrub_runs: std.atomic.Value(u64) align(64) = .init(0),
    maint_scrub_repaired: std.atomic.Value(u64) = .init(0),
    maint_scrub_errors: std.atomic.Value(u64) = .init(0),
    maint_scrub_duration_ns: std.atomic.Value(u64) = .init(0),
    maint_balance_runs: std.atomic.Value(u64) = .init(0),
    maint_balance_chunks_relocated: std.atomic.Value(u64) = .init(0),
    maint_balance_extents_moved: std.atomic.Value(u64) = .init(0),
    maint_balance_duration_ns: std.atomic.Value(u64) = .init(0),
    maint_discard_runs: std.atomic.Value(u64) = .init(0),
    maint_discard_ranges: std.atomic.Value(u64) = .init(0),
    maint_discard_bytes: std.atomic.Value(u64) = .init(0),
    maint_discard_duration_ns: std.atomic.Value(u64) = .init(0),
    maint_cancelled_total: std.atomic.Value(u64) = .init(0),
    maint_failed_total: std.atomic.Value(u64) = .init(0),
    maint_busy_rejected_total: std.atomic.Value(u64) = .init(0),
    maint_ioctl_calls: std.atomic.Value(u64) = .init(0),
    maint_ioctl_denied: std.atomic.Value(u64) = .init(0),

    // RAID5/6 parity & recovery observability (zero overhead on non-RAID5/6 volumes)
    raid56_full_stripe_writes: std.atomic.Value(u64) align(64) = .init(0),
    raid56_rmw_writes: std.atomic.Value(u64) = .init(0),
    raid56_read_rebuilds: std.atomic.Value(u64) = .init(0),
    raid56_scrub_parity_errors: std.atomic.Value(u64) = .init(0),
    raid56_scrub_parity_repaired: std.atomic.Value(u64) = .init(0),

    // Zoned Btrfs / HM-SMR observability
    zoned_resets: std.atomic.Value(u64) = .init(0),
    zoned_sb_log_writes: std.atomic.Value(u64) = .init(0),
    zoned_active_zones: std.atomic.Value(u64) = .init(0),
    zoned_wp_errors: std.atomic.Value(u64) = .init(0),

    pub fn init() BtrfsMetrics {
        return .{ .start_ns = monotonicNs() };
    }

    pub inline fn recordTrigger(self: *BtrfsMetrics, trigger: WritebackTrigger) void {
        switch (trigger) {
            .threshold => _ = self.trigger_threshold.fetchAdd(1, .monotonic),
            .backpressure => _ = self.trigger_backpressure.fetchAdd(1, .monotonic),
            .timer => _ = self.trigger_timer.fetchAdd(1, .monotonic),
            .winfsp_flush => _ = self.trigger_winfsp_flush.fetchAdd(1, .monotonic),
            .explicit_flush => _ = self.trigger_explicit_flush.fetchAdd(1, .monotonic),
            .staged_meta => _ = self.trigger_staged_meta.fetchAdd(1, .monotonic),
            .unmount => _ = self.trigger_unmount.fetchAdd(1, .monotonic),
        }
    }

    pub fn getSpaceAllocSource(self: *const BtrfsMetrics) SpaceAllocSource {
        return @enumFromInt(self.space_alloc_source.load(.monotonic));
    }

    pub fn setSpaceAllocSource(self: *BtrfsMetrics, src: SpaceAllocSource) void {
        self.space_alloc_source.store(@intFromEnum(src), .monotonic);
    }
};

/// Zero-allocation atomic metrics for the WinFsp host callback layer.
pub const WinFspMetrics = struct {
    write_calls: std.atomic.Value(u64) align(64) = .init(0),
    write_bytes: std.atomic.Value(u64) = .init(0),
    write_ns: std.atomic.Value(u64) = .init(0),
    write_bucket_le_4k: std.atomic.Value(u64) = .init(0),
    write_bucket_le_64k: std.atomic.Value(u64) = .init(0),
    write_bucket_le_256k: std.atomic.Value(u64) = .init(0),
    write_bucket_le_1m: std.atomic.Value(u64) = .init(0),
    write_bucket_gt_1m: std.atomic.Value(u64) = .init(0),
    write_latency: LatencyHistogram align(64) = .{},

    read_calls: std.atomic.Value(u64) align(64) = .init(0),
    read_bytes: std.atomic.Value(u64) = .init(0),
    read_ns: std.atomic.Value(u64) = .init(0),
    flush_calls: std.atomic.Value(u64) = .init(0),
    flush_ns: std.atomic.Value(u64) = .init(0),
    create_calls: std.atomic.Value(u64) = .init(0),
    create_ns: std.atomic.Value(u64) = .init(0),
    set_file_size_calls: std.atomic.Value(u64) = .init(0),
    set_file_size_ns: std.atomic.Value(u64) = .init(0),

    open_calls: std.atomic.Value(u64) align(64) = .init(0),
    open_ns: std.atomic.Value(u64) = .init(0),
    close_calls: std.atomic.Value(u64) = .init(0),
    close_ns: std.atomic.Value(u64) = .init(0),
    cleanup_calls: std.atomic.Value(u64) = .init(0),
    cleanup_ns: std.atomic.Value(u64) = .init(0),
    read_dir_calls: std.atomic.Value(u64) = .init(0),
    read_dir_ns: std.atomic.Value(u64) = .init(0),

    get_sec_by_name_calls: std.atomic.Value(u64) align(64) = .init(0),
    get_sec_by_name_ns: std.atomic.Value(u64) = .init(0),
    get_file_info_calls: std.atomic.Value(u64) = .init(0),
    get_file_info_ns: std.atomic.Value(u64) = .init(0),
    get_security_calls: std.atomic.Value(u64) = .init(0),
    get_security_ns: std.atomic.Value(u64) = .init(0),
    set_basic_info_calls: std.atomic.Value(u64) = .init(0),
    set_basic_info_ns: std.atomic.Value(u64) = .init(0),
    rename_calls: std.atomic.Value(u64) = .init(0),
    rename_ns: std.atomic.Value(u64) = .init(0),
    can_delete_or_set_delete_calls: std.atomic.Value(u64) = .init(0),
    can_delete_or_set_delete_ns: std.atomic.Value(u64) = .init(0),

    open_handles_current: std.atomic.Value(u64) align(64) = .init(0),
    open_handles_peak: std.atomic.Value(u64) = .init(0),
    case_cache_hits: std.atomic.Value(u64) = .init(0),
    case_cache_misses: std.atomic.Value(u64) = .init(0),
    case_cache_dir_scans: std.atomic.Value(u64) = .init(0),
    case_cache_entries: std.atomic.Value(u64) = .init(0),

    pub inline fn recordWriteSizeBucket(self: *WinFspMetrics, bytes: u64) void {
        if (bytes <= 4096) {
            _ = self.write_bucket_le_4k.fetchAdd(1, .monotonic);
        } else if (bytes <= 65536) {
            _ = self.write_bucket_le_64k.fetchAdd(1, .monotonic);
        } else if (bytes <= 262144) {
            _ = self.write_bucket_le_256k.fetchAdd(1, .monotonic);
        } else if (bytes <= 1048576) {
            _ = self.write_bucket_le_1m.fetchAdd(1, .monotonic);
        } else {
            _ = self.write_bucket_gt_1m.fetchAdd(1, .monotonic);
        }
    }

    pub inline fn setOpenHandleCount(self: *WinFspMetrics, current: u64) void {
        self.open_handles_current.store(current, .monotonic);
        var peak = self.open_handles_peak.load(.monotonic);
        while (current > peak) {
            if (self.open_handles_peak.cmpxchgWeak(peak, current, .monotonic, .monotonic)) |prev| {
                peak = prev;
            } else {
                break;
            }
        }
    }
};

// --- JSON Helpers & Low-Frequency Structured JSONL Event Log ---

pub fn writeJsonEscaped(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Low-frequency, thread-safe JSONL structured event log sink.
/// Callers check `if (event_log) |log|` — null has zero overhead and zero file I/O.
pub const BtrfsEventLog = struct {
    pub const default_throttle_ns: u64 = 5 * 1_000_000_000;

    allocator: std.mem.Allocator,
    path: []u8,
    lock: blockdev.RwLock = .{},
    throttle_ns: u64 = default_throttle_ns,
    slow_commit_total_ms: f64 = 1000.0,
    slow_commit_pre_sb_sync_ms: f64 = 500.0,
    high_convergence_iters: usize = 8,

    last_slow_commit_ns: std.atomic.Value(u64) = .init(0),
    suppressed_slow_commits: std.atomic.Value(u64) = .init(0),
    last_high_iter_ns: std.atomic.Value(u64) = .init(0),
    suppressed_high_iters: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !*BtrfsEventLog {
        return initWithConfig(allocator, path, default_throttle_ns, 1000.0, 500.0, 8);
    }

    pub fn initWithConfig(
        allocator: std.mem.Allocator,
        path: []const u8,
        throttle_ns: u64,
        slow_commit_total_ms: f64,
        slow_commit_pre_sb_sync_ms: f64,
        high_convergence_iters: usize,
    ) !*BtrfsEventLog {
        const self = try allocator.create(BtrfsEventLog);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .path = try allocator.dupe(u8, path),
            .throttle_ns = throttle_ns,
            .slow_commit_total_ms = slow_commit_total_ms,
            .slow_commit_pre_sb_sync_ms = slow_commit_pre_sb_sync_ms,
            .high_convergence_iters = @max(@as(usize, 1), high_convergence_iters),
        };
        return self;
    }

    pub fn deinit(self: *BtrfsEventLog) void {
        const alloc = self.allocator;
        alloc.free(self.path);
        alloc.destroy(self);
    }

    /// Writes a single JSONL line with `ts_utc`, `event`, `pid`, and `extra_fields_json` (without outer braces, leading comma optional).
    pub fn writeEventRawFields(self: *BtrfsEventLog, event_name: []const u8, extra_fields_json: []const u8) void {
        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();
        const w = &line.writer;

        var ts_buf: [32]u8 = undefined;
        const ts_str = formatUtcIso8601(&ts_buf);
        w.writeAll("{\"ts_utc\":") catch return;
        writeJsonEscaped(w, ts_str) catch return;
        w.writeAll(",\"event\":") catch return;
        writeJsonEscaped(w, event_name) catch return;
        w.print(",\"pid\":{d}", .{currentProcessId()}) catch return;
        if (extra_fields_json.len > 0) {
            if (extra_fields_json[0] != ',') w.writeByte(',') catch return;
            w.writeAll(extra_fields_json) catch return;
        }
        w.writeAll("}\n") catch return;

        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        appendBytesToPath(self.allocator, self.path, line.written());
    }

    fn tryAcquireThrottleSlot(
        self: *BtrfsEventLog,
        last_ns: *std.atomic.Value(u64),
        suppressed: *std.atomic.Value(u64),
    ) ?u64 {
        if (self.throttle_ns == 0) {
            return suppressed.swap(0, .monotonic);
        }
        const now = monotonicNs();
        while (true) {
            const prev = last_ns.load(.monotonic);
            if (prev != 0 and now >= prev and (now - prev) < self.throttle_ns) {
                _ = suppressed.fetchAdd(1, .monotonic);
                return null;
            }
            if (last_ns.cmpxchgWeak(prev, now, .monotonic, .monotonic) == null) {
                return suppressed.swap(0, .monotonic);
            }
        }
    }

    pub fn logSpaceAllocatorInitialized(
        self: *BtrfsEventLog,
        source: []const u8,
        bg_count: usize,
        nodes_read: u64,
        duration_ms: f64,
        fallback: bool,
        fallback_reason: ?[]const u8,
    ) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"source\":") catch return;
        writeJsonEscaped(w, source) catch return;
        w.print(",\"bg_count\":{d},\"nodes_read\":{d},\"duration_ms\":{d:.3},\"fallback\":{}", .{
            bg_count,
            nodes_read,
            duration_ms,
            fallback,
        }) catch return;
        if (fallback_reason) |reason| {
            if (reason.len > 0) {
                w.writeAll(",\"fallback_reason\":") catch return;
                writeJsonEscaped(w, reason) catch return;
            }
        }
        self.writeEventRawFields("space_allocator_initialized", buf.written());
    }

    pub fn logSlowCommitIfExceeded(
        self: *BtrfsEventLog,
        trigger: WritebackTrigger,
        dirty_bytes: u64,
        files: usize,
        iters: usize,
        total_ms: f64,
        converge_ms: f64,
        tree_write_ms: f64,
        pre_sb_sync_ms: f64,
        sb_write_ms: f64,
        post_sb_sync_ms: f64,
        dirty_nodes: usize,
        delayed_refs: u64,
    ) void {
        if (total_ms < self.slow_commit_total_ms and pre_sb_sync_ms < self.slow_commit_pre_sb_sync_ms) return;
        const suppressed = self.tryAcquireThrottleSlot(&self.last_slow_commit_ns, &self.suppressed_slow_commits) orelse return;

        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"trigger\":") catch return;
        writeJsonEscaped(w, trigger.label()) catch return;
        w.print(
            ",\"dirty_bytes\":{d},\"files\":{d},\"iters\":{d},\"total_ms\":{d:.3},\"converge_ms\":{d:.3},\"tree_write_ms\":{d:.3},\"pre_sb_sync_ms\":{d:.3},\"sb_write_ms\":{d:.3},\"post_sb_sync_ms\":{d:.3},\"dirty_nodes\":{d},\"delayed_refs\":{d}",
            .{
                dirty_bytes,
                files,
                iters,
                total_ms,
                converge_ms,
                tree_write_ms,
                pre_sb_sync_ms,
                sb_write_ms,
                post_sb_sync_ms,
                dirty_nodes,
                delayed_refs,
            },
        ) catch return;
        if (suppressed > 0) {
            w.print(",\"suppressed_since_last\":{d}", .{suppressed}) catch return;
        }
        self.writeEventRawFields("slow_commit", buf.written());
    }

    pub fn logConvergenceHighItersIfExceeded(
        self: *BtrfsEventLog,
        iters: usize,
        dirty_nodes: usize,
        delayed_refs: u64,
        bg_count: usize,
        trace_lines: []const []const u8,
    ) void {
        if (iters < self.high_convergence_iters) return;
        const suppressed = self.tryAcquireThrottleSlot(&self.last_high_iter_ns, &self.suppressed_high_iters) orelse return;

        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.print("\"iters\":{d},\"dirty_nodes\":{d},\"delayed_refs\":{d},\"bg_count\":{d}", .{
            iters,
            dirty_nodes,
            delayed_refs,
            bg_count,
        }) catch return;
        if (suppressed > 0) {
            w.print(",\"suppressed_since_last\":{d}", .{suppressed}) catch return;
        }
        w.writeAll(",\"trace\":[") catch return;
        const start = if (trace_lines.len > 12) trace_lines.len - 12 else 0;
        for (trace_lines[start..], 0..) |line, idx| {
            if (idx > 0) w.writeByte(',') catch return;
            writeJsonEscaped(w, line) catch return;
        }
        w.writeByte(']') catch return;
        self.writeEventRawFields("convergence_high_iters", buf.written());
    }

    pub fn logStickyWriteError(self: *BtrfsEventLog, err_name: []const u8, message: []const u8) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"error_type\":") catch return;
        writeJsonEscaped(w, err_name) catch return;
        w.writeAll(",\"message\":") catch return;
        writeJsonEscaped(w, message) catch return;
        self.writeEventRawFields("sticky_write_error", buf.written());
    }

    pub fn logForcedReadOnly(self: *BtrfsEventLog, reason: []const u8) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"reason\":") catch return;
        writeJsonEscaped(w, reason) catch return;
        self.writeEventRawFields("forced_readonly", buf.written());
    }

    pub fn logMaintenanceStarted(
        self: *BtrfsEventLog,
        task_id: []const u8,
        task_type: []const u8,
        source: []const u8,
        repair: bool,
        dconvert: []const u8,
        mconvert: []const u8,
        dusage: ?u8,
    ) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"task_id\":") catch return;
        writeJsonEscaped(w, task_id) catch return;
        w.writeAll(",\"type\":") catch return;
        writeJsonEscaped(w, task_type) catch return;
        w.writeAll(",\"source\":") catch return;
        writeJsonEscaped(w, source) catch return;
        if (std.mem.eql(u8, task_type, "scrub")) {
            w.print(",\"repair\":{}", .{repair}) catch return;
        }
        if (dconvert.len > 0) {
            w.writeAll(",\"dconvert\":") catch return;
            writeJsonEscaped(w, dconvert) catch return;
        }
        if (mconvert.len > 0) {
            w.writeAll(",\"mconvert\":") catch return;
            writeJsonEscaped(w, mconvert) catch return;
        }
        if (dusage) |du| {
            w.print(",\"dusage\":{d}", .{du}) catch return;
        }
        self.writeEventRawFields("maintenance_started", buf.written());
    }

    pub fn logMaintenanceCompleted(
        self: *BtrfsEventLog,
        task_id: []const u8,
        task_type: []const u8,
        state: []const u8,
        duration_ms: f64,
        bytes_processed: u64,
        summary: []const u8,
        err_msg: []const u8,
    ) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"task_id\":") catch return;
        writeJsonEscaped(w, task_id) catch return;
        w.writeAll(",\"type\":") catch return;
        writeJsonEscaped(w, task_type) catch return;
        w.writeAll(",\"state\":") catch return;
        writeJsonEscaped(w, state) catch return;
        w.print(",\"duration_ms\":{d:.3},\"bytes_processed\":{d},\"summary\":", .{ duration_ms, bytes_processed }) catch return;
        writeJsonEscaped(w, summary) catch return;
        if (err_msg.len > 0) {
            w.writeAll(",\"error\":") catch return;
            writeJsonEscaped(w, err_msg) catch return;
        }
        self.writeEventRawFields("maintenance_completed", buf.written());
    }

    pub fn logMaintenanceRejected(
        self: *BtrfsEventLog,
        task_type: []const u8,
        source: []const u8,
        reason: []const u8,
    ) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("\"type\":") catch return;
        writeJsonEscaped(w, task_type) catch return;
        w.writeAll(",\"source\":") catch return;
        writeJsonEscaped(w, source) catch return;
        w.writeAll(",\"reason\":") catch return;
        writeJsonEscaped(w, reason) catch return;
        self.writeEventRawFields("maintenance_rejected", buf.written());
    }

    pub fn logDegradedMount(
        self: *BtrfsEventLog,
        read_only: bool,
        degraded_rw: bool,
        expected_devices: u64,
        present_devices: usize,
        missing_dev_ids: []const u64,
    ) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.print("\"degraded\":true,\"read_only\":{s},\"degraded_rw\":{s},\"expected_devices\":{d},\"present_devices\":{d},\"missing_dev_ids\":[", .{
            if (read_only) "true" else "false",
            if (degraded_rw) "true" else "false",
            expected_devices,
            present_devices,
        }) catch return;
        for (missing_dev_ids, 0..) |id, i| {
            if (i > 0) w.writeByte(',') catch return;
            w.print("{d}", .{id}) catch return;
        }
        w.writeByte(']') catch return;
        self.writeEventRawFields("degraded_mount", buf.written());
    }

    pub fn logDeviceLifecycleOp(self: *BtrfsEventLog, event_name: []const u8, raw_fields: []const u8) void {
        self.writeEventRawFields(event_name, raw_fields);
    }

    pub fn logZonedZoneReset(self: *BtrfsEventLog, devid: u64, zone_start: u64, zone_index: u64, reason: []const u8) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.print("\"devid\":{d},\"zone_start\":{d},\"zone_index\":{d},\"reason\":", .{ devid, zone_start, zone_index }) catch return;
        writeJsonEscaped(w, reason) catch return;
        self.writeEventRawFields("zoned_zone_reset", buf.written());
    }

    pub fn logZonedWpError(self: *BtrfsEventLog, devid: u64, offset: u64, expected_wp: u64, length: u64, message: []const u8) void {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        const w = &buf.writer;
        w.print("\"devid\":{d},\"offset\":{d},\"expected_wp\":{d},\"length\":{d},\"message\":", .{ devid, offset, expected_wp, length }) catch return;
        writeJsonEscaped(w, message) catch return;
        self.writeEventRawFields("zoned_wp_error", buf.written());
    }
};

fn dupeZeroAlloc(allocator: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![:0]u8 {
    const out = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

// Cross-platform parent-directory creation + append / atomic-write helpers (zero dependency on std.Io).
fn ensureParentDirBestEffort(allocator: std.mem.Allocator, path: []const u8) void {
    const dir = std.fs.path.dirname(path) orelse return;
    if (dir.len == 0) return;
    if (comptime builtin.os.tag == .windows) {
        const K32 = struct {
            extern "kernel32" fn CreateDirectoryW(lpPathName: [*:0]const u16, lpSecurityAttributes: ?*anyopaque) callconv(.winapi) i32;
        };
        // Walk path separators to create nested directories.
        var pos: usize = 0;
        if (dir.len >= 3 and dir[1] == ':' and (dir[2] == '\\' or dir[2] == '/')) pos = 3;
        while (pos <= dir.len) {
            const sep = std.mem.indexOfAnyPos(u8, dir, pos, "\\/") orelse dir.len;
            if (sep > 0) {
                const sub = dir[0..sep];
                if (std.unicode.wtf8ToWtf16LeAllocZ(allocator, sub)) |wsub| {
                    defer allocator.free(wsub);
                    _ = K32.CreateDirectoryW(wsub.ptr, null);
                } else |_| {}
            }
            if (sep == dir.len) break;
            pos = sep + 1;
        }
    } else if (comptime builtin.os.tag == .linux) {
        var pos: usize = if (dir.len > 0 and dir[0] == '/') 1 else 0;
        while (pos <= dir.len) {
            const sep = std.mem.indexOfScalarPos(u8, dir, pos, '/') orelse dir.len;
            if (sep > 0) {
                if (dupeZeroAlloc(allocator, dir[0..sep])) |z| {
                    defer allocator.free(z);
                    _ = std.os.linux.mkdir(z.ptr, 0o755);
                } else |_| {}
            }
            if (sep == dir.len) break;
            pos = sep + 1;
        }
    }
}

pub fn appendBytesToPath(allocator: std.mem.Allocator, path: []const u8, data: []const u8) void {
    ensureParentDirBestEffort(allocator, path);
    if (comptime builtin.os.tag == .windows) {
        const HANDLE = std.os.windows.HANDLE;
        const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
        const K32 = struct {
            extern "kernel32" fn CreateFileW(
                lpFileName: [*:0]const u16,
                dwDesiredAccess: u32,
                dwShareMode: u32,
                lpSecurityAttributes: ?*anyopaque,
                dwCreationDisposition: u32,
                dwFlagsAndAttributes: u32,
                hTemplateFile: ?HANDLE,
            ) callconv(.winapi) HANDLE;
            extern "kernel32" fn WriteFile(
                hFile: HANDLE,
                lpBuffer: [*]const u8,
                nNumberOfBytesToWrite: u32,
                lpNumberOfBytesWritten: ?*u32,
                lpOverlapped: ?*anyopaque,
            ) callconv(.winapi) i32;
            extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) i32;
        };
        const wpath = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return;
        defer allocator.free(wpath);
        const FILE_APPEND_DATA: u32 = 0x0004;
        const FILE_SHARE_READ: u32 = 0x0001;
        const FILE_SHARE_WRITE: u32 = 0x0002;
        const OPEN_ALWAYS: u32 = 4;
        const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
        const h = K32.CreateFileW(wpath.ptr, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
        if (h == INVALID_HANDLE_VALUE) return;
        defer _ = K32.CloseHandle(h);
        var done: usize = 0;
        while (done < data.len) {
            const chunk: u32 = @intCast(@min(data.len - done, 1024 * 1024));
            var written: u32 = 0;
            if (K32.WriteFile(h, data[done..].ptr, chunk, &written, null) == 0 or written == 0) break;
            done += written;
        }
    } else if (comptime builtin.os.tag == .linux) {
        const z = dupeZeroAlloc(allocator, path) catch return;
        defer allocator.free(z);
        const fd_rc = std.os.linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644);
        if (@as(isize, @bitCast(fd_rc)) < 0) return;
        const fd: i32 = @intCast(fd_rc);
        defer _ = std.os.linux.close(fd);
        var done: usize = 0;
        while (done < data.len) {
            const wrc = std.os.linux.write(fd, data[done..].ptr, data.len - done);
            if (@as(isize, @bitCast(wrc)) <= 0) break;
            done += wrc;
        }
    }
}

pub fn writeFileAtomic(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    ensureParentDirBestEffort(allocator, path);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp);

    if (comptime builtin.os.tag == .windows) {
        const HANDLE = std.os.windows.HANDLE;
        const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
        const K32 = struct {
            extern "kernel32" fn CreateFileW(
                lpFileName: [*:0]const u16,
                dwDesiredAccess: u32,
                dwShareMode: u32,
                lpSecurityAttributes: ?*anyopaque,
                dwCreationDisposition: u32,
                dwFlagsAndAttributes: u32,
                hTemplateFile: ?HANDLE,
            ) callconv(.winapi) HANDLE;
            extern "kernel32" fn WriteFile(
                hFile: HANDLE,
                lpBuffer: [*]const u8,
                nNumberOfBytesToWrite: u32,
                lpNumberOfBytesWritten: ?*u32,
                lpOverlapped: ?*anyopaque,
            ) callconv(.winapi) i32;
            extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) i32;
            extern "kernel32" fn MoveFileExW(lpExistingFileName: [*:0]const u16, lpNewFileName: [*:0]const u16, dwFlags: u32) callconv(.winapi) i32;
        };
        const wtmp = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, tmp);
        defer allocator.free(wtmp);
        const wdst = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(wdst);

        const GENERIC_WRITE: u32 = 0x40000000;
        const FILE_SHARE_READ: u32 = 0x0001;
        const CREATE_ALWAYS: u32 = 2;
        const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
        const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;

        const h = K32.CreateFileW(wtmp.ptr, GENERIC_WRITE, FILE_SHARE_READ, null, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
        if (h == INVALID_HANDLE_VALUE) return error.IoFailed;
        var ok = true;
        var done: usize = 0;
        while (done < data.len) {
            const chunk: u32 = @intCast(@min(data.len - done, 1024 * 1024));
            var written: u32 = 0;
            if (K32.WriteFile(h, data[done..].ptr, chunk, &written, null) == 0 or written == 0) {
                ok = false;
                break;
            }
            done += written;
        }
        _ = K32.CloseHandle(h);
        if (!ok) return error.IoFailed;
        if (K32.MoveFileExW(wtmp.ptr, wdst.ptr, MOVEFILE_REPLACE_EXISTING) == 0) return error.IoFailed;
    } else if (comptime builtin.os.tag == .linux) {
        const ztmp = try dupeZeroAlloc(allocator, tmp);
        defer allocator.free(ztmp);
        const zdst = try dupeZeroAlloc(allocator, path);
        defer allocator.free(zdst);
        const fd_rc = std.os.linux.open(ztmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        if (@as(isize, @bitCast(fd_rc)) < 0) return error.IoFailed;
        const fd: i32 = @intCast(fd_rc);
        var done: usize = 0;
        while (done < data.len) {
            const wrc = std.os.linux.write(fd, data[done..].ptr, data.len - done);
            if (@as(isize, @bitCast(wrc)) <= 0) {
                _ = std.os.linux.close(fd);
                return error.IoFailed;
            }
            done += wrc;
        }
        _ = std.os.linux.close(fd);
        const rrc = std.os.linux.rename(ztmp.ptr, zdst.ptr);
        if (@as(isize, @bitCast(rrc)) < 0) return error.IoFailed;
    }
}

// --- metrics.json Snapshot Serializer ---

pub const MetricsConfigSnapshot = struct {
    profile: TuningProfile = .default,
    post_sb_sync: PostSbSyncMode = .always,
    effective_vhdx_log: bool = false,
    compression: u8 = c.compress_none,
    csum_type: u16 = c.csum_type_crc32c,
    dirty_threshold_bytes: usize = 64 * 1024 * 1024,
    backpressure_bytes: usize = 192 * 1024 * 1024,
    flush_interval_ms: i64 = 5000,
    node_cache_capacity: usize = 16384,
    comp_cache_bytes: usize = 64 * 1024 * 1024,
    staged_max_ops: usize = 4096,
    staged_max_dirty_nodes: usize = 512,
    staged_max_delayed_refs: usize = 2048,
    file_info_timeout_ms: ?u32 = null,
    dir_case_cache_max_dirs: usize = 1024,
    dir_case_cache_max_entries: usize = 262_144,
    live_upgrade_active: bool = false,
    enable_streams: bool = true,
};

pub const VhdxAggregateMetrics = struct {
    devices: usize = 0,
    effective_vhdx_log: bool = false,
    write_calls: u64 = 0,
    write_bytes: u64 = 0,
    read_calls: u64 = 0,
    read_bytes: u64 = 0,
    blocks_allocated: u64 = 0,
    set_length_ns: u64 = 0,
    alloc_flush_ns: u64 = 0,
    bat_flush_ns: u64 = 0,
    bat_entries_published: u64 = 0,
    bat_batch_flushes: u64 = 0,
    sync_calls: u64 = 0,
    sync_ns: u64 = 0,
    rwlock_wait_ns: u64 = 0,
    sync_latency: LatencyHistogramSnapshot = .{},

    pub fn add(self: *VhdxAggregateMetrics, vm: *const VhdxMetrics, effective_log: bool) void {
        self.devices += 1;
        if (effective_log) self.effective_vhdx_log = true;
        self.write_calls += vm.write_calls.load(.monotonic);
        self.write_bytes += vm.write_bytes.load(.monotonic);
        self.read_calls += vm.read_calls.load(.monotonic);
        self.read_bytes += vm.read_bytes.load(.monotonic);
        self.blocks_allocated += vm.blocks_allocated.load(.monotonic);
        self.set_length_ns += vm.set_length_ns.load(.monotonic);
        self.alloc_flush_ns += vm.alloc_flush_ns.load(.monotonic);
        self.bat_flush_ns += vm.bat_flush_ns.load(.monotonic);
        self.bat_entries_published += vm.bat_entries_published.load(.monotonic);
        self.bat_batch_flushes += vm.bat_batch_flushes.load(.monotonic);
        self.sync_calls += vm.sync_calls.load(.monotonic);
        self.sync_ns += vm.sync_ns.load(.monotonic);
        self.rwlock_wait_ns += vm.rwlock_wait_ns.load(.monotonic);
        self.sync_latency = LatencyHistogramSnapshot.merge(self.sync_latency, vm.sync_latency.snapshot());
    }
};

pub const NodeCacheSnapshot = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    capacity: usize = 0,
};

pub const SnapshotInput = struct {
    generation: u64,
    last_written_sb_gen: u64 = 0,
    last_synced_sb_gen: u64 = 0,
    pending_pin_bytes: u64 = 0,
    dirty_bytes_current: u64,
    flushing_bytes_current: u64,
    btrfs_metrics: *const BtrfsMetrics,
    node_cache: NodeCacheSnapshot,
    config: MetricsConfigSnapshot,
    vhdx_open_ns_override: u64 = 0,
    vhdx: ?VhdxAggregateMetrics = null,
    winfsp: ?*const WinFspMetrics = null,
    zoned_enabled: bool = false,
    zone_size: u64 = 0,
};

fn writeHistogramJson(w: anytype, indent: []const u8, name: []const u8, h: LatencyHistogramSnapshot) !void {
    try w.print(
        "{s}\"{s}\": {{\n" ++
            "{s}  \"le_1ms\": {d},\n" ++
            "{s}  \"le_10ms\": {d},\n" ++
            "{s}  \"le_50ms\": {d},\n" ++
            "{s}  \"le_250ms\": {d},\n" ++
            "{s}  \"le_1s\": {d},\n" ++
            "{s}  \"gt_1s\": {d},\n" ++
            "{s}  \"max_us\": {d}\n" ++
            "{s}}}",
        .{
            indent, name,
            indent, h.le_1ms,
            indent, h.le_10ms,
            indent, h.le_50ms,
            indent, h.le_250ms,
            indent, h.le_1s,
            indent, h.gt_1s,
            indent, h.max_us,
            indent,
        },
    );
}

pub fn serializeMetricsSnapshotJson(allocator: std.mem.Allocator, in: SnapshotInput) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, 8192);
    errdefer out.deinit();
    const w = &out.writer;

    const m = in.btrfs_metrics;
    var ts_buf: [32]u8 = undefined;
    const ts_str = formatUtcIso8601(&ts_buf);
    const uptime_sec = @as(f64, @floatFromInt(elapsedNs(m.start_ns))) / 1_000_000_000.0;

    try w.writeAll("{\n  \"timestamp_utc\": ");
    try writeJsonEscaped(w, ts_str);
    try w.print(",\n  \"uptime_sec\": {d:.3},\n  \"generation\": {d},\n", .{ uptime_sec, in.generation });

    // config
    const cfg = in.config;
    const dirty_mb = @as(f64, @floatFromInt(cfg.dirty_threshold_bytes)) / (1024.0 * 1024.0);
    const bp_mb = @as(f64, @floatFromInt(cfg.backpressure_bytes)) / (1024.0 * 1024.0);
    const comp_mb = @as(f64, @floatFromInt(cfg.comp_cache_bytes)) / (1024.0 * 1024.0);
    try w.writeAll("  \"config\": {\n    \"profile\": ");
    try writeJsonEscaped(w, cfg.profile.name());
    try w.writeAll(",\n    \"post_sb_sync\": ");
    try writeJsonEscaped(w, cfg.post_sb_sync.name());
    try w.print(",\n    \"effective_vhdx_log\": {}", .{cfg.effective_vhdx_log});
    try w.writeAll(",\n    \"compression\": ");
    try writeJsonEscaped(w, compress.compressAlgoName(cfg.compression));
    try w.writeAll(",\n    \"csum\": ");
    try writeJsonEscaped(w, csum.csumTypeName(cfg.csum_type));
    try w.print(
        ",\n    \"dirty_mb\": {d:.2},\n    \"backpressure_mb\": {d:.2},\n    \"flush_interval_ms\": {d},\n" ++
            "    \"node_cache_capacity\": {d},\n    \"comp_cache_mb\": {d:.2},\n" ++
            "    \"staged_max_ops\": {d},\n    \"staged_max_dirty_nodes\": {d},\n    \"staged_max_delayed_refs\": {d},\n" ++
            "    \"file_info_timeout_ms\": ",
        .{
            dirty_mb,
            bp_mb,
            cfg.flush_interval_ms,
            cfg.node_cache_capacity,
            comp_mb,
            cfg.staged_max_ops,
            cfg.staged_max_dirty_nodes,
            cfg.staged_max_delayed_refs,
        },
    );
    if (cfg.file_info_timeout_ms) |fit| {
        if (fit == file_info_timeout_infinite) {
            try w.writeAll("\"infinite\"");
        } else {
            try w.print("{d}", .{fit});
        }
    } else {
        try w.writeAll("null");
    }
    try w.print(
        ",\n    \"dir_case_cache_max_dirs\": {d},\n    \"dir_case_cache_max_entries\": {d},\n" ++
            "    \"live_upgrade_active\": {},\n    \"enable_streams\": {}\n  }},\n",
        .{
            cfg.dir_case_cache_max_dirs,
            cfg.dir_case_cache_max_entries,
            cfg.live_upgrade_active,
            cfg.enable_streams,
        },
    );

    // startup
    var vhdx_open_ns = m.vhdx_open_ns.load(.monotonic);
    if (vhdx_open_ns == 0) vhdx_open_ns = in.vhdx_open_ns_override;
    try w.print(
        "  \"startup\": {{\n" ++
            "    \"vhdx_open_us\": {d},\n" ++
            "    \"chunk_tree_load_us\": {d},\n" ++
            "    \"root_tree_load_us\": {d},\n" ++
            "    \"space_alloc_init_us\": {d},\n" ++
            "    \"space_alloc_source\": ",
        .{
            nsToUs(vhdx_open_ns),
            nsToUs(m.chunk_tree_load_ns.load(.monotonic)),
            nsToUs(m.root_tree_load_ns.load(.monotonic)),
            nsToUs(m.space_alloc_init_ns.load(.monotonic)),
        },
    );
    try writeJsonEscaped(w, m.getSpaceAllocSource().name());
    try w.print(
        ",\n    \"space_alloc_nodes_read\": {d},\n    \"space_alloc_bg_count\": {d}\n  }},\n",
        .{
            m.space_alloc_nodes_read.load(.monotonic),
            m.space_alloc_bg_count.load(.monotonic),
        },
    );

    // winfsp (optional)
    if (in.winfsp) |wf| {
        try w.print(
            "  \"winfsp\": {{\n" ++
                "    \"cb_write_calls\": {d},\n" ++
                "    \"cb_write_bytes\": {d},\n" ++
                "    \"cb_write_us\": {d},\n",
            .{
                wf.write_calls.load(.monotonic),
                wf.write_bytes.load(.monotonic),
                nsToUs(wf.write_ns.load(.monotonic)),
            },
        );
        try writeHistogramJson(w, "    ", "cb_write_latency", wf.write_latency.snapshot());
        try w.print(
            ",\n" ++
                "    \"cb_read_calls\": {d},\n    \"cb_read_bytes\": {d},\n    \"cb_read_us\": {d},\n" ++
                "    \"cb_flush_calls\": {d},\n    \"cb_flush_us\": {d},\n" ++
                "    \"cb_create_calls\": {d},\n    \"cb_create_us\": {d},\n" ++
                "    \"cb_set_file_size_calls\": {d},\n    \"cb_set_file_size_us\": {d},\n" ++
                "    \"cb_open_calls\": {d},\n    \"cb_open_us\": {d},\n" ++
                "    \"cb_close_calls\": {d},\n    \"cb_close_us\": {d},\n" ++
                "    \"cb_cleanup_calls\": {d},\n    \"cb_cleanup_us\": {d},\n" ++
                "    \"cb_read_dir_calls\": {d},\n    \"cb_read_dir_us\": {d},\n" ++
                "    \"cb_get_sec_by_name_calls\": {d},\n    \"cb_get_sec_by_name_us\": {d},\n",
            .{
                wf.read_calls.load(.monotonic),
                wf.read_bytes.load(.monotonic),
                nsToUs(wf.read_ns.load(.monotonic)),
                wf.flush_calls.load(.monotonic),
                nsToUs(wf.flush_ns.load(.monotonic)),
                wf.create_calls.load(.monotonic),
                nsToUs(wf.create_ns.load(.monotonic)),
                wf.set_file_size_calls.load(.monotonic),
                nsToUs(wf.set_file_size_ns.load(.monotonic)),
                wf.open_calls.load(.monotonic),
                nsToUs(wf.open_ns.load(.monotonic)),
                wf.close_calls.load(.monotonic),
                nsToUs(wf.close_ns.load(.monotonic)),
                wf.cleanup_calls.load(.monotonic),
                nsToUs(wf.cleanup_ns.load(.monotonic)),
                wf.read_dir_calls.load(.monotonic),
                nsToUs(wf.read_dir_ns.load(.monotonic)),
                wf.get_sec_by_name_calls.load(.monotonic),
                nsToUs(wf.get_sec_by_name_ns.load(.monotonic)),
            },
        );
        try w.print(
            "    \"cb_get_file_info_calls\": {d},\n    \"cb_get_file_info_us\": {d},\n" ++
                "    \"cb_get_security_calls\": {d},\n    \"cb_get_security_us\": {d},\n" ++
                "    \"cb_set_basic_info_calls\": {d},\n    \"cb_set_basic_info_us\": {d},\n" ++
                "    \"cb_rename_calls\": {d},\n    \"cb_rename_us\": {d},\n" ++
                "    \"cb_can_delete_or_set_delete_calls\": {d},\n    \"cb_can_delete_or_set_delete_us\": {d},\n" ++
                "    \"open_handles_current\": {d},\n    \"open_handles_peak\": {d},\n" ++
                "    \"case_cache_hits\": {d},\n    \"case_cache_misses\": {d},\n" ++
                "    \"case_cache_dir_scans\": {d},\n    \"case_cache_entries\": {d},\n" ++
                "    \"write_size_buckets\": {{\n" ++
                "      \"le_4k\": {d},\n      \"le_64k\": {d},\n      \"le_256k\": {d},\n      \"le_1m\": {d},\n      \"gt_1m\": {d}\n" ++
                "    }}\n  }},\n",
            .{
                wf.get_file_info_calls.load(.monotonic),
                nsToUs(wf.get_file_info_ns.load(.monotonic)),
                wf.get_security_calls.load(.monotonic),
                nsToUs(wf.get_security_ns.load(.monotonic)),
                wf.set_basic_info_calls.load(.monotonic),
                nsToUs(wf.set_basic_info_ns.load(.monotonic)),
                wf.rename_calls.load(.monotonic),
                nsToUs(wf.rename_ns.load(.monotonic)),
                wf.can_delete_or_set_delete_calls.load(.monotonic),
                nsToUs(wf.can_delete_or_set_delete_ns.load(.monotonic)),
                wf.open_handles_current.load(.monotonic),
                wf.open_handles_peak.load(.monotonic),
                wf.case_cache_hits.load(.monotonic),
                wf.case_cache_misses.load(.monotonic),
                wf.case_cache_dir_scans.load(.monotonic),
                wf.case_cache_entries.load(.monotonic),
                wf.write_bucket_le_4k.load(.monotonic),
                wf.write_bucket_le_64k.load(.monotonic),
                wf.write_bucket_le_256k.load(.monotonic),
                wf.write_bucket_le_1m.load(.monotonic),
                wf.write_bucket_gt_1m.load(.monotonic),
            },
        );
    }

    // writeback
    try w.print(
        "  \"writeback\": {{\n" ++
            "    \"commits_total\": {d},\n" ++
            "    \"batch_bytes_total\": {d},\n" ++
            "    \"batch_files_total\": {d},\n" ++
            "    \"dirty_bytes_current\": {d},\n" ++
            "    \"flushing_bytes_current\": {d},\n" ++
            "    \"wb_lock_wait_us\": {d},\n" ++
            "    \"flushing_wait_us\": {d},\n" ++
            "    \"triggers\": {{\n" ++
            "      \"threshold\": {d},\n      \"backpressure\": {d},\n      \"timer\": {d},\n" ++
            "      \"winfsp_flush\": {d},\n      \"explicit_flush\": {d},\n      \"staged_meta\": {d},\n      \"unmount\": {d}\n" ++
            "    }}\n  }},\n",
        .{
            m.commits_total.load(.monotonic),
            m.batch_bytes_total.load(.monotonic),
            m.batch_files_total.load(.monotonic),
            in.dirty_bytes_current,
            in.flushing_bytes_current,
            nsToUs(m.wb_lock_wait_ns.load(.monotonic)),
            nsToUs(m.flushing_wait_ns.load(.monotonic)),
            m.trigger_threshold.load(.monotonic),
            m.trigger_backpressure.load(.monotonic),
            m.trigger_timer.load(.monotonic),
            m.trigger_winfsp_flush.load(.monotonic),
            m.trigger_explicit_flush.load(.monotonic),
            m.trigger_staged_meta.load(.monotonic),
            m.trigger_unmount.load(.monotonic),
        },
    );

    // commit
    try w.print(
        "  \"commit\": {{\n" ++
            "    \"list_extents_us\": {d},\n    \"list_extents_calls\": {d},\n    \"list_extents_items_scanned\": {d},\n    \"append_fast_path_hits\": {d},\n" ++
            "    \"compress_us\": {d},\n    \"compress_attempts\": {d},\n    \"compress_hits\": {d},\n    \"compress_inline_hits\": {d},\n    \"compress_misses\": {d},\n" ++
            "    \"compress_heuristic_skips\": {d},\n    \"compress_in_bytes\": {d},\n    \"compress_out_bytes\": {d},\n" ++
            "    \"csum_us\": {d},\n    \"csum_bytes\": {d},\n" ++
            "    \"data_write_us\": {d},\n    \"data_write_calls\": {d},\n    \"data_write_bytes\": {d},\n" ++
            "    \"btree_converge_us\": {d},\n    \"btree_dirty_nodes_total\": {d},\n    \"btree_delayed_refs_total\": {d},\n    \"btree_csum_items_total\": {d},\n" ++
            "    \"tree_write_us\": {d},\n    \"pre_sb_sync_us\": {d},\n    \"sb_write_us\": {d},\n    \"post_sb_sync_us\": {d},\n" ++
            "    \"post_sb_sync_skipped\": {d},\n    \"last_written_sb_gen\": {d},\n    \"last_synced_sb_gen\": {d},\n    \"pending_pin_bytes\": {d},\n",
        .{
            nsToUs(m.list_extents_ns.load(.monotonic)),
            m.list_extents_calls.load(.monotonic),
            m.list_extents_items_scanned.load(.monotonic),
            m.append_fast_path_hits.load(.monotonic),
            nsToUs(m.compress_ns.load(.monotonic)),
            m.compress_attempts.load(.monotonic),
            m.compress_hits.load(.monotonic),
            m.compress_inline_hits.load(.monotonic),
            m.compress_misses.load(.monotonic),
            m.compress_heuristic_skips.load(.monotonic),
            m.compress_in_bytes.load(.monotonic),
            m.compress_out_bytes.load(.monotonic),
            nsToUs(m.csum_ns.load(.monotonic)),
            m.csum_bytes.load(.monotonic),
            nsToUs(m.data_write_ns.load(.monotonic)),
            m.data_write_calls.load(.monotonic),
            m.data_write_bytes.load(.monotonic),
            nsToUs(m.btree_converge_ns.load(.monotonic)),
            m.btree_dirty_nodes_total.load(.monotonic),
            m.btree_delayed_refs_total.load(.monotonic),
            m.btree_csum_items_total.load(.monotonic),
            nsToUs(m.tree_write_ns.load(.monotonic)),
            nsToUs(m.pre_sb_sync_ns.load(.monotonic)),
            nsToUs(m.sb_write_ns.load(.monotonic)),
            nsToUs(m.post_sb_sync_ns.load(.monotonic)),
            m.post_sb_sync_skipped.load(.monotonic),
            in.last_written_sb_gen,
            in.last_synced_sb_gen,
            in.pending_pin_bytes,
        },
    );
    try writeHistogramJson(w, "    ", "commit_total_latency", m.commit_total_latency.snapshot());
    try w.writeAll(",\n");
    try writeHistogramJson(w, "    ", "pre_sb_sync_latency", m.pre_sb_sync_latency.snapshot());
    try w.writeAll("\n  },\n");

    // read
    try w.print(
        "  \"read\": {{\n" ++
            "    \"read_csum_lookup_us\": {d},\n" ++
            "    \"read_dev_io_us\": {d},\n" ++
            "    \"read_verify_us\": {d}\n" ++
            "  }},\n",
        .{
            nsToUs(m.read_csum_lookup_ns.load(.monotonic)),
            nsToUs(m.read_dev_io_ns.load(.monotonic)),
            nsToUs(m.read_verify_ns.load(.monotonic)),
        },
    );

    // maintenance
    try w.print(
        "  \"maintenance\": {{\n" ++
            "    \"scrub_runs\": {d},\n" ++
            "    \"scrub_repaired\": {d},\n" ++
            "    \"scrub_errors\": {d},\n" ++
            "    \"scrub_duration_us\": {d},\n" ++
            "    \"balance_runs\": {d},\n" ++
            "    \"balance_chunks_relocated\": {d},\n" ++
            "    \"balance_extents_moved\": {d},\n" ++
            "    \"balance_duration_us\": {d},\n" ++
            "    \"discard_runs\": {d},\n" ++
            "    \"discard_ranges\": {d},\n" ++
            "    \"discard_bytes\": {d},\n" ++
            "    \"discard_duration_us\": {d},\n" ++
            "    \"cancelled_total\": {d},\n" ++
            "    \"failed_total\": {d},\n" ++
            "    \"busy_rejected_total\": {d},\n" ++
            "    \"ioctl_calls\": {d},\n" ++
            "    \"ioctl_denied\": {d}\n" ++
            "  }},\n",
        .{
            m.maint_scrub_runs.load(.monotonic),
            m.maint_scrub_repaired.load(.monotonic),
            m.maint_scrub_errors.load(.monotonic),
            nsToUs(m.maint_scrub_duration_ns.load(.monotonic)),
            m.maint_balance_runs.load(.monotonic),
            m.maint_balance_chunks_relocated.load(.monotonic),
            m.maint_balance_extents_moved.load(.monotonic),
            nsToUs(m.maint_balance_duration_ns.load(.monotonic)),
            m.maint_discard_runs.load(.monotonic),
            m.maint_discard_ranges.load(.monotonic),
            m.maint_discard_bytes.load(.monotonic),
            nsToUs(m.maint_discard_duration_ns.load(.monotonic)),
            m.maint_cancelled_total.load(.monotonic),
            m.maint_failed_total.load(.monotonic),
            m.maint_busy_rejected_total.load(.monotonic),
            m.maint_ioctl_calls.load(.monotonic),
            m.maint_ioctl_denied.load(.monotonic),
        },
    );

    // raid56
    try w.print(
        "  \"raid56\": {{\n" ++
            "    \"full_stripe_writes\": {d},\n" ++
            "    \"rmw_writes\": {d},\n" ++
            "    \"read_rebuilds\": {d},\n" ++
            "    \"scrub_parity_errors\": {d},\n" ++
            "    \"scrub_parity_repaired\": {d}\n" ++
            "  }},\n",
        .{
            m.raid56_full_stripe_writes.load(.monotonic),
            m.raid56_rmw_writes.load(.monotonic),
            m.raid56_read_rebuilds.load(.monotonic),
            m.raid56_scrub_parity_errors.load(.monotonic),
            m.raid56_scrub_parity_repaired.load(.monotonic),
        },
    );

    // zoned
    try w.print(
        "  \"zoned\": {{\n" ++
            "    \"enabled\": {},\n" ++
            "    \"zone_size\": {d},\n" ++
            "    \"zoned_resets\": {d},\n" ++
            "    \"zoned_sb_log_writes\": {d},\n" ++
            "    \"zoned_active_zones\": {d},\n" ++
            "    \"zoned_wp_errors\": {d}\n" ++
            "  }},\n",
        .{
            in.zoned_enabled,
            in.zone_size,
            m.zoned_resets.load(.monotonic),
            m.zoned_sb_log_writes.load(.monotonic),
            m.zoned_active_zones.load(.monotonic),
            m.zoned_wp_errors.load(.monotonic),
        },
    );

    // vhdx (optional)
    if (in.vhdx) |vx| {
        if (vx.devices > 0) {
            try w.print(
                "  \"vhdx\": {{\n" ++
                    "    \"devices\": {d},\n" ++
                    "    \"effective_vhdx_log\": {},\n" ++
                    "    \"write_calls\": {d},\n    \"write_bytes\": {d},\n" ++
                    "    \"read_calls\": {d},\n    \"read_bytes\": {d},\n" ++
                    "    \"blocks_allocated\": {d},\n" ++
                    "    \"set_length_us\": {d},\n    \"alloc_flush_us\": {d},\n    \"bat_flush_us\": {d},\n" ++
                    "    \"bat_entries_published\": {d},\n    \"bat_batch_flushes\": {d},\n" ++
                    "    \"sync_calls\": {d},\n    \"sync_us\": {d},\n    \"rwlock_wait_us\": {d},\n",
                .{
                    vx.devices,
                    vx.effective_vhdx_log,
                    vx.write_calls,
                    vx.write_bytes,
                    vx.read_calls,
                    vx.read_bytes,
                    vx.blocks_allocated,
                    nsToUs(vx.set_length_ns),
                    nsToUs(vx.alloc_flush_ns),
                    nsToUs(vx.bat_flush_ns),
                    vx.bat_entries_published,
                    vx.bat_batch_flushes,
                    vx.sync_calls,
                    nsToUs(vx.sync_ns),
                    nsToUs(vx.rwlock_wait_ns),
                },
            );
            try writeHistogramJson(w, "    ", "sync_latency", vx.sync_latency);
            try w.writeAll("\n  },\n");
        }
    }

    // node_cache
    try w.print(
        "  \"node_cache\": {{\n    \"hits\": {d},\n    \"misses\": {d},\n    \"evictions\": {d},\n    \"capacity\": {d}\n  }},\n",
        .{ in.node_cache.hits, in.node_cache.misses, in.node_cache.evictions, in.node_cache.capacity },
    );

    // memory (Zig zero-GC native working set / private commit metrics)
    const mem = queryProcessMemory();
    try w.print(
        "  \"memory\": {{\n    \"working_set_bytes\": {d},\n    \"peak_working_set_bytes\": {d},\n    \"private_bytes\": {d},\n    \"pagefile_bytes\": {d}\n  }}\n}}\n",
        .{ mem.working_set_bytes, mem.peak_working_set_bytes, mem.private_bytes, mem.pagefile_bytes },
    );

    return out.toOwnedSlice();
}

test "TuningProfile precedence: explicit > profile > default" {
    const def_t = resolveTuning(.{});
    try std.testing.expectEqual(TuningProfile.default, def_t.profile);
    try std.testing.expectEqual(@as(usize, 64 * 1024 * 1024), def_t.dirty_threshold_bytes);
    try std.testing.expectEqual(@as(usize, 192 * 1024 * 1024), def_t.dirty_backpressure_bytes);
    try std.testing.expectEqual(@as(usize, 16384), def_t.node_cache_entries);
    try std.testing.expectEqual(@as(usize, 64 * 1024 * 1024), def_t.comp_cache_bytes);

    const hdd_t = resolveTuning(.{ .profile = .hdd });
    try std.testing.expectEqual(@as(usize, 128 * 1024 * 1024), hdd_t.dirty_threshold_bytes);
    try std.testing.expectEqual(@as(usize, 384 * 1024 * 1024), hdd_t.dirty_backpressure_bytes);
    try std.testing.expectEqual(@as(u64, 15000), hdd_t.flush_interval_ms);
    try std.testing.expectEqual(@as(usize, 32768), hdd_t.node_cache_entries);

    const low_t = resolveTuning(.{ .profile = .low_mem });
    try std.testing.expectEqual(@as(?u32, 5000), low_t.file_info_timeout_ms);
    try std.testing.expectEqual(@as(usize, 4096), low_t.node_cache_entries);

    // Explicit overrides win over profile
    const ov_t = resolveTuning(.{
        .profile = .hdd,
        .dirty_mb = 200,
        .node_cache_nodes = 8192,
        .file_info_timeout_ms = file_info_timeout_infinite,
    });
    try std.testing.expectEqual(@as(usize, 200 * 1024 * 1024), ov_t.dirty_threshold_bytes);
    try std.testing.expectEqual(@as(usize, 600 * 1024 * 1024), ov_t.dirty_backpressure_bytes); // auto 3x dirty_mb
    try std.testing.expectEqual(@as(usize, 8192), ov_t.node_cache_entries);
    try std.testing.expectEqual(@as(?u32, file_info_timeout_infinite), ov_t.file_info_timeout_ms);
    try std.testing.expectEqual(@as(u64, 15000), ov_t.flush_interval_ms); // inherited from hdd
}

test "LatencyHistogram buckets and CAS max tracking" {
    var h: LatencyHistogram = .{};
    h.recordNs(500_000); // 0.5ms -> le_1ms
    h.recordNs(5_000_000); // 5ms -> le_10ms
    h.recordNs(40_000_000); // 40ms -> le_50ms
    h.recordNs(200_000_000); // 200ms -> le_250ms
    h.recordNs(900_000_000); // 900ms -> le_1s
    h.recordNs(1_500_000_000); // 1.5s -> gt_1s
    const s = h.snapshot();
    try std.testing.expectEqual(@as(u64, 1), s.le_1ms);
    try std.testing.expectEqual(@as(u64, 1), s.le_10ms);
    try std.testing.expectEqual(@as(u64, 1), s.le_50ms);
    try std.testing.expectEqual(@as(u64, 1), s.le_250ms);
    try std.testing.expectEqual(@as(u64, 1), s.le_1s);
    try std.testing.expectEqual(@as(u64, 1), s.gt_1s);
    try std.testing.expectEqual(@as(u64, 1_500_000), s.max_us);
}
