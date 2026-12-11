const std = @import("std");
const builtin = @import("builtin");
const btrfs = @import("btrfs/btrfs.zig");
const defender = @import("defender.zig");
const winfsp_lu = @import("winfsp/live_upgrade.zig");

pub const manifest_version: i32 = 1;
pub const default_service_name = "btrfs-win";
pub const winfsp_services_subkey_32 = "SOFTWARE\\WinFsp\\Services";
pub const winfsp_services_full_reg_path = "HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\WinFsp\\Services";
pub const winfsp_launcher_service_name = "WinFsp.Launcher";

pub const LauncherError = error{
    InvalidManifestJson,
    UnsupportedVersion,
    EmptyMounts,
    MissingRequiredField,
    InvalidIdentifier,
    DuplicateProfileName,
    InvalidPath,
    PathTraversal,
    InvalidMountPoint,
    InvalidUncPrefix,
    InvalidOptionValue,
    ConflictingOptions,
    ProfileNotFound,
    InvalidSpec,
    ConfirmationRequired,
    AdminRequired,
    UnsupportedPlatform,
    RegistryError,
    ExecutableNotFound,
    OutOfMemory,
};

pub const RawMountSpec = struct {
    name: []const u8 = "",
    devices: []const u8 = "",
    scanDir: []const u8 = "",
    part: i64 = 0,
    subvol: []const u8 = "",
    mountPoint: []const u8 = "",
    unc: []const u8 = "",
    readOnly: bool = false,
    degraded: bool = false,
    compress: []const u8 = "",
    profile: []const u8 = "",
    postSbSync: []const u8 = "",
    adsLayout: []const u8 = "",
    vhdxLog: bool = false,
    streams: ?bool = null,
    acl: bool = false,
    uid: ?i64 = null,
    gid: ?i64 = null,
    uidMap: []const u8 = "",
    caseSensitive: bool = false,
    hideDotFiles: bool = false,
    volname: []const u8 = "",
    sync: bool = false,
    discard: bool = false,
    metricsFile: []const u8 = "",
    eventLog: []const u8 = "",
    controlPipe: []const u8 = "",
    readyFile: []const u8 = "",
    stopFile: []const u8 = "",
};

pub const RawManifest = struct {
    version: i32 = 0,
    mounts: []const RawMountSpec = &.{},
};

pub const NormalizedMount = struct {
    name: []u8,
    devices: []u8,
    scan_dir: []u8,
    part: u32,
    subvol: []u8,
    mount_point: []u8,
    unc: []u8,
    read_only: bool,
    degraded: bool,
    compress_name: []const u8,
    compress_algo: u8,
    profile_name: []const u8,
    post_sb_sync_name: []const u8,
    ads_layout: btrfs.AdsLayout,
    vhdx_log: bool,
    streams: bool,
    acl: bool,
    uid: ?u32,
    gid: ?u32,
    uid_map: []u8,
    case_sensitive: bool,
    hide_dot_files: bool,
    volname: []u8,
    sync: bool,
    discard: bool,
    metrics_file: []u8,
    event_log: []u8,
    control_pipe: []u8,
    ready_file: []u8,
    stop_file: []u8,

    pub fn deinit(self: *NormalizedMount, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.devices);
        allocator.free(self.scan_dir);
        allocator.free(self.subvol);
        allocator.free(self.mount_point);
        allocator.free(self.unc);
        allocator.free(self.volname);
        allocator.free(self.metrics_file);
        allocator.free(self.event_log);
        allocator.free(self.control_pipe);
        allocator.free(self.ready_file);
        allocator.free(self.stop_file);
        allocator.free(self.uid_map);
    }
};

pub const NormalizedManifest = struct {
    version: i32,
    mounts: []NormalizedMount,

    pub fn deinit(self: *NormalizedManifest, allocator: std.mem.Allocator) void {
        for (self.mounts) |*m| m.deinit(allocator);
        allocator.free(self.mounts);
    }
};

pub const ResolvedRunSpec = struct {
    mount_index: usize,
    effective_mount: []u8,
    effective_unc: []u8,

    pub fn deinit(self: *ResolvedRunSpec, allocator: std.mem.Allocator) void {
        allocator.free(self.effective_mount);
        allocator.free(self.effective_unc);
    }

    pub fn toMountConfig(self: *const ResolvedRunSpec, manifest: *const NormalizedManifest) winfsp_lu.LiveUpgradeMountConfig {
        const m = &manifest.mounts[self.mount_index];
        return .{
            .deviceSpec = m.devices,
            .scanDir = if (m.scan_dir.len > 0) m.scan_dir else null,
            .part = m.part,
            .mountPoint = self.effective_mount,
            .volumeName = m.volname,
            .uncPrefix = self.effective_unc,
            .subvol = m.subvol,
            .readOnly = m.read_only,
            .degraded = m.degraded,
            .syncMode = m.sync,
            .discard = m.discard,
            .vhdxLog = m.vhdx_log,
            .hideDotFiles = m.hide_dot_files,
            .caseSensitive = m.case_sensitive,
            .enableStreams = m.streams,
            .adsLayout = m.ads_layout.name(),
            .enableAcl = m.acl,
            .defaultUid = m.uid,
            .defaultGid = m.gid,
            .uidMapPath = m.uid_map,
            .compression = m.compress_algo,
            .controlPipe = m.control_pipe,
            .readyFile = m.ready_file,
            .stopFile = m.stop_file,
            .metricsFile = m.metrics_file,
            .metricsIntervalSec = 5,
            .profile = m.profile_name,
            .postSbSync = m.post_sb_sync_name,
            .eventLog = m.event_log,
        };
    }
};

pub fn hasControlChars(s: []const u8) bool {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) return true;
    }
    return false;
}

fn hasParentTraversal(p: []const u8) bool {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= p.len) : (i += 1) {
        if (i == p.len or p[i] == '\\' or p[i] == '/') {
            if (std.mem.eql(u8, p[start..i], "..")) return true;
            start = i + 1;
        }
    }
    return false;
}

pub fn validateIdentifier(val: []const u8) LauncherError!void {
    if (val.len == 0 or val.len > 64) return LauncherError.InvalidIdentifier;
    if (std.mem.eql(u8, val, ".") or std.mem.eql(u8, val, "..")) return LauncherError.InvalidIdentifier;
    for (val) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-';
        if (!ok) return LauncherError.InvalidIdentifier;
    }
}

pub fn validateServiceName(name: []const u8) LauncherError!void {
    try validateIdentifier(std.mem.trim(u8, name, " \t\r\n"));
}

fn validateSafePath(p: []const u8) LauncherError!void {
    if (hasControlChars(p)) return LauncherError.InvalidPath;
    if (hasParentTraversal(p)) return LauncherError.PathTraversal;
}

fn validateDeviceSpec(spec: []const u8) LauncherError!void {
    if (hasControlChars(spec)) return LauncherError.InvalidPath;
    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t\r\n");
        if (t.len == 0) return LauncherError.InvalidPath;
        if (hasParentTraversal(t)) return LauncherError.PathTraversal;
    }
}

