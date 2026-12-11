const std = @import("std");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const tx_mod = @import("tx.zig");
const write_ops = @import("write.zig");
const btree_cow = @import("btree_cow.zig");

const FS = fs_mod.FS;
const Tx = tx_mod.Tx;
const CowTree = btree_cow.CowTree;

pub const AdsLayout = enum {
    default,
    winbtrfs,

    pub fn parse(raw: []const u8) !AdsLayout {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "default")) return .default;
        if (std.ascii.eqlIgnoreCase(trimmed, "winbtrfs")) return .winbtrfs;
        return error.InvalidAdsLayout;
    }

    pub fn parseOrDefault(raw: []const u8) AdsLayout {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "winbtrfs")) return .winbtrfs;
        return .default;
    }

    pub fn name(self: AdsLayout) []const u8 {
        return switch (self) {
            .default => "default",
            .winbtrfs => "winbtrfs",
        };
    }
};

pub const AdsConflictPolicy = enum {
    @"error",
    skip,
    overwrite,

    pub fn parse(raw: []const u8) !AdsConflictPolicy {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "error")) return .@"error";
        if (std.ascii.eqlIgnoreCase(trimmed, "skip")) return .skip;
        if (std.ascii.eqlIgnoreCase(trimmed, "overwrite")) return .overwrite;
        return error.InvalidConflictPolicy;
    }

    pub fn name(self: AdsConflictPolicy) []const u8 {
        return switch (self) {
            .@"error" => "error",
            .skip => "skip",
            .overwrite => "overwrite",
        };
    }
};

pub const xattr_user_prefix = "user.";
pub const ads_default_prefix = "user.ads.";
pub const xattr_dos_attrib = "user.DOSATTRIB";
pub const xattr_winbtrfs_ea = "user.EA";
pub const xattr_winbtrfs_reparse = "user.reparse";
pub const xattr_winbtrfs_case_sensitive = "user.casesensitive";
pub const xattr_winbtrfs_casesensitive = "user.casesensitive";
pub const max_xattr_name_bytes: usize = 255;

pub fn isWinBtrfsDriverReservedSuffix(suffix: []const u8) bool {
    return std.ascii.eqlIgnoreCase(suffix, "DOSATTRIB") or
        std.ascii.eqlIgnoreCase(suffix, "EA") or
        std.ascii.eqlIgnoreCase(suffix, "reparse") or
        std.ascii.eqlIgnoreCase(suffix, "casesensitive");
}

pub fn stripDefaultAdsSuffix(suffix: []const u8) ?[]const u8 {
    if (suffix.len > 4 and std.ascii.eqlIgnoreCase(suffix[0..4], "ads.")) {
        return suffix[4..];
    }
    return null;
}

pub fn isWinBtrfsReservedStreamName(stream_name: []const u8) bool {
    if (isWinBtrfsDriverReservedSuffix(stream_name)) return true;
    if (stream_name.len >= 4 and std.ascii.eqlIgnoreCase(stream_name[0..4], "ads.")) return true;
    return false;
}

pub fn xattrKeyAlloc(allocator: std.mem.Allocator, layout: AdsLayout, stream_name: []const u8) ![]u8 {
    return switch (layout) {
        .default => std.fmt.allocPrint(allocator, "{s}{s}", .{ ads_default_prefix, stream_name }),
        .winbtrfs => std.fmt.allocPrint(allocator, "{s}{s}", .{ xattr_user_prefix, stream_name }),
    };
}

pub fn isValidStreamName(stream_name: []const u8, layout: AdsLayout) bool {
    if (stream_name.len == 0) return false;
    for (stream_name) |ch| {
        if (ch == 0 or ch == '\\' or ch == '/' or ch == ':') return false;
    }
    const prefix_len: usize = if (layout == .winbtrfs) xattr_user_prefix.len else ads_default_prefix.len;
    if (prefix_len + stream_name.len > max_xattr_name_bytes) return false;
    if (layout == .winbtrfs and isWinBtrfsReservedStreamName(stream_name)) return false;
    return true;
}

pub fn extractStreamName(full_xattr_name: []const u8, layout: AdsLayout) ?[]const u8 {
    if (!std.mem.startsWith(u8, full_xattr_name, xattr_user_prefix) or full_xattr_name.len <= xattr_user_prefix.len) {
        return null;
    }
    const suffix = full_xattr_name[xattr_user_prefix.len..];
    if (layout == .winbtrfs) {
        if (isWinBtrfsReservedStreamName(suffix)) return null;
        return suffix;
    }
    const def_name = stripDefaultAdsSuffix(suffix) orelse return null;
    if (def_name.len == 0) return null;
    return def_name;
}

/// Computes NT packed EA size (`sum(5 + EaNameLength + EaValueLength)`) from a WinBtrfs `user.EA`
/// `FILE_FULL_EA_INFORMATION` blob without allocating.
pub fn computePackedEaSizeFromBlob(blob: []const u8) ?u32 {
    if (blob.len == 0) return 0;
    var total: u32 = 0;
    var off: usize = 0;
    while (off < blob.len) {
        if (off + 8 > blob.len) return null;
        const next_off = std.mem.readInt(u32, blob[off..][0..4], .little);
        const name_len = blob[off + 5];
        const val_len = std.mem.readInt(u16, blob[off + 6 ..][0..2], .little);
        if (name_len == 0) return null;
        const min_len: usize = 8 + @as(usize, name_len) + 1 + @as(usize, val_len);
        if (off + min_len > blob.len or blob[off + 8 + name_len] != 0) return null;
        total +|= @intCast(5 + @as(usize, name_len) + @as(usize, val_len));
        if (next_off == 0) return total;
        if (next_off < min_len or off + next_off > blob.len) return null;
        off += next_off;
    }
    return total;
}

