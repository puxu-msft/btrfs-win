const std = @import("std");
const blockdev = @import("../blockdev.zig");

pub const schema_version: i32 = 1;
pub const max_sub_authorities: usize = 15;
pub const max_authority: u64 = 0xFFFF_FFFF_FFFF;

pub const owner_security_information: u32 = 0x00000001;
pub const group_security_information: u32 = 0x00000002;

const se_dacl_present: u16 = 0x0004;
const se_dacl_protected: u16 = 0x1000;
const se_self_relative: u16 = 0x8000;
const file_all_access: u32 = 0x001F_01FF;
const max_sd_cache_entries: usize = 4096;

pub const UidMapError = error{
    InvalidSid,
    UnsupportedExtension,
    InvalidJson,
    InvalidToml,
    MissingVersion,
    UnsupportedVersion,
    MissingField,
    DuplicateSid,
    DuplicateUid,
    DuplicateGid,
    InvalidSecurityDescriptor,
    OutOfMemory,
};

pub const WindowsSid = struct {
    revision: u8 = 1,
    authority: u64 = 0,
    sub_count: u8 = 0,
    sub_authorities: [max_sub_authorities]u32 = @splat(0),
    canonical: []u8 = &.{},
    binary: []u8 = &.{},

    pub fn deinit(self: *WindowsSid, allocator: std.mem.Allocator) void {
        if (self.canonical.len > 0) allocator.free(self.canonical);
        if (self.binary.len > 0) allocator.free(self.binary);
        self.canonical = &.{};
        self.binary = &.{};
    }

    pub fn clone(self: *const WindowsSid, allocator: std.mem.Allocator) !WindowsSid {
        const canon = try allocator.dupe(u8, self.canonical);
        errdefer allocator.free(canon);
        const bin = try allocator.dupe(u8, self.binary);
        return .{
            .revision = self.revision,
            .authority = self.authority,
            .sub_count = self.sub_count,
            .sub_authorities = self.sub_authorities,
            .canonical = canon,
            .binary = bin,
        };
    }

    pub fn parse(allocator: std.mem.Allocator, raw: []const u8) UidMapError!WindowsSid {
        if (raw.len == 0) return UidMapError.InvalidSid;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len != raw.len) return UidMapError.InvalidSid;
        if (!std.mem.startsWith(u8, raw, "S-")) return UidMapError.InvalidSid;

        var it = std.mem.splitScalar(u8, raw, '-');
        const p0 = it.next() orelse return UidMapError.InvalidSid;
        if (!std.mem.eql(u8, p0, "S")) return UidMapError.InvalidSid;
        const p_rev = it.next() orelse return UidMapError.InvalidSid;
        if (!std.mem.eql(u8, p_rev, "1")) return UidMapError.InvalidSid;
        const p_auth = it.next() orelse return UidMapError.InvalidSid;
        const auth = try parseAuthority(p_auth);

        var subs: [max_sub_authorities]u32 = @splat(0);
        var count: usize = 0;
        while (it.next()) |sp| {
            if (count >= max_sub_authorities) return UidMapError.InvalidSid;
            subs[count] = try parseStrictDecimalU32(sp);
            count += 1;
        }
        if (count < 1) return UidMapError.InvalidSid;

        return try build(allocator, 1, auth, subs[0..count]);
    }

    pub fn decodeBinary(allocator: std.mem.Allocator, buf: []const u8) UidMapError!struct { sid: WindowsSid, read: usize } {
        if (buf.len < 12) return UidMapError.InvalidSid;
        const rev = buf[0];
        const count = buf[1];
        if (rev != 1 or count < 1 or count > max_sub_authorities) return UidMapError.InvalidSid;
        const need: usize = 8 + 4 * @as(usize, count);
        if (buf.len < need) return UidMapError.InvalidSid;
        const auth: u64 =
            (@as(u64, buf[2]) << 40) |
            (@as(u64, buf[3]) << 32) |
            (@as(u64, buf[4]) << 24) |
            (@as(u64, buf[5]) << 16) |
            (@as(u64, buf[6]) << 8) |
            @as(u64, buf[7]);
        var subs: [max_sub_authorities]u32 = @splat(0);
        for (0..count) |i| {
            subs[i] = std.mem.readInt(u32, buf[8 + i * 4 ..][0..4], .little);
        }
        const sid = try build(allocator, rev, auth, subs[0..count]);
        return .{ .sid = sid, .read = need };
    }

    pub fn build(allocator: std.mem.Allocator, rev: u8, auth: u64, subs: []const u32) UidMapError!WindowsSid {
        if (subs.len < 1 or subs.len > max_sub_authorities) return UidMapError.InvalidSid;
        const bin = allocator.alloc(u8, 8 + 4 * subs.len) catch return UidMapError.OutOfMemory;
        errdefer allocator.free(bin);
        bin[0] = rev;
        bin[1] = @intCast(subs.len);
        bin[2] = @intCast((auth >> 40) & 0xFF);
        bin[3] = @intCast((auth >> 32) & 0xFF);
        bin[4] = @intCast((auth >> 24) & 0xFF);
        bin[5] = @intCast((auth >> 16) & 0xFF);
        bin[6] = @intCast((auth >> 8) & 0xFF);
        bin[7] = @intCast(auth & 0xFF);
        for (subs, 0..) |sa, i| {
            std.mem.writeInt(u32, bin[8 + i * 4 ..][0..4], sa, .little);
        }

        var str_buf: std.ArrayList(u8) = .empty;
        errdefer str_buf.deinit(allocator);
        var tmp: [32]u8 = undefined;
        const head = if (auth <= 0xFFFF_FFFF)
            std.fmt.bufPrint(&tmp, "S-{d}-{d}", .{ rev, auth }) catch return UidMapError.InvalidSid
        else
            std.fmt.bufPrint(&tmp, "S-{d}-0x{x}", .{ rev, auth }) catch return UidMapError.InvalidSid;
        str_buf.appendSlice(allocator, head) catch return UidMapError.OutOfMemory;
        for (subs) |sa| {
            const seg = std.fmt.bufPrint(&tmp, "-{d}", .{sa}) catch return UidMapError.InvalidSid;
            str_buf.appendSlice(allocator, seg) catch return UidMapError.OutOfMemory;
        }
        const canon = str_buf.toOwnedSlice(allocator) catch return UidMapError.OutOfMemory;

        var fixed_subs: [max_sub_authorities]u32 = @splat(0);
        @memcpy(fixed_subs[0..subs.len], subs);
        return .{
            .revision = rev,
            .authority = auth,
            .sub_count = @intCast(subs.len),
            .sub_authorities = fixed_subs,
            .canonical = canon,
            .binary = bin,
        };
    }

    fn parseAuthority(s: []const u8) UidMapError!u64 {
        if (s.len == 0) return UidMapError.InvalidSid;
        if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
            const hex = s[2..];
            if (hex.len == 0 or hex.len > 12) return UidMapError.InvalidSid;
            for (hex) |c| {
                const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
                if (!ok) return UidMapError.InvalidSid;
            }
            const hv = std.fmt.parseInt(u64, hex, 16) catch return UidMapError.InvalidSid;
            if (hv > max_authority) return UidMapError.InvalidSid;
            return hv;
        }
        if (s.len > 1 and s[0] == '0') return UidMapError.InvalidSid;
        for (s) |c| {
            if (c < '0' or c > '9') return UidMapError.InvalidSid;
        }
        const v = std.fmt.parseInt(u64, s, 10) catch return UidMapError.InvalidSid;
        if (v > max_authority) return UidMapError.InvalidSid;
        return v;
    }

    fn parseStrictDecimalU32(s: []const u8) UidMapError!u32 {
        if (s.len == 0) return UidMapError.InvalidSid;
        if (s.len > 1 and s[0] == '0') return UidMapError.InvalidSid;
        for (s) |c| {
            if (c < '0' or c > '9') return UidMapError.InvalidSid;
        }
        return std.fmt.parseInt(u32, s, 10) catch return UidMapError.InvalidSid;
    }
};

