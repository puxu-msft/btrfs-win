const std = @import("std");
const builtin = @import("builtin");
const btrfs = @import("../btrfs/btrfs.zig");
const ondisk = btrfs.ondisk;

pub const winapi_cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

pub const NTSTATUS = u32;
pub const BOOLEAN = u8;

// NTSTATUS constants used by WinFsp callbacks.
pub const status_success: NTSTATUS = 0x00000000;
pub const status_reparse: NTSTATUS = 0x00000104;
pub const status_buffer_overflow: NTSTATUS = 0x80000005;
pub const status_invalid_parameter: NTSTATUS = 0xC000000D;
pub const status_invalid_device_request: NTSTATUS = 0xC0000010;
pub const status_end_of_file: NTSTATUS = 0xC0000011;
pub const status_access_denied: NTSTATUS = 0xC0000022;
pub const status_buffer_too_small: NTSTATUS = 0xC0000023;
pub const status_eas_not_supported: NTSTATUS = 0xC000004F;
pub const status_no_eas_on_file: NTSTATUS = 0xC0000052;
pub const status_ea_corrupt_error: NTSTATUS = 0xC0000053;
pub const file_need_ea: u8 = 0x80;
pub const status_invalid_security_descr: NTSTATUS = 0xC0000079;
pub const status_cannot_delete: NTSTATUS = 0xC0000121;
pub const status_not_a_reparse_point: NTSTATUS = 0xC0000275;
pub const status_io_reparse_tag_invalid: NTSTATUS = 0xC0000276;
pub const status_io_reparse_tag_mismatch: NTSTATUS = 0xC0000277;
pub const status_io_reparse_data_invalid: NTSTATUS = 0xC0000278;

// Reparse point constants (NT symbolic link reparse point).
pub const file_attribute_reparse_point: u32 = 0x00000400;
pub const io_reparse_tag_symlink: u32 = 0xA000000C;
pub const symlink_flag_relative: u32 = 0x00000001;

// Win32 access rights masks (used for Clone IOCTL access checks).
pub const file_read_data: u32 = 0x00000001;
pub const file_write_data: u32 = 0x00000002;
pub const file_append_data: u32 = 0x00000004;
pub const generic_write: u32 = 0x40000000;
pub const generic_read: u32 = 0x80000000;
pub const generic_all: u32 = 0x10000000;

pub const ads_xattr_prefix = "user.ads.";
pub const nt_acl_xattr_name = "security.NTACL";

// Windows FSCTL / WinFsp IOCTL codes for zero-copy Reflink extent cloning.
pub const fsctl_duplicate_extents_to_file: u32 = 0x00098344;
// Custom METHOD_BUFFERED DeviceControl codes (DeviceType bit 0x8000 set so WinFsp FSD forwards them).
pub const ioctl_btrfs_duplicate_extents: u32 = 0x80098344;
pub const ioctl_btrfs_clone_range: u32 = 0x80422004;
pub const ioctl_btrfs_get_case_sensitive: u32 = 0x80422008;
pub const ioctl_btrfs_set_case_sensitive: u32 = 0x8042200C;

pub const file_cs_flag_case_sensitive_dir: u32 = 0x00000001;
pub const file_write_attributes: u32 = 0x00000100;

/// WinFsp `FSP_FSCTL_TRANSACT_FULL_CONTEXT` (16 bytes) used when `UmFileContextIsFullContext = 1`.
/// `user_context` carries the shared inode/FCB identity (for Windows Cache Manager sharing) while
/// `user_context2` carries the per-open handle descriptor (per-open path, granted_access, delete state).
pub const FullContext = extern struct {
    user_context: u64 = 0,
    user_context2: u64 = 0,

    // WinFsp 2.2 FSP_FSCTL_TRANSACT_FULL_CONTEXT (16 bytes)
    comptime {
        std.debug.assert(@sizeOf(FullContext) == 16);
        std.debug.assert(@offsetOf(FullContext, "user_context") == 0);
        std.debug.assert(@offsetOf(FullContext, "user_context2") == 8);
    }

    pub inline fn asOutPtr(self: *FullContext) *?*anyopaque {
        return @ptrCast(@alignCast(self));
    }

    pub inline fn asCtx(self: *FullContext) ?*anyopaque {
        return @ptrCast(self);
    }
};

/// Windows DUPLICATE_EXTENTS_DATA (32 bytes on x64).
pub const DuplicateExtentsData = extern struct {
    file_handle: u64 = 0,
    source_file_offset: i64 = 0,
    target_file_offset: i64 = 0,
    byte_count: i64 = 0,
};
pub const status_object_name_invalid: NTSTATUS = 0xC0000033;
pub const status_object_name_not_found: NTSTATUS = 0xC0000034;
pub const status_object_name_collision: NTSTATUS = 0xC0000035;
pub const status_object_path_not_found: NTSTATUS = 0xC000003A;
pub const status_disk_full: NTSTATUS = 0xC000007F;
pub const status_media_write_protected: NTSTATUS = 0xC00000A2;
pub const status_device_not_ready: NTSTATUS = 0xC00000A3;
pub const status_file_is_a_directory: NTSTATUS = 0xC00000BA;
pub const status_not_supported: NTSTATUS = 0xC00000BB;
pub const status_directory_not_empty: NTSTATUS = 0xC0000101;
pub const status_not_a_directory: NTSTATUS = 0xC0000103;
pub const status_cancelled: NTSTATUS = 0xC0000120;
pub const status_internal_error: NTSTATUS = 0xC00000E5;

// WinBtrfs v1.10 (maharmstone/btrfs src/btrfsioctl.h) and standard Windows maintenance FSCTL/IOCTL codes.
// WinFsp 2.2 winfsp-x64.sys only forwards custom METHOD_BUFFERED DeviceIoControl codes (DeviceType & 0x8000 != 0);
// cbControl therefore handles BOTH native WinBtrfs/Windows FSCTL codes AND their WinFsp-forwardable IOCTL_BTRFS_* equivalents.
pub const fsctl_btrfs_start_balance: u32 = 0x002220C1;
pub const fsctl_btrfs_query_balance: u32 = 0x002220C6;
pub const fsctl_btrfs_pause_balance: u32 = 0x002220C9;
pub const fsctl_btrfs_resume_balance: u32 = 0x002220CD;
pub const fsctl_btrfs_stop_balance: u32 = 0x002220D1;
pub const fsctl_btrfs_start_scrub: u32 = 0x002220E6;
pub const fsctl_btrfs_query_scrub: u32 = 0x002220EA;
pub const fsctl_btrfs_pause_scrub: u32 = 0x002220EE;
pub const fsctl_btrfs_resume_scrub: u32 = 0x002220F2;
pub const fsctl_btrfs_stop_scrub: u32 = 0x002220F6;
pub const fsctl_file_level_trim: u32 = 0x00098208;

pub const ioctl_btrfs_start_balance: u32 = 0x802220C0;
pub const ioctl_btrfs_query_balance: u32 = 0x802220C4;
pub const ioctl_btrfs_pause_balance: u32 = 0x802220C8;
pub const ioctl_btrfs_resume_balance: u32 = 0x802220CC;
pub const ioctl_btrfs_stop_balance: u32 = 0x802220D0;
pub const ioctl_btrfs_start_scrub: u32 = 0x802220E4;
pub const ioctl_btrfs_query_scrub: u32 = 0x802220E8;
pub const ioctl_btrfs_pause_scrub: u32 = 0x802220EC;
pub const ioctl_btrfs_resume_scrub: u32 = 0x802220F0;
pub const ioctl_btrfs_stop_scrub: u32 = 0x802220F4;
pub const ioctl_btrfs_discard: u32 = 0x80098208;

pub const btrfs_balance_opts_enabled: u64 = 0x001;
pub const btrfs_balance_opts_profiles: u64 = 0x002;
pub const btrfs_balance_opts_devid: u64 = 0x004;
pub const btrfs_balance_opts_drange: u64 = 0x008;
pub const btrfs_balance_opts_vrange: u64 = 0x010;
pub const btrfs_balance_opts_limit: u64 = 0x020;
pub const btrfs_balance_opts_stripes: u64 = 0x040;
pub const btrfs_balance_opts_usage: u64 = 0x080;
pub const btrfs_balance_opts_convert: u64 = 0x100;
pub const btrfs_balance_opts_soft: u64 = 0x200;
pub const btrfs_avail_alloc_bit_single: u64 = 0x1000000000000;

