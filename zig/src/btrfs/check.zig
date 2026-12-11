const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const compress = @import("compress.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const extent_ondisk = @import("extent_ondisk.zig");
const chunk = @import("chunk.zig");
const raid56 = @import("raid56.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const Interval = alloc_mod.Interval;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write_mod = @import("write.zig");

pub const CheckOptions = struct {
    repair: bool = false,
    check_data: bool = false,
    degraded: bool = false,
};

pub const CheckIssue = struct {
    dim: u8, // 1..7
    repaired: bool = false,
    message: []u8,
};

pub const CheckReport = struct {
    errors: usize = 0,
    repaired: usize = 0,
    remaining: usize = 0,
    dim_errors: [7]usize = @splat(0),
    issues: std.ArrayList(CheckIssue) = .empty,

    pub fn deinit(self: *CheckReport, allocator: std.mem.Allocator) void {
        for (self.issues.items) |it| allocator.free(it.message);
        self.issues.deinit(allocator);
    }

    pub fn record(
        self: *CheckReport,
        allocator: std.mem.Allocator,
        dim: u8,
        repaired: bool,
        comptime fmt: []const u8,
        args: anytype,
    ) std.mem.Allocator.Error!void {
        self.errors += 1;
        if (dim >= 1 and dim <= 7) self.dim_errors[dim - 1] += 1;
        if (repaired) {
            self.repaired += 1;
        } else {
            self.remaining += 1;
        }
        const msg = try std.fmt.allocPrint(allocator, fmt, args);
        errdefer allocator.free(msg);
        try self.issues.append(allocator, .{
            .dim = dim,
            .repaired = repaired,
            .message = msg,
        });
    }

    /// Reverts any issues recorded at `idx >= start_idx` from `repaired` back to `remaining` when
    /// a post-repair device sync barrier fails (never claim a repair succeeded without durability!).
    pub fn downgradeRepairedFrom(self: *CheckReport, start_idx: usize) void {
        if (start_idx >= self.issues.items.len) return;
        for (self.issues.items[start_idx..]) |*it| {
            if (it.repaired) {
                it.repaired = false;
                self.repaired -|= 1;
                self.remaining += 1;
            }
        }
    }
};

fn stripeByteLen(ch: ondisk.ChunkItem) u64 {
    const prof = ch.chunk_type & c.block_group_profile_mask;
    return switch (prof) {
        c.block_group_raid0 => if (ch.num_stripes > 0) ch.length / ch.num_stripes else ch.length,
        c.block_group_raid10 => blk: {
            const ss: u64 = @max(@as(u16, 1), ch.sub_stripes);
            const data_stripes: u64 = @max(@as(u64, 1), ch.num_stripes / ss);
            break :blk ch.length / data_stripes;
        },
        c.block_group_raid5 => if (ch.num_stripes >= 2) ch.length / (ch.num_stripes - 1) else ch.length,
        c.block_group_raid6 => if (ch.num_stripes >= 3) ch.length / (ch.num_stripes - 2) else ch.length,
        else => ch.length,
    };
}

fn superblocksGlobalEqual(a: ondisk.Superblock, b: ondisk.Superblock) bool {
    return std.mem.eql(u8, &a.fsid, &b.fsid) and
        a.generation == b.generation and
        a.root == b.root and
        a.chunk_root == b.chunk_root and
        a.total_bytes == b.total_bytes and
        a.bytes_used == b.bytes_used and
        a.num_devices == b.num_devices and
        a.sectorsize == b.sectorsize and
        a.nodesize == b.nodesize and
        a.compat_ro_flags == b.compat_ro_flags and
        a.incompat_flags == b.incompat_flags and
        a.csum_type == b.csum_type and
        a.root_level == b.root_level and
        a.chunk_root_level == b.chunk_root_level;
}

fn devItemsEqual(a: ondisk.DevItem, b: ondisk.DevItem) bool {
    return a.devid == b.devid and
        a.total_bytes == b.total_bytes and
        a.bytes_used == b.bytes_used and
        std.mem.eql(u8, &a.uuid, &b.uuid) and
        std.mem.eql(u8, &a.fsid, &b.fsid);
}

fn chunksEqual(a: ondisk.ChunkItem, b: ondisk.ChunkItem) bool {
    if (a.logical != b.logical or a.length != b.length or a.chunk_type != b.chunk_type or
        a.stripe_len != b.stripe_len or a.num_stripes != b.num_stripes or
        a.sub_stripes != b.sub_stripes or a.stripes.len != b.stripes.len)
    {
        return false;
    }
    for (a.stripes, b.stripes) |sa, sb| {
        if (sa.devid != sb.devid or sa.offset != sb.offset or !std.mem.eql(u8, &sa.dev_uuid, &sb.dev_uuid)) {
            return false;
        }
    }
    return true;
}

fn validateRawBlockForCheck(
    raw: []const u8,
    csum_type: u16,
    expected_meta_uuid: [16]u8,
    expected_logical: u64,
    expected_level: ?u8,
) bool {
    if (raw.len < c.header_size) return false;
    const hdr = ondisk.Header.parse(raw) catch return false;
    if (hdr.bytenr != expected_logical) return false;
    if (!std.mem.eql(u8, &hdr.fsid, &expected_meta_uuid)) return false;
    if (expected_level) |el| {
        if (hdr.level != el) return false;
    }
    csum.verifyCsum(csum_type, raw[0x20..], &hdr.csum) catch return false;
    if (hdr.level == 0) {
        const headers_end = c.header_size + @as(usize, hdr.nritems) * c.item_size;
        if (headers_end > raw.len) return false;
        for (0..hdr.nritems) |i| {
            const off = c.header_size + i * c.item_size;
            const ih = ondisk.ItemHeader.parse(raw[off .. off + c.item_size]);
            const ds = c.header_size + @as(usize, ih.offset);
            const de = ds + @as(usize, ih.size);
            if (ds < headers_end or de > raw.len or ds > de) return false;
        }
    } else {
        const ptrs_end = c.header_size + @as(usize, hdr.nritems) * c.key_ptr_size;
        if (ptrs_end > raw.len) return false;
    }
    return true;
}

fn validateDataSegmentCsums(
    raw: []const u8,
    csum_type: u16,
    sector_size: usize,
    csum_sz: usize,
    expected_csums: []const u8,
    rel_off: usize,
) bool {
    if (rel_off % sector_size == 0 and raw.len % sector_size == 0) {
        const start_sec = rel_off / sector_size;
        csum.verifySectorCsumsParallel(
            csum_type,
            raw,
            sector_size,
            expected_csums[start_sec * csum_sz ..],
        ) catch return false;
        return true;
    }
    var off: usize = 0;
    while (off < raw.len) : (off += sector_size) {
        const sec_idx = (rel_off + off) / sector_size;
        const exp = expected_csums[sec_idx * csum_sz .. (sec_idx + 1) * csum_sz];
        const end = @min(off + sector_size, raw.len);
        csum.verifyCsum(csum_type, raw[off..end], exp) catch return false;
    }
    return true;
}

const InodeFixKey = struct {
    subvol_id: u64,
    ino: u64,
};

const InodeFix = struct {
    fix_nlink: ?u32 = null,
    fix_nbytes: ?u64 = null,
    fix_size: ?u64 = null,
};

const PendingRepairs = struct {
    dev_used_fixes: std.AutoHashMapUnmanaged(u64, u64) = .empty, // devid -> actual bytes_used
    bg_used_fixes: std.AutoHashMapUnmanaged(u64, u64) = .empty, // bg_start -> actual used
    fix_sb_bytes_used: ?u64 = null,
    fst_resync_bgs: std.AutoHashMapUnmanaged(u64, void) = .empty, // bg_start
    inode_fixes: std.AutoHashMapUnmanaged(InodeFixKey, InodeFix) = .empty,

    // Issue indices in CheckReport that depend on metadata Tx repair succeeding.
    deferred_issue_indices: std.ArrayList(usize) = .empty,

    fn deinit(self: *PendingRepairs, allocator: std.mem.Allocator) void {
        self.dev_used_fixes.deinit(allocator);
        self.bg_used_fixes.deinit(allocator);
        self.fst_resync_bgs.deinit(allocator);
        self.inode_fixes.deinit(allocator);
        self.deferred_issue_indices.deinit(allocator);
    }

    fn hasAnyMetaFix(self: *const PendingRepairs) bool {
        return self.dev_used_fixes.count() > 0 or
            self.bg_used_fixes.count() > 0 or
            self.fix_sb_bytes_used != null or
            self.fst_resync_bgs.count() > 0 or
            self.inode_fixes.count() > 0;
    }
};

fn recordDeferredRepair(
    rep: *CheckReport,
    pending: *PendingRepairs,
    allocator: std.mem.Allocator,
    can_repair: bool,
    dim: u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const idx = rep.issues.items.len;
    try rep.record(allocator, dim, false, fmt, args);
    if (can_repair) {
        try pending.deferred_issue_indices.append(allocator, idx);
    }
}

fn markDeferredRepaired(rep: *CheckReport, pending: *const PendingRepairs) void {
    for (pending.deferred_issue_indices.items) |idx| {
        if (idx < rep.issues.items.len and !rep.issues.items[idx].repaired) {
            rep.issues.items[idx].repaired = true;
            rep.repaired += 1;
            if (rep.remaining > 0) rep.remaining -= 1;
        }
    }
}

/// Offline 7-dimension Btrfs integrity checker and optional safe in-place `-repair` engine.
/// Runs completely offline on Windows/Linux without requiring Linux `btrfs-progs`.
pub fn checkVolume(allocator: std.mem.Allocator, devs: []const blockdev.Device, opts: CheckOptions) !CheckReport {
    var report: CheckReport = .{};
    errdefer report.deinit(allocator);

    if (devs.len == 0) {
        try report.record(allocator, 1, false, "no devices supplied", .{});
        return report;
    }

    // =========================================================================
    // Dimension 1: Superblock mirror consistency across all valid offsets & devices
    // =========================================================================
    const DevSbSlot = struct {
        dev_idx: usize,
        best_sb: ?ondisk.Superblock = null,
        valid_mask: u8 = 0,
        copies: [3]?ondisk.Superblock = .{ null, null, null },
    };
    const dev_sbs = try allocator.alloc(DevSbSlot, devs.len);
    defer allocator.free(dev_sbs);

    var global_best: ?ondisk.Superblock = null;
    var raw_sb_buf: [c.superblock_size]u8 = undefined;

    const zoned_ops = @import("zoned.zig");
    for (devs, 0..) |d, di| {
        dev_sbs[di] = .{ .dev_idx = di };
        if (d.isZoned()) {
            for (0..c.superblock_offsets.len) |oi| {
                const res = zoned_ops.readSuperblockMirror(allocator, d, oi) catch continue;
                if (!res.exists) continue;
                if (res.sb) |sb| {
                    const valid_geom = (sb.sectorsize == 4096 or sb.sectorsize == 16384 or sb.sectorsize == 65536) and
                        (sb.nodesize >= sb.sectorsize and sb.nodesize <= 65536 and (sb.nodesize & (sb.nodesize - 1)) == 0) and
                        sb.total_bytes > 0 and sb.num_devices >= 1;
                    if (!valid_geom) continue;
                    dev_sbs[di].copies[oi] = sb;
                    dev_sbs[di].valid_mask |= @as(u8, 1) << @intCast(oi);
                    if (dev_sbs[di].best_sb == null or sb.generation > dev_sbs[di].best_sb.?.generation) {
                        dev_sbs[di].best_sb = sb;
                    }
                    if (global_best == null or sb.generation > global_best.?.generation) {
                        global_best = sb;
                    }
                }
            }
            continue;
        }
        for (c.superblock_offsets, 0..) |sb_off, oi| {
            if (sb_off + c.superblock_size > d.size()) continue;
            const ok_read = if (d.readAt(&raw_sb_buf, sb_off)) |_| true else |_| false;
            if (!ok_read) continue;
            if (ondisk.Superblock.parse(&raw_sb_buf, sb_off)) |sb| {
                const valid_geom = (sb.sectorsize == 4096 or sb.sectorsize == 16384 or sb.sectorsize == 65536) and
                    (sb.nodesize >= sb.sectorsize and sb.nodesize <= 65536 and (sb.nodesize & (sb.nodesize - 1)) == 0) and
                    sb.total_bytes > 0 and sb.num_devices >= 1;
                if (!valid_geom) continue;
                dev_sbs[di].copies[oi] = sb;
                dev_sbs[di].valid_mask |= @as(u8, 1) << @intCast(oi);
                if (dev_sbs[di].best_sb == null or sb.generation > dev_sbs[di].best_sb.?.generation) {
                    dev_sbs[di].best_sb = sb;
                }
                if (global_best == null or sb.generation > global_best.?.generation) {
                    global_best = sb;
                }
            } else |_| {}
        }
    }

    const best_sb = global_best orelse {
        try report.record(allocator, 1, false, "no valid superblock found on any device", .{});
        return report;
    };

    if (opts.repair and opts.degraded) {
        return fs_mod.FsError.Unsupported;
    }
    if (opts.repair) {
        if ((best_sb.compat_ro_flags & ~c.compat_ro_flags_known) != 0) {
            return fs_mod.FsError.ReadOnlyFs;
        }
        for (devs) |d| {
            if (d.readOnly()) return fs_mod.FsError.ReadOnlyFs;
        }
    }

    var total_dev_bytes: u64 = 0;
    for (devs, 0..) |d, di| {
        const dev_best = dev_sbs[di].best_sb;
        if (dev_best == null) {
            try report.record(allocator, 1, false, "device #{d} has no valid superblock copy", .{di});
            continue;
        }
        const d_item = dev_best.?.dev_item;
        if (!std.mem.eql(u8, &dev_best.?.fsid, &best_sb.fsid)) {
            try report.record(allocator, 1, false, "device #{d} FSID mismatch against primary superblock", .{di});
            continue;
        }
        total_dev_bytes += d_item.total_bytes;

        const dev_limit: u64 = if (d_item.total_bytes > 0) @min(d.size(), d_item.total_bytes) else d.size();
        const dev_issue_start = report.issues.items.len;
        var dev_sb_repaired = false;
        if (d.zonedInfo()) |zi| {
            for (0..c.superblock_offsets.len) |oi| {
                if (!zoned_ops.sbLogExists(zi, oi)) continue;
                const copy_opt = dev_sbs[di].copies[oi];
                const needs_fix = if (copy_opt) |cp|
                    (!superblocksGlobalEqual(cp, best_sb) or !devItemsEqual(cp.dev_item, d_item))
                else
                    true;
                if (!needs_fix) continue;
                if (copy_opt == null) {
                    try report.record(allocator, 1, false, "device devid={d} zoned superblock mirror {d} is corrupt or missing", .{ d_item.devid, oi });
                } else {
                    try report.record(allocator, 1, false, "device devid={d} zoned superblock mirror {d} out of sync (gen={d}, expected={d})", .{
                        d_item.devid, oi, copy_opt.?.generation, best_sb.generation,
                    });
                }
            }
            continue;
        }
        for (c.superblock_offsets, 0..) |sb_off, oi| {
            if (sb_off + c.superblock_size > dev_limit) continue;
            const copy_opt = dev_sbs[di].copies[oi];
            const needs_fix = if (copy_opt) |cp|
                (!superblocksGlobalEqual(cp, best_sb) or !devItemsEqual(cp.dev_item, d_item))
            else
                true;
            if (!needs_fix) continue;

            var fixed = false;
            if (opts.repair and !d.readOnly()) {
                var repaired_sb = best_sb;
                repaired_sb.dev_item = d_item;
                if (repaired_sb.marshal(sb_off, &raw_sb_buf)) {
                    if (d.writeAt(&raw_sb_buf, sb_off)) |_| {
                        fixed = true;
                        dev_sb_repaired = true;
                    } else |_| {}
                } else |_| {}
            }
            if (copy_opt == null) {
                try report.record(allocator, 1, fixed, "device devid={d} superblock at 0x{x} is corrupt or invalid", .{ d_item.devid, sb_off });
            } else {
                try report.record(allocator, 1, fixed, "device devid={d} superblock at 0x{x} out of sync (gen={d}, expected={d})", .{
                    d_item.devid,
                    sb_off,
                    copy_opt.?.generation,
                    best_sb.generation,
                });
            }
        }
        if (dev_sb_repaired) {
            d.sync() catch |sync_err| {
                report.downgradeRepairedFrom(dev_issue_start);
                try report.record(allocator, 1, false, "device devid={d} superblock repair sync failed: {s}", .{
                    d_item.devid,
                    @errorName(sync_err),
                });
                return sync_err;
            };
        }
    }

    if (devs.len == best_sb.num_devices and total_dev_bytes != best_sb.total_bytes) {
        try report.record(allocator, 1, false, "superblock total_bytes={d} mismatches sum of devices={d}", .{
            best_sb.total_bytes,
            total_dev_bytes,
        });
    }

    // Open FS (read-only if !opts.repair, RW if opts.repair so metadata repairs can commit).
    // Disable silent read-time self-healing during check so dry-run never mutates disk and
    // `-repair` explicitly detects, counts, and repairs every corrupt/stale mirror in Dimension 3!
    const fs = FS.openMulti(allocator, devs, .{
        .writeback = false,
        .read_only = !opts.repair,
        .degraded = opts.degraded,
        .disable_read_heal = true,
    }) catch |err| {
        try report.record(allocator, 1, false, "failed to open filesystem trees: {s}", .{@errorName(err)});
        return report;
    };
    defer fs.close();

    if (opts.repair and fs.isReadOnly()) {
        return fs_mod.FsError.ReadOnlyFs;
    }

    const can_meta_repair = opts.repair and !fs.isReadOnly();
    var pending: PendingRepairs = .{};
    defer pending.deinit(allocator);

    const node_size: usize = fs.sb.nodesize;
    const sector_size: usize = fs.sb.sectorsize;
    const csum_type = fs.sb.csum_type;
    const csum_sz = try csum.csumSize(csum_type);
    const meta_uuid = fs.sb.effectiveMetadataUuid();
    const pool = fs.devicePool();

    // =========================================================================
    // Dimension 3 (run before logical scans so bad mirrors heal first!):
    // Full B-tree node/leaf redundant-copy validation & structure checks
    // =========================================================================
    const RootTarget = struct {
        owner: u64,
        bytenr: u64,
        expected_level: u8,
        expected_gen: ?u64,
    };
    var root_targets: std.ArrayList(RootTarget) = .empty;
    defer root_targets.deinit(allocator);

    try root_targets.append(allocator, .{ .owner = c.root_tree_objectid, .bytenr = fs.sb.root, .expected_level = fs.sb.root_level, .expected_gen = null });
    try root_targets.append(allocator, .{ .owner = c.chunk_tree_objectid, .bytenr = fs.sb.chunk_root, .expected_level = fs.sb.chunk_root_level, .expected_gen = fs.sb.chunk_root_generation });

    // Discover all ROOT_ITEMs from ROOT_TREE (using failover reader so a single bad mirror doesn't block discovery).
    const RootRefRec = struct {
        parent_sv: u64,
        child_sv: u64,
        dirid: u64,
        sequence: u64,
        name: []u8,
    };
    var root_refs: std.ArrayList(RootRefRec) = .empty;
    defer {
        for (root_refs.items) |r| allocator.free(r.name);
        root_refs.deinit(allocator);
    }
    var root_backrefs: std.ArrayList(RootRefRec) = .empty;
    defer {
        for (root_backrefs.items) |r| allocator.free(r.name);
        root_backrefs.deinit(allocator);
    }
    var subvol_roots: std.AutoHashMapUnmanaged(u64, ondisk.RootItem) = .empty;
    defer subvol_roots.deinit(allocator);
    var all_root_ids: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer all_root_ids.deinit(allocator);

    {
        const RootScanCtx = struct {
            alloc: std.mem.Allocator,
            targets: *std.ArrayList(RootTarget),
            refs: *std.ArrayList(RootRefRec),
            backrefs: *std.ArrayList(RootRefRec),
            svs: *std.AutoHashMapUnmanaged(u64, ondisk.RootItem),
            ids: *std.AutoHashMapUnmanaged(u64, void),

            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                switch (item.key.key_type) {
                    c.root_item_key => {
                        const ri = try ondisk.RootItem.parse(item.data);
                        try ctx.ids.put(ctx.alloc, item.key.objectid, {});
                        if (ri.bytenr != 0) {
                            try ctx.targets.append(ctx.alloc, .{
                                .owner = item.key.objectid,
                                .bytenr = ri.bytenr,
                                .expected_level = ri.level,
                                .expected_gen = if (ri.generation != 0) ri.generation else null,
                            });
                        }
                        if (item.key.objectid == c.fs_tree_objectid or
                            (item.key.objectid >= c.first_free_objectid and item.key.objectid <= c.last_free_objectid))
                        {
                            try ctx.svs.put(ctx.alloc, item.key.objectid, ri);
                        }
                    },
                    c.root_ref_key => {
                        const rr = try ondisk.RootRef.parse(item.data);
                        try ctx.refs.append(ctx.alloc, .{
                            .parent_sv = item.key.objectid,
                            .child_sv = item.key.offset,
                            .dirid = rr.dirid,
                            .sequence = rr.sequence,
                            .name = try ctx.alloc.dupe(u8, rr.name),
                        });
                    },
                    c.root_backref_key => {
                        const rr = try ondisk.RootRef.parse(item.data);
                        try ctx.backrefs.append(ctx.alloc, .{
                            .parent_sv = item.key.offset,
                            .child_sv = item.key.objectid,
                            .dirid = rr.dirid,
                            .sequence = rr.sequence,
                            .name = try ctx.alloc.dupe(u8, rr.name),
                        });
                    },
                    else => {},
                }
            }
        };
        var rctx: RootScanCtx = .{
            .alloc = allocator,
            .targets = &root_targets,
            .refs = &root_refs,
            .backrefs = &root_backrefs,
            .svs = &subvol_roots,
            .ids = &all_root_ids,
        };
        fs.scanRange(
            fs.sb.root,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &rctx,
            RootScanCtx.onItem,
        ) catch |err| {
            try report.record(allocator, 3, false, "failed to scan ROOT_TREE: {s}", .{@errorName(err)});
        };
    }

    if (fs.sb.log_root != 0) {
        if (fs.readNode(fs.sb.log_root)) |blk| {
            blk.release();
        } else |err| {
            try report.record(allocator, 3, false, "superblock log_root 0x{x} is unreadable/corrupt: {s}", .{ fs.sb.log_root, @errorName(err) });
        }
    }

    // Track every unique active tree block reached across all main trees, and track parent->child unique edges
    // for exact reference count validation (including COW snapshots!).
    const TreeBlockInfo = struct {
        level: u8,
        owner: u64,
        ref_count: u64 = 0,
    };
    var actual_tree_blocks: std.AutoHashMapUnmanaged(u64, TreeBlockInfo) = .empty;
    defer actual_tree_blocks.deinit(allocator);

    const TreeEdge = struct { parent: u64, child: u64 };
    var seen_tree_edges: std.AutoHashMapUnmanaged(TreeEdge, void) = .empty;
    defer seen_tree_edges.deinit(allocator);

    const raw_blk_buf = try allocator.alloc(u8, node_size);
    defer allocator.free(raw_blk_buf);
    const good_blk_buf = try allocator.alloc(u8, node_size);
    defer allocator.free(good_blk_buf);

    var mirror_repaired_any = false;

    const TreeWalker = struct {
        alloc: std.mem.Allocator,
        fs: *FS,
        pool: chunk.DevicePool,
        opts: CheckOptions,
        report: *CheckReport,
        node_size: usize,
        csum_type: u16,
        meta_uuid: [16]u8,
        sb_gen: u64,
        raw_buf: []u8,
        good_buf: []u8,
        blocks: *std.AutoHashMapUnmanaged(u64, TreeBlockInfo),
        edges: *std.AutoHashMapUnmanaged(TreeEdge, void),
        repaired_any: *bool,

        fn walk(
            self: *@This(),
            logical: u64,
            expected_level: u8,
            parent_bytenr: ?u64,
            expected_gen: ?u64,
            expected_first_key: ?ondisk.DiskKey,
            depth: usize,
        ) anyerror!void {
            if (logical == 0) return;
            if (depth > 16) {
                try self.report.record(self.alloc, 3, false, "tree depth exceeded 16 at bytenr=0x{x}", .{logical});
                return;
            }

            // Account for tree block reference (root pointer or unique parent->child edge).
            var already_checked = false;
            if (self.blocks.getPtr(logical)) |info| {
                already_checked = true;
                if (parent_bytenr) |pb| {
                    const edge: TreeEdge = .{ .parent = pb, .child = logical };
                    if (!self.edges.contains(edge)) {
                        try self.edges.put(self.alloc, edge, {});
                        info.ref_count += 1;
                    }
                } else {
                    info.ref_count += 1;
                }
                if (info.level != expected_level) {
                    try self.report.record(self.alloc, 3, false, "tree block 0x{x} level={d} mismatches expected={d}", .{
                        logical,
                        info.level,
                        expected_level,
                    });
                }
            }

            if (already_checked) {
                // Still verify parent pointer generation & first_key against cached block header.
                if (expected_gen != null or expected_first_key != null) {
                    if (self.fs.readNode(logical)) |blk| {
                        defer blk.release();
                        if (expected_gen) |eg| {
                            if (blk.header.generation != eg) {
                                try self.report.record(self.alloc, 3, false, "tree block 0x{x} generation={d} mismatches parent ptr gen={d}", .{
                                    logical,
                                    blk.header.generation,
                                    eg,
                                });
                            }
                        }
                        if (expected_first_key) |efk| {
                            if (blk.header.nritems > 0) {
                                const fk = if (blk.header.level == 0) blk.itemKey(0) else blk.keyPtrKey(0);
                                if (fk.order(efk) != .eq) {
                                    try self.report.record(self.alloc, 3, false, "tree block 0x{x} first key mismatches parent pointer key", .{logical});
                                }
                            }
                        }
                    } else |_| {}
                }
                return;
            }

            // RAID5/6 tree block check: direct read with parity fallback (and repair if requested).
            const r56_ch_opt: ?ondisk.ChunkItem = blk: {
                self.fs.chunks.lock.lockShared();
                defer self.fs.chunks.lock.unlockShared();
                const ch = self.fs.chunks.findChunk(logical, self.node_size) catch break :blk null;
                if (raid56.isRaid56Profile(ch.chunk_type)) break :blk try ch.clone(self.alloc);
                break :blk null;
            };
            if (r56_ch_opt) |ch_val| {
                var ch_mut = ch_val;
                defer ch_mut.deinit(self.alloc);
                const slices = raid56.splitSlices(self.alloc, &ch_mut, logical, self.node_size) catch |err| {
                    try self.report.record(self.alloc, 3, false, "RAID56 tree block 0x{x} slice map failed: {s}", .{ logical, @errorName(err) });
                    return;
                };
                defer self.alloc.free(slices);
                if (slices.len != 1) {
                    try self.report.record(self.alloc, 3, false, "RAID56 tree block 0x{x} crosses stripe boundary", .{logical});
                    return;
                }
                const sl = slices[0];
                const checkValid = struct {
                    fn ok(w: anytype, buf: []const u8, log: u64, exp_lvl: u8, exp_g: ?u64, exp_fk: ?ondisk.DiskKey) bool {
                        if (!validateRawBlockForCheck(buf, w.csum_type, w.meta_uuid, log, exp_lvl)) return false;
                        const hdr = ondisk.Header.parse(buf) catch return false;
                        if (hdr.generation > w.sb_gen) return false;
                        if (exp_g) |eg| {
                            if (hdr.generation != eg) return false;
                        }
                        if (exp_fk) |efk| {
                            if (hdr.nritems > 0) {
                                const fk = if (hdr.level == 0)
                                    ondisk.ItemHeader.parse(buf[c.header_size .. c.header_size + c.item_size]).key
                                else
                                    ondisk.KeyPtr.parse(buf[c.header_size .. c.header_size + c.key_ptr_size]).key;
                                if (fk.order(efk) != .eq) return false;
                            }
                        }
                        return true;
                    }
                }.ok;

                var direct_ok = false;
                var direct_missing = false;
                if (self.pool.get(sl.devid)) |dev| {
                    if (dev.readAt(self.good_buf, sl.phys_off)) |nr| {
                        if (nr == self.node_size and checkValid(self, self.good_buf, logical, expected_level, expected_gen, expected_first_key)) {
                            direct_ok = true;
                        }
                    } else |_| {}
                } else {
                    direct_missing = true;
                }

                if (!direct_ok) {
                    const ValWrap = struct {
                        w: *@TypeOf(self.*),
                        log: u64,
                        exp_lvl: u8,
                        exp_g: ?u64,
                        exp_fk: ?ondisk.DiskKey,
                        fn check(vw: @This(), _: usize, cand: []const u8) anyerror!void {
                            if (!checkValid(vw.w, cand, vw.log, vw.exp_lvl, vw.exp_g, vw.exp_fk)) return error.InvalidTreeBlock;
                        }
                    };
                    raid56.readBlock(
                        self.alloc,
                        self.pool,
                        &ch_mut,
                        logical,
                        self.good_buf,
                        ValWrap{ .w = self, .log = logical, .exp_lvl = expected_level, .exp_g = expected_gen, .exp_fk = expected_first_key },
                        ValWrap.check,
                        false,
                    ) catch |err| {
                        try self.report.record(self.alloc, 3, false, "RAID56 tree block 0x{x} unrecoverable: {s}", .{ logical, @errorName(err) });
                        return;
                    };
                    if (!(direct_missing and self.opts.degraded)) {
                        var fixed = false;
                        if (self.opts.repair and !direct_missing) {
                            if (self.pool.get(sl.devid)) |dev| {
                                if (!dev.readOnly()) {
                                    if (dev.writeAt(self.good_buf, sl.phys_off)) |_| {
                                        fixed = true;
                                        self.repaired_any.* = true;
                                    } else |_| {}
                                }
                            }
                        }
                        try self.report.record(self.alloc, 3, fixed, "RAID56 tree block 0x{x} (devid={d} off=0x{x}) corrupt", .{ logical, sl.devid, sl.phys_off });
                    }
                }

                // Register validated block and recurse into children (identical to mirror path below).
                const hdr = ondisk.Header.parse(self.good_buf) catch return;
                try self.blocks.put(self.alloc, logical, .{ .level = hdr.level, .owner = hdr.owner, .ref_count = 1 });
                if (parent_bytenr) |pb| try self.edges.put(self.alloc, .{ .parent = pb, .child = logical }, {});
                if (hdr.level > 0) {
                    const n_items: usize = hdr.nritems;
                    const child_ptrs = try self.alloc.alloc(ondisk.KeyPtr, n_items);
                    defer self.alloc.free(child_ptrs);
                    for (0..n_items) |ci| {
                        const off = c.header_size + ci * c.key_ptr_size;
                        child_ptrs[ci] = ondisk.KeyPtr.parse(self.good_buf[off .. off + c.key_ptr_size]);
                    }
                    for (child_ptrs) |kp| {
                        try self.walk(kp.blockptr, hdr.level - 1, logical, kp.generation, kp.key, depth + 1);
                    }
                }
                return;
            }

            // Read & verify EVERY physical mirror directly from disk!
            const seg = self.fs.chunks.mapSegment(logical, self.node_size) catch |err| {
                try self.report.record(self.alloc, 3, false, "tree block 0x{x} unmapped in chunk map: {s}", .{ logical, @errorName(err) });
                return;
            };
            if (seg.length < self.node_size) {
                try self.report.record(self.alloc, 3, false, "tree block 0x{x} crosses chunk stripe boundary", .{logical});
                return;
            }

            var bad_mask: u8 = 0;
            var has_good = false;
            var good_gen: u64 = 0;
            var copy_gens: [chunk.max_copies]u64 = @splat(0);
            var copy_valid_struct: [chunk.max_copies]bool = @splat(false);

            for (seg.slice(), 0..) |copy, idx| {
                const dev = self.pool.get(copy.devid) orelse {
                    if (self.opts.degraded) continue;
                    bad_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                };
                const ok_read = if (dev.readAt(self.raw_buf, copy.offset)) |_| true else |_| false;
                if (!ok_read or !validateRawBlockForCheck(self.raw_buf, self.csum_type, self.meta_uuid, logical, expected_level)) {
                    bad_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                }

                // Stale-replica guard: check generation & parent first_key BEFORE accepting any replica as authoritative!
                const chdr = ondisk.Header.parse(self.raw_buf) catch {
                    bad_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                };
                var matches_parent = chdr.generation <= self.sb_gen;
                if (expected_gen) |eg| {
                    if (chdr.generation != eg) matches_parent = false;
                }
                if (expected_first_key) |efk| {
                    if (chdr.nritems > 0) {
                        const fk = if (chdr.level == 0)
                            ondisk.ItemHeader.parse(self.raw_buf[c.header_size .. c.header_size + c.item_size]).key
                        else
                            ondisk.KeyPtr.parse(self.raw_buf[c.header_size .. c.header_size + c.key_ptr_size]).key;
                        if (fk.order(efk) != .eq) matches_parent = false;
                    }
                }
                if (!matches_parent) {
                    bad_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                }

                copy_valid_struct[idx] = true;
                copy_gens[idx] = chdr.generation;
                if (!has_good or chdr.generation > good_gen) {
                    @memcpy(self.good_buf, self.raw_buf);
                    good_gen = chdr.generation;
                    has_good = true;
                }
            }

            // When expected_gen was null (e.g. a root block) and two structurally valid mirrors have different
            // generations, mark the older-generation mirror as stale so -repair heals it from the newest mirror!
            if (has_good) {
                for (0..seg.count) |idx| {
                    if (copy_valid_struct[idx] and copy_gens[idx] < good_gen) {
                        bad_mask |= @as(u8, 1) << @intCast(idx);
                    }
                }
            }

            if (bad_mask != 0) {
                if (!has_good) {
                    try self.report.record(self.alloc, 3, false, "tree block 0x{x} corrupt on all {d} mirror(s)", .{ logical, seg.count });
                    return;
                }
                for (seg.slice(), 0..) |copy, idx| {
                    const bit: u8 = @as(u8, 1) << @intCast(idx);
                    if ((bad_mask & bit) == 0) continue;
                    var fixed = false;
                    if (self.opts.repair) {
                        if (self.pool.get(copy.devid)) |dev| {
                            if (!dev.readOnly()) {
                                if (dev.writeAt(self.good_buf, copy.offset)) |_| {
                                    fixed = true;
                                    self.repaired_any.* = true;
                                } else |_| {}
                            }
                        }
                    }
                    try self.report.record(self.alloc, 3, fixed, "tree block 0x{x} mirror #{d} (devid={d} off=0x{x}) corrupt", .{
                        logical,
                        idx,
                        copy.devid,
                        copy.offset,
                    });
                }
            }

            const hdr = try ondisk.Header.parse(self.good_buf);
            try self.blocks.put(self.alloc, logical, .{
                .level = hdr.level,
                .owner = hdr.owner,
                .ref_count = 1,
            });
            if (parent_bytenr) |pb| {
                try self.edges.put(self.alloc, .{ .parent = pb, .child = logical }, {});
            }

            if (hdr.generation > self.sb_gen) {
                try self.report.record(self.alloc, 3, false, "tree block 0x{x} generation={d} exceeds superblock generation={d}", .{
                    logical,
                    hdr.generation,
                    self.sb_gen,
                });
            }
            if (expected_gen) |eg| {
                if (hdr.generation != eg) {
                    try self.report.record(self.alloc, 3, false, "tree block 0x{x} generation={d} mismatches parent ptr gen={d}", .{
                        logical,
                        hdr.generation,
                        eg,
                    });
                }
            }

            if (hdr.level == 0) {
                // Validate leaf item key strict ascending order & non-overlapping data bounds.
                const Span = struct { start: usize, end: usize };
                var spans: std.ArrayList(Span) = .empty;
                defer spans.deinit(self.alloc);
                try spans.ensureTotalCapacity(self.alloc, hdr.nritems);

                var prev_key: ?ondisk.DiskKey = null;
                for (0..hdr.nritems) |i| {
                    const off = c.header_size + i * c.item_size;
                    const ih = ondisk.ItemHeader.parse(self.good_buf[off .. off + c.item_size]);
                    if (i == 0) {
                        if (expected_first_key) |efk| {
                            if (ih.key.order(efk) != .eq) {
                                try self.report.record(self.alloc, 3, false, "leaf 0x{x} first key mismatches parent pointer key", .{logical});
                            }
                        }
                    }
                    if (prev_key) |pk| {
                        if (pk.order(ih.key) != .lt) {
                            try self.report.record(self.alloc, 3, false, "leaf 0x{x} item #{d} key not strictly ascending", .{ logical, i });
                        }
                    }
                    prev_key = ih.key;
                    if (ih.size > 0) {
                        const ds = c.header_size + @as(usize, ih.offset);
                        spans.appendAssumeCapacity(.{ .start = ds, .end = ds + @as(usize, ih.size) });
                    }
                }
                std.mem.sort(Span, spans.items, {}, struct {
                    fn lt(_: void, a: Span, b: Span) bool {
                        if (a.start != b.start) return a.start < b.start;
                        return a.end < b.end;
                    }
                }.lt);
                if (spans.items.len > 1) {
                    for (1..spans.items.len) |i| {
                        if (spans.items[i - 1].end > spans.items[i].start) {
                            try self.report.record(self.alloc, 3, false, "leaf 0x{x} overlapping item data buffers", .{logical});
                            break;
                        }
                    }
                }
            } else {
                // Internal node: copy key pointers locally before recursing (since self.good_buf is shared across recursion!).
                const ptrs = try self.alloc.alloc(ondisk.KeyPtr, hdr.nritems);
                defer self.alloc.free(ptrs);
                var prev_key: ?ondisk.DiskKey = null;
                for (0..hdr.nritems) |i| {
                    const off = c.header_size + i * c.key_ptr_size;
                    const kp = ondisk.KeyPtr.parse(self.good_buf[off .. off + c.key_ptr_size]);
                    ptrs[i] = kp;
                    if (i == 0) {
                        if (expected_first_key) |efk| {
                            if (kp.key.order(efk) != .eq) {
                                try self.report.record(self.alloc, 3, false, "node 0x{x} first key mismatches parent pointer key", .{logical});
                            }
                        }
                    }
                    if (prev_key) |pk| {
                        if (pk.order(kp.key) != .lt) {
                            try self.report.record(self.alloc, 3, false, "node 0x{x} key pointer #{d} not strictly ascending", .{ logical, i });
                        }
                    }
                    prev_key = kp.key;
                }
                for (ptrs) |kp| {
                    try self.walk(kp.blockptr, hdr.level - 1, logical, kp.generation, kp.key, depth + 1);
                }
            }
        }
    };

    var walker: TreeWalker = .{
        .alloc = allocator,
        .fs = fs,
        .pool = pool,
        .opts = opts,
        .report = &report,
        .node_size = node_size,
        .csum_type = csum_type,
        .meta_uuid = meta_uuid,
        .sb_gen = fs.sb.generation,
        .raw_buf = raw_blk_buf,
        .good_buf = good_blk_buf,
        .blocks = &actual_tree_blocks,
        .edges = &seen_tree_edges,
        .repaired_any = &mirror_repaired_any,
    };

    const mirror_issue_start = report.issues.items.len;
    for (root_targets.items) |rt| {
        try walker.walk(rt.bytenr, rt.expected_level, null, rt.expected_gen, null, 0);
    }
    if (mirror_repaired_any) {
        fs.syncAllDevices() catch |sync_err| {
            report.downgradeRepairedFrom(mirror_issue_start);
            try report.record(allocator, 3, false, "tree mirror repair sync failed: {s}", .{@errorName(sync_err)});
            return sync_err;
        };
        fs.node_cache.clear();
    }

    // =========================================================================
    // Dimension 2: sys_chunk_array vs CHUNK_TREE, CHUNK_ITEM vs DEV_EXTENT, DEV_ITEM.bytes_used
    // =========================================================================
    var sys_cm = chunk.ChunkMap.init(allocator);
    defer sys_cm.deinit();
    sys_cm.loadSysChunkArray(fs.sb.sys_chunk_array[0..fs.sb.sys_chunk_array_size]) catch |err| {
        try report.record(allocator, 2, false, "failed to parse superblock sys_chunk_array: {s}", .{@errorName(err)});
    };

    var chunk_tree_chunks: std.ArrayList(ondisk.ChunkItem) = .empty;
    defer {
        for (chunk_tree_chunks.items) |*ch| ch.deinit(allocator);
        chunk_tree_chunks.deinit(allocator);
    }
    var dev_items: std.AutoHashMapUnmanaged(u64, ondisk.DevItem) = .empty;
    defer dev_items.deinit(allocator);

    {
        const ChunkScanCtx = struct {
            alloc: std.mem.Allocator,
            chunks: *std.ArrayList(ondisk.ChunkItem),
            devs_map: *std.AutoHashMapUnmanaged(u64, ondisk.DevItem),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type == c.dev_item_key) {
                    const di = try ondisk.DevItem.parse(item.data);
                    try ctx.devs_map.put(ctx.alloc, di.devid, di);
                } else if (item.key.key_type == c.chunk_item_key) {
                    const parsed = try ondisk.ChunkItem.parse(ctx.alloc, item.key.offset, item.data);
                    try ctx.chunks.append(ctx.alloc, parsed.item);
                }
            }
        };
        var cctx: ChunkScanCtx = .{ .alloc = allocator, .chunks = &chunk_tree_chunks, .devs_map = &dev_items };
        fs.scanRange(
            fs.sb.chunk_root,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &cctx,
            ChunkScanCtx.onItem,
        ) catch |err| {
            try report.record(allocator, 2, false, "failed to scan CHUNK_TREE: {s}", .{@errorName(err)});
        };
    }

    // Check sys_chunk_array <-> CHUNK_TREE SYSTEM chunks bijection.
    for (sys_cm.chunks.items) |sch| {
        var matched = false;
        for (chunk_tree_chunks.items) |tch| {
            if (tch.logical == sch.logical) {
                matched = chunksEqual(sch, tch);
                break;
            }
        }
        if (!matched) {
            try report.record(allocator, 2, false, "sys_chunk_array chunk logical=0x{x} missing or mismatched in CHUNK_TREE", .{sch.logical});
        }
    }
    for (chunk_tree_chunks.items) |tch| {
        if ((tch.chunk_type & c.block_group_system) == 0) continue;
        var matched = false;
        for (sys_cm.chunks.items) |sch| {
            if (sch.logical == tch.logical and chunksEqual(sch, tch)) {
                matched = true;
                break;
            }
        }
        if (!matched) {
            try report.record(allocator, 2, false, "CHUNK_TREE SYSTEM chunk logical=0x{x} missing from sys_chunk_array", .{tch.logical});
        }
    }

    // Check CHUNK_ITEM logical non-overlap & validity.
    for (chunk_tree_chunks.items, 0..) |ch, idx| {
        if (ch.length == 0 or ch.stripe_len == 0 or ch.num_stripes == 0) {
            try report.record(allocator, 2, false, "invalid CHUNK_ITEM logical=0x{x} len={d} stripes={d}", .{ ch.logical, ch.length, ch.num_stripes });
        }
        if (idx > 0) {
            const prev = chunk_tree_chunks.items[idx - 1];
            if (prev.logical + prev.length > ch.logical) {
                try report.record(allocator, 2, false, "overlapping CHUNK_ITEMs [0x{x}..0x{x}) and 0x{x}", .{
                    prev.logical,
                    prev.logical + prev.length,
                    ch.logical,
                });
            }
        }
    }

    // Scan DEV_TREE DEV_EXTENTs and cross-check against CHUNK_ITEM stripes.
    const DevExtKey = struct { devid: u64, offset: u64 };
    const DevExtVal = struct { length: u64, chunk_offset: u64, matched: bool = false };
    var dev_extents: std.AutoHashMapUnmanaged(DevExtKey, DevExtVal) = .empty;
    defer dev_extents.deinit(allocator);
    var per_dev_spans: std.AutoHashMapUnmanaged(u64, std.ArrayList(Interval)) = .empty;
    defer {
        var it = per_dev_spans.valueIterator();
        while (it.next()) |lst| lst.deinit(allocator);
        per_dev_spans.deinit(allocator);
    }

    {
        const DevExtScanCtx = struct {
            alloc: std.mem.Allocator,
            map: *std.AutoHashMapUnmanaged(DevExtKey, DevExtVal),
            spans: *std.AutoHashMapUnmanaged(u64, std.ArrayList(Interval)),
            report: *CheckReport,
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.dev_extent_key) return;
                const de = extent_ondisk.DevExtent.parse(item.data) catch {
                    try ctx.report.record(ctx.alloc, 2, false, "corrupt DEV_EXTENT key ({d}, 0x{x})", .{ item.key.objectid, item.key.offset });
                    return;
                };
                try ctx.map.put(ctx.alloc, .{ .devid = item.key.objectid, .offset = item.key.offset }, .{
                    .length = de.length,
                    .chunk_offset = de.chunk_offset,
                });
                const gop = try ctx.spans.getOrPut(ctx.alloc, item.key.objectid);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(ctx.alloc, .{ .start = item.key.offset, .end = item.key.offset + de.length });
            }
        };
        var dctx: DevExtScanCtx = .{ .alloc = allocator, .map = &dev_extents, .spans = &per_dev_spans, .report = &report };
        fs.scanRange(
            fs.dev_root.bytenr,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &dctx,
            DevExtScanCtx.onItem,
        ) catch |err| {
            try report.record(allocator, 2, false, "failed to scan DEV_TREE: {s}", .{@errorName(err)});
        };
    }

    // Check physical DEV_EXTENT non-overlap per device.
    {
        var pit = per_dev_spans.iterator();
        while (pit.next()) |entry| {
            const devid = entry.key_ptr.*;
            const list = entry.value_ptr.*;
            std.mem.sort(Interval, list.items, {}, Interval.lessThan);
            if (list.items.len > 1) {
                for (1..list.items.len) |i| {
                    if (list.items[i - 1].end > list.items[i].start) {
                        try report.record(allocator, 2, false, "overlapping DEV_EXTENTs on devid={d} at 0x{x}", .{ devid, list.items[i].start });
                    }
                }
            }
        }
    }

    // Cross-check each CHUNK_ITEM stripe against DEV_EXTENT & device bounds, and accumulate actual DEV_ITEM.bytes_used.
    var actual_dev_used: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer actual_dev_used.deinit(allocator);
    for (chunk_tree_chunks.items) |ch| {
        const s_len = stripeByteLen(ch);
        for (ch.stripes) |s| {
            const gop = try actual_dev_used.getOrPut(allocator, s.devid);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += s_len;

            if (dev_items.get(s.devid)) |di| {
                if (s.offset + s_len > di.total_bytes) {
                    try report.record(allocator, 2, false, "chunk 0x{x} stripe on devid={d} [0x{x}..0x{x}) exceeds total_bytes={d}", .{
                        ch.logical,
                        s.devid,
                        s.offset,
                        s.offset + s_len,
                        di.total_bytes,
                    });
                }
            } else {
                try report.record(allocator, 2, false, "chunk 0x{x} references unknown devid={d}", .{ ch.logical, s.devid });
            }

            if (dev_extents.getPtr(.{ .devid = s.devid, .offset = s.offset })) |dev_ext| {
                if (dev_ext.length != s_len or dev_ext.chunk_offset != ch.logical) {
                    try report.record(allocator, 2, false, "DEV_EXTENT (devid={d}, off=0x{x}) mismatches chunk 0x{x}", .{ s.devid, s.offset, ch.logical });
                }
                dev_ext.matched = true;
            } else {
                try report.record(allocator, 2, false, "missing DEV_EXTENT for chunk 0x{x} stripe (devid={d}, off=0x{x})", .{ ch.logical, s.devid, s.offset });
            }
        }
    }
    {
        var de_it = dev_extents.iterator();
        while (de_it.next()) |e| {
            if (!e.value_ptr.matched) {
                try report.record(allocator, 2, false, "orphan DEV_EXTENT (devid={d}, off=0x{x}, len={d}) has no matching chunk stripe", .{
                    e.key_ptr.devid,
                    e.key_ptr.offset,
                    e.value_ptr.length,
                });
            }
        }
    }
    {
        var di_it = dev_items.iterator();
        while (di_it.next()) |e| {
            const devid = e.key_ptr.*;
            const di = e.value_ptr.*;
            const expected_used = actual_dev_used.get(devid) orelse 0;
            if (di.bytes_used != expected_used) {
                if (can_meta_repair) {
                    try pending.dev_used_fixes.put(allocator, devid, expected_used);
                }
                try recordDeferredRepair(
                    &report,
                    &pending,
                    allocator,
                    can_meta_repair,
                    2,
                    "DEV_ITEM devid={d} bytes_used={d} mismatches actual stripe sum={d}",
                    .{ devid, di.bytes_used, expected_used },
                );
            }
        }
    }

    // =========================================================================
    // Dimension 7 (also feeds exact DATA extent refs & NODATASUM info to Dims 4 & 6):
    // FS Trees metadata reconciliation + ROOT_REF <-> ROOT_BACKREF
    // =========================================================================
    // 7a. ROOT_REF <-> ROOT_BACKREF bidirectional check.
    for (root_refs.items) |rr| {
        if (!all_root_ids.contains(rr.child_sv)) {
            try report.record(allocator, 7, false, "ROOT_REF ({d} -> {d}) references missing subvolume ROOT_ITEM", .{ rr.parent_sv, rr.child_sv });
        }
        var found = false;
        for (root_backrefs.items) |br| {
            if (br.parent_sv == rr.parent_sv and br.child_sv == rr.child_sv and
                br.dirid == rr.dirid and br.sequence == rr.sequence and std.mem.eql(u8, br.name, rr.name))
            {
                found = true;
                break;
            }
        }
        if (!found) {
            try report.record(allocator, 7, false, "ROOT_REF ({d} -> {d} '{s}') missing matching ROOT_BACKREF", .{ rr.parent_sv, rr.child_sv, rr.name });
        }
    }
    for (root_backrefs.items) |br| {
        if (!all_root_ids.contains(br.child_sv)) {
            try report.record(allocator, 7, false, "ROOT_BACKREF ({d} <- {d}) references missing subvolume ROOT_ITEM", .{ br.child_sv, br.parent_sv });
        }
        var found = false;
        for (root_refs.items) |rr| {
            if (rr.parent_sv == br.parent_sv and rr.child_sv == br.child_sv and
                rr.dirid == br.dirid and rr.sequence == br.sequence and std.mem.eql(u8, rr.name, br.name))
            {
                found = true;
                break;
            }
        }
        if (!found) {
            try report.record(allocator, 7, false, "ROOT_BACKREF ({d} <- {d} '{s}') missing matching ROOT_REF", .{ br.child_sv, br.parent_sv, br.name });
        }
    }

    // Track unique DATA extent refs (deduplicated per physical leaf block bytenr to match Btrfs COW snapshot accounting!)
    // ZIG-CHECK-PREALLOC: Separate physical space/ref accounting (REG + PREALLOC) from checksum-required
    // written ranges (ONLY datasum REG extents: full physical span for compressed, referenced [off..off+num_bytes) for uncompressed).
    const DataRefKey = struct { bytenr: u64, length: u64 };
    const DataRefAcc = struct {
        refs: u64 = 0,
        has_datasum: bool = false,
        has_nodatasum: bool = false,
        csum_ranges: std.ArrayList(alloc_mod.Interval) = .empty,
    };
    var actual_data_refs: std.AutoHashMapUnmanaged(DataRefKey, DataRefAcc) = .empty;
    defer {
        var dit = actual_data_refs.valueIterator();
        while (dit.next()) |acc| acc.csum_ranges.deinit(allocator);
        actual_data_refs.deinit(allocator);
    }
    var counted_data_leaves: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer counted_data_leaves.deinit(allocator);

    // Helper to collect unique physical leaf DATA extent references from a subvolume or DATA_RELOC_TREE.
    const collectLeafDataRefs = struct {
        fn walkTree(
            alloc: std.mem.Allocator,
            f: *FS,
            bytenr: u64,
            inode_flags_map: *const std.AutoHashMapUnmanaged(u64, u64),
            counted: *std.AutoHashMapUnmanaged(u64, void),
            acc: *std.AutoHashMapUnmanaged(DataRefKey, DataRefAcc),
        ) anyerror!void {
            if (bytenr == 0) return;
            const blk = f.readNode(bytenr) catch return;
            defer blk.release();
            if (blk.header.level > 0) {
                for (0..blk.header.nritems) |i| {
                    try walkTree(alloc, f, blk.keyPtr(i).blockptr, inode_flags_map, counted, acc);
                }
                return;
            }
            if (counted.contains(bytenr)) return;
            try counted.put(alloc, bytenr, {});
            const ss: u64 = f.sb.sectorsize;
            for (0..blk.header.nritems) |i| {
                const it = blk.leafItem(i);
                if (it.key.key_type != c.extent_data_key) continue;
                const fe = ondisk.FileExtent.parse(it.key.offset, it.data) catch continue;
                if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                    const gop = try acc.getOrPut(alloc, .{ .bytenr = fe.disk_bytenr, .length = fe.disk_num_bytes });
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    gop.value_ptr.refs += 1;
                    // Unwritten PREALLOC extents count toward physical refs/space but MUST NOT require CSUM_TREE coverage!
                    if (fe.extent_type == c.file_extent_prealloc) continue;
                    const fl = inode_flags_map.get(it.key.objectid) orelse 0;
                    if ((fl & c.inode_nodatasum) != 0) {
                        gop.value_ptr.has_nodatasum = true;
                    } else {
                        gop.value_ptr.has_datasum = true;
                        const span_start: u64 = if (fe.compression != c.compress_none)
                            fe.disk_bytenr
                        else
                            ((fe.disk_bytenr + fe.offset) / ss) * ss;
                        const span_end: u64 = if (fe.compression != c.compress_none)
                            fe.disk_bytenr + fe.disk_num_bytes
                        else
                            @min(fe.disk_bytenr + fe.disk_num_bytes, alloc_mod.alignUp(fe.disk_bytenr + fe.offset + fe.num_bytes, ss));
                        if (span_end > span_start) {
                            try alloc_mod.insertInterval(alloc, &gop.value_ptr.csum_ranges, .{ .start = span_start, .end = span_end });
                        }
                    }
                }
            }
        }
    }.walkTree;

    // Sort subvolume IDs deterministically.
    var sv_id_list: std.ArrayList(u64) = .empty;
    defer sv_id_list.deinit(allocator);
    {
        var sit = subvol_roots.keyIterator();
        while (sit.next()) |id_ptr| try sv_id_list.append(allocator, id_ptr.*);
        std.mem.sort(u64, sv_id_list.items, {}, std.sort.asc(u64));
    }

    for (sv_id_list.items) |sv_id| {
        const ri = subvol_roots.get(sv_id).?;
        if (ri.bytenr == 0) continue;

        const DirEntryInfo = struct {
            location: ondisk.DiskKey,
            file_type: u8,
            name: []u8,
        };
        const DirMapKey = struct { dir_ino: u64, name: []const u8 };
        const DirMapCtx = struct {
            pub fn hash(_: @This(), k: DirMapKey) u64 {
                var h = std.hash.Wyhash.init(0);
                h.update(std.mem.asBytes(&k.dir_ino));
                h.update(k.name);
                return h.final();
            }
            pub fn eql(_: @This(), a: DirMapKey, b: DirMapKey) bool {
                return a.dir_ino == b.dir_ino and std.mem.eql(u8, a.name, b.name);
            }
        };

        const FileExtBrief = struct {
            file_offset: u64,
            num_bytes: u64,
            ram_bytes: u64,
            extent_type: u8,
            disk_bytenr: u64,
        };

        var inodes: std.AutoHashMapUnmanaged(u64, ondisk.InodeItem) = .empty;
        defer inodes.deinit(allocator);
        var inode_flags: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer inode_flags.deinit(allocator);
        var orphans: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer orphans.deinit(allocator);
        var dir_items: std.HashMapUnmanaged(DirMapKey, DirEntryInfo, DirMapCtx, 80) = .empty;
        defer {
            var it = dir_items.valueIterator();
            while (it.next()) |v| allocator.free(v.name);
            dir_items.deinit(allocator);
        }
        var dir_indexes: std.HashMapUnmanaged(DirMapKey, DirEntryInfo, DirMapCtx, 80) = .empty;
        defer {
            var it = dir_indexes.valueIterator();
            while (it.next()) |v| allocator.free(v.name);
            dir_indexes.deinit(allocator);
        }
        var inode_extents: std.AutoHashMapUnmanaged(u64, std.ArrayList(FileExtBrief)) = .empty;
        defer {
            var it = inode_extents.valueIterator();
            while (it.next()) |lst| lst.deinit(allocator);
            inode_extents.deinit(allocator);
        }

        const SvScanCtx = struct {
            alloc: std.mem.Allocator,
            fs: *const FS,
            check_data: bool,
            sv_id: u64,
            inodes: *std.AutoHashMapUnmanaged(u64, ondisk.InodeItem),
            flags: *std.AutoHashMapUnmanaged(u64, u64),
            orphans: *std.AutoHashMapUnmanaged(u64, void),
            dir_items: *std.HashMapUnmanaged(DirMapKey, DirEntryInfo, DirMapCtx, 80),
            dir_indexes: *std.HashMapUnmanaged(DirMapKey, DirEntryInfo, DirMapCtx, 80),
            extents: *std.AutoHashMapUnmanaged(u64, std.ArrayList(FileExtBrief)),
            report: *CheckReport,

            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                switch (item.key.key_type) {
                    c.inode_item_key => {
                        const in = ondisk.InodeItem.parse(item.data) catch {
                            try ctx.report.record(ctx.alloc, 7, false, "subvol {d} corrupt INODE_ITEM ino={d}", .{ ctx.sv_id, item.key.objectid });
                            return;
                        };
                        try ctx.inodes.put(ctx.alloc, item.key.objectid, in);
                        try ctx.flags.put(ctx.alloc, item.key.objectid, in.flags);
                    },
                    c.orphan_item_key => {
                        try ctx.orphans.put(ctx.alloc, item.key.offset, {});
                    },
                    c.dir_item_key => {
                        const dis = ondisk.DirItem.parseAll(ctx.alloc, item.data) catch {
                            try ctx.report.record(ctx.alloc, 7, false, "subvol {d} corrupt DIR_ITEM dir={d}", .{ ctx.sv_id, item.key.objectid });
                            return;
                        };
                        defer ctx.alloc.free(dis);
                        for (dis) |di| {
                            const name_dup = try ctx.alloc.dupe(u8, di.name);
                            const mk: DirMapKey = .{ .dir_ino = item.key.objectid, .name = name_dup };
                            const gop = ctx.dir_items.getOrPut(ctx.alloc, mk) catch |err| {
                                ctx.alloc.free(name_dup);
                                return err;
                            };
                            if (gop.found_existing) {
                                ctx.alloc.free(name_dup);
                                gop.value_ptr.location = di.location;
                                gop.value_ptr.file_type = di.file_type;
                            } else {
                                gop.key_ptr.* = mk;
                                gop.value_ptr.* = .{
                                    .location = di.location,
                                    .file_type = di.file_type,
                                    .name = name_dup,
                                };
                            }
                        }
                    },
                    c.dir_index_key => {
                        const dis = ondisk.DirItem.parseAll(ctx.alloc, item.data) catch {
                            try ctx.report.record(ctx.alloc, 7, false, "subvol {d} corrupt DIR_INDEX dir={d}", .{ ctx.sv_id, item.key.objectid });
                            return;
                        };
                        defer ctx.alloc.free(dis);
                        for (dis) |di| {
                            const name_dup = try ctx.alloc.dupe(u8, di.name);
                            const mk: DirMapKey = .{ .dir_ino = item.key.objectid, .name = name_dup };
                            const gop = ctx.dir_indexes.getOrPut(ctx.alloc, mk) catch |err| {
                                ctx.alloc.free(name_dup);
                                return err;
                            };
                            if (gop.found_existing) {
                                ctx.alloc.free(name_dup);
                                gop.value_ptr.location = di.location;
                                gop.value_ptr.file_type = di.file_type;
                            } else {
                                gop.key_ptr.* = mk;
                                gop.value_ptr.* = .{
                                    .location = di.location,
                                    .file_type = di.file_type,
                                    .name = name_dup,
                                };
                            }
                        }
                    },
                    c.extent_data_key => {
                        const fe = ondisk.FileExtent.parse(item.key.offset, item.data) catch {
                            try ctx.report.record(ctx.alloc, 7, false, "subvol {d} corrupt EXTENT_DATA ino={d} off={d}", .{ ctx.sv_id, item.key.objectid, item.key.offset });
                            return;
                        };
                        if (fe.extent_type == c.file_extent_inline) {
                            const ss: u64 = ctx.fs.sb.sectorsize;
                            if (fe.file_offset != 0) {
                                try ctx.report.record(ctx.alloc, 7, false, "subvol {d} ino={d} inline extent at non-zero offset {d}", .{ ctx.sv_id, item.key.objectid, fe.file_offset });
                            }
                            if (fe.ram_bytes == 0) {
                                try ctx.report.record(ctx.alloc, 7, false, "subvol {d} ino={d} inline extent has zero ram_bytes", .{ ctx.sv_id, item.key.objectid });
                            } else if (fe.ram_bytes > ss) {
                                try ctx.report.record(ctx.alloc, 7, false, "subvol {d} ino={d} inline extent ram_bytes={d} exceeds sectorsize={d}", .{ ctx.sv_id, item.key.objectid, fe.ram_bytes, ss });
                            }
                            if (fe.compression == c.compress_none) {
                                if (fe.inline_data.len != fe.ram_bytes) {
                                    try ctx.report.record(ctx.alloc, 7, false, "subvol {d} ino={d} uncompressed inline extent len={d} != ram_bytes={d}", .{ ctx.sv_id, item.key.objectid, fe.inline_data.len, fe.ram_bytes });
                                }
                            } else {
                                if (fe.compression == c.compress_zstd and (ctx.fs.sb.incompat_flags & c.incompat_compress_zstd) == 0) {
                                    try ctx.report.record(ctx.alloc, 7, false, "subvol {d} ino={d} zstd inline extent missing INCOMPAT_COMPRESS_ZSTD", .{ ctx.sv_id, item.key.objectid });
                                }
                                if (fe.compression == c.compress_lzo and (ctx.fs.sb.incompat_flags & c.incompat_compress_lzo) == 0) {
                                    try ctx.report.record(ctx.alloc, 7, false, "subvol {d} ino={d} lzo inline extent missing INCOMPAT_COMPRESS_LZO", .{ ctx.sv_id, item.key.objectid });
                                }
                                if (ctx.check_data and fe.ram_bytes > 0 and fe.ram_bytes <= ss) {
                                    if (compress.decompressExtent(ctx.alloc, fe.compression, fe.inline_data, @intCast(fe.ram_bytes), @intCast(ss))) |dec| {
                                        defer ctx.alloc.free(dec);
                                        if (dec.len != fe.ram_bytes) {
                                            try ctx.report.record(ctx.alloc, 6, false, "subvol {d} ino={d} compressed inline extent decoded {d} != ram_bytes {d}", .{ ctx.sv_id, item.key.objectid, dec.len, fe.ram_bytes });
                                        }
                                    } else |err| {
                                        try ctx.report.record(ctx.alloc, 6, false, "subvol {d} ino={d} corrupt compressed inline extent ({s})", .{ ctx.sv_id, item.key.objectid, @errorName(err) });
                                    }
                                }
                            }
                        }
                        const gop = try ctx.extents.getOrPut(ctx.alloc, item.key.objectid);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(ctx.alloc, .{
                            .file_offset = fe.file_offset,
                            .num_bytes = fe.num_bytes,
                            .ram_bytes = fe.ram_bytes,
                            .extent_type = fe.extent_type,
                            .disk_bytenr = fe.disk_bytenr,
                        });
                    },
                    else => {},
                }
            }
        };

        var sv_ctx: SvScanCtx = .{
            .alloc = allocator,
            .fs = fs,
            .check_data = opts.check_data,
            .sv_id = sv_id,
            .inodes = &inodes,
            .flags = &inode_flags,
            .orphans = &orphans,
            .dir_items = &dir_items,
            .dir_indexes = &dir_indexes,
            .extents = &inode_extents,
            .report = &report,
        };
        fs.scanRange(
            ri.bytenr,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sv_ctx,
            SvScanCtx.onItem,
        ) catch |err| {
            try report.record(allocator, 7, false, "failed to scan subvol {d}: {s}", .{ sv_id, @errorName(err) });
            continue;
        };

        // Collect unique physical leaf DATA extent refs for Dimension 4 & 6.
        try collectLeafDataRefs(allocator, fs, ri.bytenr, &inode_flags, &counted_data_leaves, &actual_data_refs);

        // Compute per-dir expected size and per-inode link counts from DIR_ITEMs while verifying DIR_ITEM <-> DIR_INDEX.
        var dir_expected_size: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer dir_expected_size.deinit(allocator);
        var inode_actual_links: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer inode_actual_links.deinit(allocator);

        {
            var dit = dir_items.iterator();
            while (dit.next()) |e| {
                const mk = e.key_ptr.*;
                const val = e.value_ptr.*;
                if (dir_indexes.get(mk)) |idx_val| {
                    if (idx_val.location.order(val.location) != .eq or idx_val.file_type != val.file_type) {
                        try report.record(allocator, 7, false, "subvol {d} dir {d} entry '{s}' DIR_ITEM mismatches DIR_INDEX", .{ sv_id, mk.dir_ino, mk.name });
                    }
                } else {
                    try report.record(allocator, 7, false, "subvol {d} dir {d} entry '{s}' present in DIR_ITEM but missing in DIR_INDEX", .{ sv_id, mk.dir_ino, mk.name });
                }

                const dgop = try dir_expected_size.getOrPut(allocator, mk.dir_ino);
                if (!dgop.found_existing) dgop.value_ptr.* = 0;
                dgop.value_ptr.* += @as(u64, mk.name.len) * 2;

                if (val.location.key_type == c.inode_item_key and val.location.objectid != c.empty_subvol_dir_objectid) {
                    if (!inodes.contains(val.location.objectid)) {
                        try report.record(allocator, 7, false, "subvol {d} dir {d} entry '{s}' points to missing inode {d}", .{
                            sv_id,
                            mk.dir_ino,
                            mk.name,
                            val.location.objectid,
                        });
                    }
                    const lgop = try inode_actual_links.getOrPut(allocator, val.location.objectid);
                    if (!lgop.found_existing) lgop.value_ptr.* = 0;
                    lgop.value_ptr.* += 1;
                }
            }
        }
        {
            var iit = dir_indexes.iterator();
            while (iit.next()) |e| {
                const mk = e.key_ptr.*;
                if (!dir_items.contains(mk)) {
                    try report.record(allocator, 7, false, "subvol {d} dir {d} entry '{s}' present in DIR_INDEX but missing in DIR_ITEM", .{ sv_id, mk.dir_ino, mk.name });
                }
            }
        }

        // Reconcile every inode: nlink, dir size, file nbytes, non-overlapping extents.
        var ino_it = inodes.iterator();
        while (ino_it.next()) |e| {
            const ino = e.key_ptr.*;
            const in = e.value_ptr.*;
            if (orphans.contains(ino)) continue;

            const fix_key: InodeFixKey = .{ .subvol_id = sv_id, .ino = ino };
            if (in.isDir()) {
                // Btrfs directory nlink is always 1.
                if (in.nlink != 1) {
                    if (can_meta_repair) {
                        const fg = try pending.inode_fixes.getOrPut(allocator, fix_key);
                        if (!fg.found_existing) fg.value_ptr.* = .{};
                        fg.value_ptr.fix_nlink = 1;
                    }
                    try recordDeferredRepair(
                        &report,
                        &pending,
                        allocator,
                        can_meta_repair,
                        7,
                        "subvol {d} dir inode {d} nlink={d} expected=1",
                        .{ sv_id, ino, in.nlink },
                    );
                }
                const exp_dir_size = dir_expected_size.get(ino) orelse 0;
                if (in.size != exp_dir_size) {
                    if (can_meta_repair) {
                        const fg = try pending.inode_fixes.getOrPut(allocator, fix_key);
                        if (!fg.found_existing) fg.value_ptr.* = .{};
                        fg.value_ptr.fix_size = exp_dir_size;
                    }
                    try recordDeferredRepair(
                        &report,
                        &pending,
                        allocator,
                        can_meta_repair,
                        7,
                        "subvol {d} dir inode {d} size={d} mismatches sum(2*len(name))={d}",
                        .{ sv_id, ino, in.size, exp_dir_size },
                    );
                }
            } else {
                const exp_links: u32 = inode_actual_links.get(ino) orelse 0;
                if (in.nlink != exp_links) {
                    if (can_meta_repair) {
                        const fg = try pending.inode_fixes.getOrPut(allocator, fix_key);
                        if (!fg.found_existing) fg.value_ptr.* = .{};
                        fg.value_ptr.fix_nlink = exp_links;
                    }
                    try recordDeferredRepair(
                        &report,
                        &pending,
                        allocator,
                        can_meta_repair,
                        7,
                        "subvol {d} inode {d} nlink={d} mismatches actual dir links={d}",
                        .{ sv_id, ino, in.nlink, exp_links },
                    );
                }

                var exp_nbytes: u64 = 0;
                if (inode_extents.getPtr(ino)) |ext_list| {
                    std.mem.sort(FileExtBrief, ext_list.items, {}, struct {
                        fn lt(_: void, a: FileExtBrief, b: FileExtBrief) bool {
                            return a.file_offset < b.file_offset;
                        }
                    }.lt);
                    for (ext_list.items, 0..) |fe, idx| {
                        if (fe.extent_type != c.file_extent_inline) {
                            if ((fe.file_offset % sector_size) != 0 or (fe.num_bytes % sector_size) != 0) {
                                try report.record(allocator, 7, false, "subvol {d} inode {d} extent at off={d} len={d} unaligned to sectorsize={d}", .{
                                    sv_id,
                                    ino,
                                    fe.file_offset,
                                    fe.num_bytes,
                                    sector_size,
                                });
                            }
                        }
                        if (idx > 0) {
                            const prev = ext_list.items[idx - 1];
                            if (prev.file_offset + prev.num_bytes > fe.file_offset) {
                                try report.record(allocator, 7, false, "subvol {d} inode {d} overlapping file extents [0x{x}..0x{x}) and 0x{x}", .{
                                    sv_id,
                                    ino,
                                    prev.file_offset,
                                    prev.file_offset + prev.num_bytes,
                                    fe.file_offset,
                                });
                            }
                        }
                        switch (fe.extent_type) {
                            c.file_extent_inline => exp_nbytes += fe.ram_bytes,
                            c.file_extent_reg, c.file_extent_prealloc => {
                                if (fe.disk_bytenr != 0) exp_nbytes += fe.num_bytes;
                            },
                            else => {},
                        }
                    }
                }
                if (in.nbytes != exp_nbytes) {
                    if (can_meta_repair) {
                        const fg = try pending.inode_fixes.getOrPut(allocator, fix_key);
                        if (!fg.found_existing) fg.value_ptr.* = .{};
                        fg.value_ptr.fix_nbytes = exp_nbytes;
                    }
                    try recordDeferredRepair(
                        &report,
                        &pending,
                        allocator,
                        can_meta_repair,
                        7,
                        "subvol {d} inode {d} nbytes={d} mismatches actual extents={d}",
                        .{ sv_id, ino, in.nbytes, exp_nbytes },
                    );
                }
            }
        }
    }

    // Also include DATA_RELOC_TREE leaves if any data extents live there.
    for (root_targets.items) |rt| {
        if (rt.owner == c.data_reloc_tree_objectid and rt.bytenr != 0) {
            var empty_flags: std.AutoHashMapUnmanaged(u64, u64) = .empty;
            try collectLeafDataRefs(allocator, fs, rt.bytenr, &empty_flags, &counted_data_leaves, &actual_data_refs);
        }
    }

    // =========================================================================
    // Dimension 4: EXTENT_TREE & BLOCK_GROUP_ITEM reconciliation
    // =========================================================================
    const bgs = fs.loadBlockGroupsLocked(allocator) catch |err| blk: {
        try report.record(allocator, 4, false, "failed to load block groups: {s}", .{@errorName(err)});
        break :blk try allocator.alloc(ondisk.BlockGroupItem, 0);
    };
    defer allocator.free(bgs);
    std.mem.sort(ondisk.BlockGroupItem, bgs, {}, struct {
        fn lt(_: void, a: ondisk.BlockGroupItem, b: ondisk.BlockGroupItem) bool {
            return a.start < b.start;
        }
    }.lt);

    // Verify 1:1 correspondence between CHUNK_TREE chunks and BLOCK_GROUP_ITEMs.
    for (chunk_tree_chunks.items) |ch| {
        var found = false;
        for (bgs) |bg| {
            if (bg.start == ch.logical and bg.length == ch.length and bg.flags == ch.chunk_type) {
                found = true;
                break;
            }
        }
        if (!found) {
            try report.record(allocator, 4, false, "CHUNK_ITEM 0x{x} missing matching BLOCK_GROUP_ITEM", .{ch.logical});
        }
    }
    for (bgs) |bg| {
        var found = false;
        for (chunk_tree_chunks.items) |ch| {
            if (ch.logical == bg.start and ch.length == bg.length and ch.chunk_type == bg.flags) {
                found = true;
                break;
            }
        }
        if (!found) {
            try report.record(allocator, 4, false, "BLOCK_GROUP_ITEM 0x{x} has no matching CHUNK_ITEM", .{bg.start});
        }
    }

    const ExtRec = struct {
        bytenr: u64,
        length: u64,
        refs: u64,
        flags: u64,
        inline_ref_sum: u64,
        keyed_ref_sum: u64 = 0,
    };
    var ext_list: std.ArrayList(ExtRec) = .empty;
    defer ext_list.deinit(allocator);
    var ext_idx_by_addr: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer ext_idx_by_addr.deinit(allocator);
    var keyed_refs_by_addr: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    defer keyed_refs_by_addr.deinit(allocator);

    {
        const ExtScanCtx = struct {
            alloc: std.mem.Allocator,
            node_size: u64,
            list: *std.ArrayList(ExtRec),
            idx_map: *std.AutoHashMapUnmanaged(u64, usize),
            keyed_map: *std.AutoHashMapUnmanaged(u64, u64),
            report: *CheckReport,

            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                switch (item.key.key_type) {
                    c.extent_item_key, c.metadata_item_key => {
                        var ei = extent_ondisk.ExtentItem.parse(ctx.alloc, item.key, item.data, ctx.node_size) catch {
                            try ctx.report.record(ctx.alloc, 4, false, "corrupt EXTENT/METADATA item at 0x{x}", .{item.key.objectid});
                            return;
                        };
                        defer ei.deinit(ctx.alloc);
                        var sum_refs: u64 = 0;
                        for (ei.inline_refs.items) |r| {
                            switch (r.ref_type) {
                                c.tree_block_ref_key, c.shared_block_ref_key => sum_refs += 1,
                                c.extent_data_ref_key => sum_refs += r.data_count,
                                c.shared_data_ref_key => sum_refs += r.shared_count,
                                c.extent_owner_ref_key => {}, // squota owner tag does not contribute to ei.refs
                                else => {},
                            }
                        }
                        const idx = ctx.list.items.len;
                        try ctx.list.append(ctx.alloc, .{
                            .bytenr = ei.bytenr,
                            .length = ei.length,
                            .refs = ei.refs,
                            .flags = ei.flags,
                            .inline_ref_sum = sum_refs,
                        });
                        try ctx.idx_map.put(ctx.alloc, ei.bytenr, idx);
                    },
                    c.tree_block_ref_key, c.shared_block_ref_key => {
                        const gop = try ctx.keyed_map.getOrPut(ctx.alloc, item.key.objectid);
                        if (!gop.found_existing) gop.value_ptr.* = 0;
                        gop.value_ptr.* += 1;
                    },
                    c.extent_data_ref_key => {
                        const kr = extent_ondisk.parseKeyedExtentDataRef(item.data) catch {
                            try ctx.report.record(ctx.alloc, 4, false, "corrupt keyed EXTENT_DATA_REF at 0x{x}", .{item.key.objectid});
                            return;
                        };
                        const gop = try ctx.keyed_map.getOrPut(ctx.alloc, item.key.objectid);
                        if (!gop.found_existing) gop.value_ptr.* = 0;
                        gop.value_ptr.* += kr.data_count;
                    },
                    c.shared_data_ref_key => {
                        if (item.data.len < 4) {
                            try ctx.report.record(ctx.alloc, 4, false, "corrupt keyed SHARED_DATA_REF at 0x{x}", .{item.key.objectid});
                            return;
                        }
                        const cnt = std.mem.readInt(u32, item.data[0..4], .little);
                        const gop = try ctx.keyed_map.getOrPut(ctx.alloc, item.key.objectid);
                        if (!gop.found_existing) gop.value_ptr.* = 0;
                        gop.value_ptr.* += cnt;
                    },
                    else => {},
                }
            }
        };
        var ectx: ExtScanCtx = .{
            .alloc = allocator,
            .node_size = node_size,
            .list = &ext_list,
            .idx_map = &ext_idx_by_addr,
            .keyed_map = &keyed_refs_by_addr,
            .report = &report,
        };
        fs.scanRange(
            fs.extent_root.bytenr,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &ectx,
            ExtScanCtx.onItem,
        ) catch |err| {
            try report.record(allocator, 4, false, "failed to scan EXTENT_TREE: {s}", .{@errorName(err)});
        };
    }

    // Per-BG allocated intervals (for BG.used, sb.bytes_used, and Dim 5 FST reconciliation).
    const bg_allocs = try allocator.alloc(std.ArrayList(Interval), bgs.len);
    defer {
        for (bg_allocs) |*lst| lst.deinit(allocator);
        allocator.free(bg_allocs);
    }
    for (bg_allocs) |*lst| lst.* = .empty;

    const findBgIdx = struct {
        fn call(list: []const ondisk.BlockGroupItem, addr: u64) ?usize {
            var lo: usize = 0;
            var hi: usize = list.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (list[mid].start <= addr) lo = mid + 1 else hi = mid;
            }
            if (lo == 0) return null;
            const i = lo - 1;
            if (addr >= list[i].start and addr < list[i].start + list[i].length) return i;
            return null;
        }
    }.call;

    std.mem.sort(ExtRec, ext_list.items, {}, struct {
        fn lt(_: void, a: ExtRec, b: ExtRec) bool {
            return a.bytenr < b.bytenr;
        }
    }.lt);
    // Rebuild idx map after sorting.
    ext_idx_by_addr.clearRetainingCapacity();
    for (ext_list.items, 0..) |*er, idx| {
        er.keyed_ref_sum = keyed_refs_by_addr.get(er.bytenr) orelse 0;
        try ext_idx_by_addr.put(allocator, er.bytenr, idx);
    }

    for (ext_list.items, 0..) |er, idx| {
        if (idx > 0) {
            const prev = ext_list.items[idx - 1];
            if (prev.bytenr + prev.length > er.bytenr) {
                try report.record(allocator, 4, false, "EXTENT_TREE overlapping extents [0x{x}..0x{x}) and 0x{x}", .{
                    prev.bytenr,
                    prev.bytenr + prev.length,
                    er.bytenr,
                });
            }
        }
        const total_recorded_refs = er.inline_ref_sum + er.keyed_ref_sum;
        if (er.refs == 0 or er.refs != total_recorded_refs) {
            try report.record(allocator, 4, false, "extent 0x{x} refs={d} mismatches recorded ref items sum={d}", .{
                er.bytenr,
                er.refs,
                total_recorded_refs,
            });
        }
        const is_data = (er.flags & c.extent_flag_data) != 0;
        const is_tree = (er.flags & c.extent_flag_tree_block) != 0;
        if (is_data == is_tree) {
            try report.record(allocator, 4, false, "extent 0x{x} has invalid type flags=0x{x}", .{ er.bytenr, er.flags });
        }

        if (findBgIdx(bgs, er.bytenr)) |bgi| {
            const bg = bgs[bgi];
            if (er.bytenr + er.length > bg.start + bg.length) {
                try report.record(allocator, 4, false, "extent [0x{x}..0x{x}) exceeds block group [0x{x}..0x{x})", .{
                    er.bytenr,
                    er.bytenr + er.length,
                    bg.start,
                    bg.start + bg.length,
                });
            }
            if (is_data and (bg.flags & c.block_group_data) == 0) {
                try report.record(allocator, 4, false, "DATA extent 0x{x} resides in non-DATA block group 0x{x}", .{ er.bytenr, bg.start });
            }
            if (is_tree and (bg.flags & (c.block_group_metadata | c.block_group_system)) == 0) {
                try report.record(allocator, 4, false, "TREE_BLOCK extent 0x{x} resides in DATA-only block group 0x{x}", .{ er.bytenr, bg.start });
            }
            try alloc_mod.insertInterval(allocator, &bg_allocs[bgi], .{ .start = er.bytenr, .end = er.bytenr + er.length });
        } else {
            try report.record(allocator, 4, false, "extent 0x{x} does not fall within any block group", .{er.bytenr});
        }

        // Cross-check reachability & actual ref counts against Dim 3 tree blocks & Dim 7 file extents.
        if (is_tree) {
            if (actual_tree_blocks.get(er.bytenr)) |tinfo| {
                if (er.refs != tinfo.ref_count) {
                    try report.record(allocator, 4, false, "tree block 0x{x} EXTENT_TREE refs={d} mismatches reachable tree refs={d}", .{
                        er.bytenr,
                        er.refs,
                        tinfo.ref_count,
                    });
                }
            } else {
                try report.record(allocator, 4, false, "dangling TREE_BLOCK 0x{x} in EXTENT_TREE not reachable from any root", .{er.bytenr});
            }
        } else if (is_data) {
            const dr = actual_data_refs.get(.{ .bytenr = er.bytenr, .length = er.length });
            const actual_refs: u64 = if (dr) |d| d.refs else 0;
            if (er.refs != actual_refs) {
                try report.record(allocator, 4, false, "DATA extent 0x{x} (len={d}) EXTENT_TREE refs={d} mismatches FS leaf refs={d}", .{
                    er.bytenr,
                    er.length,
                    er.refs,
                    actual_refs,
                });
            }
        }
    }

    // Verify every reachable tree block & every referenced DATA extent exists in EXTENT_TREE.
    {
        var tbit = actual_tree_blocks.iterator();
        while (tbit.next()) |e| {
            const addr = e.key_ptr.*;
            if (ext_idx_by_addr.get(addr)) |idx| {
                if ((ext_list.items[idx].flags & c.extent_flag_tree_block) == 0) {
                    try report.record(allocator, 4, false, "tree block 0x{x} recorded as non-TREE_BLOCK in EXTENT_TREE", .{addr});
                }
            } else {
                try report.record(allocator, 4, false, "reachable tree block 0x{x} missing from EXTENT_TREE", .{addr});
            }
        }
    }
    {
        var drit = actual_data_refs.iterator();
        while (drit.next()) |e| {
            const k = e.key_ptr.*;
            if (ext_idx_by_addr.get(k.bytenr)) |idx| {
                const er = ext_list.items[idx];
                if (er.length != k.length or (er.flags & c.extent_flag_data) == 0) {
                    try report.record(allocator, 4, false, "file DATA extent (0x{x}, len={d}) mismatches EXTENT_TREE entry", .{ k.bytenr, k.length });
                }
            } else {
                try report.record(allocator, 4, false, "file DATA extent (0x{x}, len={d}) missing from EXTENT_TREE", .{ k.bytenr, k.length });
            }
        }
    }

    // Reconcile each BLOCK_GROUP_ITEM.used and Superblock.bytes_used.
    var total_actual_used: u64 = 0;
    for (bgs, 0..) |bg, bgi| {
        var bg_used: u64 = 0;
        for (bg_allocs[bgi].items) |iv| bg_used += iv.end - iv.start;
        total_actual_used += bg_used;
        if (bg.used != bg_used) {
            if (can_meta_repair) {
                try pending.bg_used_fixes.put(allocator, bg.start, bg_used);
            }
            try recordDeferredRepair(
                &report,
                &pending,
                allocator,
                can_meta_repair,
                4,
                "BLOCK_GROUP_ITEM 0x{x} used={d} mismatches actual extents={d}",
                .{ bg.start, bg.used, bg_used },
            );
        }

        // Zoned Btrfs invariants: chunk/stripe zone_size alignment, DUP distinct zones, and max allocated offset <= physical WP.
        if (fs.is_zoned) {
            if (fs.chunks.findChunk(bg.start, bg.length)) |ci| {
                if (ci.length % fs.zone_size != 0) {
                    try report.record(allocator, 4, false, "zoned chunk 0x{x} length 0x{x} not aligned to zone_size 0x{x}", .{ ci.logical, ci.length, fs.zone_size });
                }
                if (!zoned_ops.profileSupported(ci.chunk_type, fs.has_raid_stripe)) {
                    try report.record(allocator, 4, false, "zoned chunk 0x{x} uses unsupported profile 0x{x}", .{ ci.logical, ci.chunk_type });
                }
                if ((ci.chunk_type & c.block_group_dup) != 0 and ci.stripes.len >= 2 and
                    ci.stripes[0].devid == ci.stripes[1].devid and ci.stripes[0].offset == ci.stripes[1].offset)
                {
                    try report.record(allocator, 4, false, "zoned DUP chunk 0x{x} shares same physical zone 0x{x}", .{ ci.logical, ci.stripes[0].offset });
                }
                var max_alloc_rel: u64 = 0;
                for (ext_list.items) |ex| {
                    if (ex.bytenr >= bg.start and ex.bytenr < bg.start + bg.length) {
                        const rel = (ex.bytenr + ex.length) - bg.start;
                        if (rel > max_alloc_rel) max_alloc_rel = rel;
                    }
                }
                for (ci.stripes, 0..) |st, si| {
                    if (st.offset % fs.zone_size != 0) {
                        try report.record(allocator, 4, false, "zoned chunk 0x{x} stripe[{d}] offset 0x{x} unaligned", .{ ci.logical, si, st.offset });
                        continue;
                    }
                    const slot = fs.getDeviceSlot(st.devid) orelse continue;
                    const zrep = slot.dev.reportZones(allocator, st.offset, 1) catch {
                        try report.record(allocator, 4, false, "zoned chunk 0x{x} stripe[{d}] reportZones failed", .{ ci.logical, si });
                        continue;
                    };
                    defer allocator.free(zrep);
                    if (zrep.len == 0) {
                        try report.record(allocator, 4, false, "zoned chunk 0x{x} stripe[{d}] zone 0x{x} missing", .{ ci.logical, si, st.offset });
                        continue;
                    }
                    const z = zrep[0];
                    if (z.condition == .offline or z.condition == .read_only) {
                        try report.record(allocator, 4, false, "zoned BG 0x{x} stripe[{d}] zone 0x{x} condition is {s}", .{ bg.start, si, st.offset, z.condition.name() });
                    }
                    if (z.zone_type.isSequential() and (ci.chunk_type & (c.block_group_raid0 | c.block_group_raid10)) == 0) {
                        const wp_rel: u64 = if (z.condition == .full) z.capacity else if (z.write_pointer > z.start) z.write_pointer - z.start else 0;
                        if (max_alloc_rel > wp_rel) {
                            try report.record(allocator, 4, false, "zoned BG 0x{x} stripe[{d}] highest allocated offset 0x{x} exceeds physical wp 0x{x}", .{ bg.start, si, max_alloc_rel, wp_rel });
                        }
                        if (max_alloc_rel > z.capacity) {
                            try report.record(allocator, 4, false, "zoned BG 0x{x} stripe[{d}] highest allocated offset 0x{x} exceeds zone capacity 0x{x}", .{ bg.start, si, max_alloc_rel, z.capacity });
                        }
                    }
                }
            } else |_| {}
        }
    }
    if (fs.sb.bytes_used != total_actual_used) {
        if (can_meta_repair) {
            pending.fix_sb_bytes_used = total_actual_used;
        }
        try recordDeferredRepair(
            &report,
            &pending,
            allocator,
            can_meta_repair,
            4,
            "superblock bytes_used={d} mismatches actual block groups total={d}",
            .{ fs.sb.bytes_used, total_actual_used },
        );
    }

    // =========================================================================
    // Dimension 5: FREE_SPACE_TREE reconciliation (when CompatROFreeSpaceTreeValid)
    // =========================================================================
    const fst_active = (fs.sb.compat_ro_flags & c.compat_ro_free_space_tree) != 0 and
        (fs.sb.compat_ro_flags & c.compat_ro_free_space_tree_valid) != 0 and
        fs.has_free_space;
    if (fst_active) {
        for (bgs, 0..) |bg, bgi| {
            const bg_start = bg.start;
            const bg_end = bg.start + bg.length;

            // Compute expected free intervals = complement of bg_allocs[bgi] inside [bg_start, bg_end).
            const tmp_bg_state: alloc_mod.BgState = .{
                .item = bg,
                .allocated = bg_allocs[bgi],
            };
            const expected_free = try alloc_mod.freeSpaceIntervals(allocator, &tmp_bg_state);
            defer allocator.free(expected_free);

            const FstScanCtx = struct {
                alloc: std.mem.Allocator,
                sector_size: u64,
                bg_start: u64,
                bg_length: u64,
                has_info: bool = false,
                info_count: u32 = 0,
                entry_items: u32 = 0,
                actual_free: std.ArrayList(Interval) = .empty,

                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    switch (item.key.key_type) {
                        c.free_space_info_key => {
                            if (item.key.objectid == ctx.bg_start and item.key.offset == ctx.bg_length and item.data.len >= c.free_space_info_size) {
                                ctx.has_info = true;
                                ctx.info_count = std.mem.readInt(u32, item.data[0..4], .little);
                            }
                        },
                        c.free_space_extent_key => {
                            ctx.entry_items += 1;
                            try alloc_mod.insertInterval(ctx.alloc, &ctx.actual_free, .{
                                .start = item.key.objectid,
                                .end = item.key.objectid + item.key.offset,
                            });
                        },
                        c.free_space_bitmap_key => {
                            ctx.entry_items += 1;
                            const base = item.key.objectid;
                            const total_bits: usize = @intCast(item.key.offset / ctx.sector_size);
                            var run_start: ?u64 = null;
                            var bit_idx: usize = 0;
                            while (bit_idx < total_bits) : (bit_idx += 1) {
                                const byte_idx = bit_idx / 8;
                                const is_free = if (byte_idx < item.data.len)
                                    ((item.data[byte_idx] & (@as(u8, 1) << @intCast(bit_idx % 8))) != 0)
                                else
                                    false;
                                if (is_free) {
                                    if (run_start == null) run_start = base + @as(u64, bit_idx) * ctx.sector_size;
                                } else if (run_start) |rs| {
                                    try alloc_mod.insertInterval(ctx.alloc, &ctx.actual_free, .{
                                        .start = rs,
                                        .end = base + @as(u64, bit_idx) * ctx.sector_size,
                                    });
                                    run_start = null;
                                }
                            }
                            if (run_start) |rs| {
                                try alloc_mod.insertInterval(ctx.alloc, &ctx.actual_free, .{
                                    .start = rs,
                                    .end = base + @as(u64, total_bits) * ctx.sector_size,
                                });
                            }
                        },
                        else => {},
                    }
                }
            };
            var fctx: FstScanCtx = .{
                .alloc = allocator,
                .sector_size = sector_size,
                .bg_start = bg_start,
                .bg_length = bg.length,
            };
            defer fctx.actual_free.deinit(allocator);

            const scan_ok = if (fs.scanRange(
                fs.free_space_root.bytenr,
                .{ .objectid = bg_start, .key_type = 0, .offset = 0 },
                .{ .objectid = bg_end - 1, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
                &fctx,
                FstScanCtx.onItem,
            )) true else |_| false;

            var mismatch = !scan_ok or !fctx.has_info or fctx.info_count != fctx.entry_items or
                fctx.actual_free.items.len != expected_free.len;
            if (!mismatch) {
                for (fctx.actual_free.items, expected_free) |a, b| {
                    if (a.start != b.start or a.end != b.end) {
                        mismatch = true;
                        break;
                    }
                }
            }
            if (mismatch) {
                if (can_meta_repair) {
                    try pending.fst_resync_bgs.put(allocator, bg_start, {});
                }
                try recordDeferredRepair(
                    &report,
                    &pending,
                    allocator,
                    can_meta_repair,
                    5,
                    "FREE_SPACE_TREE mismatch for block group 0x{x} (info_present={}, items={d}/{d}, free_spans={d}/{d})",
                    .{ bg_start, fctx.has_info, fctx.entry_items, fctx.info_count, fctx.actual_free.items.len, expected_free.len },
                );
            }
        }
    }

    // =========================================================================
    // Dimension 6: CSUM_TREE coverage & optional `-data` full-sector replica check/heal
    // =========================================================================
    var data_repaired_any = false;
    var seg_raw_buf: std.ArrayList(u8) = .empty;
    defer seg_raw_buf.deinit(allocator);
    var seg_good_buf: std.ArrayList(u8) = .empty;
    defer seg_good_buf.deinit(allocator);
    var expected_csums_buf: std.ArrayList(u8) = .empty;
    defer expected_csums_buf.deinit(allocator);

    for (ext_list.items) |er| {
        if ((er.flags & c.extent_flag_data) == 0) continue;
        const dr_ptr = actual_data_refs.getPtr(.{ .bytenr = er.bytenr, .length = er.length });
        const has_csum_ranges = if (dr_ptr) |d| d.csum_ranges.items.len > 0 else false;
        const is_nodatasum_only = if (dr_ptr) |d| (d.has_nodatasum and !d.has_datasum) else false;
        const is_pure_prealloc = if (dr_ptr) |d| (!d.has_datasum and !d.has_nodatasum and d.refs > 0) else false;

        // ZIG-CHECK-PREALLOC: Pure unwritten PREALLOC extents legitimately have no CSUM_TREE entries!
        if (is_pure_prealloc) continue;

        // Build the list of physical sub-ranges to verify:
        // - If we collected explicit datasum REG sub-ranges (handling partial PREALLOC splits cleanly), check each sub-range.
        // - Otherwise (e.g., NODATASUM or unreferenced/orphan DATA extent), check the full extent span.
        var fallback_iv = [_]alloc_mod.Interval{.{ .start = er.bytenr, .end = er.bytenr + er.length }};
        const ranges_to_check: []const alloc_mod.Interval = if (has_csum_ranges)
            dr_ptr.?.csum_ranges.items
        else
            &fallback_iv;

        for (ranges_to_check) |span| {
            const span_len = span.end - span.start;
            if (span_len == 0) continue;
            const num_sectors: usize = @intCast((span_len + sector_size - 1) / sector_size);
            try expected_csums_buf.resize(allocator, num_sectors * csum_sz);
            const expected_csums = expected_csums_buf.items;

            var has_full_csum = false;
            var csum_lookup_err = false;
            if (!is_nodatasum_only) {
                if (fs.csum_root.bytenr != 0) {
                    if (fs.lookupDataCsumsIntoLocked(span.start, num_sectors, csum_sz, expected_csums)) |_| {
                        has_full_csum = true;
                    } else |err| {
                        if (err == fs_mod.FsError.MissingCsum) {
                            try report.record(allocator, 6, false, "CSUM_TREE missing coverage for DATA extent [0x{x}..0x{x})", .{
                                span.start,
                                span.end,
                            });
                        } else {
                            csum_lookup_err = true;
                            try report.record(allocator, 6, false, "CSUM_TREE read/parse error for DATA extent [0x{x}..0x{x}): {s}", .{
                                span.start,
                                span.end,
                                @errorName(err),
                            });
                        }
                    }
                } else {
                    try report.record(allocator, 6, false, "CSUM_TREE missing coverage for DATA extent [0x{x}..0x{x})", .{
                        span.start,
                        span.end,
                    });
                }
            }

            if (!opts.check_data or csum_lookup_err) continue;
            if (!is_nodatasum_only and !has_full_csum) continue;

            // RAID5/6 data extent verification (handles degraded parity reconstruction + repair).
            const r56_data_ch: ?ondisk.ChunkItem = blk: {
                fs.chunks.lock.lockShared();
                defer fs.chunks.lock.unlockShared();
                const ch = fs.chunks.findChunk(span.start, span_len) catch break :blk null;
                if (raid56.isRaid56Profile(ch.chunk_type)) break :blk try ch.clone(allocator);
                break :blk null;
            };
            if (r56_data_ch) |ch_val| {
                var ch_mut = ch_val;
                defer ch_mut.deinit(allocator);
                const slices = raid56.splitSlices(allocator, &ch_mut, span.start, span_len) catch |err| {
                    try report.record(allocator, 6, false, "RAID56 DATA extent 0x{x} slice map failed: {s}", .{ span.start, @errorName(err) });
                    continue;
                };
                defer allocator.free(slices);
                for (slices) |sl| {
                    const start_sec = sl.buf_off / sector_size;
                    const sl_sectors = (sl.length + sector_size - 1) / sector_size;
                    const sl_exp = if (has_full_csum) expected_csums[start_sec * csum_sz .. (start_sec + sl_sectors) * csum_sz] else &.{};
                    try seg_raw_buf.resize(allocator, sl.length);
                    const sl_raw = seg_raw_buf.items;

                    if (pool.get(sl.devid)) |dev| {
                        const ok_read = if (dev.readAt(sl_raw, sl.phys_off)) |n| n == sl_raw.len else |_| false;
                        if (ok_read and (!has_full_csum or validateDataSegmentCsums(sl_raw, csum_type, sector_size, csum_sz, expected_csums, sl.buf_off))) {
                            continue;
                        }
                        var off_s: usize = 0;
                        while (off_s < sl.length) : (off_s += sector_size) {
                            const s_len = @min(sector_size, sl.length - off_s);
                            const s_idx = start_sec + (off_s / sector_size);
                            const s_exp = if (has_full_csum) expected_csums[s_idx * csum_sz .. (s_idx + 1) * csum_sz] else &.{};
                            if (ok_read and (!has_full_csum or (if (csum.verifyCsum(csum_type, sl_raw[off_s .. off_s + s_len], s_exp)) |_| true else |_| false))) {
                                continue;
                            }
                            var fixed = false;
                            if (opts.repair and has_full_csum) {
                                const rec_sec = try allocator.alloc(u8, s_len);
                                defer allocator.free(rec_sec);
                                if (raid56.readDataVerified(allocator, pool, &ch_mut, sl.logical + off_s, rec_sec, csum_type, s_exp, csum_sz, sector_size, true, {}, null)) |_| {
                                    fixed = true;
                                    data_repaired_any = true;
                                } else |_| {}
                            }
                            try report.record(allocator, 6, fixed, "RAID56 DATA sector 0x{x} (devid={d} off=0x{x}) corrupt", .{ sl.logical + off_s, sl.devid, sl.phys_off + off_s });
                        }
                    } else if (opts.degraded) {
                        if (has_full_csum) {
                            raid56.readDataVerified(allocator, pool, &ch_mut, sl.logical, sl_raw, csum_type, sl_exp, csum_sz, sector_size, false, {}, null) catch |err| {
                                try report.record(allocator, 6, false, "degraded RAID56 DATA slice 0x{x} recovery failed: {s}", .{ sl.logical, @errorName(err) });
                            };
                        } else {
                            raid56.readBlock(allocator, pool, &ch_mut, sl.logical, sl_raw, {}, null, false) catch |err| {
                                try report.record(allocator, 6, false, "degraded RAID56 NODATASUM slice 0x{x} recovery failed: {s}", .{ sl.logical, @errorName(err) });
                            };
                        }
                    } else {
                        try report.record(allocator, 6, false, "missing device devid={d} for RAID56 DATA slice 0x{x}", .{ sl.devid, sl.logical });
                    }
                }
                continue;
            }

            var pos: usize = 0;
            const total_len: usize = @intCast(span_len);
            while (pos < total_len) {
                const cur_logical = span.start + pos;
                const rem: u64 = total_len - pos;
                const seg = (try fs.lookupRaidStripeSegmentLocked(cur_logical, rem)) orelse
                    (fs.chunks.mapSegment(cur_logical, rem) catch |err| {
                        try report.record(allocator, 6, false, "DATA extent 0x{x} unmapped: {s}", .{ cur_logical, @errorName(err) });
                        break;
                    });
                const seg_len: usize = @intCast(seg.length);
                if (seg_len == 0) break;

                try seg_raw_buf.resize(allocator, seg_len);
                const seg_raw = seg_raw_buf.items;

                // Single-replica fast path: skip seg_good allocation and full-segment @memcpy entirely!
                if (seg.count == 1) {
                    const copy = seg.slice()[0];
                    const dev = pool.get(copy.devid);
                    const ok_read = if (dev) |d| (if (d.readAt(seg_raw, copy.offset)) |n| n == seg_raw.len else |_| false) else false;
                    const ok_csum = ok_read and (!has_full_csum or validateDataSegmentCsums(seg_raw, csum_type, sector_size, csum_sz, expected_csums, pos));
                    if (!ok_csum) {
                        try report.record(allocator, 6, false, "DATA extent 0x{x} (+0x{x}, len={d}) checksum/read failure across 1 replica(s)", .{
                            span.start,
                            pos,
                            seg_len,
                        });
                    }
                    pos += seg_len;
                    continue;
                }

                try seg_good_buf.resize(allocator, seg_len);
                const seg_good = seg_good_buf.items;

                var bad_mask: u8 = 0;
                var has_good = false;
                var unverified_divergence = false;
                for (seg.slice(), 0..) |copy, idx| {
                    const dev = pool.get(copy.devid) orelse {
                        if (opts.degraded) continue;
                        bad_mask |= @as(u8, 1) << @intCast(idx);
                        continue;
                    };
                    const ok_read = if (dev.readAt(seg_raw, copy.offset)) |n| n == seg_raw.len else |_| false;
                    if (!ok_read) {
                        bad_mask |= @as(u8, 1) << @intCast(idx);
                        continue;
                    }
                    if (has_full_csum) {
                        if (validateDataSegmentCsums(seg_raw, csum_type, sector_size, csum_sz, expected_csums, pos)) {
                            if (!has_good) {
                                @memcpy(seg_good, seg_raw);
                                has_good = true;
                            }
                        } else {
                            bad_mask |= @as(u8, 1) << @intCast(idx);
                        }
                    } else {
                        // ZIG-REPAIR-UNVERIFIED: Without checksum evidence (NODATASUM), NEVER copy replica 0 over other readable replicas!
                        if (!has_good) {
                            @memcpy(seg_good, seg_raw);
                            has_good = true;
                        } else if (!std.mem.eql(u8, seg_good, seg_raw)) {
                            unverified_divergence = true;
                        }
                    }
                }

                if (unverified_divergence) {
                    try report.record(allocator, 6, false, "NODATASUM DATA extent 0x{x} (+0x{x}, len={d}) has unverified replica divergence (refusing blind overwrite)", .{
                        span.start,
                        pos,
                        seg_len,
                    });
                } else if (bad_mask != 0) {
                    if (!has_good or !has_full_csum) {
                        try report.record(allocator, 6, false, "DATA extent 0x{x} (+0x{x}, len={d}) checksum/read failure across {d} replica(s)", .{
                            span.start,
                            pos,
                            seg_len,
                            seg.count,
                        });
                    } else {
                        for (seg.slice(), 0..) |copy, idx| {
                            const bit: u8 = @as(u8, 1) << @intCast(idx);
                            if ((bad_mask & bit) == 0) continue;
                            var fixed = false;
                            if (opts.repair) {
                                if (pool.get(copy.devid)) |dev| {
                                    if (!dev.readOnly()) {
                                        if (dev.writeAt(seg_good, copy.offset)) |_| {
                                            fixed = true;
                                            data_repaired_any = true;
                                        } else |_| {}
                                    }
                                }
                            }
                            try report.record(allocator, 6, fixed, "DATA extent 0x{x} (+0x{x}) replica #{d} (devid={d}, off=0x{x}) corrupt", .{
                                span.start,
                                pos,
                                idx,
                                copy.devid,
                                copy.offset,
                            });
                        }
                    }
                }

                pos += seg_len;
            }
        }
    }
    // Dimension 6b: RAID5/6 P & Q parity consistency check across allocated Full Stripes.
    if (opts.check_data and !opts.degraded) {
        for (bgs, 0..) |bg, bgi| {
            if (!raid56.isRaid56Profile(bg.flags)) continue;
            if (bg_allocs[bgi].items.len == 0) continue;
            const ch_copy = blk: {
                fs.chunks.lock.lockShared();
                defer fs.chunks.lock.unlockShared();
                const ch = fs.chunks.findChunk(bg.start, bg.length) catch break :blk null;
                break :blk try ch.clone(allocator);
            };
            if (ch_copy == null) continue;
            var ch_mut = ch_copy.?;
            defer ch_mut.deinit(allocator);

            const nr_data = raid56.dataStripes(&ch_mut) catch continue;
            const nr_parity = raid56.parityCount(ch_mut.chunk_type);
            const sl: u64 = if (ch_mut.stripe_len > 0) ch_mut.stripe_len else raid56.default_stripe_len;
            const sl_usize: usize = @intCast(sl);
            const full_len = @as(u64, nr_data) * sl;
            var u_size: usize = if ((ch_mut.chunk_type & c.block_group_data) != 0) sector_size else node_size;
            if (u_size == 0 or sl_usize % u_size != 0) u_size = sector_size;
            const units_per_stripe = sl_usize / u_size;

            var active_units: std.AutoHashMapUnmanaged(u64, []bool) = .empty;
            defer {
                var vit = active_units.valueIterator();
                while (vit.next()) |mp| allocator.free(mp.*);
                active_units.deinit(allocator);
            }
            for (bg_allocs[bgi].items) |iv| {
                const st = @max(iv.start, ch_mut.logical);
                const en = @min(iv.end, ch_mut.logical + ch_mut.length);
                var addr = st;
                while (addr < en) : (addr += u_size) {
                    const rel = addr - ch_mut.logical;
                    const sn = rel / full_len;
                    const u_idx: usize = @intCast(((rel % full_len) % sl) / u_size);
                    const gop = try active_units.getOrPut(allocator, sn);
                    if (!gop.found_existing) {
                        const mask = try allocator.alloc(bool, units_per_stripe);
                        @memset(mask, false);
                        gop.value_ptr.* = mask;
                    }
                    gop.value_ptr.*[u_idx] = true;
                }
            }
            if (active_units.count() == 0) continue;

            var sn_list: std.ArrayList(u64) = .empty;
            defer sn_list.deinit(allocator);
            {
                var kit = active_units.keyIterator();
                while (kit.next()) |sp| try sn_list.append(allocator, sp.*);
                std.mem.sort(u64, sn_list.items, {}, std.sort.asc(u64));
            }

            const d_bufs = try allocator.alloc([]u8, nr_data);
            var alloced_d: usize = 0;
            defer {
                for (0..alloced_d) |j| allocator.free(d_bufs[j]);
                allocator.free(d_bufs);
            }
            for (0..nr_data) |j| {
                d_bufs[j] = try allocator.alloc(u8, sl_usize);
                alloced_d = j + 1;
            }
            const p_buf = try allocator.alloc(u8, sl_usize);
            defer allocator.free(p_buf);
            const q_buf: ?[]u8 = if (nr_parity == 2) try allocator.alloc(u8, sl_usize) else null;
            defer if (q_buf) |qb| allocator.free(qb);
            const exp_p = try allocator.alloc(u8, u_size);
            defer allocator.free(exp_p);
            const exp_q = try allocator.alloc(u8, u_size);
            defer allocator.free(exp_q);
            const u_views = try allocator.alloc([]const u8, nr_data);
            defer allocator.free(u_views);

            for (sn_list.items) |sn| {
                var rfs = raid56.mapFullStripe(allocator, &ch_mut, sn) catch continue;
                defer rfs.deinit(allocator);
                var data_ok = true;
                for (0..nr_data) |j| {
                    const dev = pool.get(rfs.data[j].devid) orelse {
                        data_ok = false;
                        break;
                    };
                    if (dev.readAt(d_bufs[j], rfs.data[j].phys_off)) |nr| {
                        if (nr != sl_usize) {
                            data_ok = false;
                            break;
                        }
                    } else |_| {
                        data_ok = false;
                        break;
                    }
                }
                if (!data_ok) continue;

                const p_ok_read = if (pool.get(rfs.p.devid)) |pd| (if (pd.readAt(p_buf, rfs.p.phys_off)) |nr| nr == sl_usize else |_| false) else false;
                const q_ok_read = if (nr_parity == 2)
                    (if (pool.get(rfs.q.devid)) |qd| (if (qd.readAt(q_buf.?, rfs.q.phys_off)) |nr| nr == sl_usize else |_| false) else false)
                else
                    true;

                const mask = active_units.get(sn).?;
                for (0..units_per_stripe) |u_idx| {
                    if (!mask[u_idx]) continue;
                    const off = u_idx * u_size;
                    for (0..nr_data) |j| u_views[j] = d_bufs[j][off .. off + u_size];
                    if (nr_parity == 1) {
                        try raid56.genRaid5Parity(u_views, exp_p);
                    } else {
                        try raid56.genRaid6Parity(u_views, exp_p, exp_q);
                    }
                    if (!p_ok_read or !std.mem.eql(u8, p_buf[off .. off + u_size], exp_p)) {
                        var fixed = false;
                        if (opts.repair and report.remaining == 0) {
                            if (pool.get(rfs.p.devid)) |pd| {
                                if (!pd.readOnly()) {
                                    if (pd.writeAt(exp_p, rfs.p.phys_off + off)) |_| {
                                        fixed = true;
                                        data_repaired_any = true;
                                    } else |_| {}
                                }
                            }
                        }
                        try report.record(allocator, 6, fixed, "RAID56 parity P mismatch chunk=0x{x} stripe={d} off=0x{x} devid={d}", .{ ch_mut.logical, sn, off, rfs.p.devid });
                    }
                    if (nr_parity == 2 and (!q_ok_read or !std.mem.eql(u8, q_buf.?[off .. off + u_size], exp_q))) {
                        var fixed = false;
                        if (opts.repair and report.remaining == 0) {
                            if (pool.get(rfs.q.devid)) |qd| {
                                if (!qd.readOnly()) {
                                    if (qd.writeAt(exp_q, rfs.q.phys_off + off)) |_| {
                                        fixed = true;
                                        data_repaired_any = true;
                                    } else |_| {}
                                }
                            }
                        }
                        try report.record(allocator, 6, fixed, "RAID56 parity Q mismatch chunk=0x{x} stripe={d} off=0x{x} devid={d}", .{ ch_mut.logical, sn, off, rfs.q.devid });
                    }
                }
            }
        }
    }

    if (data_repaired_any) {
        fs.syncAllDevices() catch |sync_err| {
            report.downgradeRepairedFrom(0);
            try report.record(allocator, 6, false, "data mirror repair sync failed: {s}", .{@errorName(sync_err)});
            return sync_err;
        };
        fs.comp_cache.clear();
    }

    // =========================================================================
    // Apply lightweight atomic COW metadata repairs if requested & possible
    // =========================================================================
    if (can_meta_repair and pending.hasAnyMetaFix()) {
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();

        if (applyMetadataRepairsLocked(fs, &pending)) {
            markDeferredRepaired(&report, &pending);
        } else |_| {}
    }

    return report;
}

