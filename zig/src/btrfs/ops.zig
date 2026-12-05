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
};

pub const BalanceOptions = struct {
    data_profile: ?u64 = null,
    meta_profile: ?u64 = null,
    data_usage_max_pct: u8 = 100,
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

fn collectTreeBlocksForScrub(
    fs: *FS,
    bytenr: u64,
    visited: *std.AutoHashMapUnmanaged(u64, void),
    out_list: *std.ArrayList(u64),
) anyerror!void {
    if (bytenr == 0 or visited.contains(bytenr)) return;
    try visited.put(fs.allocator, bytenr, {});
    try out_list.append(fs.allocator, bytenr);

    // Read using normal failover so we can traverse even when mirror 0 is corrupt!
    const blk = fs.readNode(bytenr) catch return;
    defer blk.release();
    if (blk.header.level > 0) {
        for (0..blk.header.nritems) |i| {
            try collectTreeBlocksForScrub(fs, blk.keyPtr(i).blockptr, visited, out_list);
        }
    }
}

fn validateRawTreeBlock(raw: []const u8, csum_type: u16, expected_meta_uuid: [16]u8, expected_logical: u64) bool {
    if (raw.len < c.header_size) return false;
    const hdr = ondisk.Header.parse(raw) catch return false;
    if (hdr.bytenr != expected_logical) return false;
    if (!std.mem.eql(u8, &hdr.fsid, &expected_meta_uuid)) return false;
    csum.verifyCsum(csum_type, raw[0x20..], &hdr.csum) catch return false;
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

/// Verifies every mirror of every active metadata tree block and data extent across all member devices.
/// When `repair == true` (requires RW volume), overwrites corrupted mirrors from verified good mirrors and syncs.
pub fn scrub(fs: *FS, repair: bool) !ScrubReport {
    if (repair and fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    if (!fs.read_only) {
        try fs.flush(true);
    }

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();

    var report: ScrubReport = .{};
    const alloc = fs.allocator;
    const node_size: usize = fs.sb.nodesize;
    const sector_size: usize = fs.sb.sectorsize;
    const csum_type = fs.sb.csum_type;
    const csum_sz = try csum.csumSize(csum_type);
    const meta_uuid = fs.sb.effectiveMetadataUuid();
    const pool = fs.devicePool();

    // 1. Collect all active metadata tree blocks across ALL roots (including DATA_RELOC_TREE / RAID_STRIPE_TREE / subvols).
    var visited: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer visited.deinit(alloc);
    var meta_blocks: std.ArrayList(u64) = .empty;
    defer meta_blocks.deinit(alloc);

    try collectTreeBlocksForScrub(fs, fs.sb.root, &visited, &meta_blocks);
    try collectTreeBlocksForScrub(fs, fs.sb.chunk_root, &visited, &meta_blocks);

    // Scan every ROOT_ITEM in ROOT_TREE so no auxiliary tree is missed.
    var all_root_bytenrs: std.ArrayList(u64) = .empty;
    defer all_root_bytenrs.deinit(alloc);
    {
        const ScanRoots = struct {
            alloc: std.mem.Allocator,
            list: *std.ArrayList(u64),
            fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
                if (item.key.key_type != c.root_item_key) return;
                const ri = try ondisk.RootItem.parse(item.data);
                if (ri.bytenr != 0) try ctx.list.append(ctx.alloc, ri.bytenr);
            }
        };
        var sr: ScanRoots = .{ .alloc = alloc, .list = &all_root_bytenrs };
        try fs.scanRange(
            fs.sb.root,
            .{ .objectid = 0, .key_type = 0, .offset = 0 },
            .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
            &sr,
            ScanRoots.onItem,
        );
    }
    for (all_root_bytenrs.items) |rb| {
        try collectTreeBlocksForScrub(fs, rb, &visited, &meta_blocks);
    }

    // 2. Scrub every physical mirror of every metadata block directly from disk (bypassing cache!).
    const raw_buf = try alloc.alloc(u8, node_size);
    defer alloc.free(raw_buf);
    const good_buf = try alloc.alloc(u8, node_size);
    defer alloc.free(good_buf);

    for (meta_blocks.items) |logical| {
        report.meta_blocks_checked += 1;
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
            if (ok_read and validateRawTreeBlock(raw_buf, csum_type, meta_uuid, logical)) {
                if (!has_good) {
                    @memcpy(good_buf, raw_buf);
                    has_good = true;
                }
            } else {
                bad_mask |= @as(u8, 1) << @intCast(idx);
            }
        }

        if (bad_mask != 0) {
            if (!has_good) {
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
                                }
                            } else {
                                report.unrepairable_errors += 1;
                            }
                        } else {
                            report.unrepairable_errors += 1;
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
    for (data_exts.items) |ext| {
        report.data_extents_checked += 1;
        const num_sectors: usize = @intCast((ext.length + sector_size - 1) / sector_size);
        const expected_csums = try alloc.alloc(u8, num_sectors * csum_sz);
        defer alloc.free(expected_csums);

        const has_csum = if (fs.csum_root.bytenr != 0)
            (if (fs.lookupDataCsumsIntoLocked(ext.bytenr, num_sectors, csum_sz, expected_csums)) true else |_| false)
        else
            false;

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
                if (has_csum) {
                    if (validateDataSegmentCsums(seg_raw, csum_type, sector_size, csum_sz, expected_csums, pos)) {
                        if (!has_good) {
                            @memcpy(seg_good, seg_raw);
                            has_good = true;
                        }
                    } else {
                        bad_mask |= @as(u8, 1) << @intCast(idx);
                    }
                } else {
                    // NODATASUM extent: compare redundant copies byte-for-byte against first readable copy.
                    if (!has_good) {
                        @memcpy(seg_good, seg_raw);
                        has_good = true;
                    } else if (!std.mem.eql(u8, seg_good, seg_raw)) {
                        bad_mask |= @as(u8, 1) << @intCast(idx);
                    }
                }
            }

            if (bad_mask != 0) {
                if (!has_good) {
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
                                    }
                                } else {
                                    report.unrepairable_errors += 1;
                                }
                            } else {
                                report.unrepairable_errors += 1;
                            }
                        }
                    }
                }
            }

            pos += seg_len;
        }
    }

    if (repair and report.repaired_mirrors > 0) {
        try fs.syncAllDevices();
        fs.node_cache.clear();
        fs.comp_cache.clear();
    }

    return report;
}

