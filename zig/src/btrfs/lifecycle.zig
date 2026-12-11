const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const vhdx = @import("../vhdx.zig");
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
const mkfs_mod = @import("mkfs.zig");
const check_mod = @import("check.zig");

const min_resize_device_bytes: u64 = 16 * 1024 * 1024; // 16 MiB

pub const LifecycleError = error{
    InvalidSizeSpec,
    SizeBelowMinimum,
    SizeExceedsDevice,
    ExistingFilesystemSignature,
    DuplicateDevice,
    DeviceNotFound,
    NoMissingDevice,
    CannotRemoveLastDevice,
    InsufficientDevicesForProfile,
    ConflictingExtentsRemain,
    DegradedNotAllowed,
};

pub const ResizeReport = struct {
    devid: u64 = 0,
    old_bytes: u64 = 0,
    new_bytes: u64 = 0,
    total_bytes: u64 = 0,
    chunks_relocated: usize = 0,
};

pub const DeviceAddReport = struct {
    devid: u64 = 0,
    uuid: [16]u8 = @splat(0),
    dev_bytes: u64 = 0,
    num_devices: u64 = 0,
    total_bytes: u64 = 0,
};

pub const DeviceRemoveReport = struct {
    devid: u64 = 0,
    chunks_relocated: usize = 0,
    superblocks_wiped: bool = false,
    num_devices: u64 = 0,
    total_bytes: u64 = 0,
};

pub fn parseByteSize(raw: []const u8) !u64 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return LifecycleError.InvalidSizeSpec;

    var mult: u64 = 1;
    var num_slice = s;
    const Suffix = struct { suf: []const u8, fac: u64 };
    const suffixes = [_]Suffix{
        .{ .suf = "TiB", .fac = @as(u64, 1) << 40 },
        .{ .suf = "TB", .fac = @as(u64, 1) << 40 },
        .{ .suf = "T", .fac = @as(u64, 1) << 40 },
        .{ .suf = "GiB", .fac = @as(u64, 1) << 30 },
        .{ .suf = "GB", .fac = @as(u64, 1) << 30 },
        .{ .suf = "G", .fac = @as(u64, 1) << 30 },
        .{ .suf = "MiB", .fac = @as(u64, 1) << 20 },
        .{ .suf = "MB", .fac = @as(u64, 1) << 20 },
        .{ .suf = "M", .fac = @as(u64, 1) << 20 },
        .{ .suf = "KiB", .fac = @as(u64, 1) << 10 },
        .{ .suf = "KB", .fac = @as(u64, 1) << 10 },
        .{ .suf = "K", .fac = @as(u64, 1) << 10 },
        .{ .suf = "B", .fac = 1 },
    };
    for (suffixes) |entry| {
        if (s.len > entry.suf.len and std.ascii.eqlIgnoreCase(s[s.len - entry.suf.len ..], entry.suf)) {
            mult = entry.fac;
            num_slice = std.mem.trim(u8, s[0 .. s.len - entry.suf.len], " \t");
            break;
        }
    }
    const val = std.fmt.parseInt(u64, num_slice, 10) catch return LifecycleError.InvalidSizeSpec;
    return std.math.mul(u64, val, mult) catch return LifecycleError.InvalidSizeSpec;
}

pub const SplitResizeResult = struct {
    devid: u64 = 0,
    spec: []const u8,
    has_prefix: bool = false,
};

pub fn splitResizeSpec(raw: []const u8) SplitResizeResult {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, s, ':')) |colon| {
        if (colon > 0 and colon + 1 < s.len) {
            const id_str = std.mem.trim(u8, s[0..colon], " \t");
            const rest = std.mem.trim(u8, s[colon + 1 ..], " \t");
            if (rest.len > 0) {
                if (std.fmt.parseInt(u64, id_str, 10)) |id| {
                    if (id > 0) return .{ .devid = id, .spec = rest, .has_prefix = true };
                } else |_| {}
            }
        }
    }
    return .{ .devid = 0, .spec = s, .has_prefix = false };
}

pub fn parseResizeTargetBytes(spec: []const u8, cur_bytes: u64, actual_dev_bytes: u64, align_bytes: u64) !u64 {
    const s = std.mem.trim(u8, spec, " \t\r\n");
    if (s.len == 0) return LifecycleError.InvalidSizeSpec;
    const eff_align = if (align_bytes == 0) 1024 * 1024 else align_bytes;

    var target: u64 = 0;
    if (std.ascii.eqlIgnoreCase(s, "max")) {
        target = actual_dev_bytes;
    } else if (s[0] == '+') {
        const delta = try parseByteSize(s[1..]);
        target = std.math.add(u64, cur_bytes, delta) catch return LifecycleError.InvalidSizeSpec;
    } else if (s[0] == '-') {
        const delta = try parseByteSize(s[1..]);
        if (delta >= cur_bytes) return LifecycleError.SizeBelowMinimum;
        target = cur_bytes - delta;
    } else {
        target = try parseByteSize(s);
    }

    target = (target / eff_align) * eff_align;
    if (target < min_resize_device_bytes) return LifecycleError.SizeBelowMinimum;
    if (target > actual_dev_bytes) return LifecycleError.SizeExceedsDevice;
    return target;
}

var g_uuid_seq: std.atomic.Value(u64) = .init(1);

fn generateRandomUuidV4() [16]u8 {
    const seq = g_uuid_seq.fetchAdd(1, .monotonic);
    const ns = @import("metrics.zig").monotonicNs();
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("btrfs-win-zig-dev-uuid");
    h.update(std.mem.asBytes(&seq));
    h.update(std.mem.asBytes(&ns));
    const salt: usize = @intFromPtr(&seq);
    h.update(std.mem.asBytes(&salt));
    var digest: [32]u8 = undefined;
    h.final(&digest);
    var out: [16]u8 = undefined;
    @memcpy(&out, digest[0..16]);
    out[6] = (out[6] & 0x0f) | 0x40;
    out[8] = (out[8] & 0x3f) | 0x80;
    return out;
}

