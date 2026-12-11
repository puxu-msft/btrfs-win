const std = @import("std");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const extent_ondisk = @import("extent_ondisk.zig");
const chunk = @import("chunk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const alloc_mod = @import("allocator.zig");
const Interval = alloc_mod.Interval;
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write = @import("write.zig");

pub const ScrubReport = struct {
    meta_blocks_checked: usize = 0,
    data_extents_checked: usize = 0,
    mirrors_checked: usize = 0,
    bytes_scrubbed: u64 = 0,
    corrupt_mirrors: usize = 0,
    repaired_mirrors: usize = 0,
    unrepairable_errors: usize = 0,
    repair_write_failures: usize = 0,

    pub fn totalErrors(self: ScrubReport) usize {
        return self.corrupt_mirrors + self.unrepairable_errors - @min(self.repair_write_failures, self.unrepairable_errors);
    }
};

pub const BalanceOptions = struct {
    data_profile: ?u64 = null,
    meta_profile: ?u64 = null,
    data_usage_max_pct: u8 = 100,
    balance_data: ?bool = null,
    balance_meta: ?bool = null,
};

pub const BalanceReport = struct {
    data_chunks_relocated: usize = 0,
    meta_chunks_relocated: usize = 0,
    data_extents_moved: usize = 0,
};

pub const DiscardReport = struct {
    extents_discarded: usize = 0,
    bytes_discarded: u64 = 0,
};

// --- Online Scrub & Repair ---

const ScrubMetaTarget = struct {
    logical: u64,
    exp: btree.NodeExpectation,
};

fn collectTreeBlocksForScrub(
    fs: *FS,
    bytenr: u64,
    exp: btree.NodeExpectation,
    depth: u8,
    visited: *std.AutoHashMapUnmanaged(u64, void),
    out_list: *std.ArrayList(ScrubMetaTarget),
) anyerror!void {
    if (bytenr == 0 or depth >= c.max_level or visited.contains(bytenr)) return;
    try visited.put(fs.allocator, bytenr, {});
    try out_list.append(fs.allocator, .{ .logical = bytenr, .exp = exp });

    // Read using expected generation/level/first_key so stale valid-CRC copies are never trusted or traversed!
    const blk = fs.readNodeExpected(bytenr, exp) catch return;
    defer blk.release();
    if (blk.header.level > 0) {
        for (0..blk.header.nritems) |i| {
            const kp = blk.keyPtr(i);
            try collectTreeBlocksForScrub(fs, kp.blockptr, .{
                .level = blk.header.level - 1,
                .gen = kp.generation,
                .first_key = kp.key,
            }, depth + 1, visited, out_list);
        }
    }
}

fn validateRawTreeBlock(
    raw: []const u8,
    csum_type: u16,
    expected_meta_uuid: [16]u8,
    expected_logical: u64,
    exp: btree.NodeExpectation,
) bool {
    if (raw.len < c.header_size) return false;
    const hdr = ondisk.Header.parse(raw) catch return false;
    if (hdr.level >= c.max_level) return false;
    if (hdr.bytenr != expected_logical) return false;
    if (!std.mem.eql(u8, &hdr.fsid, &expected_meta_uuid)) return false;
    if (exp.level) |el| {
        if (hdr.level != el) return false;
    }
    if (exp.gen) |eg| {
        if (hdr.generation != eg) return false;
    }
    csum.verifyCsum(csum_type, raw[0x20..], &hdr.csum) catch return false;
    if (exp.first_key) |ek| {
        if (hdr.nritems > 0) {
            if (hdr.level == 0) {
                if (c.header_size + c.item_size > raw.len) return false;
                const fk = ondisk.DiskKey.parse(raw[c.header_size .. c.header_size + c.disk_key_size]);
                if (!fk.eql(ek)) return false;
            } else {
                if (c.header_size + c.key_ptr_size > raw.len) return false;
                const fk = ondisk.KeyPtr.parse(raw[c.header_size .. c.header_size + c.key_ptr_size]).key;
                if (!fk.eql(ek)) return false;
            }
        }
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
    var off: usize = 0;
    while (off < raw.len) : (off += sector_size) {
        const sec_idx = (rel_off + off) / sector_size;
        const exp = expected_csums[sec_idx * csum_sz .. (sec_idx + 1) * csum_sz];
        const end = @min(off + sector_size, raw.len);
        csum.verifyCsum(csum_type, raw[off..end], exp) catch return false;
    }
    return true;
}

pub const ScrubProgress = struct {
    total_chunks: u64 = 0,
    chunks_left: u64 = 0,
    bytes_scrubbed: u64 = 0,
    report: ScrubReport = .{},
};

pub const BalanceProgress = struct {
    total_chunks: u64 = 0,
    chunks_left: u64 = 0,
    report: BalanceReport = .{},
};

pub const DiscardProgress = struct {
    total_ranges: u64 = 0,
    ranges_left: u64 = 0,
    report: DiscardReport = .{},
};

pub const ScrubProgressCb = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, p: ScrubProgress) void,
};