// --- Online Balance (Profile Conversion & Usage Compaction) ---

/// Relocates qualifying DATA and/or METADATA block groups to target RAID profiles via atomic COW transactions,
/// preserving compressed extents, reflinks, snapshots, CSUM_TREE, FREE_SPACE_TREE, BLOCK_GROUP_TREE, and RAID_STRIPE_TREE.
pub fn balance(fs: *FS, opts: BalanceOptions) !BalanceReport {
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    try fs.flush(true);

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();

    var report: BalanceReport = .{};
    const alloc = fs.allocator;

    // 1. Collect snapshot of candidate DATA and METADATA block groups.
    const BgCand = struct { start: u64, length: u64, used: u64, flags: u64 };
    var data_targets: std.ArrayList(BgCand) = .empty;
    defer data_targets.deinit(alloc);
    var meta_targets: std.ArrayList(BgCand) = .empty;
    defer meta_targets.deinit(alloc);

    const bgs = try fs.loadBlockGroupsLocked(alloc);
    defer alloc.free(bgs);

    for (bgs) |bg| {
        const cur_prof = bg.flags & c.block_group_profile_mask;
        const is_mixed = (bg.flags & c.block_group_data) != 0 and (bg.flags & c.block_group_metadata) != 0;
        if (is_mixed) {
            const usage_ok = (bg.length == 0) or (bg.used * 100 <= bg.length * @as(u64, opts.data_usage_max_pct));
            const target_p = opts.data_profile orelse opts.meta_profile;
            const need_convert = if (target_p) |tp| (cur_prof != (tp & c.block_group_profile_mask)) else false;
            const usage_filter_active = (opts.data_usage_max_pct < 100);
            if ((need_convert and usage_ok) or (target_p == null and usage_filter_active and usage_ok)) {
                try data_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
            }
        } else if ((bg.flags & c.block_group_data) != 0) {
            const usage_ok = (bg.length == 0) or (bg.used * 100 <= bg.length * @as(u64, opts.data_usage_max_pct));
            const need_convert = if (opts.data_profile) |dp| (cur_prof != (dp & c.block_group_profile_mask)) else false;
            const usage_filter_active = (opts.data_usage_max_pct < 100);
            if ((need_convert and usage_ok) or (opts.data_profile == null and usage_filter_active and usage_ok)) {
                try data_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
            }
        } else if ((bg.flags & c.block_group_metadata) != 0 and (bg.flags & c.block_group_system) == 0) {
            if (opts.meta_profile) |mp| {
                if (cur_prof != (mp & c.block_group_profile_mask)) {
                    try meta_targets.append(alloc, .{ .start = bg.start, .length = bg.length, .used = bg.used, .flags = bg.flags });
                }
            }
        }
    }

    // 2. Relocate each candidate DATA (or mixed DATA|METADATA) block group in its own atomic COW transaction.
    for (data_targets.items) |cand| {
        const is_mixed = (cand.flags & c.block_group_metadata) != 0;
        const target_prof = if (opts.data_profile) |dp|
            (dp & c.block_group_profile_mask)
        else if (is_mixed and opts.meta_profile != null)
            (opts.meta_profile.? & c.block_group_profile_mask)
        else
            (cand.flags & c.block_group_profile_mask);
        const moved = try relocateDataBgLocked(fs, cand.start, cand.length, target_prof, is_mixed);
        report.data_chunks_relocated += 1;
        if (is_mixed) report.meta_chunks_relocated += 1;
        report.data_extents_moved += moved;
    }

    // 3. Relocate each candidate METADATA block group in its own atomic COW transaction.
    for (meta_targets.items) |cand| {
        const target_prof = opts.meta_profile.? & c.block_group_profile_mask;
        try relocateMetaBgLocked(fs, cand.start, cand.length, target_prof);
        report.meta_chunks_relocated += 1;
    }

    // Clear caches so subsequent reads never reference old evicted addresses.
    fs.node_cache.clear();
    fs.comp_cache.clear();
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
}

