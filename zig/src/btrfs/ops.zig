const std = @import("std");
const c = @import("constants.zig");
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
const write = @import("write.zig");

pub const ScrubReport = struct {
    meta_blocks_checked: usize = 0,
    data_extents_checked: usize = 0,
    mirrors_checked: usize = 0,
    bytes_scrubbed: u64 = 0,
    corrupt_mirrors: usize = 0,
    repaired_mirrors: usize = 0,
    parity_errors: usize = 0,
    parity_repaired: usize = 0,
    unrepairable_errors: usize = 0,
    repair_write_failures: usize = 0,

    pub fn totalErrors(self: ScrubReport) usize {
        return self.corrupt_mirrors + self.parity_errors + self.unrepairable_errors - @min(self.repair_write_failures, self.unrepairable_errors);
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
    defer if (repair and (report.repaired_mirrors > 0 or report.parity_repaired > 0)) {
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
    //    Tree blocks belonging to RAID5/6 chunks are collected for the Full-Stripe parity pass below.
    var r56_tree_blocks: std.AutoHashMapUnmanaged(u64, btree.NodeExpectation) = .empty;
    defer r56_tree_blocks.deinit(alloc);

    const raw_buf = try alloc.alloc(u8, node_size);
    defer alloc.free(raw_buf);
    const good_buf = try alloc.alloc(u8, node_size);
    defer alloc.free(good_buf);

    var zoned_meta_reloc: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer zoned_meta_reloc.deinit(alloc);
    var zoned_data_reloc: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer zoned_data_reloc.deinit(alloc);

    for (meta_blocks.items) |target| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
        const logical = target.logical;
        const is_r56_tree = blk: {
            fs.chunks.lock.lockShared();
            defer fs.chunks.lock.unlockShared();
            const ch = fs.chunks.findChunk(logical, node_size) catch break :blk false;
            break :blk raid56.isRaid56Profile(ch.chunk_type);
        };
        if (is_r56_tree) {
            try r56_tree_blocks.put(alloc, logical, target.exp);
            continue;
        }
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
                                if (fs.is_zoned and @import("zoned.zig").isPhysicalOffsetSequential(alloc, dev, copy.offset)) {
                                    if (fs.chunks.findChunk(logical, node_size)) |ch| {
                                        if ((ch.chunk_type & c.block_group_system) == 0) {
                                            const gop = try zoned_meta_reloc.getOrPutValue(alloc, ch.logical, 0);
                                            gop.value_ptr.* += 1;
                                        } else {
                                            report.unrepairable_errors += 1;
                                        }
                                    } else |_| {
                                        report.unrepairable_errors += 1;
                                    }
                                } else if (dev.writeAt(good_buf, copy.offset)) |_| {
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
    var r56_data_exts: std.ArrayList(DataExt) = .empty;
    defer r56_data_exts.deinit(alloc);
    {
        const ScanData = struct {
            alloc: std.mem.Allocator,
            fs: *FS,
            node_size: u64,
            list: *std.ArrayList(DataExt),
            r56_list: *std.ArrayList(DataExt),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.extent_item_key) return;
                if (item.data.len < c.extent_item_size) return;
                const flags = std.mem.readInt(u64, item.data[16..24], .little);
                if ((flags & c.extent_flag_data) == 0) return;
                const ext: DataExt = .{ .bytenr = item.key.objectid, .length = item.key.offset };
                const is_r56 = blk: {
                    ctx.fs.chunks.lock.lockShared();
                    defer ctx.fs.chunks.lock.unlockShared();
                    const ch = ctx.fs.chunks.findChunk(ext.bytenr, ext.length) catch break :blk false;
                    break :blk raid56.isRaid56Profile(ch.chunk_type);
                };
                if (is_r56) {
                    try ctx.r56_list.append(ctx.alloc, ext);
                } else {
                    try ctx.list.append(ctx.alloc, ext);
                }
            }
        };
        var sd: ScanData = .{ .alloc = alloc, .fs = fs, .node_size = node_size, .list = &data_exts, .r56_list = &r56_data_exts };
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
                                    if (fs.is_zoned and @import("zoned.zig").isPhysicalOffsetSequential(alloc, dev, copy.offset)) {
                                        if (fs.chunks.findChunk(ext.bytenr, ext.length)) |ch| {
                                            const gop = try zoned_data_reloc.getOrPutValue(alloc, ch.logical, 0);
                                            gop.value_ptr.* += 1;
                                        } else |_| {
                                            report.unrepairable_errors += 1;
                                        }
                                    } else if (dev.writeAt(seg_good, copy.offset)) |_| {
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

    // 5. Full-Stripe RAID5/6 scrub & repair pass (SYSTEM/METADATA/DATA/MIXED).
    if (r56_tree_blocks.count() > 0 or r56_data_exts.items.len > 0) {
        const R56DataSpan = struct { bytenr: u64, length: u64 };
        const spans = try alloc.alloc(R56DataSpan, r56_data_exts.items.len);
        defer alloc.free(spans);
        for (r56_data_exts.items, 0..) |e, idx| spans[idx] = .{ .bytenr = e.bytenr, .length = e.length };
        try scrubRaid56ChunksLocked(
            fs,
            alloc,
            pool,
            &r56_tree_blocks,
            spans,
            node_size,
            sector_size,
            csum_type,
            csum_sz,
            meta_uuid,
            repair,
            cancel,
            &report,
        );
    }

    if (report.parity_errors > 0) {
        _ = fs.metrics.raid56_scrub_parity_errors.fetchAdd(report.parity_errors, .monotonic);
    }
    if (report.parity_repaired > 0) {
        _ = fs.metrics.raid56_scrub_parity_repaired.fetchAdd(report.parity_repaired, .monotonic);
    }

    if (repair and fs.is_zoned and (zoned_data_reloc.count() > 0 or zoned_meta_reloc.count() > 0)) {
        var dit = zoned_data_reloc.iterator();
        while (dit.next()) |e| {
            const bg_start = e.key_ptr.*;
            const cnt = e.value_ptr.*;
            if (fs.chunks.findChunk(bg_start, 1)) |ch| {
                const prof = ch.chunk_type & c.block_group_profile_mask;
                if (relocateDataBgLocked(fs, ch.logical, ch.length, prof, false)) |_| {
                    report.repaired_mirrors += cnt;
                } else |_| {
                    report.unrepairable_errors += cnt;
                }
            } else |_| {
                report.unrepairable_errors += cnt;
            }
        }
        var mit = zoned_meta_reloc.iterator();
        while (mit.next()) |e| {
            const bg_start = e.key_ptr.*;
            const cnt = e.value_ptr.*;
            if (fs.chunks.findChunk(bg_start, 1)) |ch| {
                const prof = ch.chunk_type & c.block_group_profile_mask;
                if (relocateMetaBgLocked(fs, ch.logical, ch.length, prof)) {
                    report.repaired_mirrors += cnt;
                } else |_| {
                    report.unrepairable_errors += cnt;
                }
            } else |_| {
                report.unrepairable_errors += cnt;
            }
        }
        fs.node_cache.clear();
        fs.comp_cache.clear();
    }

    if (repair and (report.repaired_mirrors > 0 or report.parity_repaired > 0)) {
        try fs.syncAllDevices();
        fs.node_cache.clear();
        fs.comp_cache.clear();
    }
    if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = 0, .bytes_scrubbed = report.bytes_scrubbed, .report = report });

    return report;
}

const Raid56UnitKind = enum(u8) { none, tree, data_csum, data_nocsum };

const Raid56ScrubUnit = struct {
    kind: Raid56UnitKind = .none,
    logical: u64 = 0,
    tree_exp: btree.NodeExpectation = .{},
    exp_csum: [32]u8 = @splat(0),
};

fn scrubRaid56ChunksLocked(
    fs: *FS,
    alloc: std.mem.Allocator,
    pool: chunk.DevicePool,
    tree_blocks: *const std.AutoHashMapUnmanaged(u64, btree.NodeExpectation),
    data_exts: anytype,
    node_size: usize,
    sector_size: usize,
    csum_type: u16,
    csum_sz: usize,
    meta_uuid: [16]u8,
    repair: bool,
    cancel: ?*const std.atomic.Value(bool),
    report: *ScrubReport,
) !void {
    // Snapshot RAID5/6 chunks so we don't hold chunks.lock while doing disk I/O.
    var r56_chunks: std.ArrayList(ondisk.ChunkItem) = .empty;
    defer {
        for (r56_chunks.items) |*ch| ch.deinit(alloc);
        r56_chunks.deinit(alloc);
    }
    {
        fs.chunks.lock.lockShared();
        defer fs.chunks.lock.unlockShared();
        for (fs.chunks.chunks.items) |ch| {
            if (raid56.isRaid56Profile(ch.chunk_type)) {
                try r56_chunks.append(alloc, try ch.clone(alloc));
            }
        }
    }

    for (r56_chunks.items) |ch| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
        const nr_data = try raid56.dataStripes(&ch);
        const nr_parity = raid56.parityCount(ch.chunk_type);
        const sl: u64 = if (ch.stripe_len > 0) ch.stripe_len else raid56.default_stripe_len;
        const sl_usize: usize = @intCast(sl);
        const full_len = @as(u64, nr_data) * sl;
        var unit_size: usize = if ((ch.chunk_type & c.block_group_data) != 0) sector_size else node_size;
        if (unit_size == 0 or sl_usize % unit_size != 0) unit_size = sector_size;
        const units_per_stripe = sl_usize / unit_size;

        // stripe_nr -> flat array [nr_data * units_per_stripe]Raid56ScrubUnit
        var active: std.AutoHashMapUnmanaged(u64, []Raid56ScrubUnit) = .empty;
        defer {
            var vit = active.valueIterator();
            while (vit.next()) |grid_ptr| alloc.free(grid_ptr.*);
            active.deinit(alloc);
        }

        const getGrid = struct {
            fn call(a: std.mem.Allocator, map: *std.AutoHashMapUnmanaged(u64, []Raid56ScrubUnit), sn: u64, count: usize) ![]Raid56ScrubUnit {
                const gop = try map.getOrPut(a, sn);
                if (!gop.found_existing) {
                    const g = try a.alloc(Raid56ScrubUnit, count);
                    @memset(g, .{});
                    gop.value_ptr.* = g;
                }
                return gop.value_ptr.*;
            }
        }.call;

        const ch_end = ch.logical + ch.length;
        {
            var tit = tree_blocks.iterator();
            while (tit.next()) |e| {
                const bytenr = e.key_ptr.*;
                if (bytenr < ch.logical or bytenr + node_size > ch_end) continue;
                const rel = bytenr - ch.logical;
                const sn = rel / full_len;
                const in_full = rel % full_len;
                const d_slot: usize = @intCast(in_full / sl);
                const u_idx: usize = @intCast((in_full % sl) / unit_size);
                const g = try getGrid(alloc, &active, sn, nr_data * units_per_stripe);
                g[d_slot * units_per_stripe + u_idx] = .{
                    .kind = .tree,
                    .logical = bytenr,
                    .tree_exp = e.value_ptr.*,
                };
            }
        }
        for (data_exts) |ext| {
            if (ext.bytenr < ch.logical or ext.bytenr + ext.length > ch_end) continue;
            report.data_extents_checked += 1;
            const num_sectors: usize = @intCast((ext.length + sector_size - 1) / sector_size);
            const exp_all = try alloc.alloc(u8, num_sectors * csum_sz);
            defer alloc.free(exp_all);
            const has_all: bool = if (num_sectors > 0 and fs.csum_root.bytenr != 0) blk: {
                fs.lookupDataCsumsIntoLocked(ext.bytenr, num_sectors, csum_sz, exp_all) catch break :blk false;
                break :blk true;
            } else false;

            for (0..num_sectors) |s| {
                const sec_log = ext.bytenr + @as(u64, s) * sector_size;
                const rel = sec_log - ch.logical;
                const sn = rel / full_len;
                const in_full = rel % full_len;
                const d_slot: usize = @intCast(in_full / sl);
                const u_idx: usize = @intCast((in_full % sl) / unit_size);
                const g = try getGrid(alloc, &active, sn, nr_data * units_per_stripe);
                var um: Raid56ScrubUnit = .{ .kind = .data_nocsum, .logical = sec_log };
                if (has_all) {
                    um.kind = .data_csum;
                    @memcpy(um.exp_csum[0..csum_sz], exp_all[s * csum_sz .. (s + 1) * csum_sz]);
                } else if (fs.csum_root.bytenr != 0) {
                    if (fs.lookupDataCsumsIntoLocked(sec_log, 1, csum_sz, um.exp_csum[0..csum_sz])) |_| {
                        um.kind = .data_csum;
                    } else |_| {}
                }
                g[d_slot * units_per_stripe + u_idx] = um;
            }
        }

        if (active.count() == 0) continue;

        var stripe_nrs: std.ArrayList(u64) = .empty;
        defer stripe_nrs.deinit(alloc);
        {
            var kit = active.keyIterator();
            while (kit.next()) |sn_ptr| try stripe_nrs.append(alloc, sn_ptr.*);
            std.mem.sort(u64, stripe_nrs.items, {}, std.sort.asc(u64));
        }

        const total_slots = nr_data + nr_parity;
        const slot_p = nr_data;
        const slot_q = nr_data + 1;

        const data_bufs = try alloc.alloc([]u8, nr_data);
        var alloced_d: usize = 0;
        defer {
            for (0..alloced_d) |j| alloc.free(data_bufs[j]);
            alloc.free(data_bufs);
        }
        for (0..nr_data) |j| {
            data_bufs[j] = try alloc.alloc(u8, sl_usize);
            alloced_d = j + 1;
        }
        const p_buf = try alloc.alloc(u8, sl_usize);
        defer alloc.free(p_buf);
        const q_buf: ?[]u8 = if (nr_parity == 2) try alloc.alloc(u8, sl_usize) else null;
        defer if (q_buf) |qb| alloc.free(qb);

        const exp_p = try alloc.alloc(u8, unit_size);
        defer alloc.free(exp_p);
        const exp_q = try alloc.alloc(u8, unit_size);
        defer alloc.free(exp_q);
        const rec_a = try alloc.alloc(u8, unit_size);
        defer alloc.free(rec_a);
        const rec_b = try alloc.alloc(u8, unit_size);
        defer alloc.free(rec_b);
        const u_data = try alloc.alloc([]const u8, nr_data);
        defer alloc.free(u_data);
        const u_data_opt = try alloc.alloc(?[]const u8, nr_data);
        defer alloc.free(u_data_opt);
        const merged = try alloc.alloc([]const u8, nr_data);
        defer alloc.free(merged);
        const io_err = try alloc.alloc(bool, total_slots);
        defer alloc.free(io_err);
        const dev_missing = try alloc.alloc(bool, total_slots);
        defer alloc.free(dev_missing);

        for (stripe_nrs.items) |sn| {
            if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
            var rfs = try raid56.mapFullStripe(alloc, &ch, sn);
            defer rfs.deinit(alloc);

            @memset(io_err, false);
            @memset(dev_missing, false);

            for (0..nr_data) |j| {
                const dev = pool.get(rfs.data[j].devid) orelse {
                    io_err[j] = true;
                    dev_missing[j] = true;
                    continue;
                };
                if (dev.readAt(data_bufs[j], rfs.data[j].phys_off)) |nr| {
                    if (nr != sl_usize) io_err[j] = true;
                } else |_| io_err[j] = true;
            }
            if (pool.get(rfs.p.devid)) |pd| {
                if (pd.readAt(p_buf, rfs.p.phys_off)) |nr| {
                    if (nr != sl_usize) io_err[slot_p] = true;
                } else |_| io_err[slot_p] = true;
            } else {
                io_err[slot_p] = true;
                dev_missing[slot_p] = true;
            }
            if (nr_parity == 2) {
                if (pool.get(rfs.q.devid)) |qd| {
                    if (qd.readAt(q_buf.?, rfs.q.phys_off)) |nr| {
                        if (nr != sl_usize) io_err[slot_q] = true;
                    } else |_| io_err[slot_q] = true;
                } else {
                    io_err[slot_q] = true;
                    dev_missing[slot_q] = true;
                }
            }
            report.bytes_scrubbed += @as(u64, total_slots) * sl;

            const grid = active.get(sn).?;
            for (0..units_per_stripe) |u_idx| {
                var has_alloc = false;
                for (0..nr_data) |j| {
                    if (grid[j * units_per_stripe + u_idx].kind != .none) {
                        has_alloc = true;
                        break;
                    }
                }
                if (!has_alloc) continue;

                const off = u_idx * unit_size;
                for (0..nr_data) |j| {
                    u_data[j] = data_bufs[j][off .. off + unit_size];
                    u_data_opt[j] = if (io_err[j]) null else u_data[j];
                }
                const u_p = p_buf[off .. off + unit_size];
                const u_q: ?[]const u8 = if (q_buf) |qb| qb[off .. off + unit_size] else null;

                const verifyUnitSlot = struct {
                    fn ok(um: Raid56ScrubUnit, cand: []const u8, ct: u16, csz: usize, mu: [16]u8) bool {
                        return switch (um.kind) {
                            .tree => validateRawTreeBlock(cand, ct, mu, um.logical, um.tree_exp),
                            .data_csum => if (csum.verifyCsum(ct, cand, um.exp_csum[0..csz])) |_| true else |_| false,
                            else => true,
                        };
                    }
                }.ok;
                const writeSlot = struct {
                    fn doWrite(p_pool: chunk.DevicePool, loc: raid56.StripeLoc, u_off: usize, data: []const u8) bool {
                        const dev = p_pool.get(loc.devid) orelse return false;
                        if (dev.readOnly()) return false;
                        _ = dev.writeAt(data, loc.phys_off + u_off) catch return false;
                        return true;
                    }
                }.doWrite;

                var bad_data: std.ArrayList(usize) = .empty;
                defer bad_data.deinit(alloc);

                for (0..nr_data) |j| {
                    const um = grid[j * units_per_stripe + u_idx];
                    if (um.kind == .tree) {
                        report.meta_blocks_checked += 1;
                        report.mirrors_checked += 1;
                    } else if (um.kind == .data_csum) {
                        report.mirrors_checked += 1;
                    }
                    if (io_err[j]) {
                        try bad_data.append(alloc, j);
                    } else if ((um.kind == .tree or um.kind == .data_csum) and !verifyUnitSlot(um, u_data[j], csum_type, csum_sz, meta_uuid)) {
                        try bad_data.append(alloc, j);
                    }
                }

                if (bad_data.items.len == 0) {
                    if (nr_parity == 1) {
                        try raid56.genRaid5Parity(u_data, exp_p);
                        if (io_err[slot_p] or !std.mem.eql(u8, u_p, exp_p)) {
                            report.parity_errors += 1;
                            if (repair) {
                                if (!dev_missing[slot_p] and writeSlot(pool, rfs.p, off, exp_p)) {
                                    report.parity_repaired += 1;
                                } else {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                            }
                        }
                    } else {
                        try raid56.genRaid6Parity(u_data, exp_p, exp_q);
                        const p_ok = !io_err[slot_p] and std.mem.eql(u8, u_p, exp_p);
                        const q_ok = !io_err[slot_q] and std.mem.eql(u8, u_q.?, exp_q);
                        if (p_ok and q_ok) continue;

                        if (!p_ok and q_ok) {
                            report.parity_errors += 1;
                            if (repair) {
                                if (!dev_missing[slot_p] and writeSlot(pool, rfs.p, off, exp_p)) {
                                    report.parity_repaired += 1;
                                } else {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                            }
                        } else if (p_ok and !q_ok) {
                            report.parity_errors += 1;
                            if (repair) {
                                if (!dev_missing[slot_q] and writeSlot(pool, rfs.q, off, exp_q)) {
                                    report.parity_repaired += 1;
                                } else {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                            }
                        } else {
                            // Both P and Q disagree: check if a unique unchecksummed slot reconciles P & Q.
                            var unique_u: ?usize = null;
                            var unique_rec: ?[]u8 = null;
                            defer if (unique_rec) |ur| alloc.free(ur);
                            if (!io_err[slot_p] and !io_err[slot_q]) {
                                var matches: usize = 0;
                                for (0..nr_data) |u| {
                                    const k = grid[u * units_per_stripe + u_idx].kind;
                                    if (k != .none and k != .data_nocsum) continue;
                                    raid56.recoverRaid5Single(u_data_opt, u_p, u, rec_a) catch continue;
                                    for (0..nr_data) |j| merged[j] = if (j == u) rec_a else u_data[j];
                                    raid56.genRaid6Parity(merged, rec_b, exp_q) catch continue;
                                    if (std.mem.eql(u8, exp_q, u_q.?)) {
                                        matches += 1;
                                        unique_u = u;
                                        if (unique_rec) |old| alloc.free(old);
                                        unique_rec = try alloc.dupe(u8, rec_a);
                                    }
                                }
                                if (matches != 1) unique_u = null;
                            }
                            if (unique_u) |u_slot| {
                                report.corrupt_mirrors += 1;
                                if (repair) {
                                    if (!dev_missing[u_slot] and writeSlot(pool, rfs.data[u_slot], off, unique_rec.?)) {
                                        report.repaired_mirrors += 1;
                                    } else {
                                        report.unrepairable_errors += 1;
                                        report.repair_write_failures += 1;
                                    }
                                }
                            } else {
                                try raid56.genRaid6Parity(u_data, exp_p, exp_q);
                                report.parity_errors += 2;
                                if (repair) {
                                    if (!dev_missing[slot_p] and writeSlot(pool, rfs.p, off, exp_p)) {
                                        report.parity_repaired += 1;
                                    } else {
                                        report.unrepairable_errors += 1;
                                        report.repair_write_failures += 1;
                                    }
                                    if (!dev_missing[slot_q] and writeSlot(pool, rfs.q, off, exp_q)) {
                                        report.parity_repaired += 1;
                                    } else {
                                        report.unrepairable_errors += 1;
                                        report.repair_write_failures += 1;
                                    }
                                }
                            }
                        }
                    }
                } else if (bad_data.items.len == 1) {
                    const bad_a = bad_data.items[0];
                    const um_a = grid[bad_a * units_per_stripe + u_idx];
                    report.corrupt_mirrors += 1;
                    if (nr_parity == 1) {
                        if (io_err[slot_p]) {
                            report.parity_errors += 1;
                            report.unrepairable_errors += 2;
                            continue;
                        }
                        if (raid56.recoverRaid5Single(u_data_opt, u_p, bad_a, rec_a)) |_| {
                            if (verifyUnitSlot(um_a, rec_a, csum_type, csum_sz, meta_uuid)) {
                                if (repair) {
                                    if (!dev_missing[bad_a] and writeSlot(pool, rfs.data[bad_a], off, rec_a)) {
                                        report.repaired_mirrors += 1;
                                    } else {
                                        report.unrepairable_errors += 1;
                                        report.repair_write_failures += 1;
                                    }
                                }
                            } else {
                                report.unrepairable_errors += 1;
                            }
                        } else |_| {
                            report.unrepairable_errors += 1;
                        }
                    } else {
                        var repaired_a = false;
                        if (!io_err[slot_p]) {
                            if (raid56.recoverRaid5Single(u_data_opt, u_p, bad_a, rec_a)) |_| {
                                if (verifyUnitSlot(um_a, rec_a, csum_type, csum_sz, meta_uuid)) {
                                    repaired_a = true;
                                    if (repair) {
                                        if (!dev_missing[bad_a] and writeSlot(pool, rfs.data[bad_a], off, rec_a)) {
                                            report.repaired_mirrors += 1;
                                        } else {
                                            report.unrepairable_errors += 1;
                                            report.repair_write_failures += 1;
                                        }
                                    }
                                    for (0..nr_data) |j| merged[j] = if (j == bad_a) rec_a else u_data[j];
                                    try raid56.genRaid6Parity(merged, exp_p, exp_q);
                                    if (io_err[slot_q] or !std.mem.eql(u8, u_q.?, exp_q)) {
                                        report.parity_errors += 1;
                                        if (repair) {
                                            if (!dev_missing[slot_q] and writeSlot(pool, rfs.q, off, exp_q)) {
                                                report.parity_repaired += 1;
                                            } else {
                                                report.unrepairable_errors += 1;
                                                report.repair_write_failures += 1;
                                            }
                                        }
                                    }
                                }
                            } else |_| {}
                        }
                        if (!repaired_a and !io_err[slot_q]) {
                            if (raid56.recoverRaid6Dual(alloc, u_data_opt, null, u_q, bad_a, slot_p, rec_a, rec_b)) |_| {
                                if (verifyUnitSlot(um_a, rec_a, csum_type, csum_sz, meta_uuid)) {
                                    repaired_a = true;
                                    report.parity_errors += 1;
                                    if (repair) {
                                        if (!dev_missing[bad_a] and writeSlot(pool, rfs.data[bad_a], off, rec_a)) {
                                            report.repaired_mirrors += 1;
                                        } else {
                                            report.unrepairable_errors += 1;
                                            report.repair_write_failures += 1;
                                        }
                                        if (!dev_missing[slot_p] and writeSlot(pool, rfs.p, off, rec_b)) {
                                            report.parity_repaired += 1;
                                        } else {
                                            report.unrepairable_errors += 1;
                                            report.repair_write_failures += 1;
                                        }
                                    }
                                }
                            } else |_| {}
                        }
                        if (!repaired_a and !io_err[slot_p] and !io_err[slot_q]) {
                            for (0..nr_data) |u| {
                                if (u == bad_a) continue;
                                const k = grid[u * units_per_stripe + u_idx].kind;
                                if (k != .none and k != .data_nocsum) continue;
                                const fa = @min(bad_a, u);
                                const fb = @max(bad_a, u);
                                raid56.recoverRaid6Dual(alloc, u_data_opt, u_p, u_q, fa, fb, rec_a, rec_b) catch continue;
                                const cand_bad = if (fb == bad_a) rec_b else rec_a;
                                const cand_u = if (fb == bad_a) rec_a else rec_b;
                                if (verifyUnitSlot(um_a, cand_bad, csum_type, csum_sz, meta_uuid)) {
                                    repaired_a = true;
                                    report.corrupt_mirrors += 1;
                                    if (repair) {
                                        if (!dev_missing[bad_a] and writeSlot(pool, rfs.data[bad_a], off, cand_bad)) {
                                            report.repaired_mirrors += 1;
                                        } else {
                                            report.unrepairable_errors += 1;
                                            report.repair_write_failures += 1;
                                        }
                                        if (!dev_missing[u] and writeSlot(pool, rfs.data[u], off, cand_u)) {
                                            report.repaired_mirrors += 1;
                                        } else {
                                            report.unrepairable_errors += 1;
                                            report.repair_write_failures += 1;
                                        }
                                    }
                                    break;
                                }
                            }
                        }
                        if (!repaired_a) report.unrepairable_errors += 1;
                    }
                } else if (bad_data.items.len == 2) {
                    const bad_a = bad_data.items[0];
                    const bad_b = bad_data.items[1];
                    const um_a = grid[bad_a * units_per_stripe + u_idx];
                    const um_b = grid[bad_b * units_per_stripe + u_idx];
                    report.corrupt_mirrors += 2;
                    if (nr_parity < 2 or io_err[slot_p] or io_err[slot_q]) {
                        report.unrepairable_errors += 2;
                        continue;
                    }
                    if (raid56.recoverRaid6Dual(alloc, u_data_opt, u_p, u_q, bad_a, bad_b, rec_a, rec_b)) |_| {
                        if (verifyUnitSlot(um_a, rec_a, csum_type, csum_sz, meta_uuid) and
                            verifyUnitSlot(um_b, rec_b, csum_type, csum_sz, meta_uuid))
                        {
                            if (repair) {
                                if (!dev_missing[bad_a] and writeSlot(pool, rfs.data[bad_a], off, rec_a)) {
                                    report.repaired_mirrors += 1;
                                } else {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                                if (!dev_missing[bad_b] and writeSlot(pool, rfs.data[bad_b], off, rec_b)) {
                                    report.repaired_mirrors += 1;
                                } else {
                                    report.unrepairable_errors += 1;
                                    report.repair_write_failures += 1;
                                }
                            }
                        } else {
                            report.unrepairable_errors += 2;
                        }
                    } else |_| {
                        report.unrepairable_errors += 2;
                    }
                } else {
                    report.corrupt_mirrors += bad_data.items.len;
                    report.unrepairable_errors += bad_data.items.len;
                }
            }
        }
    }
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

    // 1. Collect snapshot of candidate DATA, METADATA, and SYSTEM block groups under commit_lock -> lock -> wb_lock.
    const BgCand = struct { start: u64, length: u64, used: u64, flags: u64 };
    var data_targets: std.ArrayList(BgCand) = .empty;
    defer data_targets.deinit(alloc);
    var meta_targets: std.ArrayList(BgCand) = .empty;
    defer meta_targets.deinit(alloc);
    var sys_targets: std.ArrayList(BgCand) = .empty;
    defer sys_targets.deinit(alloc);
    var sys_target_prof: u64 = 0;

    {
        fs.commit_lock.lockExclusive();
        defer fs.commit_lock.unlockExclusive();
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        if (fs.is_zoned) {
            const zoned_ops = @import("zoned.zig");
            if (opts.data_profile) |dp| {
                if (!zoned_ops.profileSupported(c.block_group_data | (dp & c.block_group_profile_mask), fs.has_raid_stripe)) {
                    return fs_mod.FsError.Unsupported;
                }
            }
            if (opts.meta_profile) |mp| {
                if (!zoned_ops.profileSupported(c.block_group_metadata | (mp & c.block_group_profile_mask), fs.has_raid_stripe)) {
                    return fs_mod.FsError.Unsupported;
                }
            }
        }

        // Fail closed: RAID5/6 cannot be combined with RAID_STRIPE_TREE.
        if (fs.has_raid_stripe or (fs.sb.incompat_flags & c.incompat_raid_stripe_tree) != 0) {
            if (opts.data_profile) |dp| {
                if (raid56.isRaid56Profile(dp)) return fs_mod.FsError.Unsupported;
            }
            if (opts.meta_profile) |mp| {
                if (raid56.isRaid56Profile(mp)) return fs_mod.FsError.Unsupported;
            }
        }
        if (opts.meta_profile) |mp| {
            sys_target_prof = mp & c.block_group_profile_mask;
            if (sys_target_prof == c.block_group_raid0 or sys_target_prof == c.block_group_raid10) {
                sys_target_prof = if (fs.devices.items.len >= 2) c.block_group_raid1 else 0;
            }
        }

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
            } else if ((bg.flags & c.block_group_system) != 0 and opts.meta_profile != null) {
                if (cur_prof != sys_target_prof) {
                    try sys_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
                }
            }
        }
    }

    const total_chunks: u64 = @intCast(data_targets.items.len + meta_targets.items.len + sys_targets.items.len);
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

    // 4. Relocate SYSTEM block groups when -mconvert changes metadata profile.
    for (sys_targets.items) |cand| {
        if (isCancelled(cancel)) return fs_mod.FsError.MaintenanceCancelled;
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
        try relocateSystemBgLocked(fs, cand.start, cand.length, sys_target_prof);
        fs.node_cache.clear();
        fs.comp_cache.clear();

        report.meta_chunks_relocated += 1;
        if (chunks_left > 0) chunks_left -= 1;
        if (on_progress) |cb| cb.func(cb.ctx, .{ .total_chunks = total_chunks, .chunks_left = chunks_left, .report = report });
    }

    return report;
}

fn relocateSystemBgLocked(fs: *FS, bg_start: u64, bg_len: u64, target_profile: u64) !void {
    {
        const sp = try fs.ensureSpaceAllocatorLocked();
        var has_other = false;
        for (sp.groups.items) |g| {
            if (g.item.start != bg_start and (g.item.flags & c.block_group_system) != 0 and
                (g.item.flags & c.block_group_profile_mask) == target_profile)
            {
                has_other = true;
                break;
            }
        }
        if (!has_other) {
            const t0 = try Tx.begin(fs);
            defer t0.deinit();
            t0.allow_ro_subvol_write = true;
            try t0.allocateNewChunkWithProfile(c.block_group_system, target_profile);
            try t0.commit(true);
        }
    }
    {
        const t1 = try Tx.begin(fs);
        defer t1.deinit();
        if (t1.space.findBg(bg_start)) |old| old.ro_relocating = true;
        defer if (t1.space.findBg(bg_start)) |old| {
            old.ro_relocating = false;
        };
        t1.allow_ro_subvol_write = true;
        t1.force_sys_profile = target_profile;
        t1.relocating_sys_bg = .{ .start = bg_start, .end = bg_start + bg_len };
        t1.force_commit = true;
        try t1.commit(true);
    }
    {
        const t2 = try Tx.begin(fs);
        defer t2.deinit();
        t2.allow_ro_subvol_write = true;
        t2.force_sys_profile = target_profile;
        try t2.removeEmptyBlockGroupTx(bg_start, bg_len);
        try t2.commit(true);
    }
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
    if (fs.is_zoned) {
        const zoned_ops = @import("zoned.zig");
        var zrep: DiscardReport = .{};
        const reclaimed = try fs.reclaimEmptyZonedBgsLocked();
        zrep.extents_discarded += reclaimed;
        zrep.bytes_discarded += @as(u64, reclaimed) * fs.zone_size;

        for (fs.devices.items) |slot| {
            const zi = slot.dev.zonedInfo() orelse continue;
            var used_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer used_set.deinit(alloc);
            for (fs.chunks.chunks.items) |ch| {
                const prof = ch.chunk_type & c.block_group_profile_mask;
                const stripe_bytes: u64 = switch (prof) {
                    c.block_group_raid0 => if (ch.stripes.len > 0) ch.length / ch.stripes.len else ch.length,
                    c.block_group_raid10 => if (ch.stripes.len >= 2) ch.length / (ch.stripes.len / 2) else ch.length,
                    else => ch.length,
                };
                for (ch.stripes) |st| {
                    if (st.devid != slot.devid) continue;
                    var off = (st.offset / fs.zone_size) * fs.zone_size;
                    const end = st.offset + @max(stripe_bytes, fs.zone_size);
                    while (off < end) : (off += fs.zone_size) {
                        try used_set.put(alloc, off, {});
                    }
                }
            }
            const all_z = try slot.dev.reportZones(alloc, 0, zi.num_zones);
            defer alloc.free(all_z);
            for (all_z) |z| {
                if (zoned_ops.isReservedZone(z.start, fs.zone_size) or used_set.contains(z.start)) continue;
                if (z.zone_type.isSequential()) {
                    if (z.condition != .empty and z.condition != .read_only and z.condition != .offline) {
                        try slot.dev.resetZone(z.start);
                        zrep.extents_discarded += 1;
                        zrep.bytes_discarded += z.length;
                        _ = fs.metrics.zoned_resets.fetchAdd(1, .monotonic);
                        if (fs.event_log) |ev| ev.logZonedZoneReset(slot.devid, z.start, z.start / fs.zone_size, "discard");
                    }
                } else if (z.zone_type == .conventional) {
                    if (slot.dev.discard(z.start, z.length)) |_| {
                        zrep.extents_discarded += 1;
                        zrep.bytes_discarded += z.length;
                    } else |_| {}
                }
            }
        }
        zoned_ops.refreshActiveZones(fs);
        try fs.syncAllDevices();
        return zrep;
    }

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
    //    For RAID5/6 block groups, ONLY 100%-free Full Stripes may be discarded (all data + P/Q stripes together).
    for (space.groups.items) |bg| {
        const free_ivs = try alloc_mod.discardableFreeSpaceIntervals(alloc, bg, fs.retained_pinned_awaiting_sync.items);
        defer alloc.free(free_ivs);
        if (raid56.isRaid56Profile(bg.item.flags)) {
            const ch_copy = blk: {
                fs.chunks.lock.lockShared();
                defer fs.chunks.lock.unlockShared();
                const ch = fs.chunks.findChunk(bg.item.start, bg.item.length) catch break :blk null;
                break :blk try ch.clone(alloc);
            };
            if (ch_copy) |ch_val| {
                var ch_mut = ch_val;
                defer ch_mut.deinit(alloc);
                const nr_data = raid56.dataStripes(&ch_mut) catch continue;
                const sl: u64 = if (ch_mut.stripe_len > 0) ch_mut.stripe_len else raid56.default_stripe_len;
                const full_len = @as(u64, nr_data) * sl;
                for (free_ivs) |iv| {
                    if (iv.end <= ch_mut.logical or iv.start >= ch_mut.logical + ch_mut.length) continue;
                    const rel_s = @max(iv.start, ch_mut.logical) - ch_mut.logical;
                    const rel_e = @min(iv.end, ch_mut.logical + ch_mut.length) - ch_mut.logical;
                    const first_full = alloc_mod.alignUp(rel_s, full_len);
                    const last_full = (rel_e / full_len) * full_len;
                    if (last_full <= first_full) continue;
                    var sn = first_full / full_len;
                    const end_sn = last_full / full_len;
                    while (sn < end_sn) : (sn += 1) {
                        for (ch_mut.stripes) |st| {
                            if (fs.dev_by_id.get(st.devid)) |slot_idx| {
                                const p_s = st.offset + sn * sl;
                                try alloc_mod.insertInterval(alloc, &per_dev_free[slot_idx], .{ .start = p_s, .end = p_s + sl });
                            }
                        }
                    }
                }
            }
            continue;
        }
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