pub const btrfs_balance_stopped: u32 = 0;
pub const btrfs_balance_running: u32 = 1;
pub const btrfs_balance_paused: u32 = 2;
pub const btrfs_balance_removal: u32 = 4;
pub const btrfs_balance_error: u32 = 8;
pub const btrfs_balance_shrinking: u32 = 16;

pub const btrfs_scrub_stopped: u32 = 0;
pub const btrfs_scrub_running: u32 = 1;
pub const btrfs_scrub_paused: u32 = 2;
pub const btrfs_scrub_flag_readonly: u32 = 0x00000001;

pub const sizeof_btrfs_balance_opts: usize = 88;
pub const sizeof_btrfs_start_balance: usize = 264;
pub const sizeof_btrfs_query_balance: usize = 296;
pub const offsetof_btrfs_query_scrub_errors: usize = 64;
pub const sizeof_btrfs_scrub_error: usize = 72;
pub const sizeof_btrfs_query_scrub: usize = 136;
pub const sizeof_file_level_trim_header: usize = 8;
pub const sizeof_file_level_trim_range: usize = 16;
pub const sizeof_file_level_trim_output: usize = 4;

pub const WinBtrfsBalanceOpts = extern struct {
    flags: u64 = 0,
    profiles: u64 = 0,
    devid: u64 = 0,
    drange_start: u64 = 0,
    drange_end: u64 = 0,
    vrange_start: u64 = 0,
    vrange_end: u64 = 0,
    limit_start: u64 = 0,
    limit_end: u64 = 0,
    stripes_start: u16 = 0,
    stripes_end: u16 = 0,
    usage_start: u8 = 0,
    usage_end: u8 = 0,
    _pad: u16 = 0,
    convert: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(WinBtrfsBalanceOpts) == sizeof_btrfs_balance_opts);
        std.debug.assert(@offsetOf(WinBtrfsBalanceOpts, "usage_start") == 76);
        std.debug.assert(@offsetOf(WinBtrfsBalanceOpts, "convert") == 80);
    }
};

pub const WinBtrfsStartBalance = extern struct {
    opts: [3]WinBtrfsBalanceOpts = .{ .{}, .{}, .{} },

    comptime {
        std.debug.assert(@sizeOf(WinBtrfsStartBalance) == sizeof_btrfs_start_balance);
    }
};

pub const WinBtrfsQueryBalance = extern struct {
    status: u32 = 0,
    _pad0: u32 = 0,
    chunks_left: u64 = 0,
    total_chunks: u64 = 0,
    err_status: u32 = 0,
    _pad1: u32 = 0,
    data_opts: WinBtrfsBalanceOpts = .{},
    metadata_opts: WinBtrfsBalanceOpts = .{},
    system_opts: WinBtrfsBalanceOpts = .{},

    comptime {
        std.debug.assert(@sizeOf(WinBtrfsQueryBalance) == sizeof_btrfs_query_balance);
        std.debug.assert(@offsetOf(WinBtrfsQueryBalance, "data_opts") == 32);
        std.debug.assert(@offsetOf(WinBtrfsQueryBalance, "metadata_opts") == 120);
        std.debug.assert(@offsetOf(WinBtrfsQueryBalance, "system_opts") == 208);
    }
};

pub const WinBtrfsQueryScrubHeader = extern struct {
    status: u32 = 0,
    _pad0: u32 = 0,
    start_time: i64 = 0,
    finish_time: i64 = 0,
    chunks_left: u64 = 0,
    total_chunks: u64 = 0,
    data_scrubbed: u64 = 0,
    duration: u64 = 0,
    err_status: u32 = 0,
    num_errors: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(WinBtrfsQueryScrubHeader) == offsetof_btrfs_query_scrub_errors);
    }
};

pub const WinBtrfsScrubError = extern struct {
    next_entry: u32 = 0,
    _pad0: u32 = 0,
    address: u64 = 0,
    device: u64 = 0,
    recovered: i32 = 0,
    is_metadata: i32 = 0,
    parity: i32 = 0,
    _pad1: u32 = 0,
    payload: [32]u8 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(WinBtrfsScrubError) == sizeof_btrfs_scrub_error);
    }
};

pub const WinBtrfsQueryScrub = extern struct {
    header: WinBtrfsQueryScrubHeader = .{},
    errors: WinBtrfsScrubError = .{},

    comptime {
        std.debug.assert(@sizeOf(WinBtrfsQueryScrub) == sizeof_btrfs_query_scrub);
        std.debug.assert(@offsetOf(WinBtrfsQueryScrub, "errors") == offsetof_btrfs_query_scrub_errors);
    }
};

pub const FileLevelTrimHeader = extern struct {
    key: u32 = 0,
    num_ranges: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FileLevelTrimHeader) == sizeof_file_level_trim_header);
    }
};

pub const FileLevelTrimRange = extern struct {
    offset: u64 = 0,
    length: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(FileLevelTrimRange) == sizeof_file_level_trim_range);
    }
};

pub const FileLevelTrimOutput = extern struct {
    num_ranges_processed: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(FileLevelTrimOutput) == sizeof_file_level_trim_output);
    }
};

pub fn isMaintenanceIoctl(code: u32) bool {
    return switch (code) {
        fsctl_btrfs_start_balance, ioctl_btrfs_start_balance,
        fsctl_btrfs_query_balance, ioctl_btrfs_query_balance,
        fsctl_btrfs_pause_balance, ioctl_btrfs_pause_balance,
        fsctl_btrfs_resume_balance, ioctl_btrfs_resume_balance,
        fsctl_btrfs_stop_balance, ioctl_btrfs_stop_balance,
        fsctl_btrfs_start_scrub, ioctl_btrfs_start_scrub,
        fsctl_btrfs_query_scrub, ioctl_btrfs_query_scrub,
        fsctl_btrfs_pause_scrub, ioctl_btrfs_pause_scrub,
        fsctl_btrfs_resume_scrub, ioctl_btrfs_resume_scrub,
        fsctl_btrfs_stop_scrub, ioctl_btrfs_stop_scrub,
        fsctl_file_level_trim, ioctl_btrfs_discard => true,
        else => false,
    };
}

pub const ParsedStartBalance = struct {
    status: NTSTATUS = status_success,
    noop: bool = false,
    req: btrfs.maintenance.MaintenanceStartRequest = .{},
    raw_opts: [3]btrfs.maintenance.WinBtrfsBalanceOptsRecord = .{ .{}, .{}, .{} },
};

fn decodeWinBtrfsOpts(b: []const u8) btrfs.maintenance.WinBtrfsBalanceOptsRecord {
    return .{
        .flags = std.mem.readInt(u64, b[0..8], .little),
        .profiles = std.mem.readInt(u64, b[8..16], .little),
        .devid = std.mem.readInt(u64, b[16..24], .little),
        .drange_start = std.mem.readInt(u64, b[24..32], .little),
        .drange_end = std.mem.readInt(u64, b[32..40], .little),
        .vrange_start = std.mem.readInt(u64, b[40..48], .little),
        .vrange_end = std.mem.readInt(u64, b[48..56], .little),
        .limit_start = std.mem.readInt(u64, b[56..64], .little),
        .limit_end = std.mem.readInt(u64, b[64..72], .little),
        .stripes_start = std.mem.readInt(u16, b[72..74], .little),
        .stripes_end = std.mem.readInt(u16, b[74..76], .little),
        .usage_start = b[76],
        .usage_end = b[77],
        .convert = std.mem.readInt(u64, b[80..88], .little),
    };
}

fn encodeWinBtrfsOpts(dst: []u8, o: btrfs.maintenance.WinBtrfsBalanceOptsRecord) void {
    std.mem.writeInt(u64, dst[0..8], o.flags, .little);
    std.mem.writeInt(u64, dst[8..16], o.profiles, .little);
    std.mem.writeInt(u64, dst[16..24], o.devid, .little);
    std.mem.writeInt(u64, dst[24..32], o.drange_start, .little);
    std.mem.writeInt(u64, dst[32..40], o.drange_end, .little);
    std.mem.writeInt(u64, dst[40..48], o.vrange_start, .little);
    std.mem.writeInt(u64, dst[48..56], o.vrange_end, .little);
    std.mem.writeInt(u64, dst[56..64], o.limit_start, .little);
    std.mem.writeInt(u64, dst[64..72], o.limit_end, .little);
    std.mem.writeInt(u16, dst[72..74], o.stripes_start, .little);
    std.mem.writeInt(u16, dst[74..76], o.stripes_end, .little);
    dst[76] = o.usage_start;
    dst[77] = o.usage_end;
    dst[78] = 0;
    dst[79] = 0;
    std.mem.writeInt(u64, dst[80..88], o.convert, .little);
}

