const std = @import("std");
const ondisk = @import("ondisk.zig");

pub const FileKey = struct {
    subvol_id: u64,
    ino: u64,
};

/// Maximum contiguous run size before splitting into a new run (matches 8 MiB extent target).
pub const max_run_bytes: usize = 8 * 1024 * 1024;
/// Medium warm-page tier (1 MiB) for sub-8 MiB sequential buffers.
pub const medium_run_bytes: usize = 1024 * 1024;
/// Minimum write size for immediate warm-tier allocation on a fresh run (1 MiB prevents sparse 64 KiB amplification).
pub const direct_large_write_bytes: usize = 1024 * 1024;
/// Sequential growth watermark where an actively appended run promotes to a warm buffer.
pub const seq_promote_medium_bytes: usize = 256 * 1024;
/// Small-file initial buffer allocation (4 KiB, growing dynamically on demand).
pub const initial_run_capacity: usize = 4096;

/// Bounded warm-page buffer pool for large writeback DirtyRuns.
/// Eliminates repeated 8 MiB VirtualAlloc/VirtualFree zero-page fault storms & TLB shootdowns across flush batches.
/// Protected by `FS.wb_lock`; deterministically freed in `deinit()` (zero GPA leaks).
pub const WritebackBufPool = struct {
    pub const max_large_slots: usize = 24; // up to 192 MiB warm 8 MiB buffers
    pub const max_medium_slots: usize = 16; // up to 16 MiB warm 1 MiB buffers

    large: [max_large_slots]?[]u8 = @splat(null),
    large_len: usize = 0,
    max_large: usize = max_large_slots,

    medium: [max_medium_slots]?[]u8 = @splat(null),
    medium_len: usize = 0,
    max_medium: usize = max_medium_slots,

    hits: usize = 0,
    misses: usize = 0,
    recycled: usize = 0,

    pub fn initForBackpressure(backpressure_bytes: usize) WritebackBufPool {
        const cap_large = @min(max_large_slots, @max(@as(usize, 4), backpressure_bytes / max_run_bytes));
        const cap_medium = @min(max_medium_slots, @max(@as(usize, 4), backpressure_bytes / (4 * medium_run_bytes)));
        return .{
            .max_large = cap_large,
            .max_medium = cap_medium,
        };
    }

    pub fn deinit(self: *WritebackBufPool, allocator: std.mem.Allocator) void {
        for (0..self.large_len) |i| {
            if (self.large[i]) |buf| {
                allocator.free(buf);
                self.large[i] = null;
            }
        }
        self.large_len = 0;
        for (0..self.medium_len) |i| {
            if (self.medium[i]) |buf| {
                allocator.free(buf);
                self.medium[i] = null;
            }
        }
        self.medium_len = 0;
    }

    pub fn acquireExact(self: *WritebackBufPool, allocator: std.mem.Allocator, cap: usize) std.mem.Allocator.Error!std.ArrayList(u8) {
        if (cap == max_run_bytes) {
            if (self.large_len > 0) {
                self.large_len -= 1;
                const buf = self.large[self.large_len].?;
                self.large[self.large_len] = null;
                self.hits += 1;
                return std.ArrayList(u8).initBuffer(buf);
            }
            self.misses += 1;
            const buf = try allocator.alloc(u8, max_run_bytes);
            return std.ArrayList(u8).initBuffer(buf);
        }
        if (cap == medium_run_bytes) {
            if (self.medium_len > 0) {
                self.medium_len -= 1;
                const buf = self.medium[self.medium_len].?;
                self.medium[self.medium_len] = null;
                self.hits += 1;
                return std.ArrayList(u8).initBuffer(buf);
            }
            self.misses += 1;
            const buf = try allocator.alloc(u8, medium_run_bytes);
            return std.ArrayList(u8).initBuffer(buf);
        }
        var list: std.ArrayList(u8) = .empty;
        try list.ensureTotalCapacityPrecise(allocator, cap);
        return list;
    }

    /// Returns a buffer owned by `list` to the pool if its exact allocation matches a warm tier and space remains;
    /// otherwise frees it immediately. Always resets `list.* = .empty`.
    pub fn releaseList(self: *WritebackBufPool, allocator: std.mem.Allocator, list: *std.ArrayList(u8)) void {
        const alloc_slice = list.allocatedSlice();
        if (alloc_slice.len == max_run_bytes and self.large_len < self.max_large) {
            self.large[self.large_len] = alloc_slice;
            self.large_len += 1;
            self.recycled += 1;
            list.* = .empty;
            return;
        }
        if (alloc_slice.len == medium_run_bytes and self.medium_len < self.max_medium) {
            self.medium[self.medium_len] = alloc_slice;
            self.medium_len += 1;
            self.recycled += 1;
            list.* = .empty;
            return;
        }
        list.deinit(allocator);
    }
};