// Well-known binary SID constants ([MS-DTYP] 2.4.2.2)
const sid_bin_system = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 }; // S-1-5-18
const sid_bin_admins = [_]u8{ 1, 2, 0, 0, 0, 0, 0, 5, 32, 0, 0, 0, 0x20, 0x02, 0, 0 }; // S-1-5-32-544
const sid_bin_world = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 }; // S-1-1-0

fn buildDefaultDacl() [8 + (8 + sid_bin_system.len) + (8 + sid_bin_admins.len) + (8 + sid_bin_world.len)]u8 {
    const total = 8 + (8 + sid_bin_system.len) + (8 + sid_bin_admins.len) + (8 + sid_bin_world.len);
    var buf: [total]u8 = @splat(0);
    buf[0] = 2; // ACL_REVISION
    buf[1] = 0;
    std.mem.writeInt(u16, buf[2..4], total, .little);
    std.mem.writeInt(u16, buf[4..6], 3, .little);
    std.mem.writeInt(u16, buf[6..8], 0, .little);
    var off: usize = 8;
    inline for (.{ sid_bin_system, sid_bin_admins, sid_bin_world }) |s| {
        const ace_sz: u16 = @intCast(8 + s.len);
        buf[off] = 0; // ACCESS_ALLOWED_ACE_TYPE
        buf[off + 1] = 0;
        std.mem.writeInt(u16, buf[off + 2 ..][0..2], ace_sz, .little);
        std.mem.writeInt(u32, buf[off + 4 ..][0..4], file_all_access, .little);
        @memcpy(buf[off + 8 .. off + 8 + s.len], &s);
        off += ace_sz;
    }
    return buf;
}