const RelocConstraints = struct {
    excluded_bgs: *std.AutoHashMapUnmanaged(u64, void),
    excluded_devid: ?u64 = null,
    dev_max_bytes_id: ?u64 = null,
    dev_max_bytes_limit: u64 = 0,

    fn applyToTx(self: RelocConstraints, t: *Tx) void {
        t.excluded_devid = self.excluded_devid;
        t.dev_max_bytes_id = self.dev_max_bytes_id;
        t.dev_max_bytes_limit = self.dev_max_bytes_limit;
    }

    fn markExcludedInSpace(self: RelocConstraints, space: *alloc_mod.SpaceAllocator, extra_bg: u64) void {
        for (space.groups.items) |bg| {
            if (bg.item.start == extra_bg or self.excluded_bgs.contains(bg.item.start)) {
                bg.ro_relocating = true;
            }
        }
    }

    fn clearExcludedInSpace(space: *alloc_mod.SpaceAllocator) void {
        for (space.groups.items) |bg| {
            bg.ro_relocating = false;
        }
    }
};

fn collectConflictingChunksLocked(fs: *FS, alloc: std.mem.Allocator, devid: u64, limit_offset: u64) ![]u64 {
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(alloc);
    var list: std.ArrayList(u64) = .empty;
    errdefer list.deinit(alloc);

    const ScanCtx = struct {
        alloc: std.mem.Allocator,
        limit: u64,
        seen: *std.AutoHashMapUnmanaged(u64, void),
        list: *std.ArrayList(u64),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            if (item.key.key_type != c.dev_extent_key) return;
            const de = try extent_ondisk.DevExtent.parse(item.data);
            if (ctx.limit == 0 or item.key.offset + de.length > ctx.limit) {
                if (!ctx.seen.contains(de.chunk_offset)) {
                    try ctx.seen.put(ctx.alloc, de.chunk_offset, {});
                    try ctx.list.append(ctx.alloc, de.chunk_offset);
                }
            }
        }
    };
    var sctx: ScanCtx = .{ .alloc = alloc, .limit = limit_offset, .seen = &seen, .list = &list };
    try fs.scanRange(
        fs.dev_root.bytenr,
        .{ .objectid = devid, .key_type = c.dev_extent_key, .offset = 0 },
        .{ .objectid = devid, .key_type = c.dev_extent_key, .offset = std.math.maxInt(u64) },
        &sctx,
        ScanCtx.onItem,
    );
    std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
    return try list.toOwnedSlice(alloc);
}

fn removeEmptyBgWithConstraintsLocked(fs: *FS, bg_start: u64, bg_len: u64, rc: RelocConstraints) !bool {
    const sp = try fs.ensureSpaceAllocatorLocked();
    const bg = sp.findBg(bg_start) orelse return false;
    if (bg.item.used != 0 or bg.hasAnyPins()) return false;

    const t2 = try Tx.begin(fs);
    defer t2.deinit();
    rc.applyToTx(t2);
    rc.markExcludedInSpace(t2.space, bg_start);
    defer RelocConstraints.clearExcludedInSpace(t2.space);
    t2.allow_ro_subvol_write = true;
    try t2.removeEmptyBlockGroupTx(bg_start, bg_len);
    try t2.commit(true);
    return true;
}

fn relocateSystemBgWithConstraintsLocked(fs: *FS, bg_start: u64, bg_len: u64, target_profile: u64, rc: RelocConstraints) !bool {
    // Step 0: Ensure a clean non-excluded SYSTEM chunk exists BEFORE setting ro_relocating on old BG.
    {
        const sp = try fs.ensureSpaceAllocatorLocked();
        var has_other = false;
        for (sp.groups.items) |g| {
            if (g.item.start != bg_start and !rc.excluded_bgs.contains(g.item.start) and
                (g.item.flags & c.block_group_system) != 0 and
                (g.item.flags & c.block_group_profile_mask) == target_profile)
            {
                has_other = true;
                break;
            }
        }
        if (!has_other) {
            const t0 = try Tx.begin(fs);
            defer t0.deinit();
            rc.applyToTx(t0);
            t0.allow_ro_subvol_write = true;
            try t0.allocateNewChunkWithProfile(c.block_group_system, target_profile);
            try t0.commit(true);
        }
    }

    // Step 1: Evacuate CHUNK_TREE nodes out of [bg_start, bg_start + bg_len).
    {
        const t1 = try Tx.begin(fs);
        defer t1.deinit();
        rc.applyToTx(t1);
        rc.markExcludedInSpace(t1.space, bg_start);
        defer RelocConstraints.clearExcludedInSpace(t1.space);
        t1.allow_ro_subvol_write = true;
        t1.force_sys_profile = target_profile;
        t1.relocating_sys_bg = .{ .start = bg_start, .end = bg_start + bg_len };
        t1.force_commit = true;
        try t1.commit(true);
    }

    // Step 2: Remove the now-empty old SYSTEM chunk (rebuilds sys_chunk_array automatically).
    return try removeEmptyBgWithConstraintsLocked(fs, bg_start, bg_len, rc);
}

fn relocateDataOrMixedBgWithConstraintsLocked(
    fs: *FS,
    bg_start: u64,
    bg_len: u64,
    target_profile: u64,
    is_mixed: bool,
    rc: RelocConstraints,
) !bool {
    const bg_end = bg_start + bg_len;
    const t = try Tx.begin(fs);
    defer t.deinit();

    if (t.space.findBg(bg_start) == null) return false;
    rc.applyToTx(t);
    rc.markExcludedInSpace(t.space, bg_start);
    defer RelocConstraints.clearExcludedInSpace(t.space);
    t.allow_ro_subvol_write = true;
    t.force_data_profile = target_profile;
    t.relocating_data_bg = .{ .start = bg_start, .end = bg_end };
    if (is_mixed) {
        t.force_meta_profile = target_profile;
        t.relocating_meta_bg = .{ .start = bg_start, .end = bg_end };
    }

    // Ensure target chunk exists outside excluded BGs.
    var has_target = false;
    for (t.space.groups.items) |g| {
        if (g.ro_relocating) continue;
        const want_type: u64 = if (is_mixed) (c.block_group_data | c.block_group_metadata) else c.block_group_data;
        if ((g.item.flags & want_type) == want_type and (g.item.flags & c.block_group_profile_mask) == target_profile) {
            has_target = true;
            break;
        }
    }
    if (!has_target) {
        try t.allocateNewChunkWithProfile(if (is_mixed) (c.block_group_data | c.block_group_metadata) else c.block_group_data, target_profile);
    }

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
    return try removeEmptyBgWithConstraintsLocked(fs, bg_start, bg_len, rc);
}