pub const BalanceProgressCb = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, p: BalanceProgress) void,
};

pub const DiscardProgressCb = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, p: DiscardProgress) void,
};

inline fn isCancelled(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |flag| flag.load(.acquire) else false;
}

/// Verifies every mirror of every active metadata tree block and data extent across all member devices.
/// When `repair == true` (requires RW volume), overwrites corrupted mirrors from verified good mirrors and syncs.
pub fn scrub(fs: *FS, repair: bool) !ScrubReport {
    return scrubWithControl(fs, repair, null, null);
}

/// Online-safe scrub holding strict `commit_lock -> lock -> wb_lock` order with cooperative cancellation
/// and live progress reporting.
pub fn scrubWithControl(
    fs: *FS,
    repair: bool,
    cancel: ?*const std.atomic.Value(bool),
    on_progress: ?ScrubProgressCb,
) !ScrubReport {
    if (repair and fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;

    // Strict lock order: commit_lock -> lock -> wb_lock.
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();

    if (repair and fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (!fs.isReadOnlyAtomic()) {
        fs.wb_lock.lockExclusive();
        _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
        fs.wb_lock.unlockExclusive();
        defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);
        try write.flushLocked(fs, true);
    }

    // Suppress implicit read-time self-healing while scrub collects blocks so dry-run scrub
    // never modifies disk and repair mode accurately counts every corrupt/repaired mirror.
    const prev_disable_heal = fs.disable_read_heal;
    fs.disable_read_heal = true;
    defer fs.disable_read_heal = prev_disable_heal;

    var report: ScrubReport = .{};
    const alloc = fs.allocator;
    const node_size: usize = fs.sb.nodesize;
    const sector_size: usize = fs.sb.sectorsize;
    const csum_type = fs.sb.csum_type;
    const csum_sz = try csum.csumSize(csum_type);
    const meta_uuid = fs.sb.effectiveMetadataUuid();
    const pool = fs.devicePool();

    const total_chunks: u64 = @max(@as(u64, 1), @as(u64, fs.chunks.chunks.items.len));
    if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = total_chunks, .bytes_scrubbed = 0, .report = report });

    // Ensure partially repaired mirrors are synced and caches invalidated even on cancel/error.
    defer if (repair and report.repaired_mirrors > 0) {
        fs.syncAllDevices() catch {};
        fs.node_cache.clear();
        fs.comp_cache.clear();
    };

    // 1. Collect all active metadata tree blocks across ALL roots with authoritative `(level, gen, first_key)` expectations.
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer visited.deinit(alloc);
    var meta_blocks: std.ArrayList(ScrubMetaTarget) = .empty;
    defer meta_blocks.deinit(alloc);

    try collectTreeBlocksForScrub(fs, fs.sb.root, .{
        .level = fs.sb.root_level,
        .gen = if (fs.sb.generation != 0) fs.sb.generation else null,
    }, 0, &visited, &meta_blocks);
    try collectTreeBlocksForScrub(fs, fs.sb.chunk_root, .{
        .level = fs.sb.chunk_root_level,
        .gen = if (fs.sb.chunk_root_generation != 0) fs.sb.chunk_root_generation else null,
    }, 0, &visited, &meta_blocks);

    // Scan every ROOT_ITEM in ROOT_TREE so no auxiliary tree is missed.
    var all_root_targets: std.ArrayList(ScrubMetaTarget) = .empty;
    defer all_root_targets.deinit(alloc);
    {
        const ScanRoots = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(ScrubMetaTarget),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.root_item_key) return;
                const ri = try ondisk.RootItem.parse(item.data);
                if (ri.bytenr != 0) {
                    try ctx.list.append(ctx.alloc, .{
                        .logical = ri.bytenr,
                        .exp = .{
                            .level = ri.level,
                            .gen = if (ri.generation != 0) ri.generation else null,
                        },
                    });
                }
            }
        };
        var sr: ScanRoots = .{ .alloc = alloc, .list = &all_root_targets };
        try fs.scanRange(
            fs.sb.root,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sr,
            ScanRoots.onItem,
        );
    }
    for (all_root_targets.items) |rt| {
        try collectTreeBlocksForScrub(fs, rt.logical, rt.exp, 0, &visited, &meta_blocks);
    }

    // 2. Scrub every physical mirror of every metadata block directly from disk (bypassing cache!).
    const raw_buf = try alloc.alloc(u8, node_size);
    defer alloc.free(raw_buf);
    const good_buf = try alloc.alloc(u8, node_size);
    defer alloc.free(good_buf);

    for (meta_blocks.items) |target| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
        const logical = target.logical;
        report.meta_blocks_checked += 1;
        if (on_progress) |cb| {
            if (report.meta_blocks_checked % 16 == 0) {
                cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = total_chunks, .bytes_scrubbed = report.bytes_scrubbed, .report = report });
            }
        }
        const seg = try fs.chunks.mapSegment(logical, node_size);
        var bad_mask: u8 = 0;
        var has_good = false;

        for (seg.slice(), 0..) |copy, idx| {
            report.mirrors_checked += 1;
            report.bytes_scrubbed += node_size;
            const dev = pool.get(copy.devid) orelse {
                bad_mask |= @as(u8, 1) << @intCast(idx);
                continue;
            };
            const ok_read = if (dev.readAt(raw_buf, copy.offset)) |_| true else |_| false;
            if (ok_read and validateRawTreeBlock(raw_buf, csum_type, meta_uuid, logical, target.exp)) {
                if (!has_good) {
                    @memcpy(good_buf, raw_buf);
                    has_good = true;
                }
            } else {
                bad_mask |= @as(u8, 1) << @intCast(idx);
            }
        }

        if (bad_mask != 0) {
            if (!has_good or target.exp.gen == null) {
                // ZIG-META-REPLICA: Never overwrite mirrors without authoritative expected generation!
                report.unrepairable_errors += 1;
            } else {
                for (seg.slice(), 0..) |copy, idx| {
                    const bit: u8 = @as(u8, 1) << @intCast(idx);
                    if ((bad_mask & bit) == 0) continue;
                    report.corrupt_mirrors += 1;
                    if (repair) {
                        if (pool.get(copy.devid)) |dev| {
                            if (!dev.readOnly()) {
                                if (dev.writeAt(good_buf, copy.offset)) |_| {
                                    report.repaired_mirrors += 1;
                                } else |_| {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                            } else {
                                report.unrepairable_errors += 1;
                                report.repair_write_failures += 1;
                            }
                        } else {
                            report.unrepairable_errors += 1;
                            report.repair_write_failures += 1;
                        }
                    }
                }
            }
        }
    }

    // 3. Collect all allocated DATA extents from EXTENT_TREE.
    const DataExt = struct { bytenr: u64, length: u64 };
    var data_exts: std.ArrayList(DataExt) = .empty;
    defer data_exts.deinit(alloc);
    {
        const ScanData = struct {
            alloc: std.mem.Allocator,
            node_size: u64,
            list: *std.ArrayList(DataExt),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.extent_item_key) return;
                if (item.data.len < c.extent_item_size) return;
                const flags = std.mem.readInt(u64, item.data[16..24], .little);
                if ((flags & c.extent_flag_data) == 0) return;
                try ctx.list.append(ctx.alloc, .{ .bytenr = item.key.objectid, .length = item.key.offset });
            }
        };
        var sd: ScanData = .{ .alloc = alloc, .node_size = node_size, .list = &data_exts };
        try fs.scanRange(
            fs.extent_root.bytenr,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sd,
            ScanData.onItem,
        );
    }

    // 4. Scrub every stripe segment and every physical mirror of every DATA extent.
    const total_extents = data_exts.items.len;
    for (data_exts.items, 0..) |ext, ext_idx| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
        report.data_extents_checked += 1;
        const num_sectors: usize = @intCast((ext.length + sector_size - 1) / sector_size);
        const expected_csums = try alloc.alloc(u8, num_sectors * csum_sz);
        defer alloc.free(expected_csums);

        // ZIG-REPAIR-UNVERIFIED: Distinguish true MissingCsum (NODATASUM) from CSUM_TREE I/O or corruption errors!
        const CsumStatus = enum { verified, missing, lookup_failed };
        const csum_status: CsumStatus = if (fs.csum_root.bytenr != 0) blk: {
            fs.lookupDataCsumsIntoLocked(ext.bytenr, num_sectors, csum_sz, expected_csums) catch |err| {
                if (err == fs_mod.FsError.MissingCsum) break :blk .missing;
                break :blk .lookup_failed;
            };
            break :blk .verified;
        } else .missing;

        if (csum_status == .lookup_failed) {
            report.unrepairable_errors += 1;
            continue;
        }

        var pos: usize = 0;
        const total_len: usize = @intCast(ext.length);
        while (pos < total_len) {
            const cur_logical = ext.bytenr + pos;
            const rem: u64 = total_len - pos;
            const seg = (try fs.lookupRaidStripeSegmentLocked(cur_logical, rem)) orelse
                try fs.chunks.mapSegment(cur_logical, rem);
            const seg_len: usize = @intCast(seg.length);
            if (seg_len == 0) break;

            const seg_raw = try alloc.alloc(u8, seg_len);
            defer alloc.free(seg_raw);
            const seg_good = try alloc.alloc(u8, seg_len);
            defer alloc.free(seg_good);

            var bad_mask: u8 = 0;
            var has_good = false;
            var unverified_divergence = false;

            for (seg.slice(), 0..) |copy, idx| {
                report.mirrors_checked += 1;
                report.bytes_scrubbed += seg_len;
                const dev = pool.get(copy.devid) orelse {
                    bad_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                };
                const ok_read = if (dev.readAt(seg_raw, copy.offset)) |_| true else |_| false;
                if (!ok_read) {
                    bad_mask |= @as(u8, 1) << @intCast(idx);
                    continue;
                }
                if (csum_status == .verified) {
                    if (validateDataSegmentCsums(seg_raw, csum_type, sector_size, csum_sz, expected_csums, pos)) {
                        if (!has_good) {
                            @memcpy(seg_good, seg_raw);
                            has_good = true;
                        }
                    } else {
                        bad_mask |= @as(u8, 1) << @intCast(idx);
                    }
                } else {
                    // ZIG-REPAIR-UNVERIFIED: Without checksum evidence, NEVER overwrite readable replicas!
                    // Report divergence as unrepairable so a silent error on mirror 0 cannot clobber mirror 1.
                    if (!has_good) {
                        @memcpy(seg_good, seg_raw);
                        has_good = true;
                    } else if (!std.mem.eql(u8, seg_good, seg_raw)) {
                        unverified_divergence = true;
                    }
                }
            }

            if (unverified_divergence) {
                report.unrepairable_errors += 1;
            } else if (bad_mask != 0) {
                if (!has_good or csum_status != .verified) {
                    report.unrepairable_errors += 1;
                } else {
                    for (seg.slice(), 0..) |copy, idx| {
                        const bit: u8 = @as(u8, 1) << @intCast(idx);
                        if ((bad_mask & bit) == 0) continue;
                        report.corrupt_mirrors += 1;
                        if (repair) {
                            if (pool.get(copy.devid)) |dev| {
                                if (!dev.readOnly()) {
                                    if (dev.writeAt(seg_good, copy.offset)) |_| {
                                        report.repaired_mirrors += 1;
                                    } else |_| {
                                        report.unrepairable_errors += 1;
                                        report.repair_write_failures += 1;
                                    }
                                } else {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                            } else {
                                report.unrepairable_errors += 1;
                                report.repair_write_failures += 1;
                            }
                        }
                    }
                }
            }

            pos += seg_len;
        }
        if (on_progress) |cb| {
            if (total_extents > 0 and ((ext_idx + 1) % 8 == 0 or ext_idx + 1 == total_extents)) {
                const rem: u64 = @intCast(total_extents - (ext_idx + 1));
                const left = (rem * total_chunks) / @as(u64, @intCast(total_extents));
                cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = left, .bytes_scrubbed = report.bytes_scrubbed, .report = report });
            }
        }
    }

    if (repair and report.repaired_mirrors > 0) {
        try fs.syncAllDevices();
        fs.node_cache.clear();
        fs.comp_cache.clear();
    }
    if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = 0, .bytes_scrubbed = report.bytes_scrubbed, .report = report });

    return report;
}