const default_dacl_bytes = buildDefaultDacl();

/// Constructs a valid Windows self-relative Security Descriptor ([MS-DTYP] 2.4.6) with the given
/// binary Owner and Primary Group SIDs and DACL D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD).
pub fn synthesizeSelfRelativeSd(allocator: std.mem.Allocator, owner_bin: []const u8, group_bin: []const u8) ![]u8 {
    const hdr_len: usize = 20;
    const dacl_off: usize = hdr_len;
    const owner_off: usize = dacl_off + default_dacl_bytes.len;
    const group_off: usize = owner_off + owner_bin.len;
    const total: usize = group_off + group_bin.len;

    const buf = try allocator.alloc(u8, total);
    buf[0] = 1; // SECURITY_DESCRIPTOR_REVISION
    buf[1] = 0;
    std.mem.writeInt(u16, buf[2..4], se_self_relative | se_dacl_present | se_dacl_protected, .little);
    std.mem.writeInt(u32, buf[4..8], @intCast(owner_off), .little);
    std.mem.writeInt(u32, buf[8..12], @intCast(group_off), .little);
    std.mem.writeInt(u32, buf[12..16], 0, .little);
    std.mem.writeInt(u32, buf[16..20], @intCast(dacl_off), .little);
    @memcpy(buf[dacl_off..owner_off], &default_dacl_bytes);
    @memcpy(buf[owner_off..group_off], owner_bin);
    @memcpy(buf[group_off..total], group_bin);
    return buf;
}

pub const SdParties = struct {
    owner: ?WindowsSid = null,
    group: ?WindowsSid = null,

    pub fn deinit(self: *SdParties, allocator: std.mem.Allocator) void {
        if (self.owner) |*o| o.deinit(allocator);
        if (self.group) |*g| g.deinit(allocator);
        self.owner = null;
        self.group = null;
    }
};

pub fn extractSdParties(allocator: std.mem.Allocator, sd: []const u8) UidMapError!SdParties {
    if (sd.len < 20 or sd[0] != 1) return UidMapError.InvalidSecurityDescriptor;
    const ctrl = std.mem.readInt(u16, sd[2..4], .little);
    if ((ctrl & se_self_relative) == 0) return UidMapError.InvalidSecurityDescriptor;

    const off_owner = std.mem.readInt(u32, sd[4..8], .little);
    const off_group = std.mem.readInt(u32, sd[8..12], .little);
    var res: SdParties = .{};
    errdefer res.deinit(allocator);

    if (off_owner != 0) {
        if (off_owner < 20 or off_owner >= sd.len) return UidMapError.InvalidSecurityDescriptor;
        const dec = try WindowsSid.decodeBinary(allocator, sd[off_owner..]);
        res.owner = dec.sid;
    }
    if (off_group != 0) {
        if (off_group < 20 or off_group >= sd.len) return UidMapError.InvalidSecurityDescriptor;
        const dec = try WindowsSid.decodeBinary(allocator, sd[off_group..]);
        res.group = dec.sid;
    }
    return res;
}

pub const RawUserEntry = struct {
    sid: []const u8 = "",
    uid: ?u32 = null,
    gid: ?u32 = null,
};

pub const RawGroupEntry = struct {
    sid: []const u8 = "",
    gid: ?u32 = null,
};

pub const RawUidMapFile = struct {
    version: ?i32 = null,
    default_uid: ?u32 = null,
    default_gid: ?u32 = null,
    users: []const RawUserEntry = &.{},
    groups: []const RawGroupEntry = &.{},
};

const ResolvedUser = struct {
    sid: WindowsSid,
    uid: u32,
    gid: ?u32,
};