fn decodeWinBtrfsConvertName(convert: u64) ?[]const u8 {
    if (convert == btrfs_avail_alloc_bit_single) return "single";
    return switch (convert) {
        btrfs.constants.block_group_dup => "dup",
        btrfs.constants.block_group_raid0 => "raid0",
        btrfs.constants.block_group_raid1 => "raid1",
        btrfs.constants.block_group_raid10 => "raid10",
        btrfs.constants.block_group_raid1c3 => "raid1c3",
        btrfs.constants.block_group_raid1c4 => "raid1c4",
        btrfs.constants.block_group_raid5 => "raid5",
        btrfs.constants.block_group_raid6 => "raid6",
        else => null,
    };
}

pub fn parseWinBtrfsStartBalance(input: []const u8) ParsedStartBalance {
    if (input.len < sizeof_btrfs_start_balance) return .{ .status = status_invalid_parameter };
    var opts: [3]btrfs.maintenance.WinBtrfsBalanceOptsRecord = undefined;
    for (0..3) |i| {
        opts[i] = decodeWinBtrfsOpts(input[i * sizeof_btrfs_balance_opts .. (i + 1) * sizeof_btrfs_balance_opts]);
    }
    const data_enabled = (opts[0].flags & btrfs_balance_opts_enabled) != 0;
    const meta_enabled = (opts[1].flags & btrfs_balance_opts_enabled) != 0;
    const sys_enabled = (opts[2].flags & btrfs_balance_opts_enabled) != 0;
    if (!data_enabled and !meta_enabled and !sys_enabled) {
        return .{ .status = status_success, .noop = true, .raw_opts = opts };
    }

    const unsupported_flags = btrfs_balance_opts_profiles | btrfs_balance_opts_devid | btrfs_balance_opts_drange |
        btrfs_balance_opts_vrange | btrfs_balance_opts_limit | btrfs_balance_opts_stripes | btrfs_balance_opts_soft;
    const known_flags = btrfs_balance_opts_enabled | unsupported_flags | btrfs_balance_opts_usage | btrfs_balance_opts_convert;

    for (opts, 0..) |o, i| {
        if ((o.flags & btrfs_balance_opts_enabled) == 0) continue;
        if ((o.flags & ~known_flags) != 0) return .{ .status = status_invalid_parameter };
        if ((o.flags & btrfs_balance_opts_usage) != 0) {
            if (o.usage_start > o.usage_end or o.usage_end > 100) return .{ .status = status_invalid_parameter };
            if (o.usage_start != 0 or i != 0) return .{ .status = status_not_supported };
        }
        if ((o.flags & unsupported_flags) != 0) return .{ .status = status_not_supported };
    }

    if (sys_enabled) {
        if (!meta_enabled or (opts[2].flags & btrfs_balance_opts_convert) == 0 or (opts[1].flags & btrfs_balance_opts_convert) == 0 or opts[2].convert != opts[1].convert) {
            return .{ .status = status_not_supported };
        }
    }

    var req: btrfs.maintenance.MaintenanceStartRequest = .{
        .type = btrfs.maintenance.type_balance,
        .balanceData = data_enabled,
        .balanceMeta = meta_enabled,
    };
    if (data_enabled) {
        if ((opts[0].flags & btrfs_balance_opts_convert) != 0) {
            req.dconvert = decodeWinBtrfsConvertName(opts[0].convert) orelse return .{ .status = status_invalid_parameter };
        }
        if ((opts[0].flags & btrfs_balance_opts_usage) != 0) {
            req.dusage = @as(i32, opts[0].usage_end);
        }
    }
    if (meta_enabled and (opts[1].flags & btrfs_balance_opts_convert) != 0) {
        req.mconvert = decodeWinBtrfsConvertName(opts[1].convert) orelse return .{ .status = status_invalid_parameter };
    }

    return .{ .status = status_success, .noop = false, .req = req, .raw_opts = opts };
}

pub fn marshalWinBtrfsQueryBalance(dst: []u8, snap: btrfs.maintenance.WinBtrfsBalanceQuerySnapshot, transferred: *u32) NTSTATUS {
    transferred.* = 0;
    if (dst.len < sizeof_btrfs_query_balance) return status_invalid_parameter;
    @memset(dst[0..sizeof_btrfs_query_balance], 0);

    var st_bits: u32 = if (snap.running) btrfs_balance_running else btrfs_balance_stopped;
    var err_code: u32 = status_success;
    if (snap.has_error) {
        if (snap.err) |e| {
            st_bits |= btrfs_balance_error;
            err_code = mapErrorToNtStatus(e);
        }
    }
    std.mem.writeInt(u32, dst[0..4], st_bits, .little);
    std.mem.writeInt(u64, dst[8..16], snap.chunks_left, .little);
    std.mem.writeInt(u64, dst[16..24], snap.total_chunks, .little);
    std.mem.writeInt(u32, dst[24..28], err_code, .little);
    encodeWinBtrfsOpts(dst[32..120], snap.opts[0]);
    encodeWinBtrfsOpts(dst[120..208], snap.opts[1]);
    encodeWinBtrfsOpts(dst[208..296], snap.opts[2]);
    transferred.* = sizeof_btrfs_query_balance;
    return status_success;
}

pub fn marshalWinBtrfsQueryScrub(dst: []u8, snap: btrfs.maintenance.WinBtrfsScrubQuerySnapshot, transferred: *u32) NTSTATUS {
    transferred.* = 0;
    if (dst.len < offsetof_btrfs_query_scrub_errors) return status_buffer_too_small;
    const written: usize = if (dst.len >= sizeof_btrfs_query_scrub) sizeof_btrfs_query_scrub else offsetof_btrfs_query_scrub_errors;
    @memset(dst[0..written], 0);

    const st_bits: u32 = if (snap.running) btrfs_scrub_running else btrfs_scrub_stopped;
    const err_code: u32 = if (snap.err) |e| mapErrorToNtStatus(e) else status_success;
    std.mem.writeInt(u32, dst[0..4], st_bits, .little);
    std.mem.writeInt(u64, dst[8..16], snap.start_time_ft, .little);
    std.mem.writeInt(u64, dst[16..24], snap.finish_time_ft, .little);
    std.mem.writeInt(u64, dst[24..32], snap.chunks_left, .little);
    std.mem.writeInt(u64, dst[32..40], snap.total_chunks, .little);
    std.mem.writeInt(u64, dst[40..48], snap.data_scrubbed, .little);
    std.mem.writeInt(u64, dst[48..56], snap.duration_100ns, .little);
    std.mem.writeInt(u32, dst[56..60], err_code, .little);
    std.mem.writeInt(u32, dst[60..64], snap.num_errors, .little);
    transferred.* = @intCast(written);
    return status_success;
}

pub const ParsedFileLevelTrim = struct {
    status: NTSTATUS = status_success,
    num_ranges: u32 = 0,
    full_volume: bool = false,
};

pub fn parseFileLevelTrim(input: []const u8) ParsedFileLevelTrim {
    if (input.len == 0) return .{ .status = status_success, .full_volume = true };
    if (input.len < sizeof_file_level_trim_header) return .{ .status = status_invalid_parameter };
    const n = std.mem.readInt(u32, input[4..8], .little);
    const needed: u64 = @as(u64, sizeof_file_level_trim_header) + @as(u64, n) * @as(u64, sizeof_file_level_trim_range);
    if (needed > input.len) return .{ .status = status_invalid_parameter };
    return .{ .status = status_success, .num_ranges = n, .full_volume = false };
}

// Win32 file attributes.
pub const file_attribute_readonly: u32 = 0x00000001;
pub const file_attribute_hidden: u32 = 0x00000002;
pub const file_attribute_system: u32 = 0x00000004;
pub const file_attribute_directory: u32 = 0x00000010;
pub const file_attribute_archive: u32 = 0x00000020;
pub const file_attribute_normal: u32 = 0x00000080;
pub const invalid_file_attributes: u32 = 0xFFFFFFFF;
pub const dos_attrib_persist_mask: u32 =
    file_attribute_readonly | file_attribute_hidden | file_attribute_system | file_attribute_archive;