fn relocateMetaBgWithConstraintsLocked(fs: *FS, bg_start: u64, bg_len: u64, target_profile: u64, rc: RelocConstraints) !bool {
    const bg_end = bg_start + bg_len;
    const t = try Tx.begin(fs);
    defer t.deinit();

    if (t.space.findBg(bg_start) == null) return false;
    rc.applyToTx(t);
    rc.markExcludedInSpace(t.space, bg_start);
    defer RelocConstraints.clearExcludedInSpace(t.space);
    t.allow_ro_subvol_write = true;
    t.force_meta_profile = target_profile;
    t.relocating_meta_bg = .{ .start = bg_start, .end = bg_end };

    var has_target = false;
    for (t.space.groups.items) |g| {
        if (g.ro_relocating) continue;
        if ((g.item.flags & c.block_group_metadata) != 0 and
            (g.item.flags & c.block_group_data) == 0 and
            (g.item.flags & c.block_group_profile_mask) == target_profile and
            g.item.length > g.item.used)
        {
            has_target = true;
            break;
        }
    }
    if (!has_target) {
        try t.allocateNewChunkWithProfile(c.block_group_metadata, target_profile);
    }

    try t.commit(true);
    return try removeEmptyBgWithConstraintsLocked(fs, bg_start, bg_len, rc);
}

fn evacuateChunksLocked(
    fs: *FS,
    target_logicals: []const u64,
    excluded_devid: ?u64,
    dev_max_bytes_id: ?u64,
    dev_max_bytes_limit: u64,
) !usize {
    if (target_logicals.len == 0) return 0;
    const alloc = fs.allocator;

    var excluded_bgs: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer excluded_bgs.deinit(alloc);
    for (target_logicals) |l| try excluded_bgs.put(alloc, l, {});

    const rc: RelocConstraints = .{
        .excluded_bgs = &excluded_bgs,
        .excluded_devid = excluded_devid,
        .dev_max_bytes_id = dev_max_bytes_id,
        .dev_max_bytes_limit = dev_max_bytes_limit,
    };

    const sp = try fs.ensureSpaceAllocatorLocked();
    const BgCand = struct { start: u64, length: u64, flags: u64 };
    var sys_list: std.ArrayList(BgCand) = .empty;
    defer sys_list.deinit(alloc);
    var mixed_list: std.ArrayList(BgCand) = .empty;
    defer mixed_list.deinit(alloc);
    var data_list: std.ArrayList(BgCand) = .empty;
    defer data_list.deinit(alloc);
    var meta_list: std.ArrayList(BgCand) = .empty;
    defer meta_list.deinit(alloc);

    for (target_logicals) |logical| {
        const bg = sp.findBg(logical) orelse continue;
        const cand: BgCand = .{ .start = bg.item.start, .length = bg.item.length, .flags = bg.item.flags };
        const is_mixed = (cand.flags & c.block_group_data) != 0 and (cand.flags & c.block_group_metadata) != 0;
        if ((cand.flags & c.block_group_system) != 0) {
            try sys_list.append(alloc, cand);
        } else if (is_mixed) {
            try mixed_list.append(alloc, cand);
        } else if ((cand.flags & c.block_group_data) != 0) {
            try data_list.append(alloc, cand);
        } else if ((cand.flags & c.block_group_metadata) != 0) {
            try meta_list.append(alloc, cand);
        }
    }

    var relocated: usize = 0;

    // 0. Evacuate SYSTEM chunks first.
    for (sys_list.items) |bg| {
        if (try relocateSystemBgWithConstraintsLocked(fs, bg.start, bg.length, bg.flags & c.block_group_profile_mask, rc)) {
            relocated += 1;
        }
    }

    // 1. Pre-allocate a clean METADATA chunk if ALL existing METADATA chunks are excluded.
    if (meta_list.items.len > 0) {
        const sp2 = try fs.ensureSpaceAllocatorLocked();
        var has_clean_meta = false;
        for (sp2.groups.items) |g| {
            if ((g.item.flags & c.block_group_metadata) != 0 and
                (g.item.flags & c.block_group_data) == 0 and
                !excluded_bgs.contains(g.item.start))
            {
                has_clean_meta = true;
                break;
            }
        }
        if (!has_clean_meta) {
            const t_pre = try Tx.begin(fs);
            defer t_pre.deinit();
            rc.applyToTx(t_pre);
            t_pre.allow_ro_subvol_write = true;
            try t_pre.allocateNewChunkWithProfile(c.block_group_metadata, meta_list.items[0].flags & c.block_group_profile_mask);
            try t_pre.commit(true);
        }
    }

    // 2. Evacuate MIXED chunks.
    for (mixed_list.items) |bg| {
        if (try relocateDataOrMixedBgWithConstraintsLocked(fs, bg.start, bg.length, bg.flags & c.block_group_profile_mask, true, rc)) {
            relocated += 1;
        }
    }

    // 3. Evacuate DATA chunks one by one.
    for (data_list.items) |bg| {
        if (try relocateDataOrMixedBgWithConstraintsLocked(fs, bg.start, bg.length, bg.flags & c.block_group_profile_mask, false, rc)) {
            relocated += 1;
        }
    }

    // 4. Evacuate METADATA chunks.
    for (meta_list.items) |bg| {
        if (try relocateMetaBgWithConstraintsLocked(fs, bg.start, bg.length, bg.flags & c.block_group_profile_mask, rc)) {
            relocated += 1;
        }
    }

    fs.node_cache.clear();
    fs.comp_cache.clear();
    return relocated;
}