pub const UidMap = struct {
    allocator: std.mem.Allocator,
    file_configured: bool = false,
    has_default_uid: bool = false,
    default_uid: u32 = 0,
    has_default_gid: bool = false,
    default_gid: u32 = 0,

    sid_to_user: std.StringHashMapUnmanaged(ResolvedUser) = .empty,
    uid_to_sid: std.AutoHashMapUnmanaged(u32, WindowsSid) = .empty,
    sid_to_group: std.StringHashMapUnmanaged(u32) = .empty,
    gid_to_sid: std.AutoHashMapUnmanaged(u32, WindowsSid) = .empty,

    sd_cache_lock: blockdev.RwLock = .{},
    sd_cache: std.AutoHashMapUnmanaged(u64, []u8) = .empty,

    pub fn deinit(self: *UidMap) void {
        var u_it = self.sid_to_user.iterator();
        while (u_it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            kv.value_ptr.sid.deinit(self.allocator);
        }
        self.sid_to_user.deinit(self.allocator);

        var us_it = self.uid_to_sid.valueIterator();
        while (us_it.next()) |s| s.deinit(self.allocator);
        self.uid_to_sid.deinit(self.allocator);

        var g_it = self.sid_to_group.keyIterator();
        while (g_it.next()) |k| self.allocator.free(k.*);
        self.sid_to_group.deinit(self.allocator);

        var gs_it = self.gid_to_sid.valueIterator();
        while (gs_it.next()) |s| s.deinit(self.allocator);
        self.gid_to_sid.deinit(self.allocator);

        var sd_it = self.sd_cache.valueIterator();
        while (sd_it.next()) |v| self.allocator.free(v.*);
        self.sd_cache.deinit(self.allocator);
    }

    pub fn userCount(self: *const UidMap) usize {
        return self.sid_to_user.count();
    }

    pub fn groupCount(self: *const UidMap) usize {
        return self.sid_to_group.count();
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, map_path: []const u8, cli_uid: ?u32, cli_gid: ?u32) !?*UidMap {
        const trimmed = std.mem.trim(u8, map_path, " \t\r\n");
        if (trimmed.len == 0 and cli_uid == null and cli_gid == null) return null;

        if (trimmed.len == 0) {
            return try build(allocator, null, cli_uid, cli_gid, false);
        }

        const is_json = endsWithIgnoreCase(trimmed, ".json");
        const is_toml = endsWithIgnoreCase(trimmed, ".toml");
        if (!is_json and !is_toml) return UidMapError.UnsupportedExtension;

        const file = try std.Io.Dir.cwd().openFile(io, trimmed, .{});
        defer file.close(io);
        var read_buf: [4096]u8 = undefined;
        var fr = file.reader(io, &read_buf);
        const raw = try fr.interface.allocRemaining(allocator, .limited(8 * 1024 * 1024));
        defer allocator.free(raw);

        if (is_json) {
            return try parseJsonAndBuild(allocator, raw, cli_uid, cli_gid);
        }
        return try parseTomlAndBuild(allocator, raw, cli_uid, cli_gid);
    }

    pub fn parseJsonAndBuild(allocator: std.mem.Allocator, raw_in: []const u8, cli_uid: ?u32, cli_gid: ?u32) !*UidMap {
        const raw = stripBom(raw_in);
        var parsed = std.json.parseFromSlice(RawUidMapFile, allocator, raw, .{
            .ignore_unknown_fields = false,
            .allocate = .alloc_always,
        }) catch return UidMapError.InvalidJson;
        defer parsed.deinit();
        return try build(allocator, parsed.value, cli_uid, cli_gid, true);
    }

    pub fn parseTomlAndBuild(allocator: std.mem.Allocator, raw_in: []const u8, cli_uid: ?u32, cli_gid: ?u32) !*UidMap {
        const raw = stripBom(raw_in);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var version: ?i32 = null;
        var default_uid: ?u32 = null;
        var default_gid: ?u32 = null;
        var users: std.ArrayList(RawUserEntry) = .empty;
        var groups: std.ArrayList(RawGroupEntry) = .empty;
        var top_seen: std.StringHashMapUnmanaged(void) = .empty;
        var cur_seen: std.StringHashMapUnmanaged(void) = .empty;

        const Section = enum { top, users, groups };
        var section: Section = .top;

        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const trimmed = try stripTomlCommentAndTrim(line);
            if (trimmed.len == 0) continue;

            if (trimmed[0] == '[') {
                if (!std.mem.startsWith(u8, trimmed, "[[") or !std.mem.endsWith(u8, trimmed, "]]")) {
                    return UidMapError.InvalidToml;
                }
                const sec_name = std.mem.trim(u8, trimmed[2 .. trimmed.len - 2], " \t");
                cur_seen.clearRetainingCapacity();
                if (std.mem.eql(u8, sec_name, "users")) {
                    section = .users;
                    try users.append(aa, .{});
                } else if (std.mem.eql(u8, sec_name, "groups")) {
                    section = .groups;
                    try groups.append(aa, .{});
                } else {
                    return UidMapError.InvalidToml;
                }
                continue;
            }

            const eq_idx = std.mem.indexOfScalar(u8, trimmed, '=') orelse return UidMapError.InvalidToml;
            if (eq_idx == 0) return UidMapError.InvalidToml;
            const key = std.mem.trim(u8, trimmed[0..eq_idx], " \t");
            const val_str = std.mem.trim(u8, trimmed[eq_idx + 1 ..], " \t");
            if (!isValidTomlBareKey(key) or val_str.len == 0) return UidMapError.InvalidToml;

            switch (section) {
                .top => {
                    if (top_seen.contains(key)) return UidMapError.InvalidToml;
                    try top_seen.put(aa, key, {});
                    if (std.mem.eql(u8, key, "version")) {
                        const v = try parseTomlUint32(val_str);
                        if (v > std.math.maxInt(i32)) return UidMapError.UnsupportedVersion;
                        version = @intCast(v);
                    } else if (std.mem.eql(u8, key, "default_uid")) {
                        default_uid = try parseTomlUint32(val_str);
                    } else if (std.mem.eql(u8, key, "default_gid")) {
                        default_gid = try parseTomlUint32(val_str);
                    } else if (std.mem.eql(u8, key, "users") or std.mem.eql(u8, key, "groups")) {
                        if (!std.mem.eql(u8, val_str, "[]")) return UidMapError.InvalidToml;
                    } else {
                        return UidMapError.InvalidToml;
                    }
                },
                .users => {
                    if (cur_seen.contains(key)) return UidMapError.InvalidToml;
                    try cur_seen.put(aa, key, {});
                    const ent = &users.items[users.items.len - 1];
                    if (std.mem.eql(u8, key, "sid")) {
                        ent.sid = try parseTomlString(aa, val_str);
                    } else if (std.mem.eql(u8, key, "uid")) {
                        ent.uid = try parseTomlUint32(val_str);
                    } else if (std.mem.eql(u8, key, "gid")) {
                        ent.gid = try parseTomlUint32(val_str);
                    } else {
                        return UidMapError.InvalidToml;
                    }
                },
                .groups => {
                    if (cur_seen.contains(key)) return UidMapError.InvalidToml;
                    try cur_seen.put(aa, key, {});
                    const ent = &groups.items[groups.items.len - 1];
                    if (std.mem.eql(u8, key, "sid")) {
                        ent.sid = try parseTomlString(aa, val_str);
                    } else if (std.mem.eql(u8, key, "gid")) {
                        ent.gid = try parseTomlUint32(val_str);
                    } else {
                        return UidMapError.InvalidToml;
                    }
                },
            }
        }

        return try build(allocator, .{
            .version = version,
            .default_uid = default_uid,
            .default_gid = default_gid,
            .users = users.items,
            .groups = groups.items,
        }, cli_uid, cli_gid, true);
    }

    pub fn build(allocator: std.mem.Allocator, file_opt: ?RawUidMapFile, cli_uid: ?u32, cli_gid: ?u32, file_configured: bool) !*UidMap {
        const m = try allocator.create(UidMap);
        m.* = .{
            .allocator = allocator,
            .file_configured = file_configured,
        };
        errdefer {
            m.deinit();
            allocator.destroy(m);
        }

        if (file_opt) |file| {
            const ver = file.version orelse return UidMapError.MissingVersion;
            if (ver != schema_version) return UidMapError.UnsupportedVersion;
            if (file.default_uid) |du| {
                m.default_uid = du;
                m.has_default_uid = true;
            }
            if (file.default_gid) |dg| {
                m.default_gid = dg;
                m.has_default_gid = true;
            }

            for (file.users) |u| {
                var sid = try WindowsSid.parse(allocator, u.sid);
                errdefer sid.deinit(allocator);
                const uid = u.uid orelse return UidMapError.MissingField;
                if (m.sid_to_user.contains(sid.canonical)) return UidMapError.DuplicateSid;
                if (m.uid_to_sid.contains(uid)) return UidMapError.DuplicateUid;

                const key_dup = try allocator.dupe(u8, sid.canonical);
                errdefer allocator.free(key_dup);
                var rev_sid = try sid.clone(allocator);
                errdefer rev_sid.deinit(allocator);

                try m.sid_to_user.ensureUnusedCapacity(allocator, 1);
                try m.uid_to_sid.ensureUnusedCapacity(allocator, 1);
                m.sid_to_user.putAssumeCapacity(key_dup, .{ .sid = sid, .uid = uid, .gid = u.gid });
                m.uid_to_sid.putAssumeCapacity(uid, rev_sid);
            }

            for (file.groups) |g| {
                var sid = try WindowsSid.parse(allocator, g.sid);
                errdefer sid.deinit(allocator);
                const gid = g.gid orelse return UidMapError.MissingField;
                if (m.sid_to_group.contains(sid.canonical)) return UidMapError.DuplicateSid;
                if (m.gid_to_sid.contains(gid)) return UidMapError.DuplicateGid;

                const key_dup = try allocator.dupe(u8, sid.canonical);
                errdefer allocator.free(key_dup);

                try m.sid_to_group.ensureUnusedCapacity(allocator, 1);
                try m.gid_to_sid.ensureUnusedCapacity(allocator, 1);
                m.sid_to_group.putAssumeCapacity(key_dup, gid);
                m.gid_to_sid.putAssumeCapacity(gid, sid);
            }
        }

        // CLI -uid / -gid strictly override file defaults.
        if (cli_uid) |u| {
            m.default_uid = u;
            m.has_default_uid = true;
        }
        if (cli_gid) |g| {
            m.default_gid = g;
            m.has_default_gid = true;
        }
        return m;
    }

    pub fn resolveForCreate(self: *const UidMap, owner_sid: ?*const WindowsSid, group_sid: ?*const WindowsSid) struct { uid: u32, gid: u32 } {
        var uid: u32 = self.default_uid;
        var gid: u32 = self.default_gid;
        var matched_user: ?ResolvedUser = null;

        if (owner_sid) |osid| {
            if (self.sid_to_user.get(osid.canonical)) |u| {
                uid = u.uid;
                matched_user = u;
            }
        }
        if (group_sid) |gsid| {
            if (self.sid_to_group.get(gsid.canonical)) |g| {
                gid = g;
                return .{ .uid = uid, .gid = gid };
            }
        }
        if (matched_user) |mu| {
            if (mu.gid) |pg| gid = pg;
        }
        return .{ .uid = uid, .gid = gid };
    }

    pub fn resolveForSetSecurity(
        self: *const UidMap,
        sec_info: u32,
        owner_sid: ?*const WindowsSid,
        group_sid: ?*const WindowsSid,
    ) struct { uid: ?u32, gid: ?u32 } {
        var new_uid: ?u32 = null;
        var new_gid: ?u32 = null;
        var matched_user: ?ResolvedUser = null;

        if ((sec_info & owner_security_information) != 0) {
            if (owner_sid) |osid| {
                if (self.sid_to_user.get(osid.canonical)) |u| {
                    new_uid = u.uid;
                    matched_user = u;
                } else if (self.has_default_uid) {
                    new_uid = self.default_uid;
                }
            }
        }
        if ((sec_info & group_security_information) != 0) {
            if (group_sid) |gsid| {
                if (self.sid_to_group.get(gsid.canonical)) |g| {
                    new_gid = g;
                } else if (matched_user != null and matched_user.?.gid != null) {
                    new_gid = matched_user.?.gid;
                } else if (self.has_default_gid) {
                    new_gid = self.default_gid;
                }
            }
        }
        return .{ .uid = new_uid, .gid = new_gid };
    }

    /// Synthesizes (and caches) a valid Windows self-relative SD for `(uid, gid)` if either has
    /// a reverse mapping. Returns a caller-owned slice copy (or `null` if neither uid nor gid is mapped).
    pub fn synthesizeSdCopyForInode(self: *UidMap, out_alloc: std.mem.Allocator, uid: u32, gid: u32) !?[]u8 {
        if (self.uid_to_sid.count() == 0 and self.gid_to_sid.count() == 0) return null;
        const owner_opt = self.uid_to_sid.get(uid);
        const group_opt = self.gid_to_sid.get(gid);
        if (owner_opt == null and group_opt == null) return null;

        const cache_key: u64 = (@as(u64, uid) << 32) | @as(u64, gid);
        {
            self.sd_cache_lock.lockShared();
            defer self.sd_cache_lock.unlockShared();
            if (self.sd_cache.get(cache_key)) |cached| {
                return try out_alloc.dupe(u8, cached);
            }
        }

        const owner_bin: []const u8 = if (owner_opt) |o| o.binary else &sid_bin_admins;
        const group_bin: []const u8 = if (group_opt) |g| g.binary else &sid_bin_admins;
        const built = try synthesizeSelfRelativeSd(self.allocator, owner_bin, group_bin);
        const dup = out_alloc.dupe(u8, built) catch |err| {
            self.allocator.free(built);
            return err;
        };

        self.sd_cache_lock.lockExclusive();
        defer self.sd_cache_lock.unlockExclusive();
        if (self.sd_cache.contains(cache_key)) {
            self.allocator.free(built);
            return dup;
        }
        if (self.sd_cache.count() >= max_sd_cache_entries) {
            var it = self.sd_cache.valueIterator();
            while (it.next()) |v| self.allocator.free(v.*);
            self.sd_cache.clearRetainingCapacity();
        }
        self.sd_cache.put(self.allocator, cache_key, built) catch {
            self.allocator.free(built);
        };
        return dup;
    }
};

