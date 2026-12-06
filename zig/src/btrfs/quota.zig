const std = @import("std");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write = @import("write.zig");

pub const QuotaError = error{
    TooShort,
    QuotaNotEnabled,
};

/// btrfs_qgroup_status_item (40 bytes).
pub const QgroupStatus = struct {
    version: u64 = 0,
    generation: u64 = 0,
    flags: u64 = 0,
    rescan: u64 = 0,
    enable_gen: u64 = 0,

    pub fn parse(b: []const u8) QuotaError!QgroupStatus {
        if (b.len < c.qgroup_status_item_size) return QuotaError.TooShort;
        return .{
            .version = std.mem.readInt(u64, b[0..8], .little),
            .generation = std.mem.readInt(u64, b[8..16], .little),
            .flags = std.mem.readInt(u64, b[16..24], .little),
            .rescan = std.mem.readInt(u64, b[24..32], .little),
            .enable_gen = std.mem.readInt(u64, b[32..40], .little),
        };
    }

    pub fn toBytes(self: QgroupStatus) [c.qgroup_status_item_size]u8 {
        var b: [c.qgroup_status_item_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.version, .little);
        std.mem.writeInt(u64, b[8..16], self.generation, .little);
        std.mem.writeInt(u64, b[16..24], self.flags, .little);
        std.mem.writeInt(u64, b[24..32], self.rescan, .little);
        std.mem.writeInt(u64, b[32..40], self.enable_gen, .little);
        return b;
    }
};

/// btrfs_qgroup_info_item (40 bytes).
pub const QgroupInfo = struct {
    generation: u64 = 0,
    referenced: u64 = 0,
    referenced_compressed: u64 = 0,
    exclusive: u64 = 0,
    exclusive_compressed: u64 = 0,

    pub fn parse(b: []const u8) QuotaError!QgroupInfo {
        if (b.len < c.qgroup_info_item_size) return QuotaError.TooShort;
        return .{
            .generation = std.mem.readInt(u64, b[0..8], .little),
            .referenced = std.mem.readInt(u64, b[8..16], .little),
            .referenced_compressed = std.mem.readInt(u64, b[16..24], .little),
            .exclusive = std.mem.readInt(u64, b[24..32], .little),
            .exclusive_compressed = std.mem.readInt(u64, b[32..40], .little),
        };
    }

    pub fn toBytes(self: QgroupInfo) [c.qgroup_info_item_size]u8 {
        var b: [c.qgroup_info_item_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.generation, .little);
        std.mem.writeInt(u64, b[8..16], self.referenced, .little);
        std.mem.writeInt(u64, b[16..24], self.referenced_compressed, .little);
        std.mem.writeInt(u64, b[24..32], self.exclusive, .little);
        std.mem.writeInt(u64, b[32..40], self.exclusive_compressed, .little);
        return b;
    }
};

/// btrfs_qgroup_limit_item (40 bytes).
pub const QgroupLimit = struct {
    flags: u64 = 0,
    max_referenced: u64 = 0,
    max_exclusive: u64 = 0,
    rsv_referenced: u64 = 0,
    rsv_exclusive: u64 = 0,

    pub fn parse(b: []const u8) QuotaError!QgroupLimit {
        if (b.len < c.qgroup_limit_item_size) return QuotaError.TooShort;
        return .{
            .flags = std.mem.readInt(u64, b[0..8], .little),
            .max_referenced = std.mem.readInt(u64, b[8..16], .little),
            .max_exclusive = std.mem.readInt(u64, b[16..24], .little),
            .rsv_referenced = std.mem.readInt(u64, b[24..32], .little),
            .rsv_exclusive = std.mem.readInt(u64, b[32..40], .little),
        };
    }

    pub fn toBytes(self: QgroupLimit) [c.qgroup_limit_item_size]u8 {
        var b: [c.qgroup_limit_item_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.flags, .little);
        std.mem.writeInt(u64, b[8..16], self.max_referenced, .little);
        std.mem.writeInt(u64, b[16..24], self.max_exclusive, .little);
        std.mem.writeInt(u64, b[24..32], self.rsv_referenced, .little);
        std.mem.writeInt(u64, b[32..40], self.rsv_exclusive, .little);
        return b;
    }
};