fn validateControlPipeName(name: []const u8) LauncherError!void {
    if (hasControlChars(name) or name.len > 128) return LauncherError.InvalidOptionValue;
    for (name) |ch| {
        switch (ch) {
            '\\', '/', ':', '*', '?', '"', '<', '>', '|', ' ' => return LauncherError.InvalidOptionValue,
            else => {},
        }
    }
}

pub fn normalizeAndValidateMountPoint(allocator: std.mem.Allocator, raw: []const u8) LauncherError![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, "") catch return LauncherError.OutOfMemory;
    if (hasControlChars(trimmed)) return LauncherError.InvalidMountPoint;
    if (hasParentTraversal(trimmed)) return LauncherError.PathTraversal;
    for (trimmed) |ch| {
        switch (ch) {
            '*', '?', '"', '<', '>', '|' => return LauncherError.InvalidMountPoint,
            else => {},
        }
    }
    var buf = allocator.dupe(u8, trimmed) catch return LauncherError.OutOfMemory;
    errdefer allocator.free(buf);
    for (buf) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    if (buf.len >= 2 and std.ascii.isAlphabetic(buf[0]) and buf[1] == ':') {
        buf[0] = std.ascii.toUpper(buf[0]);
        if (buf.len == 2 or (buf.len == 3 and buf[2] == '\\')) {
            const out = allocator.dupe(u8, buf[0..2]) catch return LauncherError.OutOfMemory;
            allocator.free(buf);
            return out;
        }
        if (buf[2] != '\\') return LauncherError.InvalidMountPoint;
        var end = buf.len;
        while (end > 2 and buf[end - 1] == '\\') end -= 1;
        if (end <= 2) return LauncherError.InvalidMountPoint;
        const out = allocator.dupe(u8, buf[0..end]) catch return LauncherError.OutOfMemory;
        allocator.free(buf);
        return out;
    }
    return LauncherError.InvalidMountPoint;
}

pub fn normalizeUncPrefix(allocator: std.mem.Allocator, raw: []const u8) LauncherError![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, "") catch return LauncherError.OutOfMemory;
    if (hasControlChars(trimmed)) return LauncherError.InvalidUncPrefix;

    const tmp = allocator.dupe(u8, trimmed) catch return LauncherError.OutOfMemory;
    defer allocator.free(tmp);
    for (tmp) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    var s: []const u8 = tmp;
    while (s.len > 0 and s[0] == '\\') s = s[1..];
    while (s.len > 0 and s[s.len - 1] == '\\') s = s[0 .. s.len - 1];

    var seg_count: usize = 0;
    var seg0: []const u8 = "";
    var seg1: []const u8 = "";
    var it = std.mem.splitScalar(u8, s, '\\');
    while (it.next()) |seg| {
        if (seg.len == 0) return LauncherError.InvalidUncPrefix;
        if (seg_count == 0) seg0 = seg else if (seg_count == 1) seg1 = seg;
        seg_count += 1;
    }
    if (seg_count != 2 or seg0.len == 0 or seg1.len == 0) return LauncherError.InvalidUncPrefix;

    const norm = std.fmt.allocPrint(allocator, "\\{s}\\{s}", .{ seg0, seg1 }) catch return LauncherError.OutOfMemory;
    if (norm.len > 191) {
        allocator.free(norm);
        return LauncherError.InvalidUncPrefix;
    }
    return norm;
}

fn parseCompression(raw: []const u8) LauncherError!u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "none")) return btrfs.constants.compress_none;
    if (std.ascii.eqlIgnoreCase(t, "zlib")) return btrfs.constants.compress_zlib;
    if (std.ascii.eqlIgnoreCase(t, "lzo")) return btrfs.constants.compress_lzo;
    if (std.ascii.eqlIgnoreCase(t, "zstd")) return btrfs.constants.compress_zstd;
    return LauncherError.InvalidOptionValue;
}