fn stripBom(raw: []const u8) []const u8 {
    if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) return raw[3..];
    return raw;
}

fn endsWithIgnoreCase(s: []const u8, suffix: []const u8) bool {
    if (s.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(s[s.len - suffix.len ..], suffix);
}

fn isValidTomlBareKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn stripTomlCommentAndTrim(line: []const u8) UidMapError![]const u8 {
    var in_double = false;
    var in_single = false;
    var escaped = false;
    var cut: usize = line.len;
    for (line, 0..) |c, i| {
        if (in_double) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_double = false;
            }
            continue;
        }
        if (in_single) {
            if (c == '\'') in_single = false;
            continue;
        }
        if (c == '"') {
            in_double = true;
        } else if (c == '\'') {
            in_single = true;
        } else if (c == '#') {
            cut = i;
            break;
        }
    }
    if (in_double or in_single) return UidMapError.InvalidToml;
    return std.mem.trim(u8, line[0..cut], " \t");
}

fn parseTomlString(allocator: std.mem.Allocator, raw: []const u8) UidMapError![]u8 {
    if (raw.len < 2) return UidMapError.InvalidToml;
    if (raw[0] == '\'' and raw[raw.len - 1] == '\'') {
        const inner = raw[1 .. raw.len - 1];
        for (inner) |c| {
            if (c == '\'' or (c < 0x20 and c != '\t')) return UidMapError.InvalidToml;
        }
        return allocator.dupe(u8, inner) catch return UidMapError.OutOfMemory;
    }
    if (raw[0] == '"' and raw[raw.len - 1] == '"') {
        const inner = raw[1 .. raw.len - 1];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            const c = inner[i];
            if (c < 0x20 and c != '\t') return UidMapError.InvalidToml;
            if (c == '"') return UidMapError.InvalidToml;
            if (c == '\\') {
                i += 1;
                if (i >= inner.len) return UidMapError.InvalidToml;
                const esc: u8 = switch (inner[i]) {
                    '"' => '"',
                    '\\' => '\\',
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => return UidMapError.InvalidToml,
                };
                out.append(allocator, esc) catch return UidMapError.OutOfMemory;
            } else {
                out.append(allocator, c) catch return UidMapError.OutOfMemory;
            }
        }
        return out.toOwnedSlice(allocator) catch return UidMapError.OutOfMemory;
    }
    return UidMapError.InvalidToml;
}