pub const QgroupEntry = struct {
    qgroupid: u64 = 0,
    info: QgroupInfo = .{},
    limit: QgroupLimit = .{},
};

pub const QuotaReport = struct {
    enabled: bool = false,
    simple_mode: bool = false,
    status: QgroupStatus = .{},
    groups: []QgroupEntry = &.{},

    pub fn deinit(self: *QuotaReport, allocator: std.mem.Allocator) void {
        if (self.groups.len > 0) allocator.free(self.groups);
        self.groups = &.{};
    }
};

pub fn formatQgroupId(qgroupid: u64, buf: *[32]u8) []const u8 {
    const level: u64 = qgroupid >> 48;
    const id: u64 = qgroupid & ((@as(u64, 1) << 48) - 1);
    return std.fmt.bufPrint(buf, "{d}/{d}", .{ level, id }) catch "0/0";
}

pub inline fn isSubvolOwner(owner: u64) bool {
    return owner == c.fs_tree_objectid or (owner >= c.first_free_objectid and owner <= c.last_free_objectid);
}

pub inline fn applySignedDelta(base: u64, delta: i64) u64 {
    if (delta >= 0) return base + @as(u64, @intCast(delta));
    const sub: u64 = @intCast(-@as(i128, delta));
    return if (base >= sub) base - sub else 0;
}

pub fn loadQuotaTreeLocked(fs: *FS) !void {
    fs.quota_status = .{};
    fs.qgroup_infos.clearRetainingCapacity();
    fs.qgroup_limits.clearRetainingCapacity();
    fs.simple_quota_enabled = false;
    if (!fs.has_quota_tree or fs.quota_root.bytenr == 0) return;

    const Ctx = struct {
        fs: *FS,
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            switch (item.key.key_type) {
                c.qgroup_status_key => {
                    const st = try QgroupStatus.parse(item.data);
                    ctx.fs.quota_status = st;
                    if ((st.flags & c.qgroup_status_flag_on) != 0 and
                        ((st.flags & c.qgroup_status_flag_simple_mode) != 0 or
                            (ctx.fs.sb.incompat_flags & c.incompat_simple_quota) != 0))
                    {
                        ctx.fs.simple_quota_enabled = true;
                    }
                },
                c.qgroup_info_key => {
                    const info = try QgroupInfo.parse(item.data);
                    try ctx.fs.qgroup_infos.put(ctx.fs.allocator, item.key.offset, info);
                },
                c.qgroup_limit_key => {
                    const lim = try QgroupLimit.parse(item.data);
                    try ctx.fs.qgroup_limits.put(ctx.fs.allocator, item.key.offset, lim);
                },
                else => {},
            }
        }
    };
    var ctx: Ctx = .{ .fs = fs };
    try fs.scanRange(
        fs.quota_root.bytenr,
        .{ .objectid = 0, .key_type = 0, .offset = 0 },
        .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );
}

/// Returns the current quota mode, status, and all qgroups sorted by qgroupid.
pub fn quotaShow(fs: *FS, allocator: std.mem.Allocator) !QuotaReport {
    if (!fs.read_only) {
        try fs.flush(false);
    }
    fs.lock.lockShared();
    defer fs.lock.unlockShared();

    if (!fs.has_quota_tree) {
        return .{ .enabled = false };
    }

    var id_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer id_set.deinit(allocator);
    var info_it = fs.qgroup_infos.keyIterator();
    while (info_it.next()) |k| try id_set.put(allocator, k.*, {});
    var lim_it = fs.qgroup_limits.keyIterator();
    while (lim_it.next()) |k| try id_set.put(allocator, k.*, {});

    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(allocator);
    try ids.ensureTotalCapacity(allocator, id_set.count());
    var sit = id_set.keyIterator();
    while (sit.next()) |k| ids.appendAssumeCapacity(k.*);
    std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));

    const groups = try allocator.alloc(QgroupEntry, ids.items.len);
    for (ids.items, 0..) |id, i| {
        groups[i] = .{
            .qgroupid = id,
            .info = fs.qgroup_infos.get(id) orelse .{},
            .limit = fs.qgroup_limits.get(id) orelse .{},
        };
    }

    const enabled = (fs.quota_status.flags & c.qgroup_status_flag_on) != 0;
    const simple = enabled and
        ((fs.quota_status.flags & c.qgroup_status_flag_simple_mode) != 0 or
            (fs.sb.incompat_flags & c.incompat_simple_quota) != 0);
    return .{
        .enabled = enabled,
        .simple_mode = simple,
        .status = fs.quota_status,
        .groups = groups,
    };
}