// NtCreateFile CreateOptions flags.
pub const file_directory_file: u32 = 0x00000001;
pub const file_non_directory_file: u32 = 0x00000040;
pub const file_delete_on_close: u32 = 0x00001000;

// WinFsp Cleanup flags.
pub const fsp_cleanup_delete: u32 = 0x01;
pub const fsp_cleanup_set_allocation_size: u32 = 0x02;
pub const fsp_cleanup_set_archive_bit: u32 = 0x10;
pub const fsp_cleanup_set_last_access_time: u32 = 0x20;
pub const fsp_cleanup_set_last_write_time: u32 = 0x40;
pub const fsp_cleanup_set_change_time: u32 = 0x80;

// WinFsp operation guard strategies.
pub const op_guard_strategy_fine: u32 = 0;
pub const op_guard_strategy_coarse: u32 = 1;

// VolumeParams V0 Flags at offset 0x24.
pub const vol_flag_case_sensitive_search: u32 = 1 << 0;
pub const vol_flag_case_preserved_names: u32 = 1 << 1;
pub const vol_flag_unicode_on_disk: u32 = 1 << 2;
pub const vol_flag_persistent_acls: u32 = 1 << 3;
pub const vol_flag_reparse_points: u32 = 1 << 4;
pub const vol_flag_reparse_points_access_check: u32 = 1 << 5;
pub const vol_flag_named_streams: u32 = 1 << 6;
pub const vol_flag_hard_links: u32 = 1 << 7;
pub const vol_flag_extended_attributes: u32 = 1 << 8;
pub const vol_flag_read_only_volume: u32 = 1 << 9;
pub const vol_flag_post_cleanup_when_modified_only: u32 = 1 << 10;
pub const vol_flag_pass_query_directory_pattern: u32 = 1 << 11;
pub const vol_flag_always_use_double_buffering: u32 = 1 << 12;
pub const vol_flag_pass_query_directory_file_name: u32 = 1 << 13;
pub const vol_flag_flush_and_purge_on_cleanup: u32 = 1 << 14;
pub const vol_flag_device_control: u32 = 1 << 15;
pub const vol_flag_um_file_context_is_user_context2: u32 = 1 << 16;
pub const vol_flag_um_file_context_is_full_context: u32 = 1 << 17;
pub const vol_flag_um_no_reparse_points_dir_check: u32 = 1 << 18;
pub const vol_flag_allow_open_in_kernel_mode: u32 = 1 << 24;
pub const vol_flag_supports_posix_unlink_rename: u32 = 1 << 29;
pub const vol_flag_post_disposition_when_necessary_only: u32 = 1 << 30;

// VolumeParams V1 FlagsV1 bitfields at offset 456 (fsctl.h FSP_FSCTL_VOLUME_PARAMS_V1_FIELD_DEFN).
pub const vol_flag_v1_volume_info_timeout_valid: u32 = 1 << 0;
pub const vol_flag_v1_dir_info_timeout_valid: u32 = 1 << 1;
pub const vol_flag_v1_security_timeout_valid: u32 = 1 << 2;
pub const vol_flag_v1_stream_info_timeout_valid: u32 = 1 << 3;
pub const vol_flag_v1_ea_timeout_valid: u32 = 1 << 4;

pub const file_info_timeout_infinite: u32 = 0xFFFFFFFF;
pub const fsp_fsctl_transact_code: u32 = 0x00092150;
pub const fsp_ioctl_transact_code: u32 = 0xC6572150;
pub const status_pending: NTSTATUS = 0x00000103;
pub const transact_req_size_max: usize = 16 * 1024 - 64;
pub const transact_rsp_size_max: usize = 16 * 1024;
pub const transact_rsp_header_size: usize = 128;

pub const FspMountDesc = extern struct {
    volume_handle: ?*anyopaque = null,
    volume_name: ?[*]u16 = null,
    security: ?*anyopaque = null,
    reserved: u64 = 0,
    mount_point: ?[*:0]u16 = null,
    mount_handle: ?*anyopaque = null,
};

pub const FspTransactReqHeader = extern struct {
    version: u16 = 0,
    size: u16 = 0,
    kind: u32 = 0,
    hint: u64 = 0,
};

pub const FspTransactRspHeader = extern struct {
    version: u16 = 0,
    size: u16 = 0,
    kind: u32 = 0,
    hint: u64 = 0,
    io_status_information: u32 = 0,
    io_status_status: u32 = 0,
};

pub const transact_kind_read: u32 = 5;
pub const transact_kind_write: u32 = 6;
pub const transact_kind_flush_buffers: u32 = 11;

/// Prefix shared by `FSP_FSCTL_TRANSACT_REQ` for handle-bearing ops (`Read`, `Write`, `FlushBuffers`, etc.).
/// Matches WinFsp 2.x `inc/winfsp/fsctl.h` (`Req.{Read,Write,FlushBuffers}.{UserContext,UserContext2}` at offsets 16 & 24).
pub const FspTransactHandleReq = extern struct {
    header: FspTransactReqHeader = .{},
    user_context: u64 = 0,
    user_context2: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(FspTransactReqHeader) == 16);
    std.debug.assert(@sizeOf(FspTransactHandleReq) == 32);
    std.debug.assert(@offsetOf(FspTransactHandleReq, "user_context") == 16);
    std.debug.assert(@offsetOf(FspTransactHandleReq, "user_context2") == 24);
    std.debug.assert(@sizeOf(FspTransactRspHeader) == 24);
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(FspMountDesc) == 48);
    }
}

pub const disk_device_name_w = std.unicode.utf8ToUtf16LeStringLiteral("WinFsp.Disk");
pub const net_device_name_w = std.unicode.utf8ToUtf16LeStringLiteral("WinFsp.Net");
pub const fsp_fsctl_transact_kind_count: usize = 22;

/// NT IO_STATUS_BLOCK (16 bytes on 64-bit Windows).
pub const IoStatusBlock = extern struct {
    status: usize = 0,
    information: usize = 0,
};

/// FSP_FSCTL_STREAM_INFO fixed 24-byte header (x64 / arm64).
/// Variable-length UTF-16LE `StreamNameBuf` immediately follows at offset 24.
pub const StreamInfoHeader = extern struct {
    size: u16 = 0,
    _pad: [3]u16 = @splat(0),
    stream_size: u64 = 0,
    stream_allocation_size: u64 = 0,
};

/// FSP_FSCTL_VOLUME_PARAMS (504 bytes on x64).
pub const VolumeParams = extern struct {
    version: u16 = 0,
    sector_size: u16 = 0,
    sectors_per_allocation_unit: u16 = 0,
    max_component_length: u16 = 0,
    volume_creation_time: u64 = 0,
    volume_serial_number: u32 = 0,
    transact_timeout: u32 = 0,
    irp_timeout: u32 = 0,
    irp_capacity: u32 = 0,
    file_info_timeout: u32 = 0,
    flags: u32 = 0,
    prefix: [192]u16 = @splat(0),
    file_system_name: [16]u16 = @splat(0),
    // V1 extension fields (48 bytes)
    flags_v1: u32 = 0,
    volume_info_timeout: u32 = 0,
    dir_info_timeout: u32 = 0,
    security_timeout: u32 = 0,
    stream_info_timeout: u32 = 0,
    ea_timeout: u32 = 0,
    fsext_control_code: u32 = 0,
    reserved32: [1]u32 = @splat(0),
    reserved64: [2]u64 = @splat(0),
};

/// FSP_FSCTL_VOLUME_INFO (88 bytes on x64).
pub const VolumeInfo = extern struct {
    total_size: u64 = 0,
    free_size: u64 = 0,
    volume_label_length: u16 = 0,
    volume_label: [32]u16 = @splat(0),
    _pad: [3]u16 = @splat(0),
};

/// FSP_FSCTL_FILE_INFO (72 bytes on x64).
pub const FileInfo = extern struct {
    file_attributes: u32 = 0,
    reparse_tag: u32 = 0,
    allocation_size: u64 = 0,
    file_size: u64 = 0,
    creation_time: u64 = 0,
    last_access_time: u64 = 0,
    last_write_time: u64 = 0,
    change_time: u64 = 0,
    index_number: u64 = 0,
    hard_links: u32 = 0,
    ea_size: u32 = 0,
};

/// FSP_FSCTL_OPEN_FILE_INFO (88 bytes on x64).
pub const OpenFileInfo = extern struct {
    file_info: FileInfo = .{},
    normalized_name: ?[*]u16 = null,
    normalized_name_size: u16 = 0,
    _pad: [3]u16 = @splat(0),
};