pub const PackedEaItem = struct {
    name: []u8,
    value: []u8,
    flags: u8 = 0,

    pub fn deinit(self: *PackedEaItem, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub fn freePackedEaItems(allocator: std.mem.Allocator, items: []PackedEaItem) void {
    for (items) |*it| it.deinit(allocator);
    allocator.free(items);
}

pub fn parsePackedEaBlob(allocator: std.mem.Allocator, blob: []const u8) ![]PackedEaItem {
    if (blob.len == 0) return try allocator.alloc(PackedEaItem, 0);
    var list: std.ArrayList(PackedEaItem) = .empty;
    errdefer {
        for (list.items) |*it| it.deinit(allocator);
        list.deinit(allocator);
    }
    var off: usize = 0;
    while (off < blob.len) {
        if (off + 8 > blob.len) return error.InvalidEaBlob;
        const next_off = std.mem.readInt(u32, blob[off..][0..4], .little);
        const flags = blob[off + 4];
        const name_len = blob[off + 5];
        const val_len = std.mem.readInt(u16, blob[off + 6 ..][0..2], .little);
        if (name_len == 0) return error.InvalidEaBlob;
        const min_len: usize = 8 + @as(usize, name_len) + 1 + @as(usize, val_len);
        if (off + min_len > blob.len or blob[off + 8 + name_len] != 0) return error.InvalidEaBlob;
        const name_dup = try allocator.dupe(u8, blob[off + 8 .. off + 8 + name_len]);
        errdefer allocator.free(name_dup);
        const val_dup = try allocator.dupe(u8, blob[off + 8 + name_len + 1 .. off + min_len]);
        try list.append(allocator, .{ .name = name_dup, .value = val_dup, .flags = flags });
        if (next_off == 0) break;
        if (next_off < min_len or off + next_off > blob.len) return error.InvalidEaBlob;
        off += next_off;
    }
    return list.toOwnedSlice(allocator);
}

pub fn serializePackedEaBlob(allocator: std.mem.Allocator, items: []const PackedEaItem) ![]u8 {
    if (items.len == 0) return try allocator.alloc(u8, 0);
    var total: usize = 0;
    for (items, 0..) |it, i| {
        const nlen: usize = @min(@as(usize, 255), it.name.len);
        const vlen: usize = @min(@as(usize, 65535), it.value.len);
        var rec: usize = 8 + nlen + 1 + vlen;
        if (i + 1 < items.len) rec = (rec + 3) & ~@as(usize, 3);
        total += rec;
    }
    const buf = try allocator.alloc(u8, total);
    @memset(buf, 0);
    var off: usize = 0;
    for (items, 0..) |it, i| {
        const nlen: usize = @min(@as(usize, 255), it.name.len);
        const vlen: usize = @min(@as(usize, 65535), it.value.len);
        var rec: usize = 8 + nlen + 1 + vlen;
        var next_off: u32 = 0;
        if (i + 1 < items.len) {
            rec = (rec + 3) & ~@as(usize, 3);
            next_off = @intCast(rec);
        }
        std.mem.writeInt(u32, buf[off..][0..4], next_off, .little);
        buf[off + 4] = it.flags;
        buf[off + 5] = @intCast(nlen);
        std.mem.writeInt(u16, buf[off + 6 ..][0..2], @intCast(vlen), .little);
        @memcpy(buf[off + 8 .. off + 8 + nlen], it.name[0..nlen]);
        buf[off + 8 + nlen] = 0;
        if (vlen > 0) @memcpy(buf[off + 8 + nlen + 1 .. off + 8 + nlen + 1 + vlen], it.value[0..vlen]);
        off += rec;
    }
    return buf;
}

pub const AdsSubvolSummary = struct {
    subvol_id: u64 = 0,
    path: []u8 = &.{},
    read_only: bool = false,
    inodes_with_ads: usize = 0,
    default_streams: usize = 0,
    winbtrfs_streams: usize = 0,
    reserved_user_xattrs: usize = 0,
    mixed_inodes: usize = 0,
    conflicts: usize = 0,

    pub fn deinit(self: *AdsSubvolSummary, allocator: std.mem.Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
    }
};

pub const AdsConflictDetail = struct {
    subvol_id: u64 = 0,
    subvol_path: []u8 = &.{},
    ino: u64 = 0,
    source_key: []u8 = &.{},
    target_key: []u8 = &.{},
    stream_name: []u8 = &.{},
    reason: []u8 = &.{},

    pub fn deinit(self: *AdsConflictDetail, allocator: std.mem.Allocator) void {
        if (self.subvol_path.len > 0) allocator.free(self.subvol_path);
        if (self.source_key.len > 0) allocator.free(self.source_key);
        if (self.target_key.len > 0) allocator.free(self.target_key);
        if (self.stream_name.len > 0) allocator.free(self.stream_name);
        if (self.reason.len > 0) allocator.free(self.reason);
    }
};

pub const AdsInspectReport = struct {
    subvolumes_scanned: usize = 0,
    writable_subvolumes: usize = 0,
    readonly_subvolumes: usize = 0,
    inodes_with_ads: usize = 0,
    default_streams: usize = 0,
    winbtrfs_streams: usize = 0,
    reserved_user_xattrs: usize = 0,
    mixed_inodes: usize = 0,
    conflicts: usize = 0,
    detected_layout: []const u8 = "none",
    subvols: std.ArrayList(AdsSubvolSummary) = .empty,
    conflict_details: std.ArrayList(AdsConflictDetail) = .empty,

    pub fn deinit(self: *AdsInspectReport, allocator: std.mem.Allocator) void {
        for (self.subvols.items) |*s| s.deinit(allocator);
        self.subvols.deinit(allocator);
        for (self.conflict_details.items) |*cd| cd.deinit(allocator);
        self.conflict_details.deinit(allocator);
    }
};

pub const AdsMigrateOptions = struct {
    target_layout: AdsLayout = .default,
    dry_run: bool = false,
    conflict: AdsConflictPolicy = .@"error",
};

pub const AdsMigrateSubvolReport = struct {
    subvol_id: u64 = 0,
    path: []u8 = &.{},
    read_only: bool = false,
    skipped_read_only: bool = false,
    untouched_streams: usize = 0,
    migrated: usize = 0,
    deduplicated: usize = 0,
    overwritten: usize = 0,
    skipped_conflicts: usize = 0,
    reserved_preserved: usize = 0,

    pub fn deinit(self: *AdsMigrateSubvolReport, allocator: std.mem.Allocator) void {
        if (self.path.len > 0) allocator.free(self.path);
    }
};

pub const AdsMigrateReport = struct {
    target_layout: AdsLayout = .default,
    dry_run: bool = false,
    conflict_policy: AdsConflictPolicy = .@"error",
    subvolumes_scanned: usize = 0,
    writable_subvolumes: usize = 0,
    readonly_subvols_skipped: usize = 0,
    inodes_modified: usize = 0,
    migrated: usize = 0,
    deduplicated: usize = 0,
    overwritten: usize = 0,
    skipped_conflicts: usize = 0,
    reserved_preserved: usize = 0,
    committed: bool = false,
    subvols: std.ArrayList(AdsMigrateSubvolReport) = .empty,
    conflict_details: std.ArrayList(AdsConflictDetail) = .empty,

    pub fn deinit(self: *AdsMigrateReport, allocator: std.mem.Allocator) void {
        for (self.subvols.items) |*s| s.deinit(allocator);
        self.subvols.deinit(allocator);
        for (self.conflict_details.items) |*cd| cd.deinit(allocator);
        self.conflict_details.deinit(allocator);
    }
};

const SubvolTarget = struct {
    id: u64,
    path: []u8,
    read_only: bool,
    root_item: ondisk.RootItem,

    fn deinit(self: *SubvolTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }

    fn lessThan(_: void, a: SubvolTarget, b: SubvolTarget) bool {
        return a.id < b.id;
    }
};

fn collectAllSubvolTargets(fs: *FS, allocator: std.mem.Allocator) ![]SubvolTarget {
    const non_root = fs.listSubvolumes(allocator) catch try allocator.alloc(fs_mod.SubvolInfo, 0);
    defer fs_mod.freeSubvolInfos(allocator, non_root);

    var list: std.ArrayList(SubvolTarget) = .empty;
    errdefer {
        for (list.items) |*s| s.deinit(allocator);
        list.deinit(allocator);
    }

    fs.lock.lockShared();
    defer fs.lock.unlockShared();

    var it = fs.subvols.iterator();
    while (it.next()) |kv| {
        const id = kv.key_ptr.*;
        const ri = fs.getSubvolRootLocked(id) orelse kv.value_ptr.*;
        var path_buf: []u8 = undefined;
        if (id == c.fs_tree_objectid) {
            path_buf = try allocator.dupe(u8, "/");
        } else {
            var found: ?[]const u8 = null;
            for (non_root) |sv| {
                if (sv.id == id and sv.path.len > 0) {
                    found = sv.path;
                    break;
                }
            }
            if (found) |fp| {
                if (fp[0] == '/') {
                    path_buf = try allocator.dupe(u8, fp);
                } else {
                    path_buf = try std.fmt.allocPrint(allocator, "/{s}", .{fp});
                }
            } else {
                path_buf = try std.fmt.allocPrint(allocator, "subvol:{d}", .{id});
            }
        }
        try list.append(allocator, .{
            .id = id,
            .path = path_buf,
            .read_only = (ri.flags & c.root_subvol_readonly) != 0,
            .root_item = ri,
        });
    }
    std.mem.sort(SubvolTarget, list.items, {}, SubvolTarget.lessThan);
    return list.toOwnedSlice(allocator);
}

const InodeXattrs = struct {
    ino: u64,
    pairs: std.ArrayList(fs_mod.XattrEntry) = .empty,

    fn deinit(self: *InodeXattrs, allocator: std.mem.Allocator) void {
        for (self.pairs.items) |*p| p.deinit(allocator);
        self.pairs.deinit(allocator);
    }
};

fn scanSubvolXattrsLocked(fs: *FS, allocator: std.mem.Allocator, subvol_id: u64) ![]InodeXattrs {
    const ri = fs.getSubvolRootLocked(subvol_id) orelse return fs_mod.FsError.NotFound;
    var list: std.ArrayList(InodeXattrs) = .empty;
    errdefer {
        for (list.items) |*ix| ix.deinit(allocator);
        list.deinit(allocator);
    }

    const Ctx = struct {
        alloc: std.mem.Allocator,
        list: *std.ArrayList(InodeXattrs),
        fn onItem(ctx: *@This(), item: btree.ConstLeafItem) anyerror!void {
            if (item.key.key_type != c.xattr_item_key) return;
            const dis = try ondisk.DirItem.parseAll(ctx.alloc, item.data);
            defer ctx.alloc.free(dis);
            if (dis.len == 0) return;
            const ino = item.key.objectid;
            if (ctx.list.items.len == 0 or ctx.list.items[ctx.list.items.len - 1].ino != ino) {
                try ctx.list.append(ctx.alloc, .{ .ino = ino });
            }
            const cur = &ctx.list.items[ctx.list.items.len - 1];
            for (dis) |di| {
                const n = try ctx.alloc.dupe(u8, di.name);
                errdefer ctx.alloc.free(n);
                const v = try ctx.alloc.dupe(u8, di.data);
                try cur.pairs.append(ctx.alloc, .{ .name = n, .value = v });
            }
        }
    };
    var ctx: Ctx = .{ .alloc = allocator, .list = &list };
    try fs.scanRange(
        ri.bytenr,
        .{ .objectid = 0, .key_type = 0, .offset = 0 },
        .{ .objectid = std.math.maxInt(u64), .key_type = std.math.maxInt(u8), .offset = std.math.maxInt(u64) },
        &ctx,
        Ctx.onItem,
    );

    const lessPair = struct {
        fn lt(_: void, a: fs_mod.XattrEntry, b: fs_mod.XattrEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt;
    for (list.items) |*ix| {
        std.mem.sort(fs_mod.XattrEntry, ix.pairs.items, {}, lessPair);
    }
    return list.toOwnedSlice(allocator);
}

fn appendConflict(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(AdsConflictDetail),
    sv_id: u64,
    sv_path: []const u8,
    ino: u64,
    src_key: []const u8,
    tgt_key: []const u8,
    stream_name: []const u8,
    reason: []const u8,
) !void {
    const p = try allocator.dupe(u8, sv_path);
    errdefer allocator.free(p);
    const sk = try allocator.dupe(u8, src_key);
    errdefer allocator.free(sk);
    const tk = try allocator.dupe(u8, tgt_key);
    errdefer allocator.free(tk);
    const sn = try allocator.dupe(u8, stream_name);
    errdefer allocator.free(sn);
    const rs = try allocator.dupe(u8, reason);
    try list.append(allocator, .{
        .subvol_id = sv_id,
        .subvol_path = p,
        .ino = ino,
        .source_key = sk,
        .target_key = tk,
        .stream_name = sn,
        .reason = rs,
    });
}

pub fn inspectAdsLayout(fs: *FS, allocator: std.mem.Allocator) !AdsInspectReport {
    const targets = try collectAllSubvolTargets(fs, allocator);
    defer {
        for (targets) |*t| t.deinit(allocator);
        allocator.free(targets);
    }

    var rep: AdsInspectReport = .{
        .subvolumes_scanned = targets.len,
    };
    errdefer rep.deinit(allocator);

    fs.lock.lockShared();
    defer fs.lock.unlockShared();

    for (targets) |sv| {
        if (sv.read_only) rep.readonly_subvolumes += 1 else rep.writable_subvolumes += 1;
        var sv_sum: AdsSubvolSummary = .{
            .subvol_id = sv.id,
            .path = try allocator.dupe(u8, sv.path),
            .read_only = sv.read_only,
        };
        errdefer sv_sum.deinit(allocator);

        const inodes = try scanSubvolXattrsLocked(fs, allocator, sv.id);
        defer {
            for (inodes) |*ix| ix.deinit(allocator);
            allocator.free(inodes);
        }

        const Ref = struct { full_key: []const u8, stream_name: []const u8, val: []const u8 };
        for (inodes) |ix| {
            var defs: std.ArrayList(Ref) = .empty;
            defer defs.deinit(allocator);
            var wbs: std.ArrayList(Ref) = .empty;
            defer wbs.deinit(allocator);

            for (ix.pairs.items) |p| {
                if (!std.mem.startsWith(u8, p.name, xattr_user_prefix)) continue;
                const suffix = p.name[xattr_user_prefix.len..];
                if (suffix.len == 0 or isWinBtrfsDriverReservedSuffix(suffix)) {
                    sv_sum.reserved_user_xattrs += 1;
                    continue;
                }
                if (stripDefaultAdsSuffix(suffix)) |sn| {
                    if (sn.len == 0) {
                        sv_sum.reserved_user_xattrs += 1;
                        continue;
                    }
                    sv_sum.default_streams += 1;
                    try defs.append(allocator, .{ .full_key = p.name, .stream_name = sn, .val = p.value });
                } else {
                    sv_sum.winbtrfs_streams += 1;
                    try wbs.append(allocator, .{ .full_key = p.name, .stream_name = suffix, .val = p.value });
                }
            }

            if (defs.items.len > 0 or wbs.items.len > 0) sv_sum.inodes_with_ads += 1;
            if (defs.items.len > 0 and wbs.items.len > 0) sv_sum.mixed_inodes += 1;

            for (defs.items) |de| {
                if (isWinBtrfsReservedStreamName(de.stream_name)) {
                    sv_sum.conflicts += 1;
                    const tk = try std.fmt.allocPrint(allocator, "{s}{s}", .{ xattr_user_prefix, de.stream_name });
                    defer allocator.free(tk);
                    try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, de.full_key, tk, de.stream_name, "default stream name collides with WinBtrfs reserved key");
                    continue;
                }
                for (wbs.items) |we| {
                    if (std.ascii.eqlIgnoreCase(de.stream_name, we.stream_name)) {
                        sv_sum.conflicts += 1;
                        const rsn = if (std.mem.eql(u8, de.val, we.val))
                            "exists in both default and winbtrfs layouts (identical content; idempotently deduplicatable)"
                        else
                            "exists in both default and winbtrfs layouts (different content)";
                        try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, de.full_key, we.full_key, de.stream_name, rsn);
                    }
                }
            }
            for (wbs.items) |we| {
                if (ads_default_prefix.len + we.stream_name.len > max_xattr_name_bytes) {
                    sv_sum.conflicts += 1;
                    const tk = try std.fmt.allocPrint(allocator, "{s}{s}", .{ ads_default_prefix, we.stream_name });
                    defer allocator.free(tk);
                    try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, we.full_key, tk, we.stream_name, "default-layout key exceeds 255 bytes");
                }
            }
        }

        rep.inodes_with_ads += sv_sum.inodes_with_ads;
        rep.default_streams += sv_sum.default_streams;
        rep.winbtrfs_streams += sv_sum.winbtrfs_streams;
        rep.reserved_user_xattrs += sv_sum.reserved_user_xattrs;
        rep.mixed_inodes += sv_sum.mixed_inodes;
        rep.conflicts += sv_sum.conflicts;
        try rep.subvols.append(allocator, sv_sum);
    }

    rep.detected_layout = if (rep.default_streams == 0 and rep.winbtrfs_streams == 0)
        "none"
    else if (rep.default_streams > 0 and rep.winbtrfs_streams > 0)
        "mixed"
    else if (rep.default_streams > 0)
        "default"
    else
        "winbtrfs";
    return rep;
}

const PlannedOp = struct {
    subvol_id: u64,
    ino: u64,
    set_key: ?[]u8 = null,
    set_val: ?[]u8 = null,
    remove_keys: std.ArrayList([]u8) = .empty,

    fn deinit(self: *PlannedOp, allocator: std.mem.Allocator) void {
        if (self.set_key) |sk| allocator.free(sk);
        if (self.set_val) |sv| allocator.free(sv);
        for (self.remove_keys.items) |rk| allocator.free(rk);
        self.remove_keys.deinit(allocator);
    }
};

const InodeId = struct {
    subvol_id: u64,
    ino: u64,

    fn lessThan(_: void, a: InodeId, b: InodeId) bool {
        if (a.subvol_id != b.subvol_id) return a.subvol_id < b.subvol_id;
        return a.ino < b.ino;
    }
};

pub fn migrateAdsLayout(fs: *FS, allocator: std.mem.Allocator, opts: AdsMigrateOptions) !AdsMigrateReport {
    if (!opts.dry_run and fs.isReadOnly()) return fs_mod.FsError.ReadOnlyFs;

    const targets = try collectAllSubvolTargets(fs, allocator);
    defer {
        for (targets) |*t| t.deinit(allocator);
        allocator.free(targets);
    }

    var rep: AdsMigrateReport = .{
        .target_layout = opts.target_layout,
        .dry_run = opts.dry_run,
        .conflict_policy = opts.conflict,
        .subvolumes_scanned = targets.len,
    };
    errdefer rep.deinit(allocator);

    var planned: std.ArrayList(PlannedOp) = .empty;
    defer {
        for (planned.items) |*p| p.deinit(allocator);
        planned.deinit(allocator);
    }
    var modified_set: std.AutoHashMapUnmanaged(InodeId, void) = .empty;
    defer modified_set.deinit(allocator);

    const max_payload: usize = @as(usize, fs.superblock().nodesize) - c.header_size - c.item_size - 32;

    // Pre-flight full-volume scan & conflict planning before mutating disk!
    {
        fs.lock.lockShared();
        defer fs.lock.unlockShared();

        for (targets) |sv| {
            var sv_rep: AdsMigrateSubvolReport = .{
                .subvol_id = sv.id,
                .path = try allocator.dupe(u8, sv.path),
                .read_only = sv.read_only,
            };
            errdefer sv_rep.deinit(allocator);

            const inodes = try scanSubvolXattrsLocked(fs, allocator, sv.id);
            defer {
                for (inodes) |*ix| ix.deinit(allocator);
                allocator.free(inodes);
            }

            if (sv.read_only) {
                rep.readonly_subvols_skipped += 1;
                sv_rep.skipped_read_only = true;
                for (inodes) |ix| {
                    for (ix.pairs.items) |p| {
                        if (!std.mem.startsWith(u8, p.name, xattr_user_prefix)) continue;
                        const suffix = p.name[xattr_user_prefix.len..];
                        if (suffix.len == 0 or isWinBtrfsDriverReservedSuffix(suffix)) {
                            sv_rep.reserved_preserved += 1;
                            continue;
                        }
                        if (opts.target_layout == .winbtrfs) {
                            if (stripDefaultAdsSuffix(suffix)) |sn| {
                                if (sn.len > 0) sv_rep.untouched_streams += 1;
                            }
                        } else {
                            if (stripDefaultAdsSuffix(suffix) == null) sv_rep.untouched_streams += 1;
                        }
                    }
                }
                rep.reserved_preserved += sv_rep.reserved_preserved;
                try rep.subvols.append(allocator, sv_rep);
                continue;
            }

            rep.writable_subvolumes += 1;
            const XItem = struct { key: []const u8, stream_name: []const u8, val: []const u8 };

            for (inodes) |ix| {
                var sources: std.ArrayList(XItem) = .empty;
                defer sources.deinit(allocator);
                var existing_targets: std.ArrayList(XItem) = .empty;
                defer existing_targets.deinit(allocator);

                for (ix.pairs.items) |p| {
                    if (!std.mem.startsWith(u8, p.name, xattr_user_prefix)) continue;
                    const suffix = p.name[xattr_user_prefix.len..];
                    if (suffix.len == 0 or isWinBtrfsDriverReservedSuffix(suffix)) {
                        sv_rep.reserved_preserved += 1;
                        continue;
                    }
                    const def_sn = stripDefaultAdsSuffix(suffix);
                    if (opts.target_layout == .winbtrfs) {
                        if (def_sn) |sn| {
                            if (sn.len == 0) {
                                sv_rep.reserved_preserved += 1;
                                continue;
                            }
                            try sources.append(allocator, .{ .key = p.name, .stream_name = sn, .val = p.value });
                        } else {
                            try existing_targets.append(allocator, .{ .key = p.name, .stream_name = suffix, .val = p.value });
                        }
                    } else {
                        if (def_sn == null) {
                            try sources.append(allocator, .{ .key = p.name, .stream_name = suffix, .val = p.value });
                        } else if (def_sn.?.len > 0) {
                            try existing_targets.append(allocator, .{ .key = p.name, .stream_name = def_sn.?, .val = p.value });
                        } else {
                            sv_rep.reserved_preserved += 1;
                        }
                    }
                }

                const PlannedTarget = struct { key: []u8, stream_name: []const u8, val: []const u8 };
                var planned_targets: std.ArrayList(PlannedTarget) = .empty;
                defer {
                    for (planned_targets.items) |pt| allocator.free(pt.key);
                    planned_targets.deinit(allocator);
                }

                for (sources.items) |src| {
                    const target_key = try xattrKeyAlloc(allocator, opts.target_layout, src.stream_name);
                    defer allocator.free(target_key);

                    // Guard 1: Never overwrite WinBtrfs reserved keys even under -conflict overwrite.
                    if (opts.target_layout == .winbtrfs and isWinBtrfsReservedStreamName(src.stream_name)) {
                        try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, src.key, target_key, src.stream_name, "cannot migrate into WinBtrfs reserved xattr key");
                        if (opts.conflict == .skip) {
                            sv_rep.skipped_conflicts += 1;
                            continue;
                        }
                        return error.AdsMigrateReservedConflict;
                    }

                    // Guard 2: Target xattr name length <= 255 and single-leaf capacity.
                    if (target_key.len > max_xattr_name_bytes or 30 + target_key.len + src.val.len > max_payload) {
                        try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, src.key, target_key, src.stream_name, "target xattr name or payload exceeds Btrfs limits");
                        if (opts.conflict == .skip) {
                            sv_rep.skipped_conflicts += 1;
                            continue;
                        }
                        return fs_mod.FsError.NoSpace;
                    }

                    // Guard 3: Case-insensitive collision with an earlier planned source on the same inode.
                    var prev_idx: ?usize = null;
                    for (planned_targets.items, 0..) |pt, pi| {
                        if (std.ascii.eqlIgnoreCase(pt.stream_name, src.stream_name)) {
                            prev_idx = pi;
                            break;
                        }
                    }
                    if (prev_idx) |pi| {
                        const prev = planned_targets.items[pi];
                        if (std.mem.eql(u8, prev.val, src.val)) {
                            var op: PlannedOp = .{ .subvol_id = sv.id, .ino = ix.ino };
                            errdefer op.deinit(allocator);
                            try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                            try planned.append(allocator, op);
                            try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                            sv_rep.deduplicated += 1;
                            continue;
                        }
                        try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, src.key, prev.key, src.stream_name, "case-insensitive collision with another source stream (different content)");
                        switch (opts.conflict) {
                            .@"error" => return error.AdsMigrateConflict,
                            .skip => {
                                sv_rep.skipped_conflicts += 1;
                                continue;
                            },
                            .overwrite => {
                                var op: PlannedOp = .{
                                    .subvol_id = sv.id,
                                    .ino = ix.ino,
                                    .set_key = try allocator.dupe(u8, target_key),
                                    .set_val = try allocator.dupe(u8, src.val),
                                };
                                errdefer op.deinit(allocator);
                                if (!std.mem.eql(u8, prev.key, target_key)) {
                                    try op.remove_keys.append(allocator, try allocator.dupe(u8, prev.key));
                                }
                                try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                                try planned.append(allocator, op);
                                allocator.free(planned_targets.items[pi].key);
                                planned_targets.items[pi] = .{ .key = try allocator.dupe(u8, target_key), .stream_name = src.stream_name, .val = src.val };
                                try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                                sv_rep.overwritten += 1;
                                continue;
                            },
                        }
                    }

                    // Check existing destination keys (exact & case-insensitive).
                    var exact_match: ?XItem = null;
                    var ci_matches: std.ArrayList(XItem) = .empty;
                    defer ci_matches.deinit(allocator);
                    for (existing_targets.items) |et| {
                        if (std.mem.eql(u8, et.key, target_key)) exact_match = et;
                        if (std.ascii.eqlIgnoreCase(et.stream_name, src.stream_name)) {
                            try ci_matches.append(allocator, et);
                        }
                    }

                    if (exact_match != null and ci_matches.items.len <= 1) {
                        const em = exact_match.?;
                        if (std.mem.eql(u8, em.val, src.val)) {
                            var op: PlannedOp = .{ .subvol_id = sv.id, .ino = ix.ino };
                            errdefer op.deinit(allocator);
                            try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                            try planned.append(allocator, op);
                            try planned_targets.append(allocator, .{ .key = try allocator.dupe(u8, target_key), .stream_name = src.stream_name, .val = src.val });
                            try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                            sv_rep.deduplicated += 1;
                            continue;
                        }
                        try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, src.key, target_key, src.stream_name, "target xattr already exists with different content");
                        switch (opts.conflict) {
                            .@"error" => return error.AdsMigrateConflict,
                            .skip => {
                                sv_rep.skipped_conflicts += 1;
                                continue;
                            },
                            .overwrite => {
                                var op: PlannedOp = .{
                                    .subvol_id = sv.id,
                                    .ino = ix.ino,
                                    .set_key = try allocator.dupe(u8, target_key),
                                    .set_val = try allocator.dupe(u8, src.val),
                                };
                                errdefer op.deinit(allocator);
                                try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                                try planned.append(allocator, op);
                                try planned_targets.append(allocator, .{ .key = try allocator.dupe(u8, target_key), .stream_name = src.stream_name, .val = src.val });
                                try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                                sv_rep.overwritten += 1;
                                continue;
                            },
                        }
                    } else if (ci_matches.items.len > 0) {
                        const single_ident = ci_matches.items.len == 1 and std.mem.eql(u8, ci_matches.items[0].val, src.val);
                        if (single_ident) {
                            var op: PlannedOp = .{ .subvol_id = sv.id, .ino = ix.ino };
                            errdefer op.deinit(allocator);
                            try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                            try planned.append(allocator, op);
                            try planned_targets.append(allocator, .{ .key = try allocator.dupe(u8, ci_matches.items[0].key), .stream_name = ci_matches.items[0].stream_name, .val = ci_matches.items[0].val });
                            try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                            sv_rep.deduplicated += 1;
                            continue;
                        }
                        try appendConflict(allocator, &rep.conflict_details, sv.id, sv.path, ix.ino, src.key, ci_matches.items[0].key, src.stream_name, "case-insensitive target xattr already exists with different content");
                        switch (opts.conflict) {
                            .@"error" => return error.AdsMigrateConflict,
                            .skip => {
                                sv_rep.skipped_conflicts += 1;
                                continue;
                            },
                            .overwrite => {
                                var op: PlannedOp = .{
                                    .subvol_id = sv.id,
                                    .ino = ix.ino,
                                    .set_key = try allocator.dupe(u8, target_key),
                                    .set_val = try allocator.dupe(u8, src.val),
                                };
                                errdefer op.deinit(allocator);
                                for (ci_matches.items) |cm| {
                                    if (!std.mem.eql(u8, cm.key, target_key)) {
                                        try op.remove_keys.append(allocator, try allocator.dupe(u8, cm.key));
                                    }
                                }
                                try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                                try planned.append(allocator, op);
                                try planned_targets.append(allocator, .{ .key = try allocator.dupe(u8, target_key), .stream_name = src.stream_name, .val = src.val });
                                try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                                sv_rep.overwritten += 1;
                                continue;
                            },
                        }
                    }

                    // Clean migration.
                    var op: PlannedOp = .{
                        .subvol_id = sv.id,
                        .ino = ix.ino,
                        .set_key = try allocator.dupe(u8, target_key),
                        .set_val = try allocator.dupe(u8, src.val),
                    };
                    errdefer op.deinit(allocator);
                    try op.remove_keys.append(allocator, try allocator.dupe(u8, src.key));
                    try planned.append(allocator, op);
                    try planned_targets.append(allocator, .{ .key = try allocator.dupe(u8, target_key), .stream_name = src.stream_name, .val = src.val });
                    try modified_set.put(allocator, .{ .subvol_id = sv.id, .ino = ix.ino }, {});
                    sv_rep.migrated += 1;
                }
            }

            rep.migrated += sv_rep.migrated;
            rep.deduplicated += sv_rep.deduplicated;
            rep.overwritten += sv_rep.overwritten;
            rep.skipped_conflicts += sv_rep.skipped_conflicts;
            rep.reserved_preserved += sv_rep.reserved_preserved;
            try rep.subvols.append(allocator, sv_rep);
        }
    }

    rep.inodes_modified = modified_set.count();
    if (opts.dry_run or planned.items.len == 0) {
        return rep;
    }

    var sorted_inodes: std.ArrayList(InodeId) = .empty;
    defer sorted_inodes.deinit(allocator);
    var mit = modified_set.keyIterator();
    while (mit.next()) |k| try sorted_inodes.append(allocator, k.*);
    std.mem.sort(InodeId, sorted_inodes.items, {}, InodeId.lessThan);

    // Execute all planned migrations atomically in one COW metadata transaction + durable sync!
    {
        fs.lock.lockExclusive();
        defer fs.lock.unlockExclusive();
        try fs.checkStickyErrorLocked();
        if (fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;

        const TxCtx = struct {
            ops: []const PlannedOp,
            inodes: []const InodeId,
        };
        try write_ops.runMetadataTxLocked(fs, TxCtx{ .ops = planned.items, .inodes = sorted_inodes.items }, struct {
            fn exec(t: *Tx, ctx: TxCtx) anyerror!void {
                const now = ondisk.Timespec.nowUtc();
                for (ctx.ops) |op| {
                    const fs_tree = try t.tree(op.subvol_id);
                    if (op.set_key) |sk| {
                        try write_ops.setXattrTx(t, fs_tree, op.ino, sk, op.set_val orelse &.{});
                    }
                    for (op.remove_keys.items) |rk| {
                        _ = try write_ops.removeXattrTx(t, fs_tree, op.ino, rk);
                    }
                }
                for (ctx.inodes) |id| {
                    const fs_tree = try t.tree(id.subvol_id);
                    var in = try write_ops.getInodeTx(fs_tree, id.ino);
                    in.ctime = now;
                    in.transid = t.gen;
                    in.sequence += 1;
                    const in_b = in.toBytes();
                    try fs_tree.put(.{ .objectid = id.ino, .key_type = c.inode_item_key, .offset = 0 }, &in_b);
                }
            }
        }.exec);
    }

    try fs.flush(true);
    rep.committed = true;
    return rep;
}