/// Enables simple quota (`squota`), creating QUOTA_TREE (8) if needed, setting `IncompatSimpleQuota`,
/// and initializing `QGROUP_STATUS` / `QGROUP_INFO` / `QGROUP_LIMIT` for all existing subvolumes.
pub fn quotaEnable(fs: *FS, simple: bool) !void {
    if (!simple) return fs_mod.FsError.Unsupported;

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);
    if (fs.simple_quota_enabled) return;

    const Ctx = struct {};
    try write.runTxLocked(fs, true, Ctx{}, struct {
        fn exec(t: *Tx, _: Ctx) anyerror!void {
            const node_size: u64 = t.fs.sb.nodesize;
            const qt = if (!t.fs.has_quota_tree) blk: {
                const q_bytenr = try t.allocTreeBlock(c.quota_tree_objectid);
                const q_leaf = try t.allocator.create(btree.TreeNode);
                q_leaf.* = .{
                    .header = .{
                        .fsid = t.fs.sb.effectiveMetadataUuid(),
                        .bytenr = q_bytenr,
                        .flags = c.header_flag_written | c.header_backref_rev1,
                        .chunk_tree_uuid = t.fs.chunk_tree_uuid,
                        .generation = t.gen,
                        .owner = c.quota_tree_objectid,
                        .level = 0,
                    },
                };
                try t.dirty_nodes.put(t.allocator, q_bytenr, q_leaf);
                try t.queueTreeAlloc(q_bytenr, c.quota_tree_objectid, 0, .{});

                const new_qt = try t.allocator.create(@import("btree_cow.zig").CowTree);
                new_qt.* = .{
                    .tx = t,
                    .owner = c.quota_tree_objectid,
                    .root = q_bytenr,
                    .level = 0,
                    .bytes_used = node_size,
                    .dirty = true,
                };
                try t.trees.put(t.allocator, c.quota_tree_objectid, new_qt);

                const root_tree = try t.tree(c.root_tree_objectid);
                const q_root_item: ondisk.RootItem = .{
                    .inode = .{
                        .generation = 1,
                        .size = 3,
                        .nbytes = node_size,
                        .nlink = 1,
                        .mode = c.mode_dir | 0o755,
                    },
                    .generation = t.gen,
                    .root_dirid = 0,
                    .bytenr = q_bytenr,
                    .bytes_used = node_size,
                    .refs = 1,
                    .level = 0,
                    .is_v2 = true,
                    .generation_v2 = t.gen,
                };
                const qri_bytes = try q_root_item.marshal(t.allocator);
                try root_tree.put(.{ .objectid = c.quota_tree_objectid, .key_type = c.root_item_key, .offset = 0 }, qri_bytes);
                t.quota_root_created = q_root_item;
                break :blk new_qt;
            } else try t.tree(c.quota_tree_objectid);

            const st: QgroupStatus = .{
                .version = 1,
                .generation = t.gen,
                .flags = c.qgroup_status_flag_on | c.qgroup_status_flag_simple_mode,
                .rescan = 0,
                .enable_gen = t.gen,
            };
            const st_bytes = st.toBytes();
            try qt.put(.{ .objectid = 0, .key_type = c.qgroup_status_key, .offset = 0 }, &st_bytes);

            var subvol_ids: std.ArrayList(u64) = .empty;
            var sv_it = t.fs.subvols.keyIterator();
            while (sv_it.next()) |k| try subvol_ids.append(t.allocator, k.*);
            std.mem.sort(u64, subvol_ids.items, {}, std.sort.asc(u64));

            for (subvol_ids.items) |id| {
                const info: QgroupInfo = .{ .generation = t.gen };
                const lim: QgroupLimit = .{};
                const info_b = info.toBytes();
                const lim_b = lim.toBytes();
                try qt.put(.{ .objectid = 0, .key_type = c.qgroup_info_key, .offset = id }, &info_b);
                try qt.put(.{ .objectid = 0, .key_type = c.qgroup_limit_key, .offset = id }, &lim_b);
                try t.quota_info_updates.put(t.allocator, id, info);
                try t.quota_limit_updates.put(t.allocator, id, lim);
            }

            t.quota_status_override = st;
            t.enable_simple_quota = true;
            t.setIncompatFlag(c.incompat_simple_quota);
        }
    }.exec);
}

