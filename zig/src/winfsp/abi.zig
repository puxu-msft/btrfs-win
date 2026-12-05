const std = @import("std");
const btrfs = @import("../btrfs/btrfs.zig");
const ondisk = btrfs.ondisk;

pub const NTSTATUS = u32;
pub const BOOLEAN = u8;

// NTSTATUS constants used by WinFsp callbacks.
pub const status_success: NTSTATUS = 0x00000000;
pub const status_buffer_overflow: NTSTATUS = 0x80000005;
pub const status_invalid_parameter: NTSTATUS = 0xC000000D;
pub const status_invalid_device_request: NTSTATUS = 0xC0000010;
pub const status_end_of_file: NTSTATUS = 0xC0000011;
pub const status_access_denied: NTSTATUS = 0xC0000022;
pub const status_buffer_too_small: NTSTATUS = 0xC0000023;

// Windows FSCTL / WinFsp IOCTL codes for zero-copy Reflink extent cloning.
pub const fsctl_duplicate_extents_to_file: u32 = 0x00098344;
// Custom METHOD_BUFFERED DeviceControl codes (DeviceType bit 0x8000 set so WinFsp FSD forwards them).
pub const ioctl_btrfs_duplicate_extents: u32 = 0x80098344;
pub const ioctl_btrfs_clone_range: u32 = 0x80422004;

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
pub const status_file_is_a_directory: NTSTATUS = 0xC00000BA;
pub const status_not_supported: NTSTATUS = 0xC00000BB;
pub const status_directory_not_empty: NTSTATUS = 0xC0000101;
pub const status_not_a_directory: NTSTATUS = 0xC0000103;
pub const status_internal_error: NTSTATUS = 0xC00000E5;

// Win32 file attributes.
pub const file_attribute_readonly: u32 = 0x00000001;
pub const file_attribute_hidden: u32 = 0x00000002;
pub const file_attribute_system: u32 = 0x00000004;
pub const file_attribute_directory: u32 = 0x00000010;
pub const file_attribute_archive: u32 = 0x00000020;
pub const file_attribute_normal: u32 = 0x00000080;
pub const invalid_file_attributes: u32 = 0xFFFFFFFF;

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

pub const disk_device_name_w = std.unicode.utf8ToUtf16LeStringLiteral("WinFsp.Disk");
pub const fsp_fsctl_transact_kind_count: usize = 22;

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