// --- Online Balance (Profile Conversion & Usage Compaction) ---

/// Relocates qualifying DATA and/or METADATA block groups to target RAID profiles via atomic COW transactions,
/// preserving compressed extents, reflinks, snapshots, CSUM_TREE, FREE_SPACE_TREE, BLOCK_GROUP_TREE, and RAID_STRIPE_TREE.
pub fn balance(fs: *FS, opts: BalanceOptions) !BalanceReport {
    return balanceWithControl(fs, opts, null, null);
}

/// Online-safe COW balance executing one block group per `commit_lock -> lock -> wb_lock` critical section
/// so live writers make progress between chunks and cooperative cancellation stops cleanly between chunks.
pub fn balanceWithControl(
    fs: *FS,
    opts: BalanceOptions,
    cancel: ?*const std.atomic.Value(bool),
    on_progress: ?BalanceProgressCb,
) !BalanceReport {
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;

    var report: BalanceReport = .{};
    const alloc = fs.allocator;

    // 1. Collect snapshot of candidate DATA and METADATA block groups under commit_lock -> lock -> wb_lock.
    const BgCand = struct { start: u64, length: u64, used: u64, flags: u64 };
    var data_targets: std.ArrayList(BgCand) = .empty;
    defer data_targets.deinit(alloc);
    var meta_targets: std.ArrayList(BgCand) = .empty;
    defer meta_targets.deinit(alloc);

    {
        fs.commit_lock.lockExclusive();
        defer fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        fs.wb_lock.lockExclusive();
        _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
        fs.wb_lock.unlockExclusive();
        defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);

        try write.flushLocked(fs, true);

        const bgs = try fs.loadBlockGroupsLocked(alloc);
        defer alloc.free(bgs);

        // Reject conflicting DATA vs METADATA target profiles on mixed-bg filesystems.
        if (opts.data_profile != null and opts.meta_profile != null and
            (opts.data_profile.? & c.block_group_profile_mask) != (opts.meta_profile.? & c.block_group_profile_mask))
        {
            for (bgs) |bg| {
                if ((bg.flags & c.block_group_data) != 0 and (bg.flags & c.block_group_metadata) != 0) {
                    return fs_mod.FsError.Unsupported;
                }
            }
        }

        const do_data = opts.balance_data orelse (opts.data_profile != null or opts.data_usage_max_pct < 100 or opts.meta_profile == null);
        const do_meta = opts.balance_meta orelse (opts.meta_profile != null);
        for (bgs) |bg| {
            const cur_prof = bg.flags & c.block_group_profile_mask;
            const is_mixed = (bg.flags & c.block_group_data) != 0 and (bg.flags & c.block_group_metadata) != 0;
            if (is_mixed) {
                if (!do_data and !do_meta) continue;
                const usage_ok = (bg.length == 0) or (bg.used * 100 <= bg.length * @as(u64, opts.data_usage_max_pct));
                const target_p = opts.data_profile orelse opts.meta_profile;
                const need_convert = if (target_p) |tp| (cur_prof != (tp & c.block_group_profile_mask)) else true;
                if ((need_convert and usage_ok) or (opts.data_usage_max_pct < 100 and usage_ok)) {
                    try data_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
                }
            } else if ((bg.flags & c.block_group_data) != 0 and do_data) {
                const usage_ok = (bg.length == 0) or (bg.used * 100 <= bg.length * @as(u64, opts.data_usage_max_pct));
                const need_convert = if (opts.data_profile) |dp| (cur_prof != (dp & c.block_group_profile_mask)) else true;
                if ((need_convert and usage_ok) or (opts.data_usage_max_pct < 100 and usage_ok)) {
                    try data_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
                }
            } else if ((bg.flags & c.block_group_metadata) != 0 and (bg.flags & c.block_group_system) == 0 and do_meta) {
                const need_convert = if (opts.meta_profile) |mp| (cur_prof != (mp & c.block_group_profile_mask)) else true;
                if (need_convert) {
                    try meta_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
                }
            }
        }
    }

    const total_chunks: u64 = @intCast(data_targets.items.len + meta_targets.items.len);
    var chunks_left: u64 = total_chunks;
    if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = chunks_left, .report = report });

    // 2. Relocate each candidate DATA (or mixed DATA|METADATA) block group in its own critical section.
    for (data_targets.items) |cand| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
        const is_mixed = (cand.flags & c.block_group_metadata) != 0;
        const target_prof = if (opts.data_profile) |dp|
            (dp & c.block_group_profile_mask)
        else if (is_mixed and opts.meta_profile != null)
            (opts.meta_profile.? & c.block_group_profile_mask)
        else
            (cand.flags & c.block_group_profile_mask);

        fs.commit_lock.lockExclusive();
        defer fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        fs.wb_lock.lockExclusive();
        _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
        fs.wb_lock.unlockExclusive();
        defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);

        try write.flushLocked(fs, true);
        const moved = try relocateDataBgLocked(fs, cand.start, cand.length, target_prof, is_mixed);
        fs.node_cache.clear();
        fs.comp_cache.clear();

        report.data_chunks_relocated += 1;
        if (is_mixed) report.meta_chunks_relocated += 1;
        report.data_extents_moved += moved;
        if (chunks_left > 0) chunks_left -= 1;
        if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = chunks_left, .report = report });
    }

    // 3. Relocate each candidate METADATA block group in its own critical section.
    for (meta_targets.items) |cand| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
        const target_prof = if (opts.meta_profile) |mp|
            (mp & c.block_group_profile_mask)
        else
            (cand.flags & c.block_group_profile_mask);

        fs.commit_lock.lockExclusive();
        defer fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        fs.wb_lock.lockExclusive();
        _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
        fs.wb_lock.unlockExclusive();
        defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);

        try write.flushLocked(fs, true);
        try relocateMetaBgLocked(fs, cand.start, cand.length, target_prof);
        fs.node_cache.clear();
        fs.comp_cache.clear();

        report.meta_chunks_relocated += 1;
        if (chunks_left > 0) chunks_left -= 1;
        if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = chunks_left, .report = report });
    }

    return report;
}