pub const DirtyRun = struct {
    offset: u64,
    data: std.ArrayList(u8) = .empty,

    pub inline fn end(self: *const DirtyRun) u64 {
        return self.offset + self.data.items.len;
    }

    pub fn deinit(self: *DirtyRun, allocator: std.mem.Allocator) void {
        self.data.deinit(allocator);
    }

    pub fn deinitWithPool(self: *DirtyRun, allocator: std.mem.Allocator, pool_opt: ?*WritebackBufPool) void {
        if (pool_opt) |pool| {
            pool.releaseList(allocator, &self.data);
        } else {
            self.data.deinit(allocator);
        }
    }
};

/// Per-file writeback buffer supporting coalesced sequential writes, random in-place overwrites,
/// sparse writes, truncates (shrink + regrow), metadata updates, exact read-your-own-writes,
/// and double-buffered rollback merging.
pub const DirtyFile = struct {
    subvol_id: u64,
    ino: u64,
    committed_size: u64,
    min_disk_size: u64,
    virtual_size: u64,
    size_dirty: bool = false,
    /// Snapshot of base committed inode metadata (enables hot writeAt without acquiring fs.lock!).
    base_inode: ondisk.InodeItem = .{},
    has_base_inode: bool = false,

    atime: ?ondisk.Timespec = null,
    mtime: ?ondisk.Timespec = null,
    ctime: ?ondisk.Timespec = null,
    /// True when `ctime` was explicitly requested via `setBasicByIno` / `setTimes` (must be preserved even if older
    /// than current live inode ctime); false when set automatically by data writes/truncates.
    ctime_explicit: bool = false,
    perm: ?u32 = null, // POSIX permission bits 0o7777

    runs: std.ArrayList(DirtyRun) = .empty,
    buffered_bytes: usize = 0,
    first_dirty_tick_ms: u64 = 0,

    pub fn init(subvol_id: u64, ino: u64, committed_size: u64, tick_ms: u64) DirtyFile {
        return .{
            .subvol_id = subvol_id,
            .ino = ino,
            .committed_size = committed_size,
            .min_disk_size = committed_size,
            .virtual_size = committed_size,
            .first_dirty_tick_ms = tick_ms,
        };
    }

    pub fn initWithInode(subvol_id: u64, ino: u64, base_inode: ondisk.InodeItem, tick_ms: u64) DirtyFile {
        return .{
            .subvol_id = subvol_id,
            .ino = ino,
            .committed_size = base_inode.size,
            .min_disk_size = base_inode.size,
            .virtual_size = base_inode.size,
            .base_inode = base_inode,
            .has_base_inode = true,
            .first_dirty_tick_ms = tick_ms,
        };
    }

    /// Initializes a fresh dirty state layered on top of an in-flight flushing batch for the same inode.
    pub fn initLayeredAfterFlushing(flushing: *const DirtyFile, tick_ms: u64) DirtyFile {
        var base = flushing.base_inode;
        base.size = flushing.virtual_size;
        if (flushing.atime) |at| base.atime = at;
        if (flushing.mtime) |mt| base.mtime = mt;
        if (flushing.ctime) |ct| base.ctime = ct;
        if (flushing.perm) |p| base.mode = (base.mode & 0o170000) | (p & 0o7777);
        return .{
            .subvol_id = flushing.subvol_id,
            .ino = flushing.ino,
            .committed_size = flushing.virtual_size,
            .min_disk_size = flushing.virtual_size,
            .virtual_size = flushing.virtual_size,
            .base_inode = base,
            .has_base_inode = flushing.has_base_inode,
            .first_dirty_tick_ms = tick_ms,
        };
    }

    pub fn deinit(self: *DirtyFile, allocator: std.mem.Allocator) void {
        self.deinitWithPool(allocator, null);
    }

    pub fn deinitWithPool(self: *DirtyFile, allocator: std.mem.Allocator, pool_opt: ?*WritebackBufPool) void {
        for (self.runs.items) |*r| r.deinitWithPool(allocator, pool_opt);
        self.runs.deinit(allocator);
        self.buffered_bytes = 0;
    }

    /// Returns true if this DirtyFile is a pre-seeded clean cache entry with no buffered data,
    /// no truncate, and no metadata updates (so flushes can skip it with zero B-tree work).
    pub inline fn isPristine(self: *const DirtyFile) bool {
        return self.runs.items.len == 0 and
            !self.size_dirty and
            self.min_disk_size == self.committed_size and
            self.atime == null and
            self.mtime == null and
            self.ctime == null and
            self.perm == null;
    }

    inline fn initialAllocCapacity(write_len: usize) usize {
        if (write_len >= initial_run_capacity) return write_len;
        if (write_len <= 256) return 256;
        if (write_len <= 1024) return 1024;
        return initial_run_capacity;
    }

    /// Non-destructively constructs a new combined DirtyFile representing `older` (failed flushing batch)
    /// overlaid with `self` (newer writes). Neither `self` nor `older` is mutated if allocation fails,
    /// guaranteeing zero data loss under OOM!
    pub fn buildMergedOlderUnderSelf(self: *const DirtyFile, allocator: std.mem.Allocator, older: *const DirtyFile) std.mem.Allocator.Error!DirtyFile {
        var combined: DirtyFile = .{
            .subvol_id = older.subvol_id,
            .ino = older.ino,
            .committed_size = older.committed_size,
            .min_disk_size = older.min_disk_size,
            .virtual_size = older.virtual_size,
            .size_dirty = older.size_dirty,
            .base_inode = older.base_inode,
            .has_base_inode = older.has_base_inode,
            .atime = older.atime,
            .mtime = older.mtime,
            .ctime = older.ctime,
            .ctime_explicit = older.ctime_explicit,
            .perm = older.perm,
            .first_dirty_tick_ms = @min(older.first_dirty_tick_ms, self.first_dirty_tick_ms),
        };
        errdefer combined.deinit(allocator);

        try combined.runs.ensureTotalCapacity(allocator, older.runs.items.len);
        for (older.runs.items) |r| {
            var nr: DirtyRun = .{ .offset = r.offset };
            errdefer nr.deinit(allocator);
            try nr.data.appendSlice(allocator, r.data.items);
            combined.runs.appendAssumeCapacity(nr);
            combined.buffered_bytes += r.data.items.len;
        }

        const ts = self.mtime orelse self.ctime orelse ondisk.Timespec{};
        if (self.min_disk_size < combined.virtual_size) {
            _ = combined.truncate(allocator, self.min_disk_size, ts);
        }
        for (self.runs.items) |r| {
            if (r.data.items.len > 0) {
                _ = try combined.write(allocator, r.offset, r.data.items, ts);
            }
        }
        if (self.size_dirty or combined.virtual_size != self.virtual_size) {
            _ = combined.truncate(allocator, self.virtual_size, ts);
        }
        combined.size_dirty = combined.size_dirty or self.size_dirty;
        if (self.atime) |at| combined.atime = at;
        if (self.mtime) |mt| combined.mtime = mt;
        if (self.ctime) |ct| {
            combined.ctime = ct;
            combined.ctime_explicit = self.ctime_explicit;
        }
        if (self.perm) |p| combined.perm = p;
        return combined;
    }

    /// Rollback merge: replays `self` (newer writes) on top of `older` (failed flushing batch),
    /// replacing `self` with the combined state (`newer` wins on overlapping bytes, truncates, and metadata).
    /// Non-destructive on OOM: only consumes `older` and replaces `self` after full construction succeeds.
    /// Returns net delta in buffered_bytes of `self`.
    pub fn mergeOlderUnderSelf(self: *DirtyFile, allocator: std.mem.Allocator, older: *DirtyFile) std.mem.Allocator.Error!isize {
        const old_self_bytes = self.buffered_bytes;
        const combined = try self.buildMergedOlderUnderSelf(allocator, older);

        older.deinit(allocator);
        older.* = DirtyFile.init(combined.subvol_id, combined.ino, combined.committed_size, combined.first_dirty_tick_ms);

        for (self.runs.items) |*r| r.deinit(allocator);
        self.runs.deinit(allocator);
        self.* = combined;
        return @as(isize, @intCast(self.buffered_bytes)) - @as(isize, @intCast(old_self_bytes));
    }

    /// Buffers `data` at `[off, off + data.len)` and returns the net delta in buffered bytes.
    pub fn write(self: *DirtyFile, allocator: std.mem.Allocator, off: u64, data: []const u8, now: ondisk.Timespec) std.mem.Allocator.Error!isize {
        return self.writeWithPool(allocator, null, off, data, now);
    }

    /// Buffers `data` at `[off, off + data.len)` using optional warm-page `pool_opt` for sustained sequential
    /// runs (promoting to 1 MiB / 8 MiB warm buffers to eliminate realloc & VirtualAlloc page faults),
    /// while keeping small files and disjoint sparse 64 KiB writes proportional to their payload size.
    pub fn writeWithPool(
        self: *DirtyFile,
        allocator: std.mem.Allocator,
        pool_opt: ?*WritebackBufPool,
        off: u64,
        data: []const u8,
        now: ondisk.Timespec,
    ) std.mem.Allocator.Error!isize {
        if (data.len == 0) return 0;
        const old_bytes = self.buffered_bytes;
        const write_end = off + data.len;

        // Fast path 1: sequential append or disjoint write at/after end of last run.
        if (self.runs.items.len == 0) {
            var run: DirtyRun = .{ .offset = off };
            errdefer run.deinitWithPool(allocator, pool_opt);
            if (pool_opt) |pool| {
                if (data.len >= direct_large_write_bytes and data.len <= max_run_bytes) {
                    const target_cap = if (data.len > medium_run_bytes or pool.max_large > 6 or pool.large_len > 0)
                        max_run_bytes
                    else
                        medium_run_bytes;
                    run.data = try pool.acquireExact(allocator, target_cap);
                } else {
                    try run.data.ensureTotalCapacity(allocator, initialAllocCapacity(data.len));
                }
            } else {
                try run.data.ensureTotalCapacity(allocator, initialAllocCapacity(data.len));
            }
            run.data.appendSliceAssumeCapacity(data);
            try self.runs.append(allocator, run);
            self.buffered_bytes += data.len;
        } else {
            const last = &self.runs.items[self.runs.items.len - 1];
            if (off == last.end() and last.data.items.len + data.len <= max_run_bytes) {
                const need = last.data.items.len + data.len;
                if (need <= last.data.capacity) {
                    last.data.appendSliceAssumeCapacity(data);
                } else if (pool_opt != null and need >= seq_promote_medium_bytes) {
                    const pool = pool_opt.?;
                    const target_cap: usize = if (need > medium_run_bytes)
                        max_run_bytes
                    else if (pool.large_len > 0)
                        max_run_bytes
                    else
                        medium_run_bytes;
                    var grown = try pool.acquireExact(allocator, target_cap);
                    errdefer pool.releaseList(allocator, &grown);
                    grown.appendSliceAssumeCapacity(last.data.items);
                    grown.appendSliceAssumeCapacity(data);
                    pool.releaseList(allocator, &last.data);
                    last.data = grown;
                } else {
                    try last.data.appendSlice(allocator, data);
                }
                self.buffered_bytes += data.len;
            } else if (off >= last.end()) {
                var run: DirtyRun = .{ .offset = off };
                errdefer run.deinitWithPool(allocator, pool_opt);
                const contiguous_stream = (off == last.end() and last.data.items.len >= medium_run_bytes);
                if (pool_opt) |pool| {
                    if (data.len <= max_run_bytes and (contiguous_stream or data.len >= direct_large_write_bytes)) {
                        const target_cap = if (contiguous_stream or data.len > medium_run_bytes or pool.max_large > 6 or pool.large_len > 0)
                            max_run_bytes
                        else
                            medium_run_bytes;
                        run.data = try pool.acquireExact(allocator, target_cap);
                    } else {
                        try run.data.ensureTotalCapacity(allocator, initialAllocCapacity(data.len));
                    }
                } else {
                    try run.data.ensureTotalCapacity(allocator, initialAllocCapacity(data.len));
                }
                run.data.appendSliceAssumeCapacity(data);
                try self.runs.append(allocator, run);
                self.buffered_bytes += data.len;
            } else {
                try self.writeGeneral(allocator, off, data);
            }
        }

        if (write_end > self.virtual_size) {
            self.virtual_size = write_end;
            self.size_dirty = true;
        }
        self.mtime = now;
        self.ctime = now;
        self.ctime_explicit = false;
        return @as(isize, @intCast(self.buffered_bytes)) - @as(isize, @intCast(old_bytes));
    }

    fn writeGeneral(self: *DirtyFile, allocator: std.mem.Allocator, off: u64, data: []const u8) std.mem.Allocator.Error!void {
        const write_end = off + data.len;

        // Binary search: first run with run.end() >= off (adjacent or overlapping).
        var lo: usize = 0;
        var hi: usize = self.runs.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.runs.items[mid].end() < off) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        const first = lo;

        // Find end of runs that touch or overlap [off, write_end].
        var last = first;
        while (last < self.runs.items.len and self.runs.items[last].offset <= write_end) : (last += 1) {}

        // Disjoint insertion before `first`.
        if (first == last) {
            var run: DirtyRun = .{ .offset = off };
            errdefer run.deinit(allocator);
            try run.data.appendSlice(allocator, data);
            try self.runs.insert(allocator, first, run);
            self.buffered_bytes += data.len;
            return;
        }

        // Fast in-place overwrite inside a single existing run (zero allocation!).
        if (last == first + 1) {
            const r = &self.runs.items[first];
            if (off >= r.offset and write_end <= r.end()) {
                const rel: usize = @intCast(off - r.offset);
                @memcpy(r.data.items[rel .. rel + data.len], data);
                return;
            }
            if (off >= r.offset and write_end - r.offset <= max_run_bytes) {
                const new_len: usize = @intCast(write_end - r.offset);
                const extra = new_len - r.data.items.len;
                try r.data.resize(allocator, new_len);
                const rel: usize = @intCast(off - r.offset);
                @memcpy(r.data.items[rel .. rel + data.len], data);
                self.buffered_bytes += extra;
                return;
            }
        }

        // Merge [first..last) with [off, write_end). Every byte in [merged_start, merged_end)
        // is covered by either an existing run in [first..last) or the new write (connected union).
        const merged_start = @min(off, self.runs.items[first].offset);
        const merged_end = @max(write_end, self.runs.items[last - 1].end());
        const merged_len: usize = @intCast(merged_end - merged_start);

        var merged_data: std.ArrayList(u8) = .empty;
        errdefer merged_data.deinit(allocator);
        try merged_data.resize(allocator, merged_len);

        var old_span_bytes: usize = 0;
        for (self.runs.items[first..last]) |r| {
            const dst_off: usize = @intCast(r.offset - merged_start);
            @memcpy(merged_data.items[dst_off .. dst_off + r.data.items.len], r.data.items);
            old_span_bytes += r.data.items.len;
        }
        const new_rel: usize = @intCast(off - merged_start);
        @memcpy(merged_data.items[new_rel .. new_rel + data.len], data);

        // Replace runs[first..last) with the merged run.
        for (self.runs.items[first..last]) |*r| r.deinit(allocator);
        self.runs.items[first] = .{ .offset = merged_start, .data = merged_data };
        const remove_count = last - first - 1;
        if (remove_count > 0) {
            const tail_start = first + 1 + remove_count;
            const tail_len = self.runs.items.len - tail_start;
            if (tail_len > 0) {
                std.mem.copyForwards(DirtyRun, self.runs.items[first + 1 .. first + 1 + tail_len], self.runs.items[tail_start..]);
            }
            self.runs.shrinkRetainingCapacity(self.runs.items.len - remove_count);
        }

        self.buffered_bytes = self.buffered_bytes - old_span_bytes + merged_len;
    }

    /// Applies truncate to `new_size` in memory and returns net delta in buffered bytes.
    pub fn truncate(self: *DirtyFile, allocator: std.mem.Allocator, new_size: u64, now: ondisk.Timespec) isize {
        if (new_size == self.virtual_size) return 0;
        const old_bytes = self.buffered_bytes;

        if (new_size < self.virtual_size) {
            var keep: usize = self.runs.items.len;
            while (keep > 0) {
                const r = &self.runs.items[keep - 1];
                if (r.offset >= new_size) {
                    self.buffered_bytes -= r.data.items.len;
                    r.deinit(allocator);
                    keep -= 1;
                } else if (r.end() > new_size) {
                    const keep_len: usize = @intCast(new_size - r.offset);
                    self.buffered_bytes -= (r.data.items.len - keep_len);
                    r.data.shrinkRetainingCapacity(keep_len);
                    break;
                } else {
                    break;
                }
            }
            self.runs.shrinkRetainingCapacity(keep);
            if (new_size < self.min_disk_size) {
                self.min_disk_size = new_size;
            }
        }

        self.virtual_size = new_size;
        self.size_dirty = true;
        self.mtime = now;
        self.ctime = now;
        self.ctime_explicit = false;
        return @as(isize, @intCast(self.buffered_bytes)) - @as(isize, @intCast(old_bytes));
    }

    /// Returns true if `[off, off + len)` is completely covered by a single buffered DirtyRun.
    pub fn findCoveringRun(self: *const DirtyFile, off: u64, len: usize) ?*const DirtyRun {
        if (self.runs.items.len == 0 or len == 0) return null;
        const end_off = off + len;
        var lo: usize = 0;
        var hi: usize = self.runs.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.runs.items[mid].offset <= off) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return null;
        const r = &self.runs.items[lo - 1];
        if (r.offset <= off and r.end() >= end_off) return r;
        return null;
    }

    /// Overlays all dirty bytes overlapping `[off, off + out.len)` onto `out`.
    pub fn overlayRead(self: *const DirtyFile, off: u64, out: []u8) void {
        if (self.runs.items.len == 0 or out.len == 0) return;
        const end_off = off + out.len;

        // Binary search first run with run.end() > off.
        var lo: usize = 0;
        var hi: usize = self.runs.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.runs.items[mid].end() <= off) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }

        var idx = lo;
        while (idx < self.runs.items.len) : (idx += 1) {
            const r = &self.runs.items[idx];
            if (r.offset >= end_off) break;
            const ov_start = @max(r.offset, off);
            const ov_end = @min(r.end(), end_off);
            if (ov_end <= ov_start) continue;
            const src_off: usize = @intCast(ov_start - r.offset);
            const dst_off: usize = @intCast(ov_start - off);
            const n: usize = @intCast(ov_end - ov_start);
            @memcpy(out[dst_off .. dst_off + n], r.data.items[src_off .. src_off + n]);
        }
    }
};