/// FSP_FILE_SYSTEM_INTERFACE (64 function pointers = 512 bytes on x64).
pub const FileSystemInterface = extern struct {
    get_volume_info: ?*const fn (*FileSystem, *VolumeInfo) callconv(.winapi) NTSTATUS = null, // 0
    set_volume_label: ?*const anyopaque = null, // 1
    get_security_by_name: ?*const fn (*FileSystem, [*:0]const u16, ?*u32, ?[*]u8, ?*usize) callconv(.winapi) NTSTATUS = null, // 2
    create: ?*const fn (*FileSystem, [*:0]const u16, u32, u32, u32, ?*anyopaque, u64, *?*anyopaque, ?*OpenFileInfo) callconv(.winapi) NTSTATUS = null, // 3
    open: ?*const fn (*FileSystem, [*:0]const u16, u32, u32, *?*anyopaque, ?*OpenFileInfo) callconv(.winapi) NTSTATUS = null, // 4
    overwrite: ?*const fn (*FileSystem, ?*anyopaque, u32, BOOLEAN, u64, ?*FileInfo) callconv(.winapi) NTSTATUS = null, // 5
    cleanup: ?*const fn (*FileSystem, ?*anyopaque, ?[*:0]const u16, u32) callconv(.winapi) void = null, // 6
    close: ?*const fn (*FileSystem, ?*anyopaque) callconv(.winapi) void = null, // 7
    read: ?*const fn (*FileSystem, ?*anyopaque, [*]u8, u64, u32, *u32) callconv(.winapi) NTSTATUS = null, // 8
    write: ?*const fn (*FileSystem, ?*anyopaque, [*]const u8, u64, u32, BOOLEAN, BOOLEAN, *u32, ?*FileInfo) callconv(.winapi) NTSTATUS = null, // 9
    flush: ?*const fn (*FileSystem, ?*anyopaque, ?*FileInfo) callconv(.winapi) NTSTATUS = null, // 10
    get_file_info: ?*const fn (*FileSystem, ?*anyopaque, *FileInfo) callconv(.winapi) NTSTATUS = null, // 11
    set_basic_info: ?*const fn (*FileSystem, ?*anyopaque, u32, u64, u64, u64, u64, ?*FileInfo) callconv(.winapi) NTSTATUS = null, // 12
    set_file_size: ?*const fn (*FileSystem, ?*anyopaque, u64, BOOLEAN, ?*FileInfo) callconv(.winapi) NTSTATUS = null, // 13
    can_delete: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16) callconv(.winapi) NTSTATUS = null, // 14
    rename: ?*const fn (*FileSystem, ?*anyopaque, [*:0]const u16, [*:0]const u16, BOOLEAN) callconv(.winapi) NTSTATUS = null, // 15
    get_security: ?*const fn (*FileSystem, ?*anyopaque, ?[*]u8, ?*usize) callconv(.winapi) NTSTATUS = null, // 16
    set_security: ?*const fn (*FileSystem, ?*anyopaque, u32, ?*anyopaque) callconv(.winapi) NTSTATUS = null, // 17
    read_directory: ?*const fn (*FileSystem, ?*anyopaque, ?[*:0]const u16, ?[*:0]const u16, [*]u8, u32, *u32) callconv(.winapi) NTSTATUS = null, // 18
    resolve_reparse_points: ?*const anyopaque = null, // 19
    get_reparse_point: ?*const anyopaque = null, // 20
    set_reparse_point: ?*const anyopaque = null, // 21
    delete_reparse_point: ?*const anyopaque = null, // 22
    get_stream_info: ?*const anyopaque = null, // 23
    get_dir_info_by_name: ?*const anyopaque = null, // 24
    control: ?*const fn (*FileSystem, ?*anyopaque, u32, ?*const anyopaque, u32, ?*anyopaque, u32, *u32) callconv(.winapi) NTSTATUS = null, // 25
    set_delete: ?*const anyopaque = null, // 26
    create_ex: ?*const anyopaque = null, // 27
    overwrite_ex: ?*const anyopaque = null, // 28
    get_ea: ?*const anyopaque = null, // 29
    set_ea: ?*const anyopaque = null, // 30
    obsolete0: ?*const anyopaque = null, // 31
    dispatcher_stopped: ?*const fn (*FileSystem, BOOLEAN) callconv(.winapi) void = null, // 32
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

    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(OpenFileInfo) == 88);
        std.debug.assert(@offsetOf(OpenFileInfo, "normalized_name") == 72);
        std.debug.assert(@offsetOf(OpenFileInfo, "normalized_name_size") == 80);

        std.debug.assert(@sizeOf(FileSystemInterface) == 512);
        std.debug.assert(@offsetOf(FileSystemInterface, "read_directory") == 18 * 8);
        std.debug.assert(@offsetOf(FileSystemInterface, "control") == 25 * 8);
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

pub fn fillFileInfoFromStat(dst: ?*FileInfo, src: btrfs.StatInfo, name_hint: []const u8, sector_size_in: u64) void {
    const out = dst orelse return;
    var attrs: u32 = 0;
    if (src.isDir()) {
        attrs |= file_attribute_directory;
    } else {
        attrs |= file_attribute_archive;
    }
    if (!src.isDir() and (src.mode & 0o222) == 0) {
        attrs |= file_attribute_readonly;
    }
    if (name_hint.len > 0 and name_hint[0] == '.' and !std.mem.eql(u8, name_hint, ".") and !std.mem.eql(u8, name_hint, "..")) {
        attrs |= file_attribute_hidden;
    }
    if (attrs == 0) attrs = file_attribute_normal;

    var alloc_size: u64 = 0;
    if (!src.isDir() and src.size > 0) {
        const ss = if (sector_size_in == 0) 4096 else sector_size_in;
        alloc_size = ((src.size + ss - 1) / ss) * ss;
    }

    const cr_time = if (src.otime.isZero()) src.ctime else src.otime;
    out.* = .{
        .file_attributes = attrs,
        .reparse_tag = 0,
        .allocation_size = if (src.isDir()) 0 else alloc_size,
        .file_size = if (src.isDir()) 0 else src.size,
        .creation_time = timespecToFileTime(cr_time),
        .last_access_time = timespecToFileTime(src.atime),
        .last_write_time = timespecToFileTime(src.mtime),
        .change_time = timespecToFileTime(src.ctime),
        .index_number = (src.subvol_id << 48) | (src.ino & 0x0000FFFFFFFFFFFF),
        .hard_links = 0,
        .ea_size = 0,
    };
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