/// Resizes a member device offline to `size_spec` ("size", "+delta", "-delta", or "max").
pub fn resizeDevice(fs: *FS, req_devid: u64, size_spec: []const u8) !ResizeReport {
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (fs.isDegraded()) return LifecycleError.DegradedNotAllowed;

    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    try write.flushLocked(fs, true);

    var devid = req_devid;
    if (devid == 0) {
        if (fs.devices.items.len == 1) {
            devid = fs.devices.items[0].devid;
        } else if (fs.getDeviceSlot(1) != null) {
            devid = 1;
        } else {
            return LifecycleError.DeviceNotFound;
        }
    }

    const slot = fs.getDeviceSlot(devid) orelse return LifecycleError.DeviceNotFound;
    const old_bytes = slot.dev_item.total_bytes;
    const actual_bytes = slot.dev.size();
    const align_bytes: u64 = @max(@as(u64, 1024 * 1024), fs.sb.sectorsize);
    const new_bytes = try parseResizeTargetBytes(size_spec, old_bytes, actual_bytes, align_bytes);

    var rep: ResizeReport = .{
        .devid = devid,
        .old_bytes = old_bytes,
        .new_bytes = new_bytes,
        .total_bytes = fs.sb.total_bytes,
    };
    if (new_bytes == old_bytes) return rep;

    // Shrink path: COW-relocate all chunks whose DEV_EXTENTs exceed new_bytes.
    if (new_bytes < old_bytes) {
        for (0..2) |_| {
            const conflicts = try collectConflictingChunksLocked(fs, fs.allocator, devid, new_bytes);
            defer fs.allocator.free(conflicts);
            if (conflicts.len == 0) break;
            rep.chunks_relocated += try evacuateChunksLocked(fs, conflicts, null, devid, new_bytes);
        }
        const rem = try collectConflictingChunksLocked(fs, fs.allocator, devid, new_bytes);
        defer fs.allocator.free(rem);
        if (rem.len > 0) return LifecycleError.ConflictingExtentsRemain;
    }

    // Commit updated DEV_ITEM.total_bytes and sb.total_bytes.
    {
        const t = try Tx.begin(fs);
        defer t.deinit();
        if (new_bytes < old_bytes) {
            t.dev_max_bytes_id = devid;
            t.dev_max_bytes_limit = new_bytes;
        }
        const s_ptr = fs.getDeviceSlot(devid) orelse return LifecycleError.DeviceNotFound;
        const prev_tot = s_ptr.dev_item.total_bytes;
        errdefer {
            s_ptr.dev_item.total_bytes = prev_tot;
            fs.all_dev_items.put(fs.allocator, devid, s_ptr.dev_item) catch {};
        }
        s_ptr.dev_item.total_bytes = new_bytes;
        try fs.all_dev_items.put(fs.allocator, devid, s_ptr.dev_item);

        const chunk_tree = try t.tree(c.chunk_tree_objectid);
        var dev_buf: [c.dev_item_size]u8 = undefined;
        s_ptr.dev_item.write(&dev_buf);
        try chunk_tree.put(.{
            .objectid = c.dev_items_objectid,
            .key_type = c.dev_item_key,
            .offset = devid,
        }, &dev_buf);

        var new_total: u64 = 0;
        for (fs.devices.items) |s| new_total += s.dev_item.total_bytes;
        t.override_total_bytes = new_total;
        t.chunk_tree_dirty = true;
        t.force_commit = true;
        try t.commit(true);
    }

    if (new_bytes < old_bytes) {
        if (fs.getDeviceSlot(devid)) |s| {
            try FS.wipeSuperblocksAbove(s.dev, new_bytes);
        }
    }

    rep.total_bytes = fs.sb.total_bytes;
    if (fs.event_log) |log| {
        var fbuf: [256]u8 = undefined;
        const fields = std.fmt.bufPrint(&fbuf, "\"dev_id\":{d},\"old_bytes\":{d},\"new_bytes\":{d},\"total_bytes\":{d},\"chunks_relocated\":{d}", .{
            devid, old_bytes, new_bytes, rep.total_bytes, rep.chunks_relocated,
        }) catch "";
        if (fields.len > 0) log.logDeviceLifecycleOp("device_resize", fields);
    }
    return rep;
}

/// Adds a new block device to the Btrfs volume offline.
pub fn addDevice(fs: *FS, new_dev: blockdev.Device, force: bool) !DeviceAddReport {
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
    if (fs.isDegraded()) return LifecycleError.DegradedNotAllowed;
    if (new_dev.readOnly()) return fs_mod.FsError.ReadOnlyFs;

    const one_mib: u64 = 1024 * 1024;
    const actual_size = new_dev.size();
    const aligned_size = (actual_size / one_mib) * one_mib;
    if (aligned_size < min_resize_device_bytes) return LifecycleError.SizeBelowMinimum;

    // Unconditionally reject adding a device that is already a live member of this volume
    // (even when force == true, including via symlinks/hardlinks/aliases) BEFORE touching disk!
    if (fs_mod.readBestSuperblock(new_dev)) |cand_sb| {
        if (std.mem.eql(u8, &cand_sb.fsid, &fs.sb.fsid) and fs.getDeviceSlot(cand_sb.dev_item.devid) != null) {
            return LifecycleError.DuplicateDevice;
        }
    } else |_| {}

    if (!force) {
        if (FS.detectExistingFilesystemSignature(new_dev) != null) {
            return LifecycleError.ExistingFilesystemSignature;
        }
    }

    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    try write.flushLocked(fs, true);

    var max_devid: u64 = 0;
    var dit = fs.all_dev_items.keyIterator();
    while (dit.next()) |k| {
        if (k.* > max_devid) max_devid = k.*;
    }
    for (fs.devices.items) |s| {
        if (s.devid > max_devid) max_devid = s.devid;
    }
    const new_devid = max_devid + 1;
    const new_uuid = generateRandomUuidV4();

    // Clean [0, 1 MiB) and any stale backup superblocks before publishing new superblocks.
    const zbuf = try fs.allocator.alloc(u8, 128 * 1024);
    defer fs.allocator.free(zbuf);
    @memset(zbuf, 0);
    var off: u64 = 0;
    while (off < one_mib) : (off += zbuf.len) {
        _ = try new_dev.writeAt(zbuf, off);
    }
    try FS.wipeSuperblocksAbove(new_dev, one_mib);
    try new_dev.sync();

    const new_dev_item: ondisk.DevItem = .{
        .devid = new_devid,
        .total_bytes = aligned_size,
        .bytes_used = 0,
        .io_align = fs.sb.sectorsize,
        .io_width = fs.sb.sectorsize,
        .sector_size = fs.sb.sectorsize,
        .uuid = new_uuid,
        .fsid = fs.sb.fsid,
    };

    try fs.addDeviceSlotLocked(.{
        .devid = new_devid,
        .dev = new_dev,
        .dev_item = new_dev_item,
        .sb_gen = fs.sb.generation,
    });
    errdefer {
        _ = fs.removeDeviceSlotLocked(new_devid);
        _ = fs.all_dev_items.remove(new_devid);
    }

    {
        const t = try Tx.begin(fs);
        defer t.deinit();
        t.excluded_devid = new_devid;
        t.priority_first_sb_devid = new_devid;
        const chunk_tree = try t.tree(c.chunk_tree_objectid);
        var dev_buf: [c.dev_item_size]u8 = undefined;
        new_dev_item.write(&dev_buf);
        try chunk_tree.put(.{
            .objectid = c.dev_items_objectid,
            .key_type = c.dev_item_key,
            .offset = new_devid,
        }, &dev_buf);

        t.override_num_devices = fs.sb.num_devices + 1;
        t.override_total_bytes = fs.sb.total_bytes + aligned_size;
        t.chunk_tree_dirty = true;
        t.force_commit = true;
        try t.commit(true);
    }

    const rep: DeviceAddReport = .{
        .devid = new_devid,
        .uuid = new_uuid,
        .dev_bytes = aligned_size,
        .num_devices = fs.sb.num_devices,
        .total_bytes = fs.sb.total_bytes,
    };
    if (fs.event_log) |log| {
        var fbuf: [256]u8 = undefined;
        const fields = std.fmt.bufPrint(&fbuf, "\"dev_id\":{d},\"dev_bytes\":{d},\"num_devices\":{d},\"total_bytes\":{d}", .{
            new_devid, aligned_size, rep.num_devices, rep.total_bytes,
        }) catch "";
        if (fields.len > 0) log.logDeviceLifecycleOp("device_add", fields);
    }
    return rep;
}