/// Fixed 104-byte header of FSP_FSCTL_DIR_INFO on x64 (with 6 bytes padding after Size).
/// Variable-length UTF-16LE FileNameBuf follows immediately at offset 104.
pub const DirInfoHeader = extern struct {
    size: u16 = 0,
    _pad: [3]u16 = @splat(0),
    file_info: FileInfo = .{},
    padding: [24]u8 = @splat(0),
};

/// Windows FILE_FULL_EA_INFORMATION fixed 8-byte header.
/// Followed immediately by `EaName[ea_name_length + 1]` (NUL-terminated) and `EaValue[ea_value_length]`.
pub const FileFullEaInformation = extern struct {
    next_entry_offset: u32 = 0,
    flags: u8 = 0,
    ea_name_length: u8 = 0,
    ea_value_length: u16 = 0,
};

pub const ParsedEa = struct {
    flags: u8,
    name: []const u8,
    value: []const u8,
};

/// Safely parses a Windows `FILE_FULL_EA_INFORMATION` chain into slices referencing `raw`.
pub fn parseEaBuffer(allocator: std.mem.Allocator, raw: []const u8) ![]ParsedEa {
    var out: std.ArrayList(ParsedEa) = .empty;
    errdefer out.deinit(allocator);
    if (raw.len == 0) return out.toOwnedSlice(allocator);

    var off: usize = 0;
    while (off < raw.len) {
        if (raw.len - off < @sizeOf(FileFullEaInformation)) return error.InvalidEaBuffer;
        const next_off = std.mem.readInt(u32, raw[off..][0..4], .little);
        const flags = raw[off + 4];
        const name_len: usize = raw[off + 5];
        const val_len: usize = std.mem.readInt(u16, raw[off + 6 ..][0..2], .little);
        const entry_limit: usize = if (next_off == 0) raw.len - off else next_off;
        if (next_off != 0 and (next_off < @sizeOf(FileFullEaInformation) or off + entry_limit > raw.len)) {
            return error.InvalidEaBuffer;
        }
        const need = @sizeOf(FileFullEaInformation) + name_len + 1 + val_len;
        if (name_len == 0 or need > entry_limit) return error.InvalidEaBuffer;
        const name_start = off + @sizeOf(FileFullEaInformation);
        const nul_pos = name_start + name_len;
        if (raw[nul_pos] != 0) return error.InvalidEaBuffer;
        const val_start = nul_pos + 1;
        try out.append(allocator, .{
            .flags = flags,
            .name = raw[name_start..nul_pos],
            .value = raw[val_start .. val_start + val_len],
        });
        if (next_off == 0) break;
        off += next_off;
    }
    return out.toOwnedSlice(allocator);
}

/// Pure-Zig WinFsp-compatible `FspFileSystemAddEa` implementation (used as fallback & unit-test helper).
/// Appends one `FILE_FULL_EA_INFORMATION` record to `buf_ptr[0..length]` with 4-byte alignment and updates
/// the previous record's `NextEntryOffset`. Passing `ea_opt == null` finalizes the buffer and returns 1.
pub fn appendEaToBuffer(ea_opt: ?*const anyopaque, buf_ptr: [*]u8, length: u32, p_transferred: *u32) callconv(winapi_cc) BOOLEAN {
    const ea_raw = ea_opt orelse return 1;
    const src: [*]const u8 = @ptrCast(ea_raw);
    const name_len: usize = src[5];
    const val_len: usize = std.mem.readInt(u16, src[6..8], .little);
    const rec_len: usize = @sizeOf(FileFullEaInformation) + name_len + 1 + val_len;

    const cur_len: usize = p_transferred.*;
    var write_off: usize = cur_len;
    var prev_off: ?usize = null;

    if (cur_len > 0) {
        // Walk to the last record so we can patch its `next_entry_offset` when appending.
        var scan: usize = 0;
        while (scan + @sizeOf(FileFullEaInformation) <= cur_len) {
            const nxt = std.mem.readInt(u32, buf_ptr[scan..][0..4], .little);
            if (nxt == 0) {
                prev_off = scan;
                break;
            }
            scan += nxt;
        }
        write_off = std.mem.alignForward(usize, cur_len, 4);
    }

    if (write_off + rec_len > length) return 0;

    if (write_off > cur_len) {
        @memset(buf_ptr[cur_len..write_off], 0);
    }
    @memcpy(buf_ptr[write_off .. write_off + rec_len], src[0..rec_len]);
    std.mem.writeInt(u32, buf_ptr[write_off..][0..4], 0, .little);

    if (prev_off) |po| {
        std.mem.writeInt(u32, buf_ptr[po..][0..4], @intCast(write_off - po), .little);
    }
    p_transferred.* = @intCast(write_off + rec_len);
    return 1;
}

/// Pure-Zig WinFsp-compatible `FspFileSystemAddStreamInfo` implementation (fallback & unit-test helper).
pub fn appendStreamInfoToBuffer(info_opt: ?*const anyopaque, buf_ptr: [*]u8, length: u32, p_transferred: *u32) callconv(winapi_cc) BOOLEAN {
    const info_raw = info_opt orelse return 1;
    const hdr: *const StreamInfoHeader = @ptrCast(@alignCast(info_raw));
    const entry_size: usize = hdr.size;
    const aligned_size: usize = (entry_size + 7) & ~@as(usize, 7);
    const cur: usize = p_transferred.*;
    if (cur + aligned_size > length) return 0;
    const src: [*]const u8 = @ptrCast(info_raw);
    @memcpy(buf_ptr[cur .. cur + entry_size], src[0..entry_size]);
    if (aligned_size > entry_size) @memset(buf_ptr[cur + entry_size .. cur + aligned_size], 0);
    p_transferred.* = @intCast(cur + aligned_size);
    return 1;
}

/// Normalizes a UNC prefix into `\server\share` form and strictly rejects prefixes exceeding 191 UTF-16 code units
/// so `VolumeParams.prefix[192]` can never silently truncate.
pub fn normalizeUncPrefix(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return allocator.alloc(u8, 0);

    const buf = try allocator.dupe(u8, trimmed);
    defer allocator.free(buf);
    for (buf) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    var s: []const u8 = buf;
    while (std.mem.startsWith(u8, s, "\\\\")) s = s[1..];
    s = std.mem.trimEnd(u8, s, "\\");
    if (s.len == 0) return error.InvalidUncPrefix;
    const no_lead = if (s[0] == '\\') s[1..] else s;
    const sep = std.mem.indexOfScalar(u8, no_lead, '\\') orelse return error.InvalidUncPrefix;
    const server = no_lead[0..sep];
    const share = no_lead[sep + 1 ..];
    if (server.len == 0 or share.len == 0 or std.mem.indexOfScalar(u8, share, '\\') != null) {
        return error.InvalidUncPrefix;
    }

    const out = try std.fmt.allocPrint(allocator, "\\{s}\\{s}", .{ server, share });
    errdefer allocator.free(out);
    const u16_check = std.unicode.wtf8ToWtf16LeAlloc(allocator, out) catch return error.InvalidUncPrefix;
    defer allocator.free(u16_check);
    if (u16_check.len > 191) return error.UncPrefixTooLong;
    return out;
}