pub fn parseAndValidateManifest(allocator: std.mem.Allocator, raw_in: []const u8) LauncherError!NormalizedManifest {
    var raw = raw_in;
    if (raw.len >= 3 and raw[0] == 0xEF and raw[1] == 0xBB and raw[2] == 0xBF) {
        raw = raw[3..];
    }
    const parsed = std.json.parseFromSlice(RawManifest, allocator, raw, .{
        .ignore_unknown_fields = false,
        .allocate = .alloc_always,
    }) catch return LauncherError.InvalidManifestJson;
    defer parsed.deinit();

    const m = parsed.value;
    if (m.version != manifest_version) return LauncherError.UnsupportedVersion;
    if (m.mounts.len == 0) return LauncherError.EmptyMounts;

    var out: std.ArrayList(NormalizedMount) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(allocator);
        out.deinit(allocator);
    }

    for (m.mounts) |raw_mt| {
        const name = std.mem.trim(u8, raw_mt.name, " \t\r\n");
        try validateIdentifier(name);
        for (out.items) |prev| {
            if (std.ascii.eqlIgnoreCase(prev.name, name)) return LauncherError.DuplicateProfileName;
        }

        const devices = std.mem.trim(u8, raw_mt.devices, " \t\r\n");
        if (devices.len == 0) return LauncherError.MissingRequiredField;
        try validateDeviceSpec(devices);

        const scan_dir = std.mem.trim(u8, raw_mt.scanDir, " \t\r\n");
        if (scan_dir.len > 0) try validateSafePath(scan_dir);

        if (raw_mt.part < 0 or raw_mt.part > std.math.maxInt(u32)) return LauncherError.InvalidOptionValue;

        const subvol = std.mem.trim(u8, raw_mt.subvol, " \t\r\n");
        if (subvol.len > 0) try validateSafePath(subvol);

        const mp = try normalizeAndValidateMountPoint(allocator, raw_mt.mountPoint);
        errdefer allocator.free(mp);

        const unc = try normalizeUncPrefix(allocator, raw_mt.unc);
        errdefer allocator.free(unc);

        const comp_algo = try parseCompression(raw_mt.compress);
        const comp_name = btrfs.compress.compressAlgoName(comp_algo);

        const prof_val = btrfs.metrics.TuningProfile.parse(raw_mt.profile) catch return LauncherError.InvalidOptionValue;
        const pss_raw = std.mem.trim(u8, raw_mt.postSbSync, " \t\r\n");
        const pss_val = if (pss_raw.len == 0)
            btrfs.metrics.PostSbSyncMode.always
        else
            btrfs.metrics.PostSbSyncMode.parse(pss_raw) catch return LauncherError.InvalidOptionValue;
        const ads_layout = btrfs.AdsLayout.parse(raw_mt.adsLayout) catch return LauncherError.InvalidOptionValue;

        // Fail-closed parameter conflict checks.
        if (raw_mt.degraded and !raw_mt.readOnly) return LauncherError.ConflictingOptions;
        if (raw_mt.readOnly and comp_algo != btrfs.constants.compress_none) return LauncherError.ConflictingOptions;
        if (raw_mt.readOnly and raw_mt.vhdxLog) return LauncherError.ConflictingOptions;
        if (raw_mt.readOnly and raw_mt.discard) return LauncherError.ConflictingOptions;
        if (raw_mt.readOnly and raw_mt.sync) return LauncherError.ConflictingOptions;

        const volname = std.mem.trim(u8, raw_mt.volname, " \t\r\n");
        if (hasControlChars(volname) or volname.len > 32) return LauncherError.InvalidOptionValue;

        const metrics_file = std.mem.trim(u8, raw_mt.metricsFile, " \t\r\n");
        if (metrics_file.len > 0) try validateSafePath(metrics_file);
        const event_log = std.mem.trim(u8, raw_mt.eventLog, " \t\r\n");
        if (event_log.len > 0) try validateSafePath(event_log);
        const ready_file = std.mem.trim(u8, raw_mt.readyFile, " \t\r\n");
        if (ready_file.len > 0) try validateSafePath(ready_file);
        const stop_file = std.mem.trim(u8, raw_mt.stopFile, " \t\r\n");
        if (stop_file.len > 0) try validateSafePath(stop_file);

        const control_pipe = std.mem.trim(u8, raw_mt.controlPipe, " \t\r\n");
        if (control_pipe.len > 0) try validateControlPipeName(control_pipe);

        var parsed_uid: ?u32 = null;
        if (raw_mt.uid) |u| {
            if (u < 0 or u > std.math.maxInt(u32)) return LauncherError.InvalidOptionValue;
            parsed_uid = @intCast(u);
        }
        var parsed_gid: ?u32 = null;
        if (raw_mt.gid) |g| {
            if (g < 0 or g > std.math.maxInt(u32)) return LauncherError.InvalidOptionValue;
            parsed_gid = @intCast(g);
        }
        const uid_map_str = std.mem.trim(u8, raw_mt.uidMap, " \t\r\n");
        if (uid_map_str.len > 0) {
            try validateSafePath(uid_map_str);
            const has_json = uid_map_str.len >= 5 and std.ascii.eqlIgnoreCase(uid_map_str[uid_map_str.len - 5 ..], ".json");
            const has_toml = uid_map_str.len >= 5 and std.ascii.eqlIgnoreCase(uid_map_str[uid_map_str.len - 5 ..], ".toml");
            if (!has_json and !has_toml) return LauncherError.InvalidOptionValue;
        }

        var item: NormalizedMount = .{
            .name = allocator.dupe(u8, name) catch return LauncherError.OutOfMemory,
            .devices = allocator.dupe(u8, devices) catch return LauncherError.OutOfMemory,
            .scan_dir = allocator.dupe(u8, scan_dir) catch return LauncherError.OutOfMemory,
            .part = @intCast(raw_mt.part),
            .subvol = allocator.dupe(u8, subvol) catch return LauncherError.OutOfMemory,
            .mount_point = mp,
            .unc = unc,
            .read_only = raw_mt.readOnly,
            .degraded = raw_mt.degraded,
            .compress_name = comp_name,
            .compress_algo = comp_algo,
            .profile_name = prof_val.name(),
            .post_sb_sync_name = pss_val.name(),
            .ads_layout = ads_layout,
            .vhdx_log = raw_mt.vhdxLog,
            .streams = raw_mt.streams orelse true,
            .acl = raw_mt.acl,
            .uid = parsed_uid,
            .gid = parsed_gid,
            .uid_map = allocator.dupe(u8, uid_map_str) catch return LauncherError.OutOfMemory,
            .case_sensitive = raw_mt.caseSensitive,
            .hide_dot_files = raw_mt.hideDotFiles,
            .volname = allocator.dupe(u8, volname) catch return LauncherError.OutOfMemory,
            .sync = raw_mt.sync,
            .discard = raw_mt.discard,
            .metrics_file = allocator.dupe(u8, metrics_file) catch return LauncherError.OutOfMemory,
            .event_log = allocator.dupe(u8, event_log) catch return LauncherError.OutOfMemory,
            .control_pipe = allocator.dupe(u8, control_pipe) catch return LauncherError.OutOfMemory,
            .ready_file = allocator.dupe(u8, ready_file) catch return LauncherError.OutOfMemory,
            .stop_file = allocator.dupe(u8, stop_file) catch return LauncherError.OutOfMemory,
        };
        errdefer item.deinit(allocator);
        out.append(allocator, item) catch return LauncherError.OutOfMemory;
    }

    return .{
        .version = m.version,
        .mounts = out.toOwnedSlice(allocator) catch return LauncherError.OutOfMemory,
    };
}

pub fn resolveProfileSpec(
    allocator: std.mem.Allocator,
    manifest: *const NormalizedManifest,
    raw_spec: []const u8,
    raw_mount_point: []const u8,
) LauncherError!ResolvedRunSpec {
    const spec = std.mem.trim(u8, raw_spec, " \t\r\n");
    if (spec.len == 0 or hasControlChars(spec)) return LauncherError.InvalidSpec;

    const tmp = allocator.dupe(u8, spec) catch return LauncherError.OutOfMemory;
    defer allocator.free(tmp);
    for (tmp) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }

    var profile_name: []const u8 = "";
    var inferred_unc: ?[]u8 = null;
    defer if (inferred_unc) |iu| allocator.free(iu);

    if (tmp[0] == '\\') {
        var s: []const u8 = tmp;
        while (s.len > 0 and s[0] == '\\') s = s[1..];
        while (s.len > 0 and s[s.len - 1] == '\\') s = s[0 .. s.len - 1];
        var segs: [3][]const u8 = undefined;
        var cnt: usize = 0;
        var it = std.mem.splitScalar(u8, s, '\\');
        while (it.next()) |seg| {
            if (seg.len == 0 or cnt >= 2) return LauncherError.InvalidSpec;
            segs[cnt] = seg;
            cnt += 1;
        }
        if (cnt != 2) return LauncherError.InvalidSpec;
        try validateIdentifier(segs[0]);
        try validateIdentifier(segs[1]);
        const joined = std.fmt.allocPrint(allocator, "\\{s}\\{s}", .{ segs[0], segs[1] }) catch return LauncherError.OutOfMemory;
        defer allocator.free(joined);
        inferred_unc = try normalizeUncPrefix(allocator, joined);
        profile_name = segs[1];
    } else {
        if (std.mem.indexOfScalar(u8, tmp, '\\') != null) return LauncherError.InvalidSpec;
        try validateIdentifier(tmp);
        profile_name = tmp;
    }

    var matched_idx: ?usize = null;
    for (manifest.mounts, 0..) |mt, idx| {
        if (std.ascii.eqlIgnoreCase(mt.name, profile_name)) {
            matched_idx = idx;
            break;
        }
    }
    const idx = matched_idx orelse return LauncherError.ProfileNotFound;
    const mt = &manifest.mounts[idx];

    const eff_mp = if (std.mem.trim(u8, raw_mount_point, " \t\r\n").len > 0)
        try normalizeAndValidateMountPoint(allocator, raw_mount_point)
    else
        allocator.dupe(u8, mt.mount_point) catch return LauncherError.OutOfMemory;
    errdefer allocator.free(eff_mp);

    const eff_unc = if (mt.unc.len == 0 and inferred_unc != null)
        allocator.dupe(u8, inferred_unc.?) catch return LauncherError.OutOfMemory
    else
        allocator.dupe(u8, mt.unc) catch return LauncherError.OutOfMemory;

    return .{
        .mount_index = idx,
        .effective_mount = eff_mp,
        .effective_unc = eff_unc,
    };
}