pub const ResolvedTarget = struct {
    devid: u64,
    is_missing: bool,
};

pub fn resolveDeviceTarget(fs: *FS, target: []const u8, member_paths: []const []const u8, member_devs: []const blockdev.Device) !ResolvedTarget {
    const t = std.mem.trim(u8, target, " \t\r\n");
    if (t.len == 0) return LifecycleError.DeviceNotFound;

    if (std.ascii.eqlIgnoreCase(t, "missing")) {
        if (fs.missing_dev_ids.items.len == 0) return LifecycleError.NoMissingDevice;
        return .{ .devid = fs.missing_dev_ids.items[0], .is_missing = true };
    }

    if (std.fmt.parseInt(u64, t, 10)) |id| {
        if (id > 0) {
            if (fs.getDeviceSlot(id) != null) return .{ .devid = id, .is_missing = false };
            if (fs.all_dev_items.contains(id)) return .{ .devid = id, .is_missing = true };
            return LifecycleError.DeviceNotFound;
        }
    } else |_| {}

    const canon_t = blockdev.canonicalizePathAlloc(fs.allocator, t) catch null;
    defer if (canon_t) |ct| fs.allocator.free(ct);

    for (member_paths, 0..) |mp, idx| {
        if (idx >= member_devs.len) break;
        var matched = std.ascii.eqlIgnoreCase(mp, t);
        if (!matched) {
            if (canon_t) |ct| {
                const canon_m = blockdev.canonicalizePathAlloc(fs.allocator, mp) catch null;
                defer if (canon_m) |cm| fs.allocator.free(cm);
                if (canon_m) |cm| {
                    matched = std.ascii.eqlIgnoreCase(cm, ct);
                }
            }
        }
        if (matched) {
            const dev_ptr = member_devs[idx].ptr;
            for (fs.devices.items) |slot| {
                if (slot.dev.ptr == dev_ptr) {
                    return .{ .devid = slot.devid, .is_missing = false };
                }
            }
        }
    }
    return LifecycleError.DeviceNotFound;
}