test "ADS inspect, round-trip migration, RO snapshot skip, and conflict policies" {
    const blockdev = @import("../blockdev.zig");
    const mkfs_mod = @import("mkfs.zig");
    const check_mod = @import("check.zig");

    const alloc = std.testing.allocator;
    const img_buf = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(img_buf);
    @memset(img_buf, 0);
    var mem = blockdev.MemoryDevice.init(img_buf, 512, false);

    var mk_opts = mkfs_mod.defaultMkfsOptions();
    mk_opts.label = "ADSTEST";
    _ = try mkfs_mod.format(alloc, &.{mem.device()}, mk_opts);

    {
        const fs = try FS.openWithOptions(alloc, mem.device(), .{});
        defer fs.close();

        try fs.writeFile("/doc.txt", "hello", 0o644);
        try fs.setXattr("/doc.txt", "user.ads.Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n");
        try fs.setXattr("/doc.txt", "user.ads.EmptyStream", "");
        try fs.setXattr("/doc.txt", "user.DOSATTRIB", "0x22");
        try fs.setXattr("/doc.txt", "user.EA", "ea-blob");
        try fs.setXattr("/doc.txt", "user.reparse", "rp-blob");
        try fs.setXattr("/doc.txt", "user.casesensitive", "1");
        try fs.setXattr("/doc.txt", "security.NTACL", "acl-bytes");

        _ = try fs.createSubvolume("/work");
        try fs.writeFile("/work/note.txt", "subvol-data", 0o644);
        try fs.setXattr("/work/note.txt", "user.ads.Author", "alice");
        _ = try fs.createSnapshot("/work", "/snap_ro", true);
        try fs.flush(true);

        var insp = try inspectAdsLayout(fs, alloc);
        defer insp.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), insp.subvolumes_scanned);
        try std.testing.expectEqual(@as(usize, 2), insp.writable_subvolumes);
        try std.testing.expectEqual(@as(usize, 1), insp.readonly_subvolumes);
        try std.testing.expectEqual(@as(usize, 4), insp.default_streams);
        try std.testing.expectEqual(@as(usize, 0), insp.winbtrfs_streams);
        try std.testing.expectEqual(@as(usize, 4), insp.reserved_user_xattrs);
        try std.testing.expectEqualStrings("default", insp.detected_layout);

        const gen_before = fs.superblock().generation;
        var dry = try migrateAdsLayout(fs, alloc, .{ .target_layout = .winbtrfs, .dry_run = true, .conflict = .@"error" });
        defer dry.deinit(alloc);
        try std.testing.expect(!dry.committed);
        try std.testing.expectEqual(@as(usize, 3), dry.migrated);
        try std.testing.expectEqual(@as(usize, 1), dry.readonly_subvols_skipped);
        try std.testing.expectEqual(gen_before, fs.superblock().generation);

        var mig1 = try migrateAdsLayout(fs, alloc, .{ .target_layout = .winbtrfs, .dry_run = false, .conflict = .@"error" });
        defer mig1.deinit(alloc);
        try std.testing.expect(mig1.committed);
        try std.testing.expectEqual(@as(usize, 3), mig1.migrated);
        try std.testing.expectEqual(@as(usize, 1), mig1.readonly_subvols_skipped);
        try std.testing.expectEqual(@as(usize, 4), mig1.reserved_preserved);

        const z = try fs.getXattr(alloc, "/doc.txt", "user.Zone.Identifier");
        defer alloc.free(z);
        try std.testing.expectEqualStrings("[ZoneTransfer]\r\nZoneId=3\r\n", z);
        const emp = try fs.getXattr(alloc, "/doc.txt", "user.EmptyStream");
        defer alloc.free(emp);
        try std.testing.expectEqual(@as(usize, 0), emp.len);
        try std.testing.expectError(fs_mod.FsError.NotFound, fs.getXattr(alloc, "/doc.txt", "user.ads.Zone.Identifier"));

        const dos = try fs.getXattr(alloc, "/doc.txt", "user.DOSATTRIB");
        defer alloc.free(dos);
        try std.testing.expectEqualStrings("0x22", dos);
        const ea = try fs.getXattr(alloc, "/doc.txt", "user.EA");
        defer alloc.free(ea);
        try std.testing.expectEqualStrings("ea-blob", ea);

        // RO snapshot untouched!
        const ro_a = try fs.getXattr(alloc, "/snap_ro/note.txt", "user.ads.Author");
        defer alloc.free(ro_a);
        try std.testing.expectEqualStrings("alice", ro_a);
        try std.testing.expectError(fs_mod.FsError.NotFound, fs.getXattr(alloc, "/snap_ro/note.txt", "user.Author"));

        // Round-trip back to default
        var mig2 = try migrateAdsLayout(fs, alloc, .{ .target_layout = .default, .dry_run = false, .conflict = .@"error" });
        defer mig2.deinit(alloc);
        try std.testing.expect(mig2.committed);
        try std.testing.expectEqual(@as(usize, 3), mig2.migrated);
        const z2 = try fs.getXattr(alloc, "/doc.txt", "user.ads.Zone.Identifier");
        defer alloc.free(z2);
        try std.testing.expectEqualStrings("[ZoneTransfer]\r\nZoneId=3\r\n", z2);

        // Conflict policies + reserved protection
        try fs.writeFile("/c.txt", "c", 0o644);
        try fs.setXattr("/c.txt", "user.ads.Same", "v1");
        try fs.setXattr("/c.txt", "user.Same", "v1");
        try fs.setXattr("/c.txt", "user.ads.Diff", "from-default");
        try fs.setXattr("/c.txt", "user.Diff", "from-winbtrfs");

        try std.testing.expectError(error.AdsMigrateConflict, migrateAdsLayout(fs, alloc, .{ .target_layout = .winbtrfs, .conflict = .@"error" }));
        var sk = try migrateAdsLayout(fs, alloc, .{ .target_layout = .winbtrfs, .conflict = .skip });
        defer sk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), sk.deduplicated);
        try std.testing.expectEqual(@as(usize, 1), sk.skipped_conflicts);
        try std.testing.expectError(fs_mod.FsError.NotFound, fs.getXattr(alloc, "/c.txt", "user.ads.Same"));

        var ov = try migrateAdsLayout(fs, alloc, .{ .target_layout = .winbtrfs, .conflict = .overwrite });
        defer ov.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), ov.overwritten);
        const diff_v = try fs.getXattr(alloc, "/c.txt", "user.Diff");
        defer alloc.free(diff_v);
        try std.testing.expectEqualStrings("from-default", diff_v);

        // Reserved key collision must fail even under overwrite!
        try fs.setXattr("/doc.txt", "user.ads.DOSATTRIB", "evil");
        try std.testing.expectError(error.AdsMigrateReservedConflict, migrateAdsLayout(fs, alloc, .{ .target_layout = .winbtrfs, .conflict = .overwrite }));
        const dos_still = try fs.getXattr(alloc, "/doc.txt", "user.DOSATTRIB");
        defer alloc.free(dos_still);
        try std.testing.expectEqualStrings("0x22", dos_still);
    }

    // Run btrfs check -data!
    var chk = try check_mod.checkVolume(alloc, &.{mem.device()}, .{ .check_data = true });
    defer chk.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), chk.errors);
}