/// Configures `max_referenced` and optional `max_exclusive` byte limits for a subvolume (path or numeric ID).
/// Passing 0 clears that limit.
pub fn quotaSetLimit(fs: *FS, subvol_path_or_id: []const u8, max_ref: u64, max_excl: ?u64) !u64 {
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (!fs.has_quota_tree or !fs.simple_quota_enabled) return QuotaError.QuotaNotEnabled;
    if (fs.dirty_files.count() > 0) try write.flushLocked(fs, false);

    const trimmed = std.mem.trim(u8, subvol_path_or_id, " \t\r\n");
    if (trimmed.len == 0) return fs_mod.FsError.InvalidPath;

    var target_id: u64 = 0;
    if (std.fmt.parseInt(u64, trimmed, 10)) |id| {
        if (!fs.subvols.contains(id)) return fs_mod.FsError.NotFound;
        target_id = id;
    } else |_| {
        var r = try fs.resolvePathLocked(fs.allocator, c.fs_tree_objectid, trimmed);
        defer r.deinit(fs.allocator);
        if (r.is_empty_subvol_stub) return fs_mod.FsError.InvalidPath;
        const ri = fs.subvols.get(r.subvol_id) orelse return fs_mod.FsError.NotFound;
        if (r.ino != ri.root_dirid) return fs_mod.FsError.InvalidPath;
        target_id = r.subvol_id;
    }

    var lim = fs.qgroup_limits.get(target_id) orelse QgroupLimit{};
    if (max_ref > 0) {
        lim.flags |= c.qgroup_limit_max_rfer;
        lim.max_referenced = max_ref;
    } else {
        lim.flags &= ~c.qgroup_limit_max_rfer;
        lim.max_referenced = 0;
    }
    if (max_excl) |me| {
        if (me > 0) {
            lim.flags |= c.qgroup_limit_max_excl;
            lim.max_exclusive = me;
        } else {
            lim.flags &= ~c.qgroup_limit_max_excl;
            lim.max_exclusive = 0;
        }
    }

    const Ctx = struct { target_id: u64, lim: QgroupLimit };
    try write.runTxLocked(fs, true, Ctx{ .target_id = target_id, .lim = lim }, struct {
        fn exec(t: *Tx, ctx: Ctx) anyerror!void {
            const qt = try t.tree(c.quota_tree_objectid);
            const lim_b = ctx.lim.toBytes();
            try qt.put(.{ .objectid = 0, .key_type = c.qgroup_limit_key, .offset = ctx.target_id }, &lim_b);
            try t.quota_limit_updates.put(t.allocator, ctx.target_id, ctx.lim);

            if (!t.fs.qgroup_infos.contains(ctx.target_id)) {
                const info: QgroupInfo = .{ .generation = t.gen };
                const info_b = info.toBytes();
                try qt.put(.{ .objectid = 0, .key_type = c.qgroup_info_key, .offset = ctx.target_id }, &info_b);
                try t.quota_info_updates.put(t.allocator, ctx.target_id, info);
            }
        }
    }.exec);

    return target_id;
}

/// Computes the deduplicated sector-aligned COW footprint of buffered dirty runs for `subvol_id`.
pub fn computeDirtySubvolAlignedBytes(fs: *const FS, subvol_id: u64) u64 {
    const ss: u64 = fs.sb.sectorsize;
    var total: u64 = 0;
    var dit = fs.dirty_files.iterator();
    while (dit.next()) |e| {
        if (e.key_ptr.subvol_id != subvol_id) continue;
        // runs in DirtyFile are kept sorted and non-overlapping, so adjacent runs can only touch on a shared sector boundary.
        var file_aligned: u64 = 0;
        var prev_end: u64 = 0;
        for (e.value_ptr.runs.items) |run| {
            if (run.data.items.len == 0) continue;
            var r_start = (run.offset / ss) * ss;
            const r_end = ((run.offset + run.data.items.len + ss - 1) / ss) * ss;
            if (r_start < prev_end) r_start = prev_end;
            if (r_end > r_start) {
                file_aligned += r_end - r_start;
                prev_end = r_end;
            }
        }
        total += file_aligned;
    }
    return total;
}