// --- WinFsp.Launcher Registry & .reg Export ---

pub const ServiceRegConfig = struct {
    service_name: []u8,
    executable: []u8,
    config_path: []u8,
    command_line: []u8,
    work_directory: []u8,
    security: []u8,
    job_control: u32 = 1,

    pub fn deinit(self: *ServiceRegConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.service_name);
        allocator.free(self.executable);
        allocator.free(self.config_path);
        allocator.free(self.command_line);
        allocator.free(self.work_directory);
        allocator.free(self.security);
    }
};

pub const ServiceRecord = struct {
    registered: bool = false,
    key_path: []u8 = &.{},
    executable: []u8 = &.{},
    command_line: []u8 = &.{},
    work_directory: []u8 = &.{},
    security: []u8 = &.{},
    job_control: u32 = 0,
    has_job_control: bool = false,
    credentials: u32 = 0,

    pub fn deinit(self: *ServiceRecord, allocator: std.mem.Allocator) void {
        if (self.key_path.len > 0) allocator.free(self.key_path);
        if (self.executable.len > 0) allocator.free(self.executable);
        if (self.command_line.len > 0) allocator.free(self.command_line);
        if (self.work_directory.len > 0) allocator.free(self.work_directory);
        if (self.security.len > 0) allocator.free(self.security);
    }
};

pub const WinServiceStatus = struct {
    installed: bool = false,
    state: []const u8 = "unknown",
    start_type: []const u8 = "unknown",
};

pub const StatusReport = struct {
    service_name: []u8,
    is_admin: bool,
    launcher_service: WinServiceStatus,
    registry: ServiceRecord,

    pub fn deinit(self: *StatusReport, allocator: std.mem.Allocator) void {
        allocator.free(self.service_name);
        self.registry.deinit(allocator);
    }
};

pub fn buildCommandLineAlloc(allocator: std.mem.Allocator, abs_config_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "launcher run -config \"{s}\" %1 %2", .{abs_config_path});
}

pub fn escapeRegStringAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |ch| {
        if (ch == '\\') {
            try out.appendSlice(allocator, "\\\\");
        } else if (ch == '"') {
            try out.appendSlice(allocator, "\\\"");
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn exportRegTextAlloc(allocator: std.mem.Allocator, cfg: *const ServiceRegConfig) LauncherError![]u8 {
    try validateServiceName(cfg.service_name);
    if (cfg.executable.len == 0 or cfg.command_line.len == 0) return LauncherError.MissingRequiredField;
    if (hasControlChars(cfg.executable) or hasControlChars(cfg.command_line) or hasControlChars(cfg.work_directory) or hasControlChars(cfg.security)) {
        return LauncherError.InvalidOptionValue;
    }

    const esc_exe = escapeRegStringAlloc(allocator, cfg.executable) catch return LauncherError.OutOfMemory;
    defer allocator.free(esc_exe);
    const esc_cmd = escapeRegStringAlloc(allocator, cfg.command_line) catch return LauncherError.OutOfMemory;
    defer allocator.free(esc_cmd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    out.appendSlice(allocator, "Windows Registry Editor Version 5.00\r\n\r\n") catch return LauncherError.OutOfMemory;
    const hdr = std.fmt.allocPrint(allocator, "[{s}\\{s}]\r\n", .{ winfsp_services_full_reg_path, cfg.service_name }) catch return LauncherError.OutOfMemory;
    defer allocator.free(hdr);
    out.appendSlice(allocator, hdr) catch return LauncherError.OutOfMemory;

    const l1 = std.fmt.allocPrint(allocator, "\"Executable\"=\"{s}\"\r\n\"CommandLine\"=\"{s}\"\r\n\"JobControl\"=dword:{x:0>8}\r\n", .{
        esc_exe, esc_cmd, cfg.job_control,
    }) catch return LauncherError.OutOfMemory;
    defer allocator.free(l1);
    out.appendSlice(allocator, l1) catch return LauncherError.OutOfMemory;

    if (cfg.work_directory.len > 0) {
        const esc_wd = escapeRegStringAlloc(allocator, cfg.work_directory) catch return LauncherError.OutOfMemory;
        defer allocator.free(esc_wd);
        const l2 = std.fmt.allocPrint(allocator, "\"WorkDirectory\"=\"{s}\"\r\n", .{esc_wd}) catch return LauncherError.OutOfMemory;
        defer allocator.free(l2);
        out.appendSlice(allocator, l2) catch return LauncherError.OutOfMemory;
    }
    if (cfg.security.len > 0) {
        const esc_sec = escapeRegStringAlloc(allocator, cfg.security) catch return LauncherError.OutOfMemory;
        defer allocator.free(esc_sec);
        const l3 = std.fmt.allocPrint(allocator, "\"Security\"=\"{s}\"\r\n", .{esc_sec}) catch return LauncherError.OutOfMemory;
        defer allocator.free(l3);
        out.appendSlice(allocator, l3) catch return LauncherError.OutOfMemory;
    }
    return out.toOwnedSlice(allocator);
}

pub fn encodeUtf16LeWithBomAlloc(allocator: std.mem.Allocator, text_utf8: []const u8) ![]u8 {
    const u16s = try std.unicode.wtf8ToWtf16LeAlloc(allocator, text_utf8);
    defer allocator.free(u16s);
    const raw = std.mem.sliceAsBytes(u16s);
    const out = try allocator.alloc(u8, 2 + raw.len);
    out[0] = 0xFF;
    out[1] = 0xFE;
    @memcpy(out[2..], raw);
    return out;
}

pub fn writeRegFileAtomic(allocator: std.mem.Allocator, out_path: []const u8, cfg: *const ServiceRegConfig) ![]u8 {
    const text = try exportRegTextAlloc(allocator, cfg);
    errdefer allocator.free(text);
    const bytes = try encodeUtf16LeWithBomAlloc(allocator, text);
    defer allocator.free(bytes);
    try btrfs.metrics.writeFileAtomic(allocator, out_path, bytes);
    return text;
}

// --- Windows API helpers for absolute paths, SCM, and WOW64_32KEY Registry ---

const Win32 = struct {
    const HKEY = usize;
    const HANDLE = *anyopaque;
    const DWORD = u32;
    const BOOL = i32;
    const LSTATUS = i32;

    const HKEY_LOCAL_MACHINE: HKEY = 0x80000002;
    const KEY_QUERY_VALUE: DWORD = 0x0001;
    const KEY_SET_VALUE: DWORD = 0x0002;
    const KEY_WOW64_32KEY: DWORD = 0x0200;
    const REG_SZ: DWORD = 1;
    const REG_DWORD: DWORD = 4;
    const ERROR_SUCCESS: LSTATUS = 0;
    const ERROR_FILE_NOT_FOUND: LSTATUS = 2;
    const ERROR_SERVICE_DOES_NOT_EXIST: DWORD = 1060;
    const SC_MANAGER_CONNECT: DWORD = 0x0001;
    const SERVICE_QUERY_CONFIG: DWORD = 0x0001;
    const SERVICE_QUERY_STATUS: DWORD = 0x0004;

    const SERVICE_STATUS = extern struct {
        service_type: DWORD = 0,
        current_state: DWORD = 0,
        controls_accepted: DWORD = 0,
        win32_exit_code: DWORD = 0,
        service_specific_exit_code: DWORD = 0,
        check_point: DWORD = 0,
        wait_hint: DWORD = 0,
    };

    const QUERY_SERVICE_CONFIGW = extern struct {
        service_type: DWORD = 0,
        start_type: DWORD = 0,
        error_control: DWORD = 0,
        binary_path_name: ?[*:0]u16 = null,
        load_order_group: ?[*:0]u16 = null,
        tag_id: DWORD = 0,
        dependencies: ?[*:0]u16 = null,
        service_start_name: ?[*:0]u16 = null,
        display_name: ?[*:0]u16 = null,
    };

    extern "kernel32" fn GetModuleFileNameW(hModule: ?*anyopaque, lpFilename: [*]u16, nSize: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetFullPathNameW(lpFileName: [*:0]const u16, nBufferLength: DWORD, lpBuffer: ?[*]u16, lpFilePart: ?*?[*:0]u16) callconv(.winapi) DWORD;
    extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) DWORD;
    extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

    extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: DWORD, samDesired: DWORD, phkResult: *HKEY) callconv(.winapi) LSTATUS;
    extern "advapi32" fn RegCreateKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, reserved: DWORD, lpClass: ?[*:0]const u16, dwOptions: DWORD, samDesired: DWORD, lpSecurityAttributes: ?*anyopaque, phkResult: *HKEY, lpdwDisposition: ?*DWORD) callconv(.winapi) LSTATUS;
    extern "advapi32" fn RegQueryValueExW(hKey: HKEY, lpValueName: [*:0]const u16, lpReserved: ?*DWORD, lpType: ?*DWORD, lpData: ?[*]u8, lpcbData: ?*DWORD) callconv(.winapi) LSTATUS;
    extern "advapi32" fn RegSetValueExW(hKey: HKEY, lpValueName: [*:0]const u16, reserved: DWORD, dwType: DWORD, lpData: [*]const u8, cbData: DWORD) callconv(.winapi) LSTATUS;
    extern "advapi32" fn RegDeleteValueW(hKey: HKEY, lpValueName: [*:0]const u16) callconv(.winapi) LSTATUS;
    extern "advapi32" fn RegDeleteKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, samDesired: DWORD, reserved: DWORD) callconv(.winapi) LSTATUS;
    extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) LSTATUS;

    extern "advapi32" fn OpenSCManagerW(lpMachineName: ?[*:0]const u16, lpDatabaseName: ?[*:0]const u16, dwDesiredAccess: DWORD) callconv(.winapi) ?HANDLE;
    extern "advapi32" fn OpenServiceW(hSCManager: HANDLE, lpServiceName: [*:0]const u16, dwDesiredAccess: DWORD) callconv(.winapi) ?HANDLE;
    extern "advapi32" fn QueryServiceStatus(hService: HANDLE, lpServiceStatus: *SERVICE_STATUS) callconv(.winapi) BOOL;
    extern "advapi32" fn QueryServiceConfigW(hService: HANDLE, lpServiceConfig: ?[*]u8, cbBufSize: DWORD, pcbBytesNeeded: *DWORD) callconv(.winapi) BOOL;
    extern "advapi32" fn CloseServiceHandle(hSCObject: HANDLE) callconv(.winapi) BOOL;
};