fn parseTomlUint32(raw: []const u8) UidMapError!u32 {
    if (raw.len == 0) return UidMapError.InvalidToml;
    var digits: [32]u8 = undefined;
    var n: usize = 0;
    for (raw, 0..) |c, i| {
        if (c == '_') {
            if (i == 0 or i + 1 >= raw.len) return UidMapError.InvalidToml;
            if (raw[i - 1] < '0' or raw[i - 1] > '9' or raw[i + 1] < '0' or raw[i + 1] > '9') return UidMapError.InvalidToml;
            continue;
        }
        if (c < '0' or c > '9') return UidMapError.InvalidToml;
        if (n >= digits.len) return UidMapError.InvalidToml;
        digits[n] = c;
        n += 1;
    }
    if (n == 0) return UidMapError.InvalidToml;
    if (n > 1 and digits[0] == '0') return UidMapError.InvalidToml;
    return std.fmt.parseInt(u32, digits[0..n], 10) catch return UidMapError.InvalidToml;
}

test "WindowsSid strict validation and binary round-trip" {
    const alloc = std.testing.allocator;
    const valid = [_][]const u8{
        "S-1-1-0",
        "S-1-5-18",
        "S-1-5-32-544",
        "S-1-5-21-3623811015-3361044348-30300820-1013",
        "S-1-0x100000000-42",
        "S-1-5-1-2-3-4-5-6-7-8-9-10-11-12-13-14-15",
    };
    for (valid) |s| {
        var sid = try WindowsSid.parse(alloc, s);
        defer sid.deinit(alloc);
        var dec = try WindowsSid.decodeBinary(alloc, sid.binary);
        defer dec.sid.deinit(alloc);
        try std.testing.expectEqual(sid.binary.len, dec.read);
        try std.testing.expectEqualStrings(sid.canonical, dec.sid.canonical);
    }

    const invalid = [_][]const u8{
        "",
        " S-1-5-18",
        "s-1-5-18",
        "S-2-5-18",
        "S-1-5",
        "S-1-05-18",
        "S-1-5-018",
        "S-1-5-4294967296",
        "S-1-5-1-2-3-4-5-6-7-8-9-10-11-12-13-14-15-16",
    };
    for (invalid) |s| {
        try std.testing.expectError(UidMapError.InvalidSid, WindowsSid.parse(alloc, s));
    }
}