/// Removes a present or missing member device offline.
pub fn removeDevice(fs: *FS, target_devid: u64, is_missing_in: bool) !DeviceRemoveReport {
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    fs.commit_lock.lockExclusive();
    defer fs.commit_lock.unlockExclusive();
    fs.lock.lockExclusive();
    defer fs.lock.unlockExclusive();
    if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

    try write.flushLocked(fs, true);

    const present = fs.getDeviceSlot(target_devid) != null;
    const is_missing = is_missing_in or !present;
    if (!present and !fs.all_dev_items.contains(target_devid)) {
        return LifecycleError.DeviceNotFound;
    }

    const rem_healthy: usize = if (present) fs.devices.items.len - 1 else fs.devices.items.len;
    if (rem_healthy < 1) return LifecycleError.CannotRemoveLastDevice;

    for (fs.chunks.chunks.items) |ch| {
        const min_devs = chunk.ChunkMap.minDevicesForProfile(ch.chunk_type);
        if (rem_healthy < min_devs) return LifecycleError.InsufficientDevicesForProfile;
    }

    var rep: DeviceRemoveReport = .{ .devid = target_devid };

    for (0..2) |_| {
        const conflicts = try collectConflictingChunksLocked(fs, fs.allocator, target_devid, 0);
        defer fs.allocator.free(conflicts);
        if (conflicts.len == 0) break;
        rep.chunks_relocated += try evacuateChunksLocked(fs, conflicts, target_devid, null, 0);
    }

    const leftover = try collectConflictingChunksLocked(fs, fs.allocator, target_devid, 0);
    defer fs.allocator.free(leftover);
    if (leftover.len > 0) return LifecycleError.ConflictingExtentsRemain;
    for (fs.chunks.chunks.items) |ch| {
        for (ch.stripes) |s| {
            if (s.devid == target_devid) return LifecycleError.ConflictingExtentsRemain;
        }
    }

    const removed_slot = if (present) fs.removeDeviceSlotLocked(target_devid) else null;
    const saved_di = fs.all_dev_items.get(target_devid);
    _ = fs.all_dev_items.remove(target_devid);

    {
        var committed = false;
        const t = Tx.begin(fs) catch |err| {
            if (removed_slot) |rs| fs.addDeviceSlotLocked(rs) catch {};
            if (saved_di) |di| fs.all_dev_items.put(fs.allocator, target_devid, di) catch {};
            return err;
        };
        defer t.deinit();
        // Declared AFTER `defer t.deinit()` so LIFO unwind re-attaches `removed_slot` BEFORE
        // `t.deinit()` invokes `loadChunkTreeLocked()`, preventing `fs.missing_dev_ids` poisoning!
        defer if (!committed) {
            if (removed_slot) |rs| fs.addDeviceSlotLocked(rs) catch {};
            if (saved_di) |di| fs.all_dev_items.put(fs.allocator, target_devid, di) catch {};
        };
        t.excluded_devid = target_devid;

        const chunk_tree = try t.tree(c.chunk_tree_objectid);
        _ = try chunk_tree.delete(.{
            .objectid = c.dev_items_objectid,
            .key_type = c.dev_item_key,
            .offset = target_devid,
        });

        const dev_tree = try t.tree(c.dev_tree_objectid);
        _ = try dev_tree.delete(.{
            .objectid = c.dev_stats_objectid,
            .key_type = c.dev_stats_key,
            .offset = target_devid,
        });

        var new_num: u64 = 0;
        var new_tot: u64 = 0;
        var dit = fs.all_dev_items.valueIterator();
        while (dit.next()) |di| {
            new_num += 1;
            new_tot += di.total_bytes;
        }
        t.override_num_devices = new_num;
        t.override_total_bytes = new_tot;
        t.chunk_tree_dirty = true;
        t.force_commit = true;
        try t.commit(true);
        committed = true;
    }

    // Update missing_dev_ids & degraded status if array is now healthy.
    var wi: usize = 0;
    for (fs.missing_dev_ids.items) |id| {
        if (id != target_devid) {
            fs.missing_dev_ids.items[wi] = id;
            wi += 1;
        }
    }
    fs.missing_dev_ids.items.len = wi;
    if (fs.missing_dev_ids.items.len == 0) {
        fs.degraded = false;
        fs.degraded_rw = false;
        fs.allow_degraded_write = false;
    }

    // Wipe superblocks on removed physical device AFTER durable commit on survivors.
    if (!is_missing) {
        if (removed_slot) |rs| {
            rep.superblocks_wiped = try FS.wipeSuperblocks(rs.dev);
        }
    }

    rep.num_devices = fs.sb.num_devices;
    rep.total_bytes = fs.sb.total_bytes;
    if (fs.event_log) |log| {
        var fbuf: [256]u8 = undefined;
        const fields = std.fmt.bufPrint(&fbuf, "\"dev_id\":{d},\"was_missing\":{s},\"chunks_relocated\":{d},\"superblocks_wiped\":{s},\"num_devices\":{d},\"total_bytes\":{d}", .{
            target_devid,
            if (is_missing) "true" else "false",
            rep.chunks_relocated,
            if (rep.superblocks_wiped) "true" else "false",
            rep.num_devices,
            rep.total_bytes,
        }) catch "";
        if (fields.len > 0) log.logDeviceLifecycleOp("device_remove", fields);
    }
    return rep;
}

// =========================================================================
// Unit Tests
// =========================================================================

fn makeMemVol(alloc: std.mem.Allocator, count: usize, size_mib: usize, data_prof: u64, meta_prof: u64) !struct {
    bufs: [][]u8,
    mems: []blockdev.MemoryDevice,
    devs: []blockdev.Device,
} {
    const bufs = try alloc.alloc([]u8, count);
    const mems = try alloc.alloc(blockdev.MemoryDevice, count);
    const devs = try alloc.alloc(blockdev.Device, count);
    for (0..count) |i| {
        bufs[i] = try alloc.alloc(u8, size_mib * 1024 * 1024);
        @memset(bufs[i], 0);
        mems[i] = blockdev.MemoryDevice.init(bufs[i], 4096, false);
        devs[i] = mems[i].device();
    }
    var opts: mkfs_mod.MkfsOptions = .{};
    opts.data_profile = data_prof;
    opts.metadata_profile = meta_prof;
    _ = try mkfs_mod.format(alloc, devs, opts);
    return .{ .bufs = bufs, .mems = mems, .devs = devs };
}

fn freeMemVol(alloc: std.mem.Allocator, bufs: [][]u8, mems: []blockdev.MemoryDevice, devs: []blockdev.Device) void {
    for (bufs) |b| alloc.free(b);
    alloc.free(bufs);
    alloc.free(mems);
    alloc.free(devs);
}