/// Estimates ONLY the incremental sector-aligned bytes added by writing `[off, off+len)` to `(subvol_id, ino)`,
/// avoiding double-counting when overwriting already-buffered dirty sectors in writeback mode.
pub fn estimateWriteQuotaDeltaLocked(fs: *const FS, subvol_id: u64, ino: u64, off: u64, len: usize) u64 {
    if (!fs.simple_quota_enabled or len == 0) return 0;
    const ss: u64 = fs.sb.sectorsize;
    const w_start = (off / ss) * ss;
    const w_end = ((off + len + ss - 1) / ss) * ss;
    const df = fs.dirty_files.getPtr(.{ .subvol_id = subvol_id, .ino = ino }) orelse return w_end - w_start;

    var uncovered: u64 = 0;
    var cur = w_start;
    for (df.runs.items) |run| {
        if (run.data.items.len == 0) continue;
        const r_start = (run.offset / ss) * ss;
        const r_end = ((run.offset + run.data.items.len + ss - 1) / ss) * ss;
        if (r_end <= cur) continue;
        if (r_start >= w_end) break;
        if (r_start > cur) uncovered += r_start - cur;
        if (r_end > cur) cur = @min(r_end, w_end);
        if (cur >= w_end) break;
    }
    if (cur < w_end) uncovered += w_end - cur;
    return uncovered;
}

/// Validates that adding `delta_bytes` to `subvol_id` will not exceed its configured `QGROUP_LIMIT`.
/// Zero-overhead fast path when `fs.simple_quota_enabled == false`.
pub inline fn checkQuotaLimitLocked(fs: *const FS, active_tx: ?*const Tx, subvol_id: u64, delta_bytes: u64) !void {
    if (!fs.simple_quota_enabled) return;
    if (delta_bytes == 0 or !isSubvolOwner(subvol_id)) return;
    return checkQuotaLimitSlow(fs, active_tx, subvol_id, delta_bytes);
}

fn checkQuotaLimitSlow(fs: *const FS, active_tx: ?*const Tx, subvol_id: u64, delta_bytes: u64) !void {
    const lim = fs.qgroup_limits.get(subvol_id) orelse return;
    if ((lim.flags & (c.qgroup_limit_max_rfer | c.qgroup_limit_max_excl)) == 0) return;

    const info = fs.qgroup_infos.get(subvol_id) orelse QgroupInfo{};
    var tx_delta: i64 = 0;
    var tx_pending_alloc: u64 = 0;
    var is_dirty_flush = false;
    if (active_tx) |t| {
        tx_delta = t.quota_deltas.get(subvol_id) orelse 0;
        tx_pending_alloc = t.pending_quota_alloc.get(subvol_id) orelse 0;
        is_dirty_flush = t.is_dirty_flush;
    }
    const pending: i64 = tx_delta + @as(i64, @intCast(tx_pending_alloc));

    const dirty_buf = computeDirtySubvolAlignedBytes(fs, subvol_id);
    // ZIG-SQUOTA-RESERVE: During a writeback flush transaction, actual extent allocations (`flushed_alloc + delta_bytes`)
    // CONSUME/REPLACE the subvolume's buffered dirty reservation rather than stacking on top of it a second time!
    const remaining_dirty: u64 = if (is_dirty_flush) blk: {
        const pos_delta: u64 = if (tx_delta > 0) @intCast(tx_delta) else 0;
        const consumed = pos_delta + tx_pending_alloc + delta_bytes;
        break :blk dirty_buf -| consumed;
    } else dirty_buf;

    const cur_rfer = applySignedDelta(info.referenced, pending) + remaining_dirty;
    const cur_excl = applySignedDelta(info.exclusive, pending) + remaining_dirty;

    if ((lim.flags & c.qgroup_limit_max_rfer) != 0 and cur_rfer + delta_bytes > lim.max_referenced) {
        return fs_mod.FsError.QuotaExceeded;
    }
    if ((lim.flags & c.qgroup_limit_max_excl) != 0 and cur_excl + delta_bytes > lim.max_exclusive) {
        return fs_mod.FsError.QuotaExceeded;
    }
}