test "DirtyFile coalescing, random overwrite, truncate shrink+regrow, and overlayRead" {
    const alloc = std.testing.allocator;
    const now: ondisk.Timespec = .{ .sec = 1000, .nsec = 0 };

    var df = DirtyFile.init(5, 256, 20000, 0);
    defer df.deinit(alloc);

    // Coalesced sequential writes -> single run
    _ = try df.write(alloc, 0, "aaaa", now);
    _ = try df.write(alloc, 4, "bbbb", now);
    _ = try df.write(alloc, 8, "cccc", now);
    try std.testing.expectEqual(@as(usize, 1), df.runs.items.len);
    try std.testing.expectEqual(@as(usize, 12), df.buffered_bytes);

    // Mid-run in-place overwrite
    _ = try df.write(alloc, 2, "XXXX", now);
    try std.testing.expectEqual(@as(usize, 1), df.runs.items.len);
    try std.testing.expectEqualStrings("aaXXXXbbcccc", df.runs.items[0].data.items);

    // Disjoint run + bridging write merges both runs
    _ = try df.write(alloc, 20, "ZZZZ", now);
    try std.testing.expectEqual(@as(usize, 2), df.runs.items.len);
    _ = try df.write(alloc, 10, "0123456789AB", now);
    try std.testing.expectEqual(@as(usize, 1), df.runs.items.len);
    try std.testing.expectEqualStrings("aaXXXXbbcc0123456789ABZZ", df.runs.items[0].data.items);

    // Truncate shrink + regrow
    _ = df.truncate(alloc, 6, now);
    try std.testing.expectEqual(@as(u64, 6), df.min_disk_size);
    try std.testing.expectEqual(@as(u64, 6), df.virtual_size);
    _ = df.truncate(alloc, 10, now);
    try std.testing.expectEqual(@as(u64, 6), df.min_disk_size);
    try std.testing.expectEqual(@as(u64, 10), df.virtual_size);

    var out: [10]u8 = @splat(0);
    df.overlayRead(0, &out);
    try std.testing.expectEqualSlices(u8, "aaXXXX\x00\x00\x00\x00", &out);
}