/// Encodes a POSIX Btrfs symlink target into a Windows `REPARSE_DATA_BUFFER` (`IO_REPARSE_TAG_SYMLINK`).
pub fn encodeSymlinkReparseData(allocator: std.mem.Allocator, posix_target: []const u8) ![]u8 {
    const win_target = try allocator.dupe(u8, posix_target);
    defer allocator.free(win_target);
    for (win_target) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    const flags: u32 = if (win_target.len > 0 and win_target[0] == '\\') 0 else symlink_flag_relative;
    const u16_target = try std.unicode.wtf8ToWtf16LeAlloc(allocator, win_target);
    defer allocator.free(u16_target);

    const name_bytes = u16_target.len * 2;
    const path_buf_len = name_bytes * 2;
    if (12 + path_buf_len > std.math.maxInt(u16)) return error.InvalidReparseData;

    const out = try allocator.alloc(u8, 20 + path_buf_len);
    std.mem.writeInt(u32, out[0..4], io_reparse_tag_symlink, .little);
    std.mem.writeInt(u16, out[4..6], @intCast(12 + path_buf_len), .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    std.mem.writeInt(u16, out[8..10], 0, .little); // SubstituteNameOffset
    std.mem.writeInt(u16, out[10..12], @intCast(name_bytes), .little); // SubstituteNameLength
    std.mem.writeInt(u16, out[12..14], @intCast(name_bytes), .little); // PrintNameOffset
    std.mem.writeInt(u16, out[14..16], @intCast(name_bytes), .little); // PrintNameLength
    std.mem.writeInt(u32, out[16..20], flags, .little);
    for (u16_target, 0..) |cu, idx| {
        std.mem.writeInt(u16, out[20 + idx * 2 ..][0..2], cu, .little);
        std.mem.writeInt(u16, out[20 + name_bytes + idx * 2 ..][0..2], cu, .little);
    }
    return out;
}

/// Decodes a Windows `REPARSE_DATA_BUFFER` (`IO_REPARSE_TAG_SYMLINK`) into a normalized POSIX target.
/// Uses `SubstituteName` as the authoritative target (falling back to `PrintName` only if empty).
pub fn decodeSymlinkReparseData(allocator: std.mem.Allocator, buf: []const u8) ![]u8 {
    if (buf.len < 8) return error.InvalidReparseData;
    const tag = std.mem.readInt(u32, buf[0..4], .little);
    if (tag != io_reparse_tag_symlink) return error.UnsupportedReparseTag;
    if (buf.len < 20) return error.InvalidReparseData;
    const data_len: usize = std.mem.readInt(u16, buf[4..6], .little);
    if (data_len < 12 or 8 + data_len > buf.len) return error.InvalidReparseData;

    const sub_off: usize = std.mem.readInt(u16, buf[8..10], .little);
    const sub_len: usize = std.mem.readInt(u16, buf[10..12], .little);
    const print_off: usize = std.mem.readInt(u16, buf[12..14], .little);
    const print_len: usize = std.mem.readInt(u16, buf[14..16], .little);
    const flags = std.mem.readInt(u32, buf[16..20], .little);

    const path_buf = buf[20 .. 8 + data_len];
    const decodeSlice = struct {
        fn call(alloc: std.mem.Allocator, pb: []const u8, off: usize, len: usize) ![]u8 {
            if (len == 0) return alloc.alloc(u8, 0);
            if ((len & 1) != 0 or off > pb.len or len > pb.len - off) return error.InvalidReparseData;
            const n = len / 2;
            const u16s = try alloc.alloc(u16, n);
            defer alloc.free(u16s);
            for (0..n) |i| {
                u16s[i] = std.mem.readInt(u16, pb[off + i * 2 ..][0..2], .little);
            }
            var trimmed = u16s;
            while (trimmed.len > 0 and trimmed[trimmed.len - 1] == 0) trimmed = trimmed[0 .. trimmed.len - 1];
            return std.unicode.wtf16LeToWtf8Alloc(alloc, trimmed) catch return error.InvalidReparseData;
        }
    }.call;

    // Authoritative target is SubstituteName per Windows/NT reparse point semantics!
    var raw = try decodeSlice(allocator, path_buf, sub_off, sub_len);
    if (raw.len == 0) {
        allocator.free(raw);
        raw = try decodeSlice(allocator, path_buf, print_off, print_len);
    }
    defer allocator.free(raw);
    if (raw.len == 0) return error.InvalidReparseData;

    var t: []const u8 = raw;
    if (std.mem.startsWith(u8, t, "\\??\\")) t = t[4..];
    if (t.len >= 3 and std.ascii.isAlphabetic(t[0]) and t[1] == ':' and (t[2] == '\\' or t[2] == '/')) {
        t = t[2..];
    }

    const need_lead_slash = (flags & symlink_flag_relative) == 0 and (t.len == 0 or (t[0] != '\\' and t[0] != '/'));
    const out = try allocator.alloc(u8, t.len + @as(usize, if (need_lead_slash) 1 else 0));
    var pos: usize = 0;
    if (need_lead_slash) {
        out[0] = '/';
        pos = 1;
    }
    for (t) |ch| {
        out[pos] = if (ch == '\\') '/' else ch;
        pos += 1;
    }
    return out;
}

pub const SplitStreamResult = struct {
    base_win_path: []const u8,
    stream_name: []const u8,
    is_named_stream: bool,
};

/// Splits a WinFsp path such as `\dir\file.txt:Zone.Identifier:$DATA` into base path + stream name.
/// Default stream (`::$DATA` or no colon) returns `is_named_stream = false`.
pub fn splitStreamPath(win_path: []const u8) SplitStreamResult {
    const colon = std.mem.indexOfScalar(u8, win_path, ':') orelse {
        return .{ .base_win_path = win_path, .stream_name = "", .is_named_stream = false };
    };
    const base = win_path[0..colon];
    var rest = win_path[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, ':')) |type_colon| {
        rest = rest[0..type_colon];
    }
    if (rest.len == 0) {
        return .{ .base_win_path = base, .stream_name = "", .is_named_stream = false };
    }
    return .{ .base_win_path = base, .stream_name = rest, .is_named_stream = true };
}

/// FSP_FILE_SYSTEM_INTERFACE (64 function pointers = 512 bytes on x64).
pub const FileSystemInterface = extern struct {
    get_volume_info: ?*const fn (*FileSystem, *VolumeInfo) callconv(winapi_cc) NTSTATUS = null, // 0
    set_volume_label: ?*const fn (*FileSystem, [*:0]const u16, *VolumeInfo) callconv(winapi_cc) NTSTATUS = null, // 1
    get_security_by_name: ?*const fn (*FileSystem, [*:0]const u16, ?*u32, ?[*]u8, ?*usize) callconv(winapi_cc) NTSTATUS = null, // 2
    create: ?*const fn (*FileSystem, [*:0]const u16, u32, u32, u32, ?*anyopaque, u64, *?*anyopaque, ?*OpenFileInfo) callconv(winapi_cc) NTSTATUS = null, // 3
    open: ?*const fn (*FileSystem, [*:0]const u16, u32, u32, *?*anyopaque, ?*OpenFileInfo) callconv(winapi_cc) NTSTATUS = null, // 4
    overwrite: ?*const fn (*FileSystem, ?*anyopaque, u32, BOOLEAN, u64, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 5
    cleanup: ?*const fn (*FileSystem, ?*anyopaque, ?[*:0]const u16, u32) callconv(winapi_cc) void = null, // 6
    close: ?*const fn (*FileSystem, ?*anyopaque) callconv(winapi_cc) void = null, // 7
    read: ?*const fn (*FileSystem, ?*anyopaque, [*]u8, u64, u32, *u32) callconv(winapi_cc) NTSTATUS = null, // 8
    write: ?*const fn (*FileSystem, ?*anyopaque, [*]const u8, u64, u32, BOOLEAN, BOOLEAN, *u32, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 9
    flush: ?*const fn (*FileSystem, ?*anyopaque, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 10
    get_file_info: ?*const fn (*FileSystem, ?*anyopaque, *FileInfo) callconv(winapi_cc) NTSTATUS = null, // 11
    set_basic_info: ?*const fn (*FileSystem, ?*anyopaque, u32, u64, u64, u64, u64, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 12
    set_file_size: ?*const fn (*FileSystem, ?*anyopaque, u64, BOOLEAN, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 13
    can_delete: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16) callconv(winapi_cc) NTSTATUS = null, // 14
    rename: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, [*:0]const u16, BOOLEAN) callconv(winapi_cc) NTSTATUS = null, // 15
    get_security: ?*const fn (*FileSystem, ?*anyopaque, ?[*]u8, ?*usize) callconv(winapi_cc) NTSTATUS = null, // 16
    set_security: ?*const fn (*FileSystem, ?*anyopaque, u32, ?*anyopaque) callconv(winapi_cc) NTSTATUS = null, // 17
    read_directory: ?*const fn (*FileSystem, ?*anyopaque, ?[*:0]const u16, ?[*:0]const u16, [*]u8, u32, *u32) callconv(winapi_cc) NTSTATUS = null, // 18
    resolve_reparse_points: ?*const fn (*FileSystem, [*:0]const u16, u32, BOOLEAN, *IoStatusBlock, ?*anyopaque, ?*usize) callconv(winapi_cc) NTSTATUS = null, // 19
    get_reparse_point: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, ?[*]u8, ?*usize) callconv(winapi_cc) NTSTATUS = null, // 20
    set_reparse_point: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, ?[*]const u8, usize) callconv(winapi_cc) NTSTATUS = null, // 21
    delete_reparse_point: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, ?[*]const u8, usize) callconv(winapi_cc) NTSTATUS = null, // 22
    get_stream_info: ?*const fn (*FileSystem, ?*anyopaque, ?[*]u8, u32, *u32) callconv(winapi_cc) NTSTATUS = null, // 23
    get_dir_info_by_name: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, *DirInfoHeader) callconv(winapi_cc) NTSTATUS = null, // 24
    control: ?*const fn (*FileSystem, ?*anyopaque, u32, ?*const anyopaque, u32, ?*anyopaque, u32, *u32) callconv(winapi_cc) NTSTATUS = null, // 25
    set_delete: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, BOOLEAN) callconv(winapi_cc) NTSTATUS = null, // 26
    create_ex: ?*const fn (*FileSystem, [*:0]const u16, u32, u32, u32, ?*anyopaque, u64, ?*const anyopaque, u32, BOOLEAN, *?*anyopaque, ?*OpenFileInfo) callconv(winapi_cc) NTSTATUS = null, // 27
    overwrite_ex: ?*const fn (*FileSystem, ?*anyopaque, u32, BOOLEAN, u64, ?*const anyopaque, u32, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 28
    get_ea: ?*const fn (*FileSystem, ?*anyopaque, ?[*]u8, u32, *u32) callconv(winapi_cc) NTSTATUS = null, // 29
    set_ea: ?*const fn (*FileSystem, ?*anyopaque, ?[*]const u8, u32, ?*FileInfo) callconv(winapi_cc) NTSTATUS = null, // 30
    obsolete0: ?*const anyopaque = null, // 31
    dispatcher_stopped: ?*const fn (*FileSystem, BOOLEAN) callconv(winapi_cc) void = null, // 32
    reserved: [31]?*const anyopaque = @splat(null), // 33..63
};