test "UidMap JSON and TOML parity, CLI overrides, SD synthesis, and fail-closed checks" {
    const alloc = std.testing.allocator;
    const json_raw =
        \\{
        \\  "version": 1,
        \\  "default_uid": 65534,
        \\  "default_gid": 65534,
        \\  "users": [
        \\    { "sid": "S-1-5-21-100-200-300-1001", "uid": 1000, "gid": 1000 },
        \\    { "sid": "S-1-5-18", "uid": 0 }
        \\  ],
        \\  "groups": [
        \\    { "sid": "S-1-5-32-544", "gid": 0 },
        \\    { "sid": "S-1-5-21-100-200-300-513", "gid": 1000 }
        \\  ]
        \\}
    ;
    const toml_raw =
        \\# v1 map
        \\version = 1
        \\default_uid = 65534
        \\default_gid = 65534
        \\
        \\[[users]]
        \\sid = "S-1-5-21-100-200-300-1001"
        \\uid = 1000
        \\gid = 1000
        \\
        \\[[users]]
        \\sid = 'S-1-5-18'
        \\uid = 0
        \\
        \\[[groups]]
        \\sid = "S-1-5-32-544"
        \\gid = 0
        \\
        \\[[groups]]
        \\sid = "S-1-5-21-100-200-300-513"
        \\gid = 1000
    ;

    var m_json = try UidMap.parseJsonAndBuild(alloc, json_raw, null, null);
    defer {
        m_json.deinit();
        alloc.destroy(m_json);
    }
    var m_toml = try UidMap.parseTomlAndBuild(alloc, toml_raw, null, null);
    defer {
        m_toml.deinit();
        alloc.destroy(m_toml);
    }

    var alice = try WindowsSid.parse(alloc, "S-1-5-21-100-200-300-1001");
    defer alice.deinit(alloc);
    var admins = try WindowsSid.parse(alloc, "S-1-5-32-544");
    defer admins.deinit(alloc);
    var unknown = try WindowsSid.parse(alloc, "S-1-5-21-999-999-999-2000");
    defer unknown.deinit(alloc);

    for ([_]*UidMap{ m_json, m_toml }) |m| {
        try std.testing.expectEqual(@as(usize, 2), m.userCount());
        try std.testing.expectEqual(@as(usize, 2), m.groupCount());
        const r1 = m.resolveForCreate(&alice, &admins);
        try std.testing.expectEqual(@as(u32, 1000), r1.uid);
        try std.testing.expectEqual(@as(u32, 0), r1.gid);

        const r2 = m.resolveForCreate(&alice, &unknown);
        try std.testing.expectEqual(@as(u32, 1000), r2.uid);
        try std.testing.expectEqual(@as(u32, 1000), r2.gid);

        const r3 = m.resolveForCreate(&unknown, &unknown);
        try std.testing.expectEqual(@as(u32, 65534), r3.uid);
        try std.testing.expectEqual(@as(u32, 65534), r3.gid);

        const sd = (try m.synthesizeSdCopyForInode(alloc, 1000, 1000)).?;
        defer alloc.free(sd);
        var parties = try extractSdParties(alloc, sd);
        defer parties.deinit(alloc);
        try std.testing.expectEqualStrings("S-1-5-21-100-200-300-1001", parties.owner.?.canonical);
        try std.testing.expectEqualStrings("S-1-5-21-100-200-300-513", parties.group.?.canonical);
    }

    var m_over = try UidMap.parseTomlAndBuild(alloc, toml_raw, 2000, 2001);
    defer {
        m_over.deinit();
        alloc.destroy(m_over);
    }
    const r_over = m_over.resolveForCreate(&unknown, &unknown);
    try std.testing.expectEqual(@as(u32, 2000), r_over.uid);
    try std.testing.expectEqual(@as(u32, 2001), r_over.gid);

    try std.testing.expectError(UidMapError.InvalidJson, UidMap.parseJsonAndBuild(alloc, "{\"version\":1,\"bad\":true}", null, null));
    try std.testing.expectError(UidMapError.UnsupportedVersion, UidMap.parseJsonAndBuild(alloc, "{\"version\":2}", null, null));
    try std.testing.expectError(UidMapError.DuplicateUid, UidMap.parseJsonAndBuild(alloc, "{\"version\":1,\"users\":[{\"sid\":\"S-1-5-18\",\"uid\":1},{\"sid\":\"S-1-5-19\",\"uid\":1}]}", null, null));
    try std.testing.expectError(UidMapError.InvalidToml, UidMap.parseTomlAndBuild(alloc, "version = 1\n[users]\nsid = \"S-1-5-18\"\nuid = 0\n", null, null));
    try std.testing.expectError(UidMapError.InvalidToml, UidMap.parseTomlAndBuild(alloc, "version = 1\n[[users]]\nsid = \"S-1-5-18\"\nuid = -1\n", null, null));
}