fn applyMetadataRepairsLocked(fs: *FS, pending: *const PendingRepairs) !void {
    const t = try Tx.begin(fs);
    defer t.deinit();
    t.allow_ro_subvol_write = true;

    // 1. DEV_ITEM.bytes_used fixes (in CHUNK_TREE and in-memory device slots -> persisted to Superblocks).
    if (pending.dev_used_fixes.count() > 0) {
        const chunk_tree = try t.tree(c.chunk_tree_objectid);
        var it = pending.dev_used_fixes.iterator();
        while (it.next()) |e| {
            const devid = e.key_ptr.*;
            const new_used = e.value_ptr.*;
            const key: ondisk.DiskKey = .{ .objectid = c.dev_items_objectid, .key_type = c.dev_item_key, .offset = devid };
            if (try chunk_tree.get(key)) |hit| {
                var di = blk: {
                    defer hit.deinit();
                    break :blk try ondisk.DevItem.parse(hit.data);
                };
                di.bytes_used = new_used;
                var buf: [c.dev_item_size]u8 = undefined;
                di.write(&buf);
                try chunk_tree.put(key, &buf);
                if (fs.getDeviceSlot(devid)) |slot| {
                    slot.dev_item.bytes_used = new_used;
                }
            }
        }
    }

    // 2. BLOCK_GROUP_ITEM.used & FREE_SPACE_TREE resyncs:
    //    `SpaceAllocator.init` already computed each BG's exact `used` from EXTENT_TREE, and step 1 above
    //    may have already COW-allocated blocks inside `t.space`; only mark affected BGs dirty so commit
    //    writes their live reconciled `used` and rebuilds their FST without clobbering in-tx deltas!
    {
        var it = pending.bg_used_fixes.keyIterator();
        while (it.next()) |bg_start| {
            if (t.space.findBg(bg_start.*)) |bg| {
                bg.dirty = true;
            }
        }
    }
    {
        var it = pending.fst_resync_bgs.keyIterator();
        while (it.next()) |bg_start| {
            if (t.space.findBg(bg_start.*)) |bg| {
                bg.dirty = true;
            }
        }
    }

    // 3. Inode metadata fixes (nlink, nbytes, dir size).
    {
        var it = pending.inode_fixes.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            const fix = e.value_ptr.*;
            const sv_tree = try t.tree(k.subvol_id);
            var in = try write_mod.getInodeTx(sv_tree, k.ino);
            if (fix.fix_nlink) |nl| in.nlink = nl;
            if (fix.fix_nbytes) |nb| in.nbytes = nb;
            if (fix.fix_size) |sz| in.size = sz;
            in.transid = t.gen;
            const ib = in.toBytes();
            try sv_tree.put(.{ .objectid = k.ino, .key_type = c.inode_item_key, .offset = 0 }, &ib);
        }
    }

    // 4. If only Superblock.bytes_used needed fixing, touch ROOT_TREE root so Tx commits updated Superblock cleanly.
    if (pending.fix_sb_bytes_used != null) {
        const root_tree = try t.tree(c.root_tree_objectid);
        if (!root_tree.dirty) try root_tree.touchRoot();
    }

    try t.commit(true);
}