fn relocateDataBgLocked(fs: *FS, bg_start: u64, bg_len: u64, target_profile: u64, is_mixed: bool) !usize {
    const bg_end = bg_start + bg_len;
    const t = try Tx.begin(fs);
    defer t.deinit();

    const src_bg = t.space.findBg(bg_start) orelse return 0;
    src_bg.ro_relocating = true;
    t.allow_ro_subvol_write = true;
    t.force_data_profile = target_profile;
    t.relocating_data_bg = .{ .start = bg_start, .end = bg_end };
    if (is_mixed) {
        t.force_meta_profile = target_profile;
        t.relocating_meta_bg = .{ .start = bg_start, .end = bg_end };
    }

    // Collect all DATA extents currently inside [bg_start, bg_end).
    const OldExt = struct { bytenr: u64, length: u64 };
    var old_exts: std.ArrayList(OldExt) = .empty;
    {
        const ext_tree = try t.tree(c.extent_tree_objectid);
        const ScanCtx = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(OldExt),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.extent_item_key) return;
                if (item.data.len < c.extent_item_size) return;
                const flags = std.mem.readInt(u64, item.data[16..24], .little);
                if ((flags & c.extent_flag_data) == 0) return;
                try ctx.list.append(ctx.alloc, .{ .bytenr = item.key.objectid, .length = item.key.offset });
            }
        };
        var sctx: ScanCtx = .{ .alloc = t.allocator, .list = &old_exts };
        try ext_tree.scanRange(
            .{ .objectid = bg_start, .key_type = 0, .offset = 0 },
            .{ .objectid = bg_end - 1, .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sctx,
            ScanCtx.onItem,
        );
    }

    // Allocate & write physical copies of every extent into the target profile chunk (raw bytes preserve compression!).
    const RelocEntry = struct { new_bytenr: u64, length: u64 };
    var reloc_map: std.AutoHashMapUnmanaged(u64, RelocEntry) = .empty;
    const sector_size: usize = fs.sb.sectorsize;
    const csum_sz = try csum.csumSize(fs.sb.csum_type);

    for (old_exts.items) |oe| {
        const num_sectors: usize = @intCast((oe.length + sector_size - 1) / sector_size);
        const tmp_csums = try t.allocator.alloc(u8, num_sectors * csum_sz);
        const has_csum = if (fs.csum_root.bytenr != 0)
            (if (fs.lookupDataCsumsIntoLocked(oe.bytenr, num_sectors, csum_sz, tmp_csums)) true else |_| false)
        else
            false;

        const raw = try t.allocator.alloc(u8, @intCast(oe.length));
        try fs.readExtentVerifiedLocked(oe.bytenr, raw, has_csum);

        const new_bytenr = try t.allocDataExtentNoRef(raw, has_csum);
        try reloc_map.put(t.allocator, oe.bytenr, .{ .new_bytenr = new_bytenr, .length = oe.length });
    }

    // Rewrite every FILE_EXTENT_ITEM across ALL subvolumes & snapshots referencing relocated extents!
    // Using standard CowTree + queueDataRefAdd/queueDataFree automatically handles reflinks & shared snapshot leaves.
    if (reloc_map.count() > 0) {
        var sv_ids: std.ArrayList(u64) = .empty;
        var sv_it = fs.subvols.keyIterator();
        while (sv_it.next()) |k| try sv_ids.append(t.allocator, k.*);
        std.mem.sort(u64, sv_ids.items, {}, std.sort.asc(u64));

        const HitFe = struct {
            key: ondisk.DiskKey,
            fe: ondisk.FileExtent,
            new_bytenr: u64,
        };

        for (sv_ids.items) |sv_id| {
            var ro_ct = try write.readOnlyOrActiveTree(t, sv_id);
            var hits: std.ArrayList(HitFe) = .empty;
            const ScanFe = struct {
                alloc: std.mem.Allocator,
                rmap: *const std.AutoHashMapUnmanaged(u64, RelocEntry),
                list: *std.ArrayList(HitFe),
                fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                    if (item.key.key_type != c.extent_data_key) return;
                    const fe = try ondisk.FileExtent.parse(item.key.offset, item.data);
                    if ((fe.extent_type == c.file_extent_reg or fe.extent_type == c.file_extent_prealloc) and fe.disk_bytenr != 0) {
                        if (ctx.rmap.get(fe.disk_bytenr)) |re| {
                            try ctx.list.append(ctx.alloc, .{
                                .key = item.key,
                                .fe = fe,
                                .new_bytenr = re.new_bytenr,
                            });
                        }
                    }
                }
            };
            var sfe: ScanFe = .{ .alloc = t.allocator, .rmap = &reloc_map, .list = &hits };
            try ro_ct.scanRange(
                .{ .objectid = 0, .key_type = 0, .offset = 0 },
                .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
                &sfe,
                ScanFe.onItem,
            );

            if (hits.items.len == 0) continue;
            const ct = try t.tree(sv_id);
            for (hits.items) |h| {
                const orig_off = h.fe.file_offset -% h.fe.offset;
                var new_fe = h.fe;
                new_fe.disk_bytenr = h.new_bytenr;
                new_fe.generation = t.gen;
                const feb = try new_fe.marshal(t.allocator);
                try ct.put(h.key, feb);
                try t.queueDataRefAdd(h.new_bytenr, h.fe.disk_num_bytes, sv_id, h.key.objectid, orig_off);
                try t.queueDataFree(h.fe.disk_bytenr, h.fe.disk_num_bytes, sv_id, h.key.objectid, orig_off);
            }
        }
    }

    try t.commit(true);
    try removeEmptyBgAfterRelocateLocked(fs, bg_start, bg_len);
    return old_exts.items.len;
}