pub fn resolveAbsolutePathAlloc(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    if (comptime builtin.os.tag != .windows) return allocator.dupe(u8, p);
    const w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, p);
    defer allocator.free(w);
    var buf: [4096]u16 = undefined;
    const n = Win32.GetFullPathNameW(w.ptr, buf.len, &buf, null);
    if (n == 0 or n >= buf.len) return allocator.dupe(u8, p);
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buf[0..n]);
}

pub fn currentExePathAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    var buf: [4096]u16 = undefined;
    const n = Win32.GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return error.ExecutableNotFound;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buf[0..n]);
}

pub fn fileExistsRegular(allocator: std.mem.Allocator, p: []const u8) bool {
    if (comptime builtin.os.tag != .windows) return false;
    const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, p) catch return false;
    defer allocator.free(w);
    const attrs = Win32.GetFileAttributesW(w.ptr);
    if (attrs == 0xFFFFFFFF) return false;
    return (attrs & 0x10) == 0;
}

pub fn prepareServiceRegConfig(
    allocator: std.mem.Allocator,
    service_name_in: []const u8,
    exe_in: []const u8,
    config_in: []const u8,
    workdir_in: []const u8,
    security_in: []const u8,
) !ServiceRegConfig {
    const svc = if (std.mem.trim(u8, service_name_in, " \t\r\n").len == 0)
        default_service_name
    else
        std.mem.trim(u8, service_name_in, " \t\r\n");
    try validateServiceName(svc);

    const abs_exe = if (std.mem.trim(u8, exe_in, " \t\r\n").len == 0)
        try currentExePathAlloc(allocator)
    else
        try resolveAbsolutePathAlloc(allocator, std.mem.trim(u8, exe_in, " \t\r\n"));
    errdefer allocator.free(abs_exe);
    if (hasControlChars(abs_exe)) return LauncherError.InvalidPath;

    const abs_cfg = if (std.mem.trim(u8, config_in, " \t\r\n").len == 0) blk: {
        const dir = std.fs.path.dirname(abs_exe) orelse ".";
        break :blk try std.fmt.allocPrint(allocator, "{s}\\btrfs-win-mounts.json", .{dir});
    } else try resolveAbsolutePathAlloc(allocator, std.mem.trim(u8, config_in, " \t\r\n"));
    errdefer allocator.free(abs_cfg);
    if (hasControlChars(abs_cfg) or std.mem.indexOfScalar(u8, abs_cfg, '"') != null) return LauncherError.InvalidPath;

    const abs_wd = if (std.mem.trim(u8, workdir_in, " \t\r\n").len > 0)
        try resolveAbsolutePathAlloc(allocator, std.mem.trim(u8, workdir_in, " \t\r\n"))
    else
        try allocator.dupe(u8, "");
    errdefer allocator.free(abs_wd);
    if (hasControlChars(abs_wd)) return LauncherError.InvalidPath;

    const sec = std.mem.trim(u8, security_in, " \t\r\n");
    if (hasControlChars(sec)) return LauncherError.InvalidOptionValue;

    const cmd_line = try buildCommandLineAlloc(allocator, abs_cfg);
    errdefer allocator.free(cmd_line);

    return .{
        .service_name = try allocator.dupe(u8, svc),
        .executable = abs_exe,
        .config_path = abs_cfg,
        .command_line = cmd_line,
        .work_directory = abs_wd,
        .security = try allocator.dupe(u8, sec),
        .job_control = 1,
    };
}

pub const Backend = struct {
    ctx: *anyopaque = undefined,
    isAdminFn: *const fn (*anyopaque) bool,
    querySvcFn: *const fn (*anyopaque) WinServiceStatus,
    readRegFn: *const fn (*anyopaque, std.mem.Allocator, []const u8) LauncherError!ServiceRecord,
    writeRegFn: *const fn (*anyopaque, std.mem.Allocator, *const ServiceRegConfig) LauncherError!void,
    deleteRegFn: *const fn (*anyopaque, std.mem.Allocator, []const u8) LauncherError!bool,
};