/// FSP_FILE_SYSTEM (792 bytes on x64, matching WinFsp 2.2 winfsp.h STATIC_ASSERT).
pub const FileSystem = extern struct {
    version: u16 = 0,
    user_context: ?*anyopaque = null,
    volume_name: [256]u16 = @splat(0),
    volume_handle: ?*anyopaque = null,
    enter_operation: ?*const anyopaque = null,
    leave_operation: ?*const anyopaque = null,
    operations: [fsp_fsctl_transact_kind_count]?*const anyopaque = @splat(null),
    interface: ?*const FileSystemInterface = null,
    dispatcher_thread: ?*anyopaque = null,
    dispatcher_thread_count: u32 = 0,
    dispatcher_result: NTSTATUS = 0,
    mount_point: ?[*:0]u16 = null,
    mount_handle: ?*anyopaque = null,
    debug_log: u32 = 0,
    op_guard_strategy: u32 = 0,
    op_guard_lock: ?*anyopaque = null,
    um_file_context_is_user_context2: BOOLEAN = 0,
    um_file_context_is_full_context: BOOLEAN = 0,
    um_flags: u16 = 0,
};

// Compile-time ABI layout verification matching WinFsp 2.2 fsctl.h & winfsp.h on x64.
comptime {
    std.debug.assert(@sizeOf(VolumeParams) == 504);
    std.debug.assert(@offsetOf(VolumeParams, "flags") == 0x24);
    std.debug.assert(@offsetOf(VolumeParams, "prefix") == 0x28);
    std.debug.assert(@offsetOf(VolumeParams, "file_system_name") == 0x1a8);
    std.debug.assert(@offsetOf(VolumeParams, "flags_v1") == 456);
    std.debug.assert(@offsetOf(VolumeParams, "volume_info_timeout") == 460);
    std.debug.assert(@offsetOf(VolumeParams, "dir_info_timeout") == 464);
    std.debug.assert(@offsetOf(VolumeParams, "security_timeout") == 468);

    std.debug.assert(@sizeOf(VolumeInfo) == 88);
    std.debug.assert(@offsetOf(VolumeInfo, "volume_label_length") == 16);
    std.debug.assert(@offsetOf(VolumeInfo, "volume_label") == 18);

    std.debug.assert(@sizeOf(FileInfo) == 72);
    std.debug.assert(@offsetOf(FileInfo, "allocation_size") == 8);
    std.debug.assert(@offsetOf(FileInfo, "index_number") == 56);

    std.debug.assert(@sizeOf(DirInfoHeader) == 104);
    std.debug.assert(@offsetOf(DirInfoHeader, "file_info") == 8);
    std.debug.assert(@offsetOf(DirInfoHeader, "padding") == 80);

    std.debug.assert(@sizeOf(StreamInfoHeader) == 24);
    std.debug.assert(@offsetOf(StreamInfoHeader, "stream_size") == 8);
    std.debug.assert(@offsetOf(StreamInfoHeader, "stream_allocation_size") == 16);

    std.debug.assert(@sizeOf(FileFullEaInformation) == 8);
    std.debug.assert(@offsetOf(FileFullEaInformation, "flags") == 4);
    std.debug.assert(@offsetOf(FileFullEaInformation, "ea_name_length") == 5);
    std.debug.assert(@offsetOf(FileFullEaInformation, "ea_value_length") == 6);

    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(IoStatusBlock) == 16);
        std.debug.assert(@sizeOf(OpenFileInfo) == 88);
        std.debug.assert(@offsetOf(OpenFileInfo, "normalized_name") == 72);
        std.debug.assert(@offsetOf(OpenFileInfo, "normalized_name_size") == 80);

        std.debug.assert(@sizeOf(FileSystemInterface) == 512);
        std.debug.assert(@offsetOf(FileSystemInterface, "set_volume_label") == 1 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "read_directory") == 18 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "resolve_reparse_points") == 19 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "get_reparse_point") == 20 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "set_reparse_point") == 21 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "delete_reparse_point") == 22 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "get_stream_info") == 23 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "get_dir_info_by_name") == 24 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "control") == 25 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "set_delete") == 26 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "create_ex") == 27 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "overwrite_ex") == 28 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "get_ea") == 29 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "set_ea") == 30 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "dispatcher_stopped") == 32 * 8);
        std.debug.assert(@sizeOf(DuplicateExtentsData) == 32);
        std.debug.assert(@offsetOf(DuplicateExtentsData, "source_file_offset") == 8);
        std.debug.assert(@offsetOf(DuplicateExtentsData, "target_file_offset") == 16);
        std.debug.assert(@offsetOf(DuplicateExtentsData, "byte_count") == 24);

        std.debug.assert(@sizeOf(FileSystem) == 792);
        std.debug.assert(@offsetOf(FileSystem, "user_context") == 8);
        std.debug.assert(@offsetOf(FileSystem, "volume_name") == 16);
        std.debug.assert(@offsetOf(FileSystem, "volume_handle") == 528);
        std.debug.assert(@offsetOf(FileSystem, "operations") == 552);
        std.debug.assert(@offsetOf(FileSystem, "interface") == 728);
        std.debug.assert(@offsetOf(FileSystem, "mount_point") == 752);
        std.debug.assert(@offsetOf(FileSystem, "op_guard_strategy") == 772);
        std.debug.assert(@offsetOf(FileSystem, "op_guard_lock") == 776);
    }
}

pub const filetime_unix_epoch_diff: u64 = 116444736000000000;

pub fn timespecToFileTime(ts: ondisk.Timespec) u64 {
    if (ts.isZero() or ts.sec < 0) return filetime_unix_epoch_diff;
    const sec_ticks: u64 = @as(u64, @intCast(ts.sec)) * 10_000_000;
    const nsec_ticks: u64 = @as(u64, ts.nsec) / 100;
    return sec_ticks + nsec_ticks + filetime_unix_epoch_diff;
}

/// Converts a Windows FILETIME to Btrfs Timespec, returning null for WinFsp "do not change" sentinels (0, ~0, ~1).
pub fn fileTimeToTimespec(ft: u64) ?ondisk.Timespec {
    if (ft == 0 or ft == std.math.maxInt(u64) or ft == std.math.maxInt(u64) - 1) return null;
    if (ft <= filetime_unix_epoch_diff) return .{ .sec = 0, .nsec = 0 };
    const ticks = ft - filetime_unix_epoch_diff;
    return .{
        .sec = @intCast(ticks / 10_000_000),
        .nsec = @intCast((ticks % 10_000_000) * 100),
    };
}