test "degraded RAID tolerance matrix, default RO + degraded-rw, and event log" {
    const alloc = std.testing.allocator;

    // 1. RAID0 tolerates 0 missing devices.
    {
        const v = try makeMemVol(alloc, 2, 64, c.block_group_raid0, c.block_group_raid1);
        defer freeMemVol(alloc, v.bufs, v.mems, v.devs);
        try std.testing.expectError(fs_mod.FsError.MissingDevice, FS.openMulti(alloc, v.devs[0..1], .{ .degraded = true }));
    }

    // 2. RAID1 tolerates 1 missing: non-degraded fails, degraded defaults RO, degraded-rw writes!
    {
        const v = try makeMemVol(alloc, 2, 64, c.block_group_raid1, c.block_group_raid1);
        defer freeMemVol(alloc, v.bufs, v.mems, v.devs);

        const payload = try alloc.alloc(u8, 32 * 1024);
        defer alloc.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate((i *% 13) +% 5);
        {
            const fs = try FS.openMulti(alloc, v.devs, .{});
            defer fs.close();
            try fs.writeFile("/hello.bin", payload, 0o644);
        }

        // Non-degraded missing disk fails closed.
        try std.testing.expectError(fs_mod.FsError.MissingDevice, FS.openMulti(alloc, v.devs[0..1], .{}));

        // Degraded default forces read-only & check -data passes.
        {
            const dfs = try FS.openMulti(alloc, v.devs[0..1], .{ .degraded = true });
            defer dfs.close();
            try std.testing.expect(dfs.isReadOnly());
            try std.testing.expect(dfs.isDegraded());
            const got = try dfs.readFile(alloc, "/hello.bin");
            defer alloc.free(got);
            try std.testing.expectEqualSlices(u8, payload, got);
            try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, dfs.writeFile("/no.txt", "x", 0o644));
        }
        {
            var chk = try check_mod.checkVolume(alloc, v.devs[0..1], .{ .check_data = true, .degraded = true });
            defer chk.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), chk.remaining);
        }

        // Explicit degraded-rw allows writing healthy replica!
        const rescued = "ZIG_WRITTEN_DEGRADED_RW";
        {
            const rwfs = try FS.openMulti(alloc, v.devs[0..1], .{ .degraded = true, .degraded_rw = true });
            defer rwfs.close();
            try std.testing.expect(!rwfs.isReadOnly());
            try std.testing.expect(rwfs.isDegradedRW());
            try rwfs.writeFile("/rescued.txt", rescued, 0o644);
        }
        {
            const vfs = try FS.openMulti(alloc, v.devs[0..1], .{ .degraded = true });
            defer vfs.close();
            const got = try vfs.readFile(alloc, "/rescued.txt");
            defer alloc.free(got);
            try std.testing.expectEqualSlices(u8, rescued, got);
        }
    }

    // 3. RAID1C3 tolerates 2 missing; RAID1C4 tolerates 3 missing; RAID10 tolerates 1 per group.
    {
        const v3 = try makeMemVol(alloc, 3, 64, c.block_group_raid1c3, c.block_group_raid1c3);
        defer freeMemVol(alloc, v3.bufs, v3.mems, v3.devs);
        const fs3 = try FS.openMulti(alloc, v3.devs[0..1], .{ .degraded = true });
        fs3.close();

        const v4 = try makeMemVol(alloc, 4, 64, c.block_group_raid1c4, c.block_group_raid1c4);
        defer freeMemVol(alloc, v4.bufs, v4.mems, v4.devs);
        const fs4 = try FS.openMulti(alloc, v4.devs[0..1], .{ .degraded = true });
        fs4.close();

        const v10 = try makeMemVol(alloc, 4, 64, c.block_group_raid10, c.block_group_raid1);
        defer freeMemVol(alloc, v10.bufs, v10.mems, v10.devs);
        const fs10 = try FS.openMulti(alloc, v10.devs[0..3], .{ .degraded = true });
        fs10.close();
        try std.testing.expectError(fs_mod.FsError.MissingDevice, FS.openMulti(alloc, v10.devs[0..1], .{ .degraded = true }));
    }
}

test "vhdx resize grow/shrink/BAT-relocate + offline btrfs resize across 64 MiB threshold" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-lifecycle");
    const vp = "..\\tmp\\zig-lifecycle\\resize_e2e.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, vp) catch {};

    try vhdx.create(alloc, vp, 48 * 1024 * 1024, false, true);
    {
        var vd = try vhdx.VhdxDevice.open(alloc, vp, false);
        defer vd.close();
        var opts: mkfs_mod.MkfsOptions = .{};
        opts.data_profile = 0;
        opts.metadata_profile = c.block_group_dup;
        _ = try mkfs_mod.format(alloc, &.{vd.device()}, opts);
    }

    // Grow VHDX 48M -> 128M (with log) -> Btrfs resize max -> crosses 64 MiB backup superblock!
    const vrep = try vhdx.resize(alloc, vp, 128 * 1024 * 1024, .{ .enable_log_journal = true });
    try std.testing.expectEqual(@as(u64, 48 * 1024 * 1024), vrep.old_virtual_size);
    try std.testing.expectEqual(@as(u64, 128 * 1024 * 1024), vrep.new_virtual_size);
    try std.testing.expect(!vrep.bat_relocated);

    const keep_data = try alloc.alloc(u8, 2 * 1024 * 1024);
    defer alloc.free(keep_data);
    for (keep_data, 0..) |*b, i| b.* = @truncate((i *% 31) +% 7);
    const temp_data = try alloc.alloc(u8, 6 * 1024 * 1024);
    defer alloc.free(temp_data);
    @memset(temp_data, 0xCC);

    {
        var vd = try vhdx.VhdxDevice.open(alloc, vp, false);
        defer vd.close();
        const fs = try FS.openMulti(alloc, &.{vd.device()}, .{});
        defer fs.close();

        const grow = try resizeDevice(fs, 0, "max");
        try std.testing.expectEqual(@as(u64, 128 * 1024 * 1024), grow.new_bytes);
        try std.testing.expectEqual(@as(u64, 128 * 1024 * 1024), grow.total_bytes);

        // Verify 64 MiB backup superblock written!
        var sb_buf: [c.superblock_size]u8 = undefined;
        _ = try vd.device().readAt(&sb_buf, c.superblock_offset_1);
        const backup = try ondisk.Superblock.parse(&sb_buf, c.superblock_offset_1);
        try std.testing.expectEqual(@as(u64, 128 * 1024 * 1024), backup.total_bytes);

        try fs.writeFile("/keep.bin", keep_data, 0o644);
        try fs.writeFile("/temp.bin", temp_data, 0o644);
        try fs.remove("/temp.bin");

        // Shrink to 56 MiB (below 64 MiB threshold -> evacuates high chunks & wipes 64 MiB backup SB!).
        const shrink = try resizeDevice(fs, 0, "56M");
        try std.testing.expectEqual(@as(u64, 56 * 1024 * 1024), shrink.new_bytes);

        _ = try vd.device().readAt(&sb_buf, c.superblock_offset_1);
        try std.testing.expectError(ondisk.ParseError.InvalidMagic, ondisk.Superblock.parse(&sb_buf, c.superblock_offset_1));
    }

    // Reopen and verify check -data == 0 & /keep.bin intact!
    {
        var vd = try vhdx.VhdxDevice.open(alloc, vp, true);
        defer vd.close();
        var chk = try check_mod.checkVolume(alloc, &.{vd.device()}, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.remaining);

        const fs = try FS.openMulti(alloc, &.{vd.device()}, .{ .read_only = true });
        defer fs.close();
        const got = try fs.readFile(alloc, "/keep.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, keep_data, got);
    }

    // Test VHDX shrink failure when allocated block lies beyond target & BAT relocation at 300 GiB!
    const vp2 = "..\\tmp\\zig-lifecycle\\bat_reloc.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, vp2) catch {};
    try vhdx.create(alloc, vp2, 64 * 1024 * 1024, false, true);
    {
        var vd = try vhdx.VhdxDevice.open(alloc, vp2, false);
        defer vd.close();
        var blk: [4096]u8 = @splat(0x55);
        _ = try vd.device().writeAt(&blk, 48 * 1024 * 1024);
        try vd.device().sync();
    }
    try std.testing.expectError(vhdx.VhdxError.InvalidSize, vhdx.resize(alloc, vp2, 32 * 1024 * 1024, .{}));

    const target_300g: u64 = 300 * 1024 * 1024 * 1024;
    const reloc = try vhdx.resize(alloc, vp2, target_300g, .{ .enable_log_journal = true });
    try std.testing.expect(reloc.bat_relocated);
    {
        var vd = try vhdx.VhdxDevice.open(alloc, vp2, false);
        defer vd.close();
        try std.testing.expectEqual(target_300g, vd.device().size());
        var far: [4096]u8 = @splat(0x7A);
        const far_off: u64 = 280 * 1024 * 1024 * 1024;
        _ = try vd.device().writeAt(&far, far_off);
        try vd.device().sync();
        var got: [4096]u8 = undefined;
        _ = try vd.device().readAt(&got, far_off);
        try std.testing.expectEqualSlices(u8, &far, &got);
    }
}