var g_win_dummy: u8 = 0;

pub fn defaultBackend() Backend {
    return .{
        .ctx = @ptrCast(&g_win_dummy),
        .isAdminFn = winIsAdmin,
        .querySvcFn = winQueryLauncherService,
        .readRegFn = winReadServiceRecord,
        .writeRegFn = winWriteServiceRecord,
        .deleteRegFn = winDeleteServiceRecord,
    };
}

fn winIsAdmin(_: *anyopaque) bool {
    return defender.isAdmin();
}

fn winQueryLauncherService(_: *anyopaque) WinServiceStatus {
    if (comptime builtin.os.tag != .windows) return .{ .installed = false, .state = "unsupported-os", .start_type = "none" };
    const scm = Win32.OpenSCManagerW(null, null, Win32.SC_MANAGER_CONNECT) orelse return .{ .installed = false, .state = "unknown", .start_type = "unknown" };
    defer _ = Win32.CloseServiceHandle(scm);

    const svc_w = std.unicode.utf8ToUtf16LeStringLiteral(winfsp_launcher_service_name);
    const svc = Win32.OpenServiceW(scm, svc_w, Win32.SERVICE_QUERY_STATUS | Win32.SERVICE_QUERY_CONFIG) orelse {
        if (Win32.GetLastError() == Win32.ERROR_SERVICE_DOES_NOT_EXIST) {
            return .{ .installed = false, .state = "not-installed", .start_type = "none" };
        }
        return .{ .installed = false, .state = "unknown", .start_type = "unknown" };
    };
    defer _ = Win32.CloseServiceHandle(svc);

    var st: Win32.SERVICE_STATUS = .{};
    const state_str: []const u8 = if (Win32.QueryServiceStatus(svc, &st) != 0) switch (st.current_state) {
        1 => "Stopped",
        2 => "StartPending",
        3 => "StopPending",
        4 => "Running",
        5 => "ContinuePending",
        6 => "PausePending",
        7 => "Paused",
        else => "Unknown",
    } else "unknown";

    var cfg_buf: [4096]u8 align(8) = undefined;
    var needed: u32 = 0;
    const start_str: []const u8 = if (Win32.QueryServiceConfigW(svc, &cfg_buf, cfg_buf.len, &needed) != 0) blk: {
        const cfg: *const Win32.QUERY_SERVICE_CONFIGW = @ptrCast(@alignCast(&cfg_buf));
        break :blk switch (cfg.start_type) {
            2 => "Automatic",
            3 => "Manual",
            4 => "Disabled",
            else => "Unknown",
        };
    } else "unknown";

    return .{ .installed = true, .state = state_str, .start_type = start_str };
}

fn regReadStringAlloc(allocator: std.mem.Allocator, hkey: Win32.HKEY, name_w: [*:0]const u16) ?[]u8 {
    var reg_type: u32 = 0;
    var size: u32 = 0;
    if (Win32.RegQueryValueExW(hkey, name_w, null, &reg_type, null, &size) != Win32.ERROR_SUCCESS) return null;
    if (reg_type != Win32.REG_SZ or size < 2) return null;
    const buf = allocator.alloc(u8, size) catch return null;
    defer allocator.free(buf);
    if (Win32.RegQueryValueExW(hkey, name_w, null, &reg_type, buf.ptr, &size) != Win32.ERROR_SUCCESS) return null;
    const u16_slice: []const u16 = @as([*]const u16, @ptrCast(@alignCast(buf.ptr)))[0 .. size / 2];
    var len = u16_slice.len;
    while (len > 0 and u16_slice[len - 1] == 0) len -= 1;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, u16_slice[0..len]) catch null;
}

fn regReadDword(hkey: Win32.HKEY, name_w: [*:0]const u16) ?u32 {
    var reg_type: u32 = 0;
    var val: u32 = 0;
    var size: u32 = @sizeOf(u32);
    if (Win32.RegQueryValueExW(hkey, name_w, null, &reg_type, std.mem.asBytes(&val).ptr, &size) != Win32.ERROR_SUCCESS) return null;
    if (reg_type != Win32.REG_DWORD or size != @sizeOf(u32)) return null;
    return val;
}

fn regSetString(allocator: std.mem.Allocator, hkey: Win32.HKEY, name_w: [*:0]const u16, value: []const u8) LauncherError!void {
    const val_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, value) catch return LauncherError.OutOfMemory;
    defer allocator.free(val_w);
    const byte_len: u32 = @intCast((val_w.len + 1) * 2);
    const rc = Win32.RegSetValueExW(hkey, name_w, 0, Win32.REG_SZ, @ptrCast(val_w.ptr), byte_len);
    if (rc != Win32.ERROR_SUCCESS) return LauncherError.RegistryError;
}

fn regSetDword(hkey: Win32.HKEY, name_w: [*:0]const u16, val: u32) LauncherError!void {
    var v = val;
    const rc = Win32.RegSetValueExW(hkey, name_w, 0, Win32.REG_DWORD, std.mem.asBytes(&v).ptr, @sizeOf(u32));
    if (rc != Win32.ERROR_SUCCESS) return LauncherError.RegistryError;
}

fn winReadServiceRecord(_: *anyopaque, allocator: std.mem.Allocator, service_name: []const u8) LauncherError!ServiceRecord {
    const key_path = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ winfsp_services_full_reg_path, service_name }) catch return LauncherError.OutOfMemory;
    var rec: ServiceRecord = .{ .key_path = key_path };
    errdefer rec.deinit(allocator);
    if (comptime builtin.os.tag != .windows) return rec;

    const sub_key = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ winfsp_services_subkey_32, service_name }) catch return LauncherError.OutOfMemory;
    defer allocator.free(sub_key);
    const sub_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, sub_key) catch return LauncherError.OutOfMemory;
    defer allocator.free(sub_w);

    var hkey: Win32.HKEY = 0;
    const rc = Win32.RegOpenKeyExW(Win32.HKEY_LOCAL_MACHINE, sub_w.ptr, 0, Win32.KEY_QUERY_VALUE | Win32.KEY_WOW64_32KEY, &hkey);
    if (rc == Win32.ERROR_FILE_NOT_FOUND) return rec;
    if (rc != Win32.ERROR_SUCCESS) return LauncherError.RegistryError;
    defer _ = Win32.RegCloseKey(hkey);

    rec.registered = true;
    if (regReadStringAlloc(allocator, hkey, std.unicode.utf8ToUtf16LeStringLiteral("Executable"))) |v| rec.executable = v;
    if (regReadStringAlloc(allocator, hkey, std.unicode.utf8ToUtf16LeStringLiteral("CommandLine"))) |v| rec.command_line = v;
    if (regReadStringAlloc(allocator, hkey, std.unicode.utf8ToUtf16LeStringLiteral("WorkDirectory"))) |v| rec.work_directory = v;
    if (regReadStringAlloc(allocator, hkey, std.unicode.utf8ToUtf16LeStringLiteral("Security"))) |v| rec.security = v;
    if (regReadDword(hkey, std.unicode.utf8ToUtf16LeStringLiteral("JobControl"))) |v| {
        rec.job_control = v;
        rec.has_job_control = true;
    }
    if (regReadDword(hkey, std.unicode.utf8ToUtf16LeStringLiteral("Credentials"))) |v| rec.credentials = v;
    return rec;
}