fn relocateMetaBgLocked(fs: *FS, bg_start: u64, bg_len: u64, target_profile: u64) !void {
    const bg_end = bg_start + bg_len;
    const t = try Tx.begin(fs);
    defer t.deinit();

    const src_bg = t.space.findBg(bg_start) orelse return;
    src_bg.ro_relocating = true;
    t.allow_ro_subvol_write = true;
    t.force_meta_profile = target_profile;
    t.relocating_meta_bg = .{ .start = bg_start, .end = bg_end };

    // Ensure at least one writable target-profile metadata chunk exists BEFORE tree relocation starts!
    var has_target = false;
    for (t.space.groups.items) |bg| {
        if (bg.ro_relocating) continue;
        if ((bg.item.flags & c.block_group_metadata) != 0 and
            (bg.item.flags & c.block_group_profile_mask) == target_profile and
            bg.item.length > bg.item.used)
        {
            has_target = true;
            break;
        }
    }
    if (!has_target) {
        try t.allocateNewChunkWithProfile(c.block_group_metadata, target_profile);
    }

    try t.commit(true);
    try removeEmptyBgAfterRelocateLocked(fs, bg_start, bg_len);
}

/// Phase-2 durable removal of a relocated block group: runs in a SEPARATE synced COW transaction AFTER
/// relocation commit(true) has persisted and retired every pinned extent inside the source block group!
fn removeEmptyBgAfterRelocateLocked(fs: *FS, bg_start: u64, bg_len: u64) !void {
    const sp = try fs.ensureSpaceAllocatorLocked();
    const bg = sp.findBg(bg_start) orelse return;
    if (bg.item.used != 0 or bg.hasAnyPins()) return;

    const t2 = try Tx.begin(fs);
    defer t2.deinit();
    t2.allow_ro_subvol_write = true;
    try t2.removeEmptyBlockGroupTx(bg_start, bg_len);
    try t2.commit(true);
}