/// Copies UTF-8 string into fixed UTF-16LE buffer (NUL-terminated if space permits).
/// Returns byte length written excluding NUL.
pub fn copyUtf16Fixed(dst: []u16, s: []const u8) u16 {
    var out_idx: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp <= 0xFFFF) {
            if (out_idx >= dst.len) break;
            dst[out_idx] = @intCast(cp);
            out_idx += 1;
        } else {
            if (out_idx + 1 >= dst.len) break;
            const v = cp - 0x10000;
            dst[out_idx] = @intCast(0xD800 + (v >> 10));
            dst[out_idx + 1] = @intCast(0xDC00 + (v & 0x3FF));
            out_idx += 2;
        }
    }
    if (out_idx < dst.len) dst[out_idx] = 0;
    return @intCast(out_idx * 2);
}

/// Converts a WinFsp path (`\dir\file.txt`) to a Btrfs POSIX path (`/dir/file.txt`).
pub fn winPathToBtrfs(allocator: std.mem.Allocator, win_path: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (win_path.len == 0 or (win_path[0] != '\\' and win_path[0] != '/')) {
        try out.append(allocator, '/');
    }
    for (win_path) |ch| {
        try out.append(allocator, if (ch == '\\') '/' else ch);
    }
    while (out.items.len > 1 and out.items[out.items.len - 1] == '/') {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

/// Converts a Btrfs POSIX path (`/dir/file.txt`) to a WinFsp normalized path (`\dir\file.txt`).
pub fn btrfsPathToWin(allocator: std.mem.Allocator, btrfs_path: []const u8) std.mem.Allocator.Error![]u8 {
    if (btrfs_path.len == 0 or std.mem.eql(u8, btrfs_path, "/")) {
        return allocator.dupe(u8, "\\");
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (btrfs_path[0] != '/') try out.append(allocator, '\\');
    for (btrfs_path) |ch| {
        try out.append(allocator, if (ch == '/') '\\' else ch);
    }
    return out.toOwnedSlice(allocator);
}

pub fn fillFileInfoFull(
    dst: ?*FileInfo,
    src: btrfs.StatInfo,
    name_hint: []const u8,
    sector_size_in: u64,
    xattr_meta: btrfs.XattrMeta,
    hide_dot_files: bool,
    is_dir_symlink: bool,
) void {
    const out = dst orelse return;
    var attrs: u32 = 0;
    var reparse_tag: u32 = 0;
    const is_sym = src.isSymlink();

    if (is_sym) {
        attrs = file_attribute_reparse_point;
        reparse_tag = io_reparse_tag_symlink;
        if (is_dir_symlink or (xattr_meta.has_dos_attrib and (xattr_meta.dos_attrib & file_attribute_directory) != 0)) {
            attrs |= file_attribute_directory;
        }
        if (xattr_meta.has_dos_attrib) {
            attrs |= xattr_meta.dos_attrib & dos_attrib_persist_mask;
        }
    } else if (src.isDir()) {
        attrs = file_attribute_directory;
        if (xattr_meta.has_dos_attrib) {
            attrs |= xattr_meta.dos_attrib & dos_attrib_persist_mask;
        }
    } else {
        if (xattr_meta.has_dos_attrib) {
            attrs = xattr_meta.dos_attrib & dos_attrib_persist_mask;
        } else {
            attrs = file_attribute_archive;
        }
        if ((src.mode & 0o222) == 0) {
            attrs |= file_attribute_readonly;
        }
    }
    if (hide_dot_files and name_hint.len > 0 and name_hint[0] == '.' and !std.mem.eql(u8, name_hint, ".") and !std.mem.eql(u8, name_hint, "..")) {
        attrs |= file_attribute_hidden;
    }
    if (attrs == 0) attrs = file_attribute_normal;

    const zero_size = src.isDir() or is_sym;
    var alloc_size: u64 = 0;
    if (!zero_size and src.size > 0) {
        const ss = if (sector_size_in == 0) 4096 else sector_size_in;
        alloc_size = ((src.size + ss - 1) / ss) * ss;
    }

    const cr_time = if (src.otime.isZero()) src.ctime else src.otime;
    out.* = .{
        .file_attributes = attrs,
        .reparse_tag = reparse_tag,
        .allocation_size = if (zero_size) 0 else alloc_size,
        .file_size = if (zero_size) 0 else src.size,
        .creation_time = timespecToFileTime(cr_time),
        .last_access_time = timespecToFileTime(src.atime),
        .last_write_time = timespecToFileTime(src.mtime),
        .change_time = timespecToFileTime(src.ctime),
        .index_number = (src.subvol_id << 48) | (src.ino & 0x0000FFFFFFFFFFFF),
        .hard_links = 0,
        .ea_size = xattr_meta.ea_size,
    };
}

pub fn fillFileInfoEx(
    dst: ?*FileInfo,
    src: btrfs.StatInfo,
    name_hint: []const u8,
    sector_size_in: u64,
    xattr_meta: btrfs.XattrMeta,
    hide_dot_files: bool,
) void {
    fillFileInfoFull(dst, src, name_hint, sector_size_in, xattr_meta, hide_dot_files, false);
}

pub fn fillFileInfoFromStat(dst: ?*FileInfo, src: btrfs.StatInfo, name_hint: []const u8, sector_size_in: u64) void {
    fillFileInfoEx(dst, src, name_hint, sector_size_in, .{}, false);
}

pub fn fillFileInfo(dst: ?*FileInfo, src: btrfs.FileInfo, sector_size_in: u64) void {
    fillFileInfoFromStat(dst, src.toStatInfo(), src.name, sector_size_in);
}

pub fn mapErrorToNtStatus(err: anyerror) NTSTATUS {
    return switch (err) {
        error.NotFound => status_object_name_not_found,
        error.ParentPathNotFound => status_object_path_not_found,
        error.NotDir => status_not_a_directory,
        error.IsDir => status_file_is_a_directory,
        error.AlreadyExists => status_object_name_collision,
        error.NotEmpty => status_directory_not_empty,
        error.ReadOnlyFs, error.ReadOnly => status_media_write_protected,
        error.NoSpace => status_disk_full,
        error.InvalidPath => status_object_name_invalid,
        error.Unsupported => status_not_supported,
        error.MaintenanceBusy, error.MaintenanceNotRunning => status_device_not_ready,
        error.MaintenanceAccessDenied => status_access_denied,
        error.MaintenanceCancelled => status_cancelled,
        else => status_internal_error,
    };
}

test "WinFsp 2.2 ABI layout assertions, FILETIME roundtrip, and path mapping" {
    // Explicit runtime assertions complementing comptime checks above
    try std.testing.expectEqual(@as(usize, 504), @sizeOf(VolumeParams));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(VolumeInfo));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(FileInfo));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(OpenFileInfo));
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(DirInfoHeader));
    try std.testing.expectEqual(@as(usize, 512), @sizeOf(FileSystemInterface));
    try std.testing.expectEqual(@as(usize, 792), @sizeOf(FileSystem));

    const ts: ondisk.Timespec = .{ .sec = 1796379630, .nsec = 123456700 };
    const ft = timespecToFileTime(ts);
    const rt = fileTimeToTimespec(ft).?;
    try std.testing.expectEqual(ts.sec, rt.sec);
    try std.testing.expectEqual(ts.nsec, rt.nsec);

    try std.testing.expect(fileTimeToTimespec(0) == null);
    try std.testing.expect(fileTimeToTimespec(std.math.maxInt(u64)) == null);
    try std.testing.expect(fileTimeToTimespec(std.math.maxInt(u64) - 1) == null);

    const alloc = std.testing.allocator;
    const p1 = try winPathToBtrfs(alloc, "\\a\\b\\c.txt");
    defer alloc.free(p1);
    try std.testing.expectEqualStrings("/a/b/c.txt", p1);

    const p2 = try winPathToBtrfs(alloc, "\\");
    defer alloc.free(p2);
    try std.testing.expectEqualStrings("/", p2);

    const w1 = try btrfsPathToWin(alloc, "/a/b/c.txt");
    defer alloc.free(w1);
    try std.testing.expectEqualStrings("\\a\\b\\c.txt", w1);

    try std.testing.expectEqual(status_object_name_not_found, mapErrorToNtStatus(btrfs.FsError.NotFound));
    try std.testing.expectEqual(status_directory_not_empty, mapErrorToNtStatus(btrfs.FsError.NotEmpty));
    try std.testing.expectEqual(status_media_write_protected, mapErrorToNtStatus(btrfs.FsError.ReadOnlyFs));
}