fn winWriteServiceRecord(_: *anyopaque, allocator: std.mem.Allocator, cfg: *const ServiceRegConfig) LauncherError!void {
    if (comptime builtin.os.tag != .windows) return LauncherError.UnsupportedPlatform;
    const sub_key = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ winfsp_services_subkey_32, cfg.service_name }) catch return LauncherError.OutOfMemory;
    defer allocator.free(sub_key);
    const sub_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, sub_key) catch return LauncherError.OutOfMemory;
    defer allocator.free(sub_w);

    var hkey: Win32.HKEY = 0;
    const rc = Win32.RegCreateKeyExW(Win32.HKEY_LOCAL_MACHINE, sub_w.ptr, 0, null, 0, Win32.KEY_SET_VALUE | Win32.KEY_WOW64_32KEY, null, &hkey, null);
    if (rc != Win32.ERROR_SUCCESS) return LauncherError.RegistryError;
    defer _ = Win32.RegCloseKey(hkey);

    try regSetString(allocator, hkey, std.unicode.utf8ToUtf16LeStringLiteral("Executable"), cfg.executable);
    try regSetString(allocator, hkey, std.unicode.utf8ToUtf16LeStringLiteral("CommandLine"), cfg.command_line);
    try regSetDword(hkey, std.unicode.utf8ToUtf16LeStringLiteral("JobControl"), cfg.job_control);

    const wd_w = std.unicode.utf8ToUtf16LeStringLiteral("WorkDirectory");
    if (cfg.work_directory.len > 0) try regSetString(allocator, hkey, wd_w, cfg.work_directory) else _ = Win32.RegDeleteValueW(hkey, wd_w);

    const sec_w = std.unicode.utf8ToUtf16LeStringLiteral("Security");
    if (cfg.security.len > 0) try regSetString(allocator, hkey, sec_w, cfg.security) else _ = Win32.RegDeleteValueW(hkey, sec_w);
}

fn winDeleteServiceRecord(_: *anyopaque, allocator: std.mem.Allocator, service_name: []const u8) LauncherError!bool {
    if (comptime builtin.os.tag != .windows) return LauncherError.UnsupportedPlatform;
    const sub_key = std.fmt.allocPrint(allocator, "{s}\\{s}", .{ winfsp_services_subkey_32, service_name }) catch return LauncherError.OutOfMemory;
    defer allocator.free(sub_key);
    const sub_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, sub_key) catch return LauncherError.OutOfMemory;
    defer allocator.free(sub_w);

    const rc = Win32.RegDeleteKeyExW(Win32.HKEY_LOCAL_MACHINE, sub_w.ptr, Win32.KEY_WOW64_32KEY, 0);
    if (rc == Win32.ERROR_FILE_NOT_FOUND) return false;
    if (rc != Win32.ERROR_SUCCESS) return LauncherError.RegistryError;
    return true;
}

pub fn queryStatus(backend: Backend, allocator: std.mem.Allocator, service_name_in: []const u8) LauncherError!StatusReport {
    const svc = if (std.mem.trim(u8, service_name_in, " \t\r\n").len == 0) default_service_name else std.mem.trim(u8, service_name_in, " \t\r\n");
    try validateServiceName(svc);
    const rec = try backend.readRegFn(backend.ctx, allocator, svc);
    return .{
        .service_name = allocator.dupe(u8, svc) catch return LauncherError.OutOfMemory,
        .is_admin = backend.isAdminFn(backend.ctx),
        .launcher_service = backend.querySvcFn(backend.ctx),
        .registry = rec,
    };
}

pub fn registerService(backend: Backend, allocator: std.mem.Allocator, cfg: *const ServiceRegConfig, confirmed: bool) LauncherError!void {
    try validateServiceName(cfg.service_name);
    if (cfg.executable.len == 0 or cfg.command_line.len == 0) return LauncherError.MissingRequiredField;
    if (!confirmed) return LauncherError.ConfirmationRequired;
    if (!backend.isAdminFn(backend.ctx)) return LauncherError.AdminRequired;
    try backend.writeRegFn(backend.ctx, allocator, cfg);
}

pub fn unregisterService(backend: Backend, allocator: std.mem.Allocator, service_name_in: []const u8, confirmed: bool) LauncherError!bool {
    const svc = if (std.mem.trim(u8, service_name_in, " \t\r\n").len == 0) default_service_name else std.mem.trim(u8, service_name_in, " \t\r\n");
    try validateServiceName(svc);
    if (!confirmed) return LauncherError.ConfirmationRequired;
    if (!backend.isAdminFn(backend.ctx)) return LauncherError.AdminRequired;
    return backend.deleteRegFn(backend.ctx, allocator, svc);
}