// --- Discard / TRIM (Unallocated Physical Regions + Free Space Inside Block Groups) ---

/// Discards/trims unallocated physical disk ranges and free intervals inside block groups across all member devices.
/// Strictly protects `[0, 1 MiB)` and a 64 KiB guard around every Superblock offset!
pub fn discard(fs: *FS) !DiscardReport {
    if (fs.read_only) return fs_mod.FsError.ReadOnlyFs;
    try fs.flush(true);

    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();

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

    // 1. Unallocated physical disk regions outside all DEV_EXTENTs on each member device.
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

    // 2. Free intervals inside every Block Group mapped through ChunkMap to all physical stripes/copies.
    for (space.groups.items) |bg| {
        const free_ivs = try alloc_mod.freeSpaceIntervals(alloc, bg);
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
    for (fs.devices.items, 0..) |slot, i| {
        _ = try alloc_mod.removeInterval(alloc, &per_dev_free[i], .{ .start = 0, .end = one_mib });
        for (c.superblock_offsets) |sb_off| {
            _ = try alloc_mod.removeInterval(alloc, &per_dev_free[i], .{ .start = sb_off, .end = sb_off + sb_guard });
        }

        const dev_size = slot.dev.size();
        for (per_dev_free[i].items) |iv| {
            if (iv.start >= dev_size) continue;
            const end = @min(iv.end, dev_size);
            if (end <= iv.start) continue;
            const len = end - iv.start;
            try slot.dev.discard(iv.start, len);
            report.extents_discarded += 1;
            report.bytes_discarded += len;
        }
    }

    return report;
}