test "offline device add/remove + 3-disk RAID1 missing rescue" {
    const alloc = std.testing.allocator;

    // Part A: 2-disk RAID1 -> add 3rd disk (reject NTFS sig without force, accept with force) -> remove devid 1.
    {
        const v = try makeMemVol(alloc, 2, 64, c.block_group_raid1, c.block_group_raid1);
        defer freeMemVol(alloc, v.bufs, v.mems, v.devs);

        const payload = try alloc.alloc(u8, 64 * 1024);
        defer alloc.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate((i *% 17) +% 9);
        const buf3 = try alloc.alloc(u8, 64 * 1024 * 1024);
        defer alloc.free(buf3);
        @memset(buf3, 0);
        @memcpy(buf3[3..11], "NTFS    ");
        var mem3 = blockdev.MemoryDevice.init(buf3, 4096, false);
        const dev3 = mem3.device();

        {
            const fs = try FS.openMulti(alloc, v.devs, .{});
            defer fs.close();
            try fs.writeFile("/data.bin", payload, 0o644);

            // Reject re-adding a live member even with -force (protects active volume from self-wipe!).
            try std.testing.expectError(LifecycleError.DuplicateDevice, addDevice(fs, v.devs[0], true));
            try std.testing.expect(std.mem.eql(u8, v.bufs[0][c.superblock_offset_0 + 0x40 .. c.superblock_offset_0 + 0x48], &c.superblock_magic));

            // Verify resolveDeviceTarget matches canonical full paths (NOT bare basename collisions!).
            const same_name_paths = [_][]const u8{ "C:\\disk1\\data.vhdx", "C:\\disk2\\data.vhdx" };
            const res_d2 = try resolveDeviceTarget(fs, "C:\\disk2\\data.vhdx", &same_name_paths, v.devs);
            try std.testing.expectEqual(@as(u64, 2), res_d2.devid);
            try std.testing.expectError(LifecycleError.DeviceNotFound, resolveDeviceTarget(fs, "data.vhdx", &same_name_paths, v.devs));

            try std.testing.expectError(LifecycleError.ExistingFilesystemSignature, addDevice(fs, dev3, false));
            const added = try addDevice(fs, dev3, true);
            try std.testing.expectEqual(@as(u64, 3), added.devid);
            try std.testing.expectEqual(@as(u64, 3), added.num_devices);

            const rm = try removeDevice(fs, 1, false);
            try std.testing.expectEqual(@as(u64, 2), rm.num_devices);
            try std.testing.expect(rm.superblocks_wiped);
            try std.testing.expect(rm.chunks_relocated > 0);

            // Verify dev 1 superblock magic was wiped!
            try std.testing.expect(!std.mem.eql(u8, v.bufs[0][c.superblock_offset_0 + 0x40 .. c.superblock_offset_0 + 0x48], &c.superblock_magic));

            // Removing another device must fail (RAID1 requires >= 2).
            try std.testing.expectError(LifecycleError.InsufficientDevicesForProfile, removeDevice(fs, 2, false));
        }

        // Reopen remaining 2 devices cleanly and check -data!
        const rem_devs = [_]blockdev.Device{ v.devs[1], dev3 };
        var chk = try check_mod.checkVolume(alloc, &rem_devs, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.remaining);

        const fs2 = try FS.openMulti(alloc, &rem_devs, .{ .read_only = true });
        defer fs2.close();
        const got = try fs2.readFile(alloc, "/data.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, payload, got);
    }

    // Part B: 3-disk RAID1 -> lose disk 3 -> device remove missing -> healthy 2-disk RAID1!
    {
        const v = try makeMemVol(alloc, 3, 64, c.block_group_raid1, c.block_group_raid1);
        defer freeMemVol(alloc, v.bufs, v.mems, v.devs);

        const payload = try alloc.alloc(u8, 128 * 1024);
        defer alloc.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate((i *% 23) +% 11);
        {
            const fs = try FS.openMulti(alloc, v.devs, .{});
            defer fs.close();
            try fs.writeFile("/important.bin", payload, 0o644);
        }

        // Open survivors (disks 1 & 2) degraded-rw and remove missing disk 3!
        const survivors = v.devs[0..2];
        {
            const dfs = try FS.openMulti(alloc, survivors, .{ .degraded = true, .degraded_rw = true });
            defer dfs.close();
            const resolved = try resolveDeviceTarget(dfs, "missing", &.{}, &.{});
            try std.testing.expectEqual(@as(u64, 3), resolved.devid);
            try std.testing.expect(resolved.is_missing);

            const rm = try removeDevice(dfs, resolved.devid, resolved.is_missing);
            try std.testing.expectEqual(@as(u64, 2), rm.num_devices);
            try std.testing.expect(!rm.superblocks_wiped);
        }

        // Reopen survivors WITHOUT degraded flag -> must be 100% healthy!
        var chk = try check_mod.checkVolume(alloc, survivors, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.remaining);

        const hfs = try FS.openMulti(alloc, survivors, .{ .read_only = true });
        defer hfs.close();
        try std.testing.expect(!hfs.isDegraded());
        const got = try hfs.readFile(alloc, "/important.bin");
        defer alloc.free(got);
        try std.testing.expectEqualSlices(u8, payload, got);
    }
}