test "Launcher manifest validation, profile spec resolution, .reg export, and guardrails" {
    const alloc = std.testing.allocator;
    const valid_json =
        \\{
        \\  "version": 1,
        \\  "mounts": [
        \\    {
        \\      "name": "data-vol",
        \\      "devices": "D:\\images\\data.vhdx",
        \\      "subvol": "@data",
        \\      "mountPoint": "m:\\",
        \\      "compress": "zstd",
        \\      "profile": "ssd",
        \\      "postSbSync": "on-flush",
        \\      "adsLayout": "winbtrfs",
        \\      "vhdxLog": true,
        \\      "acl": true,
        \\      "caseSensitive": true,
        \\      "metricsFile": "C:\\logs\\metrics.json",
        \\      "eventLog": "C:\\logs\\events.jsonl",
        \\      "controlPipe": "btrfs-win-data"
        \\    },
        \\    {
        \\      "name": "ro-degraded",
        \\      "devices": "D:\\images\\d1.img,D:\\images\\d2.img",
        \\      "scanDir": "D:\\images",
        \\      "unc": "\\\\btrfs-win\\ro-degraded",
        \\      "readOnly": true,
        \\      "degraded": true,
        \\      "streams": false
        \\    }
        \\  ]
        \\}
    ;

    var m = try parseAndValidateManifest(alloc, valid_json);
    defer m.deinit(alloc);
    try std.testing.expectEqual(@as(i32, 1), m.version);
    try std.testing.expectEqual(@as(usize, 2), m.mounts.len);
    try std.testing.expectEqualStrings("M:", m.mounts[0].mount_point);
    try std.testing.expect(m.mounts[0].streams);
    try std.testing.expectEqual(btrfs.AdsLayout.winbtrfs, m.mounts[0].ads_layout);
    try std.testing.expect(!m.mounts[1].streams);
    try std.testing.expectEqualStrings("\\btrfs-win\\ro-degraded", m.mounts[1].unc);

    var r1 = try resolveProfileSpec(alloc, &m, "data-vol", "");
    defer r1.deinit(alloc);
    try std.testing.expectEqualStrings("M:", r1.effective_mount);
    try std.testing.expectEqualStrings("", r1.effective_unc);

    var r2 = try resolveProfileSpec(alloc, &m, "\\btrfs-win\\DATA-VOL", "z:");
    defer r2.deinit(alloc);
    try std.testing.expectEqualStrings("Z:", r2.effective_mount);
    try std.testing.expectEqualStrings("\\btrfs-win\\DATA-VOL", r2.effective_unc);
    try std.testing.expectEqualStrings("winbtrfs", r2.toMountConfig(&m).adsLayout);

    // Reject invalid manifests & parameter conflicts
    try std.testing.expectError(LauncherError.UnsupportedVersion, parseAndValidateManifest(alloc, "{\"version\":2,\"mounts\":[{\"name\":\"a\",\"devices\":\"x.img\"}]}"));
    try std.testing.expectError(LauncherError.InvalidManifestJson, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"x.img\",\"bogus\":1}]}"));
    try std.testing.expectError(LauncherError.DuplicateProfileName, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"A\",\"devices\":\"a.img\"},{\"name\":\"a\",\"devices\":\"b.img\"}]}"));
    try std.testing.expectError(LauncherError.PathTraversal, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"C:\\\\dir\\\\..\\\\x.img\"}]}"));
    try std.testing.expectError(LauncherError.ConflictingOptions, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"degraded\":true}]}"));
    try std.testing.expectError(LauncherError.ConflictingOptions, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"readOnly\":true,\"compress\":\"zstd\"}]}"));
    try std.testing.expectError(LauncherError.ConflictingOptions, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"readOnly\":true,\"vhdxLog\":true}]}"));

    // .reg export + UTF-16LE BOM + escaping + no default Security weakening
    var reg_cfg: ServiceRegConfig = .{
        .service_name = try alloc.dupe(u8, "btrfs-win"),
        .executable = try alloc.dupe(u8, "C:\\Program Files\\btrfs-win\\btrfs-win-zig.exe"),
        .config_path = try alloc.dupe(u8, "C:\\ProgramData\\btrfs-win\\mounts.json"),
        .command_line = try buildCommandLineAlloc(alloc, "C:\\ProgramData\\btrfs-win\\mounts.json"),
        .work_directory = try alloc.dupe(u8, ""),
        .security = try alloc.dupe(u8, ""),
        .job_control = 1,
    };
    defer reg_cfg.deinit(alloc);

    const reg_text = try exportRegTextAlloc(alloc, &reg_cfg);
    defer alloc.free(reg_text);
    try std.testing.expect(std.mem.startsWith(u8, reg_text, "Windows Registry Editor Version 5.00\r\n\r\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\WinFsp\\Services\\btrfs-win]\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, reg_text, "\"Executable\"=\"C:\\\\Program Files\\\\btrfs-win\\\\btrfs-win-zig.exe\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg_text, "\"CommandLine\"=\"launcher run -config \\\"C:\\\\ProgramData\\\\btrfs-win\\\\mounts.json\\\" %1 %2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg_text, "\"JobControl\"=dword:00000001") != null);
    try std.testing.expect(std.mem.indexOf(u8, reg_text, "\"Security\"") == null);

    const u16_bytes = try encodeUtf16LeWithBomAlloc(alloc, reg_text);
    defer alloc.free(u16_bytes);
    try std.testing.expectEqual(@as(u8, 0xFF), u16_bytes[0]);
    try std.testing.expectEqual(@as(u8, 0xFE), u16_bytes[1]);

    // Guardrails via fake backend
    const Fake = struct {
        admin: bool = false,
        registered: bool = false,
        fn isAdm(p: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(p))).admin;
        }
        fn qSvc(_: *anyopaque) WinServiceStatus {
            return .{ .installed = true, .state = "Running", .start_type = "Automatic" };
        }
        fn rdReg(p: *anyopaque, a: std.mem.Allocator, sn: []const u8) LauncherError!ServiceRecord {
            const self: *@This() = @ptrCast(@alignCast(p));
            return .{
                .registered = self.registered,
                .key_path = std.fmt.allocPrint(a, "{s}\\{s}", .{ winfsp_services_full_reg_path, sn }) catch return LauncherError.OutOfMemory,
            };
        }
        fn wrReg(p: *anyopaque, _: std.mem.Allocator, _: *const ServiceRegConfig) LauncherError!void {
            @as(*@This(), @ptrCast(@alignCast(p))).registered = true;
        }
        fn delReg(p: *anyopaque, _: std.mem.Allocator, _: []const u8) LauncherError!bool {
            const self: *@This() = @ptrCast(@alignCast(p));
            const was = self.registered;
            self.registered = false;
            return was;
        }
    };
    var fake: Fake = .{};
    const fb: Backend = .{
        .ctx = @ptrCast(&fake),
        .isAdminFn = Fake.isAdm,
        .querySvcFn = Fake.qSvc,
        .readRegFn = Fake.rdReg,
        .writeRegFn = Fake.wrReg,
        .deleteRegFn = Fake.delReg,
    };
    try std.testing.expectError(LauncherError.ConfirmationRequired, registerService(fb, alloc, &reg_cfg, false));
    try std.testing.expectError(LauncherError.AdminRequired, registerService(fb, alloc, &reg_cfg, true));
    fake.admin = true;
    try registerService(fb, alloc, &reg_cfg, true);
    var st = try queryStatus(fb, alloc, "btrfs-win");
    defer st.deinit(alloc);
    try std.testing.expect(st.registry.registered);
    try std.testing.expectError(LauncherError.ConfirmationRequired, unregisterService(fb, alloc, "btrfs-win", false));
    try std.testing.expect(try unregisterService(fb, alloc, "btrfs-win", true));
}

test "Launcher manifest uid/gid/uidMap validation and LiveUpgradeMountConfig propagation" {
    const alloc = std.testing.allocator;
    const raw =
        \\{
        \\  "version": 1,
        \\  "mounts": [{
        \\    "name": "mapped",
        \\    "devices": "E:\\data\\disk.vhdx",
        \\    "mountPoint": "Z:",
        \\    "uid": 1000,
        \\    "gid": 1001,
        \\    "uidMap": "C:\\ProgramData\\btrfs-win\\uid-map.toml"
        \\  }]
        \\}
    ;
    var m = try parseAndValidateManifest(alloc, raw);
    defer m.deinit(alloc);
    var res = try resolveProfileSpec(alloc, &m, "mapped", "");
    defer res.deinit(alloc);
    const cfg = res.toMountConfig(&m);
    try std.testing.expectEqual(@as(?u32, 1000), cfg.defaultUid);
    try std.testing.expectEqual(@as(?u32, 1001), cfg.defaultGid);
    try std.testing.expectEqualStrings("C:\\ProgramData\\btrfs-win\\uid-map.toml", cfg.uidMapPath);

    try std.testing.expectError(LauncherError.InvalidOptionValue, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"uidMap\":\"C:\\\\x.yaml\"}]}"));
    try std.testing.expectError(LauncherError.PathTraversal, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"uidMap\":\"..\\\\x.json\"}]}"));
    try std.testing.expectError(LauncherError.InvalidOptionValue, parseAndValidateManifest(alloc, "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"uid\":-1}]}"));
}