// --- Discard / TRIM (Unallocated Physical Regions + Free Space Inside Block Groups) ---

/// Discards/trims unallocated physical disk ranges and free intervals inside block groups across all member devices.
/// Strictly protects `[0, 1 MiB)`, a 64 KiB guard around every Superblock offset, ALL pinned spans,
/// and any physical DEV_EXTENTs freed by Balance whose removal superblock is not yet durable!
pub fn discard(fs: *FS) !DiscardReport {
    return discardWithControl(fs, null, null);
}

pub fn discardWithControl(
    fs: *FS,
    cancel: ?*const std.atomic.Value(bool),
    on_progress: ?DiscardProgressCb,
) !DiscardReport {
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;

    // Hold commit_lock + fs.lock + wb admission gate across drain, scan, and destructive TRIM I/O!
    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    fs.wb_lock.lockExclusive();
    _ = fs.wb_ro_subvol_transition.fetchAdd(1, .acq_rel);
    fs.wb_lock.unlockExclusive();
    defer _ = fs.wb_ro_subvol_transition.fetchSub(1, .release);

    try write.flushLocked(fs, true);

    const alloc = fs.allocator;
    const space = try fs.ensureSpaceAllocatorLocked();
    const one_mib: u64 = 1024 * 1024;
    const sb_guard: u64 = 64 * 1024;

    // Per-device list of discardable physical intervals (indexed by slot index).
    const dev_count = fs.devices.items.len;
    var per_dev_free = try alloc.alloc(std.ArrayList(Interval), dev_count);
    defer {
        for (per_dev_free) |*l| l.deinit(alloc);
        alloc.free(per_dev_free);
    }
    for (per_dev_free) |*l| l.* = .empty;

    // 1. Unallocated physical disk regions outside all DEV_EXTENTs (and any pending-freed DEV_EXTENTs).
    for (fs.devices.items, 0..) |slot, i| {
        var dev_used: std.ArrayList(Interval) = .empty;
        defer dev_used.deinit(alloc);
        try alloc_mod.insertInterval(alloc, &dev_used, .{ .start = 0, .end = one_mib });

        const ScanDe = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(Interval),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                const de = try extent_ondisk.DevExtent.parse(item.data);
                try alloc_mod.insertInterval(ctx.alloc, ctx.list, .{
                    .start = item.key.offset,
                    .end = item.key.offset + de.length,
                });
            }
        };
        var sde: ScanDe = .{ .alloc = alloc, .list = &dev_used };
        try fs.scanRange(
            fs.dev_root.bytenr,
            .{ .objectid = slot.devid, .key_type = c.dev_extent_key, .offset = 0 },
            .{ .objectid = slot.devid, .key_type = c.dev_extent_key, .offset = std.math.maxInt(u64) },
            &sde,
            ScanDe.onItem,
        );
        for (fs.pending_freed_dev_extents.items) |pde| {
            if (pde.devid == slot.devid) {
                try alloc_mod.insertInterval(alloc, &dev_used, .{ .start = pde.start, .end = pde.end });
            }
        }

        const dev_size = slot.dev.size();
        var cur: u64 = one_mib;
        for (dev_used.items) |iv| {
            if (iv.start > cur and iv.start <= dev_size) {
                try alloc_mod.insertInterval(alloc, &per_dev_free[i], .{ .start = cur, .end = iv.start });
            }
            if (iv.end > cur) cur = iv.end;
        }
        if (cur < dev_size) {
            try alloc_mod.insertInterval(alloc, &per_dev_free[i], .{ .start = cur, .end = dev_size });
        }
    }

    // 2. Discard-safe free intervals inside every Block Group (strictly excluding allocated ∪ pinned ∪ pinned_awaiting_sync!).
    for (space.groups.items) |bg| {
        const free_ivs = try alloc_mod.discardableFreeSpaceIntervals(alloc, bg, fs.retained_pinned_awaiting_sync.items);
        defer alloc.free(free_ivs);
        for (free_ivs) |iv| {
            var pos = iv.start;
            while (pos < iv.end) {
                const seg = fs.chunks.mapSegment(pos, iv.end - pos) catch break;
                if (seg.length == 0) break;
                for (seg.slice()) |copy| {
                    if (fs.dev_by_id.get(copy.devid)) |slot_idx| {
                        try alloc_mod.insertInterval(alloc, &per_dev_free[slot_idx], .{
                            .start = copy.offset,
                            .end = copy.offset + seg.length,
                        });
                    }
                }
                pos += seg.length;
            }
        }
    }

    // 3. Strictly subtract protected regions ([0, 1 MiB) and [sb_off, sb_off + 64 KiB)) then invoke dev.discard().
    var report: DiscardReport = .{};
    var total_ranges: u64 = 0;
    for (fs.devices.items, 0..) |_, i| {
        _ = try alloc_mod.removeInterval(alloc, &per_dev_free[i], .{ .start = 0, .end = one_mib });
        for (c.superblock_offsets) |sb_off| {
            _ = try alloc_mod.removeInterval(alloc, &per_dev_free[i], .{ .start = sb_off, .end = sb_off + sb_guard });
        }
        total_ranges += @intCast(per_dev_free[i].items.len);
    }
    var ranges_left: u64 = total_ranges;
    if (on_progress) |cb| cb.func(cb.ctx, .{ .total_ranges = total_ranges, .ranges_left = ranges_left, .report = report });

    for (fs.devices.items, 0..) |slot, i| {
        const dev_size = slot.dev.size();
        for (per_dev_free[i].items) |iv| {
            if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
            if (iv.start >= dev_size) continue;
            const end = @min(iv.end, dev_size);
            if (end <= iv.start) continue;
            const len = end - iv.start;
            try slot.dev.discard(iv.start, len);
            report.extents_discarded += 1;
            report.bytes_discarded += len;
            if (ranges_left > 0) ranges_left -= 1;
            if (on_progress) |cb| cb.func(cb.ctx, .{ .total_ranges = total_ranges, .ranges_left = ranges_left, .report = report });
        }
    }

    return report;
}
