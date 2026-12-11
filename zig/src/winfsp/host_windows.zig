const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const btrfs = @import("../btrfs/btrfs.zig");
const btrfs_metrics = btrfs.metrics;
const abi = @import("abi.zig");
const dir_case_cache = @import("dir_case_cache.zig");
const uid_map_mod = @import("uid_map.zig");
const live_upgrade = @import("live_upgrade.zig");

const winfsp_dll_name = switch (builtin.cpu.arch) {
    .aarch64 => "winfsp-a64.dll",
    .x86 => "winfsp-x86.dll",
    else => "winfsp-x64.dll",
};

const HANDLE = std.os.windows.HANDLE;
const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
const HMODULE = *anyopaque;
const HKEY = *anyopaque;
const DWORD = u32;
const BOOL = i32;
const LONG = i32;

const HKEY_LOCAL_MACHINE: HKEY = @ptrFromInt(0x80000002);
const KEY_QUERY_VALUE: DWORD = 0x0001;
const KEY_WOW64_32KEY: DWORD = 0x0200;
const REG_SZ: DWORD = 1;
const REG_EXPAND_SZ: DWORD = 2;
const SDDL_REVISION_1: DWORD = 1;
const INFINITE: DWORD = 0xFFFFFFFF;

const GENERIC_READ: DWORD = 0x80000000;
const GENERIC_WRITE: DWORD = 0x40000000;
const FILE_SHARE_READ: DWORD = 0x00000001;
const FILE_SHARE_WRITE: DWORD = 0x00000002;
const FILE_SHARE_DELETE: DWORD = 0x00000004;
const OPEN_EXISTING: DWORD = 3;
const FILE_ATTRIBUTE_NORMAL: DWORD = 0x00000080;
const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
const PROCESS_DUP_HANDLE: DWORD = 0x0040;
const DUPLICATE_SAME_ACCESS: DWORD = 0x00000002;
const ERROR_IO_PENDING: DWORD = 997;
const ERROR_OPERATION_ABORTED: DWORD = 995;

const WinOverlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    h_event: ?HANDLE = null,
};

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateEventW(lpAttr: ?*anyopaque, bManualReset: BOOL, bInitialState: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn ResetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) DWORD;
extern "kernel32" fn DeviceIoControl(
    hDevice: HANDLE,
    dwIoControlCode: DWORD,
    lpInBuffer: ?*const anyopaque,
    nInBufferSize: DWORD,
    lpOutBuffer: ?*anyopaque,
    nOutBufferSize: DWORD,
    lpBytesReturned: ?*DWORD,
    lpOverlapped: ?*WinOverlapped,
) callconv(.winapi) BOOL;
extern "kernel32" fn GetOverlappedResult(
    hFile: HANDLE,
    lpOverlapped: *WinOverlapped,
    lpNumberOfBytesTransferred: *DWORD,
    bWait: BOOL,
) callconv(.winapi) BOOL;
extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: DWORD,
    dwShareMode: DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: DWORD,
    dwFlagsAndAttributes: DWORD,
    hTemplateFile: ?HANDLE,
) callconv(.winapi) HANDLE;
extern "kernel32" fn FlushFileBuffers(hFile: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetFinalPathNameByHandleW(hFile: HANDLE, lpszFilePath: [*]u16, cchFilePath: DWORD, dwFlags: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn OpenProcess(dwDesiredAccess: DWORD, bInheritHandle: BOOL, dwProcessId: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn DuplicateHandle(
    hSourceProcessHandle: HANDLE,
    hSourceHandle: HANDLE,
    hTargetProcessHandle: HANDLE,
    lpTargetHandle: *HANDLE,
    dwDesiredAccess: DWORD,
    bInheritHandle: BOOL,
    dwOptions: DWORD,
) callconv(.winapi) BOOL;

extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: DWORD, samDesired: DWORD, phkResult: *HKEY) callconv(.winapi) LONG;
extern "advapi32" fn RegQueryValueExW(hKey: HKEY, lpValueName: [*:0]const u16, lpReserved: ?*DWORD, lpType: ?*DWORD, lpData: ?[*]u8, lpcbData: ?*DWORD) callconv(.winapi) LONG;
extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(.winapi) LONG;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(
    StringSecurityDescriptor: [*:0]const u16,
    StringSDRevision: DWORD,
    SecurityDescriptor: *?*anyopaque,
    SecurityDescriptorSize: ?*DWORD,
) callconv(.winapi) BOOL;
extern "advapi32" fn IsValidSecurityDescriptor(pSecurityDescriptor: *const anyopaque) callconv(.winapi) BOOL;
extern "advapi32" fn GetSecurityDescriptorLength(pSecurityDescriptor: *const anyopaque) callconv(.winapi) DWORD;
extern "advapi32" fn MakeSelfRelativeSD(
    pAbsoluteSecurityDescriptor: *const anyopaque,
    pSelfRelativeSecurityDescriptor: ?*anyopaque,
    lpdwBufferLength: *DWORD,
) callconv(.winapi) BOOL;

pub const MountOptions = struct {
    mount_point: []const u8 = "",
    unc_prefix: []const u8 = "",
    volume_name: []const u8 = "",
    read_only: bool = false,
    writeback: bool = true,
    sync_mode: bool = false,
    discard: bool = false,
    compress: u8 = btrfs.constants.compress_none,
    flush_interval_ms: u64 = 5000,
    hide_dot_files: bool = false,
    case_sensitive: bool = false,
    enable_streams: bool = true,
    ads_layout: btrfs.AdsLayout = .default,
    enable_acl: bool = false,
    default_uid: ?u32 = null,
    default_gid: ?u32 = null,
    uid_map_path: []const u8 = "",
    uid_map: ?*uid_map_mod.UidMap = null,
    debug_log: bool = false,
    file_info_timeout_ms: ?u32 = null,
    dir_case_cache_max_dirs: usize = dir_case_cache.DirCaseCache.default_max_dirs,
    dir_case_cache_max_entries: usize = dir_case_cache.DirCaseCache.default_max_total_entries,
    enable_live_upgrade: bool = true,
};

pub const VolumeParamOpts = struct {
    unc_prefix: []const u8 = "",
    case_sensitive: bool = false,
    enable_streams: bool = true,
    enable_acl: bool = false,
    file_info_timeout_ms: ?u32 = null,
};

pub const WinFspError = error{
    WinFspNotFound,
    MissingExport,
    SecurityDescriptorFailed,
    CreateFileSystemFailed,
    SetMountPointFailed,
    StartDispatcherFailed,
    EventCreationFailed,
    InvalidPath,
    InvalidUncPrefix,
    UncPrefixTooLong,
    LiveUpgradeUnsupported,
    LiveUpgradeNotActive,
    HandleDuplicateFailed,
    OutOfMemory,
};

const FnFsCreate = *const fn ([*:0]const u16, *const abi.VolumeParams, *const abi.FileSystemInterface, *?*abi.FileSystem) callconv(.winapi) abi.NTSTATUS;
const FnFsDelete = *const fn (*abi.FileSystem) callconv(.winapi) void;
const FnFsSetMountPoint = *const fn (*abi.FileSystem, ?[*:0]const u16) callconv(.winapi) abi.NTSTATUS;
const FnFsRemoveMountPoint = *const fn (*abi.FileSystem) callconv(.winapi) void;
const FnFsStartDispatcher = *const fn (*abi.FileSystem, u32) callconv(.winapi) abi.NTSTATUS;
const FnFsStopDispatcher = *const fn (*abi.FileSystem) callconv(.winapi) void;
const FnFsAddDirInfo = *const fn (?*const anyopaque, [*]u8, u32, *u32) callconv(.winapi) abi.BOOLEAN;
const FnFsAddEa = *const fn (?*const anyopaque, [*]u8, u32, *u32) callconv(.winapi) abi.BOOLEAN;
const FnFsAddStreamInfo = *const fn (?*const anyopaque, [*]u8, u32, *u32) callconv(.winapi) abi.BOOLEAN;
const FnGetReparseByName = *const fn (*abi.FileSystem, ?*anyopaque, [*:0]const u16, abi.BOOLEAN, ?[*]u8, ?*usize) callconv(.winapi) abi.NTSTATUS;
const FnFsFindReparsePoint = *const fn (*abi.FileSystem, FnGetReparseByName, ?*anyopaque, [*:0]const u16, ?*u32) callconv(.winapi) abi.BOOLEAN;
const FnFsResolveReparsePoints = *const fn (*abi.FileSystem, FnGetReparseByName, ?*anyopaque, [*:0]const u16, u32, abi.BOOLEAN, *abi.IoStatusBlock, ?*anyopaque, ?*usize) callconv(.winapi) abi.NTSTATUS;
const FnSetSecurityDescriptor = *const fn (*const anyopaque, u32, *const anyopaque, *?*anyopaque) callconv(.winapi) abi.NTSTATUS;
const FnDeleteSecurityDescriptor = *const fn (?*anyopaque, ?*const anyopaque) callconv(.winapi) void;
const FnFsMountPointF = *const fn (*abi.FileSystem) callconv(.winapi) ?[*:0]const u16;
const FnFsSetGuardStrategyF = *const fn (*abi.FileSystem, u32) callconv(.winapi) void;
const FnFsSetDebugLogF = *const fn (*abi.FileSystem, u32) callconv(.winapi) void;

// Plan D low-level Fsctl / Mount / Op marshaller exports (WinFsp 2.x ABI)
const FnFsctlStop0 = *const fn (HANDLE) callconv(.winapi) abi.NTSTATUS;
const FnFsctlStop = *const fn (HANDLE) callconv(.winapi) abi.NTSTATUS;
const FnFsctlServiceVersion = *const fn (*u32) callconv(.winapi) abi.NTSTATUS;
const FnMountRemove = *const fn (*abi.FspMountDesc) callconv(.winapi) abi.NTSTATUS;
const FnFsOp = *const fn (*abi.FileSystem, *anyopaque, *anyopaque) callconv(.winapi) abi.NTSTATUS;

pub const WinFspApi = struct {
    module: HMODULE,
    fs_create: FnFsCreate,
    fs_delete: FnFsDelete,
    fs_set_mount_point: FnFsSetMountPoint,
    fs_remove_mount_point: FnFsRemoveMountPoint,
    fs_start_dispatcher: FnFsStartDispatcher,
    fs_stop_dispatcher: FnFsStopDispatcher,
    fs_add_dir_info: FnFsAddDirInfo,
    fs_add_ea: FnFsAddEa,
    fs_add_stream_info: FnFsAddStreamInfo,
    fs_find_reparse_point: ?FnFsFindReparsePoint = null,
    fs_resolve_reparse_points: ?FnFsResolveReparsePoints = null,
    fsp_set_sd: ?FnSetSecurityDescriptor = null,
    fsp_delete_sd: ?FnDeleteSecurityDescriptor = null,
    fs_mount_point_f: ?FnFsMountPointF,
    fs_set_guard_strategy_f: ?FnFsSetGuardStrategyF,
    fs_set_debug_log_f: ?FnFsSetDebugLogF,

    // Plan D live-upgrade exports & ABI gate
    fsctl_stop0: ?FnFsctlStop0 = null,
    fsctl_stop: ?FnFsctlStop = null,
    fsctl_service_version: ?FnFsctlServiceVersion = null,
    mount_remove: ?FnMountRemove = null,
    op_enter: ?*const anyopaque = null,
    op_leave: ?*const anyopaque = null,
    operations: [abi.fsp_fsctl_transact_kind_count]?*const anyopaque = @splat(null),
    service_version: u32 = 0,
    transact_control_code: u32 = abi.fsp_ioctl_transact_code,
    live_upgrade_supported: bool = false,
    live_upgrade_fallback_reason: []const u8 = "",
};

fn getProc(comptime T: type, mod: HMODULE, name: [*:0]const u8) WinFspError!T {
    const p = GetProcAddress(mod, name) orelse return WinFspError.MissingExport;
    return @ptrCast(@alignCast(p));
}

fn getProcOpt(comptime T: type, mod: HMODULE, name: [*:0]const u8) ?T {
    const p = GetProcAddress(mod, name) orelse return null;
    return @ptrCast(@alignCast(p));
}

fn queryInstallDirFromReg(allocator: std.mem.Allocator, subkey: [*:0]const u16, sam: DWORD) ?[]u16 {
    var hkey: HKEY = undefined;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, subkey, 0, sam, &hkey) != 0) return null;
    defer _ = RegCloseKey(hkey);

    const val_name = std.unicode.utf8ToUtf16LeStringLiteral("InstallDir");
    var reg_type: DWORD = 0;
    var byte_len: DWORD = 0;
    if (RegQueryValueExW(hkey, val_name, null, &reg_type, null, &byte_len) != 0 or byte_len == 0) return null;
    if (reg_type != REG_SZ and reg_type != REG_EXPAND_SZ) return null;

    const u16_count = (byte_len + 1) / 2;
    const buf = allocator.alloc(u16, u16_count) catch return null;
    var out_len = byte_len;
    if (RegQueryValueExW(hkey, val_name, null, &reg_type, @ptrCast(buf.ptr), &out_len) != 0) {
        allocator.free(buf);
        return null;
    }
    var end: usize = out_len / 2;
    while (end > 0 and buf[end - 1] == 0) : (end -= 1) {}
    const trimmed = allocator.realloc(buf, end) catch buf[0..end];
    return trimmed;
}

/// Loads the architecture-matching WinFsp DLL (`winfsp-a64.dll` on ARM64, `winfsp-x64.dll` on x64):
/// 1. Standard LoadLibraryW(winfsp_dll_name) (PATH / System32);
/// 2. HKLM\SOFTWARE\WOW6432Node\WinFsp\InstallDir + \bin\<winfsp_dll_name>;
/// 3. Standard fallback install paths.
fn loadWinFspApi(allocator: std.mem.Allocator) WinFspError!WinFspApi {
    var mod_opt: ?HMODULE = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral(winfsp_dll_name));

    if (mod_opt == null) {
        const reg_specs = [_]struct { key: [*:0]const u16, sam: DWORD }{
            .{ .key = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\WOW6432Node\\WinFsp"), .sam = KEY_QUERY_VALUE },
            .{ .key = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\WinFsp"), .sam = KEY_QUERY_VALUE | KEY_WOW64_32KEY },
            .{ .key = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\WinFsp"), .sam = KEY_QUERY_VALUE },
        };
        const suffix = std.unicode.utf8ToUtf16LeStringLiteral("bin\\" ++ winfsp_dll_name);
        for (reg_specs) |spec| {
            if (queryInstallDirFromReg(allocator, spec.key, spec.sam)) |install_dir| {
                defer allocator.free(install_dir);
                if (install_dir.len == 0) continue;
                const need_sep = install_dir[install_dir.len - 1] != '\\';
                const full = allocator.allocSentinel(u16, install_dir.len + (if (need_sep) @as(usize, 1) else 0) + suffix.len, 0) catch continue;
                defer allocator.free(full);
                @memcpy(full[0..install_dir.len], install_dir);
                var pos = install_dir.len;
                if (need_sep) {
                    full[pos] = '\\';
                    pos += 1;
                }
                @memcpy(full[pos .. pos + suffix.len], suffix);
                mod_opt = LoadLibraryW(full.ptr);
                if (mod_opt != null) break;
            }
        }
    }

    if (mod_opt == null) {
        const fallbacks = [_][*:0]const u16{
            std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files (x86)\\WinFsp\\bin\\" ++ winfsp_dll_name),
            std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\WinFsp\\bin\\" ++ winfsp_dll_name),
        };
        for (fallbacks) |fb| {
            mod_opt = LoadLibraryW(fb);
            if (mod_opt != null) break;
        }
    }

    const mod = mod_opt orelse return WinFspError.WinFspNotFound;
    var api: WinFspApi = .{
        .module = mod,
        .fs_create = try getProc(FnFsCreate, mod, "FspFileSystemCreate"),
        .fs_delete = try getProc(FnFsDelete, mod, "FspFileSystemDelete"),
        .fs_set_mount_point = try getProc(FnFsSetMountPoint, mod, "FspFileSystemSetMountPoint"),
        .fs_remove_mount_point = try getProc(FnFsRemoveMountPoint, mod, "FspFileSystemRemoveMountPoint"),
        .fs_start_dispatcher = try getProc(FnFsStartDispatcher, mod, "FspFileSystemStartDispatcher"),
        .fs_stop_dispatcher = try getProc(FnFsStopDispatcher, mod, "FspFileSystemStopDispatcher"),
        .fs_add_dir_info = try getProc(FnFsAddDirInfo, mod, "FspFileSystemAddDirInfo"),
        .fs_add_ea = getProcOpt(FnFsAddEa, mod, "FspFileSystemAddEa") orelse abi.appendEaToBuffer,
        .fs_add_stream_info = getProcOpt(FnFsAddStreamInfo, mod, "FspFileSystemAddStreamInfo") orelse abi.appendStreamInfoToBuffer,
        .fs_find_reparse_point = getProcOpt(FnFsFindReparsePoint, mod, "FspFileSystemFindReparsePoint"),
        .fs_resolve_reparse_points = getProcOpt(FnFsResolveReparsePoints, mod, "FspFileSystemResolveReparsePoints"),
        .fsp_set_sd = getProcOpt(FnSetSecurityDescriptor, mod, "FspSetSecurityDescriptor"),
        .fsp_delete_sd = getProcOpt(FnDeleteSecurityDescriptor, mod, "FspDeleteSecurityDescriptor"),
        .fs_mount_point_f = getProcOpt(FnFsMountPointF, mod, "FspFileSystemMountPointF"),
        .fs_set_guard_strategy_f = getProcOpt(FnFsSetGuardStrategyF, mod, "FspFileSystemSetOperationGuardStrategyF"),
        .fs_set_debug_log_f = getProcOpt(FnFsSetDebugLogF, mod, "FspFileSystemSetDebugLogF"),
        .fsctl_stop0 = getProcOpt(FnFsctlStop0, mod, "FspFsctlStop0"),
        .fsctl_stop = getProcOpt(FnFsctlStop, mod, "FspFsctlStop"),
        .fsctl_service_version = getProcOpt(FnFsctlServiceVersion, mod, "FspFsctlServiceVersion"),
        .mount_remove = getProcOpt(FnMountRemove, mod, "FspMountRemove"),
        .op_enter = GetProcAddress(mod, "FspFileSystemOpEnter"),
        .op_leave = GetProcAddress(mod, "FspFileSystemOpLeave"),
    };

    api.operations[1] = GetProcAddress(mod, "FspFileSystemOpCreate");
    api.operations[2] = GetProcAddress(mod, "FspFileSystemOpOverwrite");
    api.operations[3] = GetProcAddress(mod, "FspFileSystemOpCleanup");
    api.operations[4] = GetProcAddress(mod, "FspFileSystemOpClose");
    api.operations[5] = GetProcAddress(mod, "FspFileSystemOpRead");
    api.operations[6] = GetProcAddress(mod, "FspFileSystemOpWrite");
    api.operations[7] = GetProcAddress(mod, "FspFileSystemOpQueryInformation");
    api.operations[8] = GetProcAddress(mod, "FspFileSystemOpSetInformation");
    api.operations[9] = GetProcAddress(mod, "FspFileSystemOpQueryEa");
    api.operations[10] = GetProcAddress(mod, "FspFileSystemOpSetEa");
    api.operations[11] = GetProcAddress(mod, "FspFileSystemOpFlushBuffers");
    api.operations[12] = GetProcAddress(mod, "FspFileSystemOpQueryVolumeInformation");
    api.operations[13] = GetProcAddress(mod, "FspFileSystemOpSetVolumeInformation");
    api.operations[14] = GetProcAddress(mod, "FspFileSystemOpQueryDirectory");
    api.operations[15] = GetProcAddress(mod, "FspFileSystemOpFileSystemControl");
    api.operations[16] = GetProcAddress(mod, "FspFileSystemOpDeviceControl");
    api.operations[19] = GetProcAddress(mod, "FspFileSystemOpQuerySecurity");
    api.operations[20] = GetProcAddress(mod, "FspFileSystemOpSetSecurity");
    api.operations[21] = GetProcAddress(mod, "FspFileSystemOpQueryStreamInformation");

    var ver: u32 = 0;
    if (api.fsctl_service_version) |sv_fn| {
        _ = sv_fn(&ver);
    }
    api.service_version = ver;
    api.transact_control_code = if (ver >= 0x0001000B) abi.fsp_ioctl_transact_code else abi.fsp_fsctl_transact_code;

    // Evaluate WinFsp 2.x Plan D ABI support gate.
    const required_ops = [_]usize{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 19, 20, 21 };
    if (@sizeOf(abi.FileSystem) != 792) {
        api.live_upgrade_supported = false;
        api.live_upgrade_fallback_reason = "unexpected sizeof(FileSystem) != 792";
    } else if (ver < 0x00020000 or ver >= 0x00030000) {
        api.live_upgrade_supported = false;
        api.live_upgrade_fallback_reason = "WinFsp service version outside verified 2.x ABI range";
    } else if (api.fsctl_stop0 == null or api.fsctl_stop == null or api.mount_remove == null or api.op_enter == null or api.op_leave == null) {
        api.live_upgrade_supported = false;
        api.live_upgrade_fallback_reason = "WinFsp DLL missing FspFsctlStop*/FspMountRemove/FspFileSystemOpEnter/Leave exports";
    } else {
        var all_ops = true;
        for (required_ops) |k| {
            if (api.operations[k] == null) {
                all_ops = false;
                break;
            }
        }
        api.live_upgrade_supported = all_ops;
        if (!all_ops) {
            api.live_upgrade_fallback_reason = "WinFsp DLL missing required FspFileSystemOp* exports";
        }
    }
    return api;
}

/// Public ABI probe helper for tests and standby prewarm.
pub fn probeLiveUpgradeAbi(allocator: std.mem.Allocator) WinFspError!struct {
    supported: bool,
    service_version: u32,
    fallback_reason: []const u8,
} {
    const api = try loadWinFspApi(allocator);
    return .{
        .supported = api.live_upgrade_supported,
        .service_version = api.service_version,
        .fallback_reason = api.live_upgrade_fallback_reason,
    };
}

fn buildDefaultSD(allocator: std.mem.Allocator) WinFspError![]u8 {
    const sddl = std.unicode.utf8ToUtf16LeStringLiteral("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;WD)");
    var sd_ptr: ?*anyopaque = null;
    var sd_len: DWORD = 0;
    if (ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, &sd_ptr, &sd_len) == 0 or sd_ptr == null or sd_len == 0) {
        return WinFspError.SecurityDescriptorFailed;
    }
    defer _ = LocalFree(sd_ptr);

    const out = allocator.alloc(u8, sd_len) catch return WinFspError.OutOfMemory;
    const src: [*]const u8 = @ptrCast(sd_ptr.?);
    @memcpy(out, src[0..sd_len]);
    return out;
}

/// Validates that `raw` is a well-formed, bounded self-relative Windows Security Descriptor
/// whose Owner/Group SIDs and DACL/SACL ACLs + ACEs all lie strictly within `raw.len` (ZIG-WIN-ACL-READ).
fn validateSelfRelativeSdBytes(raw: []const u8) bool {
    if (raw.len < 20 or raw.len > 65536) return false;
    if (raw[0] != 1) return false; // SECURITY_DESCRIPTOR_REVISION == 1
    const control = std.mem.readInt(u16, raw[2..4], .little);
    const se_self_relative: u16 = 0x8000;
    if ((control & se_self_relative) == 0) return false;

    const owner_off: usize = std.mem.readInt(u32, raw[4..8], .little);
    const group_off: usize = std.mem.readInt(u32, raw[8..12], .little);
    const sacl_off: usize = std.mem.readInt(u32, raw[12..16], .little);
    const dacl_off: usize = std.mem.readInt(u32, raw[16..20], .little);

    const checkSid = struct {
        fn ok(buf: []const u8, off: usize) bool {
            if (off == 0) return true;
            if (off < 20 or (off & 3) != 0 or off + 8 > buf.len) return false;
            if (buf[off] != 1) return false; // SID_REVISION == 1
            const sub_cnt: usize = buf[off + 1];
            if (sub_cnt > 15) return false; // SID_MAX_SUB_AUTHORITIES
            return off + 8 + sub_cnt * 4 <= buf.len;
        }
    }.ok;

    const checkAcl = struct {
        fn ok(buf: []const u8, off: usize) bool {
            if (off == 0) return true;
            if (off < 20 or (off & 3) != 0 or off + 8 > buf.len) return false;
            const acl_rev = buf[off];
            if (acl_rev != 2 and acl_rev != 4) return false; // ACL_REVISION / ACL_REVISION_DS
            const acl_size: usize = std.mem.readInt(u16, buf[off + 2 ..][0..2], .little);
            const ace_count: usize = std.mem.readInt(u16, buf[off + 4 ..][0..2], .little);
            if (acl_size < 8 or off + acl_size > buf.len) return false;
            var pos: usize = 8;
            for (0..ace_count) |_| {
                if (pos + 4 > acl_size) return false;
                const ace_size: usize = std.mem.readInt(u16, buf[off + pos + 2 ..][0..2], .little);
                if (ace_size < 4 or pos + ace_size > acl_size) return false;
                pos += ace_size;
            }
            return true;
        }
    }.ok;

    if (!checkSid(raw, owner_off) or !checkSid(raw, group_off)) return false;
    if (!checkAcl(raw, sacl_off) or !checkAcl(raw, dacl_off)) return false;
    if (IsValidSecurityDescriptor(raw.ptr) == 0) return false;
    const win_len = GetSecurityDescriptorLength(raw.ptr);
    if (win_len < 20 or win_len > raw.len) return false;
    return true;
}

/// Validates and converts an absolute or self-relative Windows Security Descriptor into self-relative bytes.
/// Strictly returns an error on invalid descriptors (never silently falls back to permissive SDs).
fn serializeSelfRelativeSD(allocator: std.mem.Allocator, sd_ptr: *const anyopaque) ![]u8 {
    if (IsValidSecurityDescriptor(sd_ptr) == 0) return error.InvalidSecurityDescriptor;
    var need: DWORD = 0;
    _ = MakeSelfRelativeSD(sd_ptr, null, &need);
    if (need == 0) {
        const sd_len = GetSecurityDescriptorLength(sd_ptr);
        if (sd_len < 20) return error.InvalidSecurityDescriptor;
        const out = try allocator.alloc(u8, sd_len);
        errdefer allocator.free(out);
        const src: [*]const u8 = @ptrCast(sd_ptr);
        @memcpy(out, src[0..sd_len]);
        if (!validateSelfRelativeSdBytes(out)) return error.InvalidSecurityDescriptor;
        return out;
    }
    const out = try allocator.alloc(u8, need);
    errdefer allocator.free(out);
    var out_len: DWORD = need;
    if (MakeSelfRelativeSD(sd_ptr, out.ptr, &out_len) == 0 or out_len < 20) {
        return error.InvalidSecurityDescriptor;
    }
    const final_buf = if (out_len < out.len)
        (allocator.realloc(out, out_len) catch out[0..out_len])
    else
        out;
    if (!validateSelfRelativeSdBytes(final_buf)) return error.InvalidSecurityDescriptor;
    return final_buf;
}

/// Pre-sorted, pre-encoded directory entry row cached on directory FileNode for O(1) paginated ReadDirectory.
const DirRow = struct {
    name: []u8,
    name_u16: []u16,
    file_info: abi.FileInfo,

    fn deinit(self: *DirRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.name_u16);
    }
};

const DirSnapshot = struct {
    rows: []DirRow = &.{},
    last_idx: ?usize = null,

    fn deinit(self: *DirSnapshot, allocator: std.mem.Allocator) void {
        for (self.rows) |*r| r.deinit(allocator);
        if (self.rows.len > 0) allocator.free(self.rows);
        self.rows = &.{};
        self.last_idx = null;
    }
};

const NodeKey = struct {
    subvol_id: u64,
    ino: u64,
};

/// Shared per-inode lifecycle state tracking ALL live opens (main stream + every ADS named stream!)
/// and the inode-level orphan flag (ZIG-WIN-ADS-ORPHAN, ZIG-WIN-RENAME-VICTIM).
const InodeState = struct {
    fcb_id: u64 = 0, // stable opaque integer FCB identity for WinFsp UserContext across live upgrades
    subvol_id: u64,
    ino: u64,
    open_count: u32 = 0, // protected by Host.handle_lock (counts BOTH main and ADS handles!)
    had_writer: bool = false, // protected by Host.handle_lock
    last_win_path: []u8 = &.{}, // protected by Host.handle_lock (exact WinFsp case path of latest main open/create)
    is_orphan: std.atomic.Value(bool) = .init(false),
    is_symlink: std.atomic.Value(bool) = .init(false),
    is_dir_symlink: std.atomic.Value(bool) = .init(false),
    xattr_meta_packed: std.atomic.Value(u64) = .init(0),
};

/// Per-open WinFsp handle context (CCB, `vol_flag_um_file_context_is_full_context`).
/// Each Open/Create gets its own stable integer `id`, exact `path`, `stream_name`, and immutable `granted_access`
/// while sharing `inode: *InodeState` for cross-handle/ADS orphan lifecycle and Cache Manager FCB sharing.
const FileNode = struct {
    id: u64 = 0, // stable opaque integer handle ID for WinFsp UserContext2 across live upgrades
    lock: blockdev.RwLock = .{}, // protects `path` (updated only on rename of this path) and `dir_snap`
    inode: *InodeState,
    ref_count: u32 = 1, // protected by Host.handle_lock; preserves Go/C# multi-open refCount > 1 across live upgrades
    deleted: bool = false, // protected by Host.handle_lock
    delete_pending: std.atomic.Value(bool) = .init(false),
    path: []u8,
    stream_name: []u8 = &.{}, // non-empty => NTFS ADS backed by user.ads.<stream_name>
    subvol_id: u64,
    ino: u64,
    is_dir: bool,
    is_empty_subvol_stub: bool,
    is_hidden: std.atomic.Value(bool),
    granted_access: u32, // immutable access rights granted for THIS open instance only!
    dir_snap: ?DirSnapshot = null,

    inline fn getXattrMeta(self: *const FileNode) btrfs.XattrMeta {
        return btrfs.XattrMeta.unpack(self.inode.xattr_meta_packed.load(.acquire));
    }

    inline fn setXattrMeta(self: *FileNode, meta: btrfs.XattrMeta) void {
        self.inode.xattr_meta_packed.store(meta.pack(), .release);
    }

    inline fn isSymlink(self: *const FileNode) bool {
        return self.inode.is_symlink.load(.acquire);
    }

    inline fn setSymlink(self: *FileNode, v: bool) void {
        self.inode.is_symlink.store(v, .release);
    }

    inline fn isDirSymlink(self: *const FileNode) bool {
        return self.inode.is_dir_symlink.load(.acquire);
    }

    inline fn setDirSymlink(self: *FileNode, v: bool) void {
        self.inode.is_dir_symlink.store(v, .release);
    }

    inline fn isOrphan(self: *const FileNode) bool {
        return self.inode.is_orphan.load(.acquire);
    }

    fn baseNameHint(self: *const FileNode) []const u8 {
        return if (self.is_hidden.load(.monotonic)) ".h" else "f";
    }

    fn copyPath(self: *FileNode, allocator: std.mem.Allocator) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return allocator.dupe(u8, self.path);
    }

    fn deinit(self: *FileNode, allocator: std.mem.Allocator) void {
        if (self.dir_snap) |*snap| snap.deinit(allocator);
        if (self.stream_name.len > 0) allocator.free(self.stream_name);
        allocator.free(self.path);
    }
};

/// Pre-allocated open-handle bundle so `cbCreateEx` can publish newly committed files/streams
/// without ANY fallible post-commit heap allocation (ZIG-WIN-CREATE-PUBLISH).
const PreparedOpen = struct {
    node: *FileNode,
    spare_inode: *InodeState,
    path_dup: []u8,
    stream_dup: []u8,
    committed: bool = false,

    fn deinitIfUncommitted(self: *PreparedOpen, allocator: std.mem.Allocator) void {
        if (self.committed) return;
        if (self.stream_dup.len > 0) allocator.free(self.stream_dup);
        allocator.free(self.path_dup);
        allocator.destroy(self.spare_inode);
        allocator.destroy(self.node);
        self.committed = true;
    }
};

fn isHiddenName(p: []const u8) bool {
    const base = baseNameOf(p);
    return base.len > 0 and base[0] == '.' and !std.mem.eql(u8, base, ".") and !std.mem.eql(u8, base, "..");
}

fn baseNameOf(p: []const u8) []const u8 {
    if (std.mem.eql(u8, p, "/")) return "/";
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |idx| {
        return p[idx + 1 ..];
    }
    return p;
}

pub const Host = struct {
    allocator: std.mem.Allocator,
    api: WinFspApi,
    fs: *btrfs.FS,
    dev: blockdev.Device,
    read_only: bool,
    writeback: bool,
    sync_mode: bool,
    discard_on_unmount: bool = false,
    hide_dot_files: bool = false,
    case_sensitive: bool = false,
    enable_streams: bool = true,
    ads_layout: btrfs.AdsLayout = .default,
    enable_acl: bool = false,
    uid_map: ?*uid_map_mod.UidMap = null,
    owns_uid_map: bool = false,
    flush_interval_ms: u64,
    sector_size: u64,
    label_lock: blockdev.RwLock = .{},
    vol_label: []u8,
    unc_prefix: []u8 = &.{},
    mount_point_req: []u8,
    default_sd: []u8,

    fs_ptr: ?*abi.FileSystem = null,
    params: abi.VolumeParams = .{},
    iface: abi.FileSystemInterface = .{},

    // Registry of live per-open *FileNode handles (keyed by process-stable integer ID) and shared *InodeState records.
    handle_lock: blockdev.RwLock = .{},
    handles: std.AutoHashMapUnmanaged(*FileNode, void) = .empty,
    handles_by_id: std.AutoHashMapUnmanaged(u64, *FileNode) = .empty,
    inodes: std.AutoHashMapUnmanaged(NodeKey, *InodeState) = .empty,
    next_handle_id: std.atomic.Value(u64) = .init(1),
    cleanup_failed_count: std.atomic.Value(u64) = .init(0),
    alias_flush_busy: std.atomic.Value(bool) = .init(false),

    // Layer 1/3 bounded LRU directory case-folding cache & zero-allocation callback metrics.
    metrics: btrfs_metrics.WinFspMetrics = .{},
    case_cache: dir_case_cache.DirCaseCache = undefined,
    case_cache_max_dirs: usize = dir_case_cache.DirCaseCache.default_max_dirs,
    case_cache_max_entries: usize = dir_case_cache.DirCaseCache.default_max_total_entries,
    effective_file_info_timeout_ms: u32 = INFINITE,

    // Plan D custom OVERLAPPED FSP_IOCTL_TRANSACT dispatcher & live-upgrade state.
    use_custom_dispatcher: bool = false,
    owns_custom_fs_struct: bool = false,
    custom_mount_point_buf: ?[:0]u16 = null,
    custom_threads: [16]?std.Thread = @splat(null),
    custom_thread_alive: [16]std.atomic.Value(bool) = @splat(.init(false)),
    custom_thread_count: usize = 0,
    custom_gate_lock: blockdev.RwLock = .{},
    custom_gate_cond: blockdev.CondVar = .{},
    custom_gate_state: enum(u8) { waiting, go, abort } = .waiting,
    standard_dispatcher_active: std.atomic.Value(bool) = .init(false),
    custom_draining: std.atomic.Value(bool) = .init(false),
    handed_off: std.atomic.Value(bool) = .init(false),
    live_upgrade_fallback_reason: []const u8 = "",
    drain_probe_seq: std.atomic.Value(u64) = .init(0),

    flusher_thread: ?std.Thread = null,
    flusher_stop: std.atomic.Value(bool) = .init(false),
    engine_attached: std.atomic.Value(bool) = .init(true),
    stopping: std.atomic.Value(bool) = .init(false),
    cleanup_started: std.atomic.Value(bool) = .init(false),
    stopped_event: HANDLE,
    stopped: std.atomic.Value(bool) = .init(false),
    stop_err: ?anyerror = null,

    pub fn defaultDispatcherThreadCount() usize {
        const cpus = std.Thread.getCpuCount() catch 4;
        return std.math.clamp(cpus, 4, 16);
    }

    pub fn liveUpgradeActive(self: *const Host) bool {
        return self.use_custom_dispatcher;
    }

    pub fn wasHandedOff(self: *const Host) bool {
        return self.handed_off.load(.acquire);
    }

    pub fn openHandleCount(self: *Host) usize {
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();
        return self.handles.count();
    }

    pub fn currentVolumeLabelAlloc(self: *Host, allocator: std.mem.Allocator) ![]u8 {
        self.label_lock.lockShared();
        defer self.label_lock.unlockShared();
        return allocator.dupe(u8, self.vol_label);
    }

    pub fn kernelVolumeNameAlloc(self: *const Host, allocator: std.mem.Allocator) ![]u8 {
        const fp = self.fs_ptr orelse return allocator.alloc(u8, 0);
        const wptr: [*:0]const u16 = @ptrCast(&fp.volume_name);
        return readWideStringAlloc(allocator, wptr);
    }

    pub fn buildVolumeParams(sb: btrfs.ondisk.Superblock, read_only: bool, sync_mode: bool) abi.VolumeParams {
        return buildVolumeParamsEx(sb, read_only, sync_mode, .{});
    }

    pub fn buildVolumeParamsEx(sb: btrfs.ondisk.Superblock, read_only: bool, sync_mode: bool, vopts: VolumeParamOpts) abi.VolumeParams {
        // Always set vol_flag_case_sensitive_search so WinFsp's kernel ContextByNameTable isolates
        // case-differing sibling files inside per-directory case-sensitive folders (Alpha.txt vs alpha.txt),
        // while user-mode DirCaseCache enforces per-directory case sensitivity vs insensitivity.
        var flags: u32 = abi.vol_flag_case_sensitive_search |
            abi.vol_flag_case_preserved_names |
            abi.vol_flag_unicode_on_disk |
            abi.vol_flag_extended_attributes |
            abi.vol_flag_reparse_points |
            abi.vol_flag_pass_query_directory_file_name |
            abi.vol_flag_supports_posix_unlink_rename |
            abi.vol_flag_post_cleanup_when_modified_only |
            abi.vol_flag_post_disposition_when_necessary_only |
            abi.vol_flag_allow_open_in_kernel_mode |
            abi.vol_flag_device_control |
            abi.vol_flag_um_file_context_is_full_context;
        if (read_only) flags |= abi.vol_flag_read_only_volume;
        if (vopts.enable_streams) flags |= abi.vol_flag_named_streams;
        if (vopts.enable_acl) flags |= abi.vol_flag_persistent_acls;

        const file_info_timeout: u32 = vopts.file_info_timeout_ms orelse
            (if (!read_only and sync_mode) @as(u32, 1000) else INFINITE);
        const win_sector_size: u16 = if (sb.sectorsize > 4096) 4096 else @intCast(sb.sectorsize);
        const sectors_per_alloc_unit: u16 = if (sb.sectorsize > 4096) @intCast(sb.sectorsize / 4096) else 1;
        var params: abi.VolumeParams = .{
            .version = @sizeOf(abi.VolumeParams), // V1 VolumeParams (504 bytes)
            .sector_size = win_sector_size,
            .sectors_per_allocation_unit = sectors_per_alloc_unit,
            .max_component_length = 255,
            .volume_creation_time = abi.timespecToFileTime(btrfs.ondisk.Timespec.nowUtc()),
            .volume_serial_number = std.mem.readInt(u32, sb.fsid[0..4], .little),
            .file_info_timeout = file_info_timeout,
            .flags = flags,
            .flags_v1 = abi.vol_flag_v1_volume_info_timeout_valid,
            .volume_info_timeout = 1000,
        };
        if (vopts.unc_prefix.len > 0) {
            _ = abi.copyUtf16Fixed(&params.prefix, vopts.unc_prefix);
        }
        _ = abi.copyUtf16Fixed(&params.file_system_name, "Btrfs");
        return params;
    }

    fn makeInterface(enable_streams: bool) abi.FileSystemInterface {
        return .{
            .get_volume_info = cbGetVolumeInfo,
            .set_volume_label = cbSetVolumeLabel,
            .get_security_by_name = cbGetSecurityByName,
            .create = cbCreate,
            .open = cbOpen,
            .overwrite = cbOverwrite,
            .cleanup = cbCleanup,
            .close = cbClose,
            .read = cbRead,
            .write = cbWrite,
            .flush = cbFlush,
            .get_file_info = cbGetFileInfo,
            .set_basic_info = cbSetBasicInfo,
            .set_file_size = cbSetFileSize,
            .can_delete = cbCanDelete,
            .rename = cbRename,
            .get_security = cbGetSecurity,
            .set_security = cbSetSecurity,
            .read_directory = cbReadDirectory,
            .resolve_reparse_points = cbResolveReparsePoints,
            .get_reparse_point = cbGetReparsePoint,
            .set_reparse_point = cbSetReparsePoint,
            .delete_reparse_point = cbDeleteReparsePoint,
            .get_stream_info = if (enable_streams) cbGetStreamInfo else null,
            .get_dir_info_by_name = cbGetDirInfoByName,
            .control = cbControl,
            .set_delete = cbSetDelete,
            .create_ex = cbCreateEx,
            .overwrite_ex = cbOverwriteEx,
            .get_ea = cbGetEa,
            .set_ea = cbSetEa,
            .dispatcher_stopped = cbDispatcherStopped,
        };
    }

    pub fn mount(allocator: std.mem.Allocator, fs: *btrfs.FS, dev: blockdev.Device, opts: MountOptions) !*Host {
        const norm_unc = if (opts.unc_prefix.len > 0)
            abi.normalizeUncPrefix(allocator, opts.unc_prefix) catch |err| switch (err) {
                error.UncPrefixTooLong => return WinFspError.UncPrefixTooLong,
                error.OutOfMemory => return WinFspError.OutOfMemory,
                else => return WinFspError.InvalidUncPrefix,
            }
        else
            try allocator.alloc(u8, 0);
        errdefer allocator.free(norm_unc);

        const api = try loadWinFspApi(allocator);
        if (opts.enable_acl and (api.fsp_set_sd == null or api.fsp_delete_sd == null)) {
            return WinFspError.MissingExport;
        }
        const sd_bytes = try buildDefaultSD(allocator);
        errdefer allocator.free(sd_bytes);

        const sb = fs.superblock();
        const read_only = opts.read_only or dev.readOnly() or fs.isReadOnly();
        const sync_mode = opts.sync_mode or !opts.writeback;
        const writeback = !read_only and !sync_mode;
        fs.setWriteback(writeback);
        if (opts.compress != btrfs.constants.compress_none) {
            fs.setDefaultCompress(opts.compress);
        }

        const raw_label = if (opts.volume_name.len > 0)
            opts.volume_name
        else if (sb.labelSlice().len > 0)
            sb.labelSlice()
        else
            "Btrfs";

        const vol_label = try allocator.dupe(u8, raw_label);
        errdefer allocator.free(vol_label);

        const mp_req = try allocator.dupe(u8, opts.mount_point);
        errdefer allocator.free(mp_req);

        const ev = CreateEventW(null, 1, 0, null) orelse return WinFspError.EventCreationFailed;
        errdefer _ = CloseHandle(ev);

        var owned_uid_map: ?*uid_map_mod.UidMap = null;
        errdefer if (owned_uid_map) |um| {
            um.deinit();
            allocator.destroy(um);
        };
        const eff_uid_map: ?*uid_map_mod.UidMap = if (opts.uid_map) |existing|
            existing
        else blk: {
            var threaded = std.Io.Threaded.init(allocator, .{});
            defer threaded.deinit();
            owned_uid_map = try uid_map_mod.UidMap.load(allocator, threaded.io(), opts.uid_map_path, opts.default_uid, opts.default_gid);
            break :blk owned_uid_map;
        };

        const host = try allocator.create(Host);
        errdefer allocator.destroy(host);

        const params = buildVolumeParamsEx(sb, read_only, sync_mode, .{
            .unc_prefix = norm_unc,
            .case_sensitive = opts.case_sensitive,
            .enable_streams = opts.enable_streams,
            .enable_acl = opts.enable_acl,
            .file_info_timeout_ms = opts.file_info_timeout_ms,
        });

        host.* = .{
            .allocator = allocator,
            .api = api,
            .fs = fs,
            .dev = dev,
            .read_only = read_only,
            .writeback = writeback,
            .sync_mode = sync_mode,
            .discard_on_unmount = opts.discard and !read_only,
            .hide_dot_files = opts.hide_dot_files,
            .case_sensitive = opts.case_sensitive,
            .enable_streams = opts.enable_streams,
            .ads_layout = opts.ads_layout,
            .enable_acl = opts.enable_acl,
            .uid_map = eff_uid_map,
            .owns_uid_map = owned_uid_map != null,
            .flush_interval_ms = opts.flush_interval_ms,
            .sector_size = sb.sectorsize,
            .vol_label = vol_label,
            .unc_prefix = norm_unc,
            .mount_point_req = mp_req,
            .default_sd = sd_bytes,
            .params = params,
            .iface = makeInterface(opts.enable_streams),
            .case_cache_max_dirs = opts.dir_case_cache_max_dirs,
            .case_cache_max_entries = opts.dir_case_cache_max_entries,
            .effective_file_info_timeout_ms = params.file_info_timeout,
            .stopped_event = ev,
        };
        host.case_cache = dir_case_cache.DirCaseCache.init(
            allocator,
            &host.metrics,
            opts.dir_case_cache_max_dirs,
            opts.dir_case_cache_max_entries,
        );
        errdefer host.case_cache.deinit();

        const dev_name_w = if (norm_unc.len > 0) abi.net_device_name_w else abi.disk_device_name_w;
        var fs_ptr: ?*abi.FileSystem = null;
        const st_create = api.fs_create(dev_name_w, &host.params, &host.iface, &fs_ptr);
        if (st_create != abi.status_success or fs_ptr == null) {
            return WinFspError.CreateFileSystemFailed;
        }
        host.fs_ptr = fs_ptr;
        fs_ptr.?.user_context = host;

        errdefer {
            if (host.fs_ptr) |fp| {
                fp.user_context = null;
                api.fs_delete(fp);
                host.fs_ptr = null;
            }
        }

        if (api.fs_set_guard_strategy_f) |set_guard| {
            set_guard(fs_ptr.?, abi.op_guard_strategy_fine);
        }
        if (opts.debug_log) {
            if (api.fs_set_debug_log_f) |set_dbg| {
                set_dbg(fs_ptr.?, 0xFFFFFFFF);
            }
        }

        var mp = opts.mount_point;
        if (mp.len == 3 and mp[1] == ':' and (mp[2] == '\\' or mp[2] == '/')) {
            mp = mp[0..2];
        }
        var mp_w: ?[:0]u16 = null;
        defer if (mp_w) |w| allocator.free(w);
        if (mp.len > 0) {
            mp_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, mp) catch return WinFspError.InvalidPath;
        }

        const set_mp = mp.len > 0 or host.unc_prefix.len == 0;
        if (set_mp) {
            const st_mp = api.fs_set_mount_point(fs_ptr.?, if (mp_w) |w| w.ptr else null);
            if (st_mp != abi.status_success) {
                return WinFspError.SetMountPointFailed;
            }
        }

        // Plan D ABI gate: use custom OVERLAPPED FSP_IOCTL_TRANSACT dispatcher when enabled & supported,
        // automatically falling back to standard WinFsp dispatcher otherwise!
        if (opts.enable_live_upgrade and api.live_upgrade_supported) {
            host.use_custom_dispatcher = true;
            host.startCustomOverlappedThreads(defaultDispatcherThreadCount()) catch {
                host.use_custom_dispatcher = false;
                host.live_upgrade_fallback_reason = "failed to spawn custom OVERLAPPED dispatcher threads";
                const st_start = api.fs_start_dispatcher(fs_ptr.?, 0);
                if (st_start != abi.status_success) {
                    if (set_mp) api.fs_remove_mount_point(fs_ptr.?);
                    return WinFspError.StartDispatcherFailed;
                }
                host.standard_dispatcher_active.store(true, .release);
            };
        } else {
            host.live_upgrade_fallback_reason = if (!opts.enable_live_upgrade)
                "disabled via -no-live-upgrade"
            else
                api.live_upgrade_fallback_reason;
            const st_start = api.fs_start_dispatcher(fs_ptr.?, 0);
            if (st_start != abi.status_success) {
                if (set_mp) api.fs_remove_mount_point(fs_ptr.?);
                return WinFspError.StartDispatcherFailed;
            }
            host.standard_dispatcher_active.store(true, .release);
        }

        // Start FS background flusher if not already running in async writeback mode (unless disabled via -flush-interval-ms -1).
        host.maybeStartFlusherThread();

        return host;
    }

    fn maybeStartFlusherThread(self: *Host) void {
        if (self.read_only or !self.writeback or self.flush_interval_ms == 0 or
            self.flusher_thread != null or self.fs.async_writeback_enabled or
            self.flusher_stop.load(.acquire) or self.stopping.load(.acquire))
        {
            return;
        }
        self.flusher_thread = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, flusherLoop, .{self}) catch null;
    }

    fn flusherLoop(self: *Host) void {
        while (!self.flusher_stop.load(.acquire) and !self.stopping.load(.acquire)) {
            Sleep(50);
            if (self.flusher_stop.load(.acquire) or self.stopping.load(.acquire)) break;
            self.fs.flushIfOlderThan(self.flush_interval_ms, true) catch {};
        }
    }

    pub fn effectiveMountPoint(self: *Host, allocator: std.mem.Allocator) ![]u8 {
        if (self.fs_ptr) |fp| {
            if (self.api.fs_mount_point_f) |mp_fn| {
                if (mp_fn(fp)) |wptr| {
                    const s = try readWideStringAlloc(allocator, wptr);
                    if (s.len > 0) return s;
                    allocator.free(s);
                }
            }
        }
        if (self.mount_point_req.len > 0) {
            return allocator.dupe(u8, self.mount_point_req);
        }
        if (self.unc_prefix.len > 0) {
            // WinFsp.Net mounts with no drive letter are accessed at `\\server\share`.
            return std.fmt.allocPrint(allocator, "\\{s}", .{self.unc_prefix});
        }
        return allocator.alloc(u8, 0);
    }

    pub fn wait(self: *Host) void {
        _ = WaitForSingleObject(self.stopped_event, INFINITE);
    }

    pub fn isStopped(self: *Host) bool {
        return self.stopping.load(.acquire) or self.stopped.load(.acquire);
    }

    /// Sends IRP_MJ_FLUSH_BUFFERS to the mounted volume/root while WinFsp dispatcher is still active,
    /// forcing Windows Cache Manager to drain all lazy-writer dirty pages through cbWrite + cbFlush
    /// before unmount tears down the dispatcher. Returns false if flushing failed.
    fn flushVolumeCache(self: *Host) bool {
        if (self.read_only) return true;
        const mp = self.effectiveMountPoint(self.allocator) catch return false;
        defer self.allocator.free(mp);
        if (mp.len == 0) return true;

        const Target = struct { path: []u8, flags: DWORD };
        var targets: [2]?Target = .{ null, null };
        defer for (targets) |t_opt| {
            if (t_opt) |t| self.allocator.free(t.path);
        };

        if (mp.len >= 2 and mp[1] == ':') {
            targets[0] = .{
                .path = std.fmt.allocPrint(self.allocator, "\\\\.\\{s}", .{mp[0..2]}) catch return false,
                .flags = FILE_ATTRIBUTE_NORMAL,
            };
            targets[1] = .{
                .path = std.fmt.allocPrint(self.allocator, "{s}\\", .{mp[0..2]}) catch return false,
                .flags = FILE_FLAG_BACKUP_SEMANTICS,
            };
        } else {
            const trimmed = std.mem.trimEnd(u8, mp, "\\");
            targets[0] = .{
                .path = std.fmt.allocPrint(self.allocator, "{s}\\", .{trimmed}) catch return false,
                .flags = FILE_FLAG_BACKUP_SEMANTICS,
            };
        }

        const share: DWORD = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
        var attempted = false;
        for (targets) |t_opt| {
            const t = t_opt orelse continue;
            const wpath = std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, t.path) catch continue;
            defer self.allocator.free(wpath);
            const vh = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, share, null, OPEN_EXISTING, t.flags, null);
            if (vh == INVALID_HANDLE_VALUE) continue;
            attempted = true;
            const ok = FlushFileBuffers(vh);
            _ = CloseHandle(vh);
            if (ok != 0) return true;
        }
        return !attempted;
    }

    /// ZIG-WIN-UNMOUNT-WRITEBACK: Separates stop notification (`stopping`) from one-time cleanup
    /// (`cleanup_started`), performs full cache drain + orphan purge + final `fs.flush(true)`, and
    /// propagates the first writeback/sync error back to the caller / CLI exit code!
    pub fn stop(self: *Host) anyerror!void {
        self.flusher_stop.store(true, .release);
        self.stopping.store(true, .release);
        if (self.cleanup_started.swap(true, .acq_rel)) {
            if (self.stop_err) |e| return e;
            return;
        }
        if (self.handed_off.load(.acquire)) {
            self.stopped.store(true, .release);
            _ = SetEvent(self.stopped_event);
            return;
        }

        var first_err: ?anyerror = null;
        const recordErr = struct {
            fn set(dst: *?anyerror, err: anyerror) void {
                if (dst.* == null) dst.* = err;
            }
        }.set;

        // 1. Force Windows Cache Manager to flush every dirty page ONLY when an active WinFsp dispatcher
        //    is servicing IRPs (calling FlushFileBuffers with 0 active dispatcher threads would deadlock!).
        if (self.hasActiveDispatcher() and !self.read_only) {
            if (!self.flushVolumeCache()) {
                recordErr(&first_err, error.IoFailed);
            }
        }

        // 2. Stop WinFsp dispatcher (custom OVERLAPPED or standard) so all in-flight callbacks complete cleanly.
        if (self.fs_ptr) |fp| {
            if (self.use_custom_dispatcher) {
                self.stopCustomDispatcherForUnmount(fp);
            } else if (self.standard_dispatcher_active.swap(false, .acq_rel)) {
                self.api.fs_stop_dispatcher(fp);
            }
        }

        // 3. Join background writeback flusher thread cleanly.
        if (self.flusher_thread) |th| {
            th.join();
            self.flusher_thread = null;
        }

        // 4. Purge any surviving orphan inodes and atomically commit remaining writeback data
        //    (skip when the FS engine was already detached & closed during a failed handoff rollback!).
        if (!self.read_only and self.engine_attached.load(.acquire)) {
            {
                self.handle_lock.lockExclusive();
                defer self.handle_lock.unlockExclusive();
                var it = self.inodes.valueIterator();
                while (it.next()) |st_ptr| {
                    const st = st_ptr.*;
                    if (st.is_orphan.swap(false, .acq_rel)) {
                        self.fs.purgeOrphanInode(st.subvol_id, st.ino) catch |err| recordErr(&first_err, err);
                    }
                }
            }
            btrfs.write.flushWithTrigger(self.fs, true, .unmount) catch |err| recordErr(&first_err, err);
            if (self.fs.lastWriteError()) |we| recordErr(&first_err, we);
            if (self.discard_on_unmount) {
                _ = self.fs.discard() catch |err| recordErr(&first_err, err);
            }
        }

        // 5. Remove mount point and free WinFsp object.
        if (self.fs_ptr) |fp| {
            if (self.owns_custom_fs_struct) {
                self.cleanupOwnedCustomFsStruct(fp);
            } else {
                self.api.fs_remove_mount_point(fp);
                fp.user_context = null;
                self.api.fs_delete(fp);
            }
            self.fs_ptr = null;
        }
        self.stop_err = first_err;
        self.stopped.store(true, .release);
        _ = SetEvent(self.stopped_event);
        if (first_err) |e| return e;
    }

    pub fn deinit(self: *Host) void {
        self.stop() catch {};
        const alloc = self.allocator;
        self.case_cache.deinit();
        {
            self.handle_lock.lockExclusive();
            defer self.handle_lock.unlockExclusive();
            var it = self.handles.keyIterator();
            while (it.next()) |node_ptr| {
                node_ptr.*.deinit(alloc);
                alloc.destroy(node_ptr.*);
            }
            self.handles.deinit(alloc);
            self.handles_by_id.deinit(alloc);
            var iit = self.inodes.valueIterator();
            while (iit.next()) |st_ptr| {
                if (st_ptr.*.last_win_path.len > 0) alloc.free(st_ptr.*.last_win_path);
                alloc.destroy(st_ptr.*);
            }
            self.inodes.deinit(alloc);
        }
        if (self.custom_mount_point_buf) |mpb| {
            alloc.free(mpb);
            self.custom_mount_point_buf = null;
        }
        if (self.owns_uid_map) {
            if (self.uid_map) |um| {
                um.deinit();
                alloc.destroy(um);
                self.uid_map = null;
            }
        }
        _ = CloseHandle(self.stopped_event);
        alloc.free(self.default_sd);
        alloc.free(self.vol_label);
        if (self.unc_prefix.len > 0) alloc.free(self.unc_prefix);
        alloc.free(self.mount_point_req);
        alloc.destroy(self);
    }

    /// Pre-allocates FileNode, spare InodeState, path/stream copies, and hash-map capacity BEFORE a
    /// disk create transaction commits (ZIG-WIN-CREATE-PUBLISH).
    fn prepareOpen(self: *Host, p: []const u8, stream_name: []const u8) !PreparedOpen {
        const node = try self.allocator.create(FileNode);
        errdefer self.allocator.destroy(node);
        const spare_inode = try self.allocator.create(InodeState);
        errdefer self.allocator.destroy(spare_inode);
        const path_dup = try self.allocator.dupe(u8, p);
        errdefer self.allocator.free(path_dup);
        const stream_dup: []u8 = if (stream_name.len > 0) try self.allocator.dupe(u8, stream_name) else &.{};
        errdefer if (stream_dup.len > 0) self.allocator.free(stream_dup);

        {
            self.handle_lock.lockExclusive();
            defer self.handle_lock.unlockExclusive();
            try self.handles.ensureUnusedCapacity(self.allocator, 1);
            try self.handles_by_id.ensureUnusedCapacity(self.allocator, 1);
            try self.inodes.ensureUnusedCapacity(self.allocator, 1);
        }

        return .{
            .node = node,
            .spare_inode = spare_inode,
            .path_dup = path_dup,
            .stream_dup = stream_dup,
        };
    }

    /// Infallibly publishes a `PreparedOpen` after disk creation succeeded!
    fn commitPreparedOpen(
        self: *Host,
        prep: *PreparedOpen,
        subvol_id: u64,
        ino: u64,
        is_dir: bool,
        is_symlink: bool,
        is_dir_symlink: bool,
        is_stub: bool,
        xattr_meta: btrfs.XattrMeta,
        granted_access: u32,
    ) *FileNode {
        const key: NodeKey = .{ .subvol_id = subvol_id, .ino = ino };
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();

        const handle_id = self.next_handle_id.fetchAdd(1, .monotonic);
        const gop = self.inodes.getOrPutAssumeCapacity(key);
        const inode_st: *InodeState = if (gop.found_existing) blk: {
            self.allocator.destroy(prep.spare_inode);
            const st = gop.value_ptr.*;
            st.open_count += 1;
            st.is_symlink.store(is_symlink, .release);
            st.is_dir_symlink.store(is_dir_symlink, .release);
            st.xattr_meta_packed.store(xattr_meta.pack(), .release);
            break :blk st;
        } else blk: {
            // Use handle_id as the initial fcb_id so single-handle opens have user_context == user_context2 == id,
            // guaranteeing cross-engine live-upgrade compatibility back to Go/C# (which index handles by UserContext)!
            prep.spare_inode.* = .{
                .fcb_id = handle_id,
                .subvol_id = subvol_id,
                .ino = ino,
                .open_count = 1,
                .is_symlink = .init(is_symlink),
                .is_dir_symlink = .init(is_dir_symlink),
                .xattr_meta_packed = .init(xattr_meta.pack()),
            };
            gop.value_ptr.* = prep.spare_inode;
            break :blk prep.spare_inode;
        };

        prep.node.* = .{
            .id = handle_id,
            .inode = inode_st,
            .deleted = false,
            .path = prep.path_dup,
            .stream_name = prep.stream_dup,
            .subvol_id = subvol_id,
            .ino = ino,
            .is_dir = is_dir,
            .is_empty_subvol_stub = is_stub,
            .is_hidden = .init(isHiddenName(prep.path_dup)),
            .granted_access = granted_access,
        };
        self.handles.putAssumeCapacity(prep.node, {});
        self.handles_by_id.putAssumeCapacity(handle_id, prep.node);
        self.metrics.setOpenHandleCount(self.handles.count());
        prep.committed = true;
        return prep.node;
    }

    /// Allocates a fresh per-open FileNode linked to the shared `(subvol_id, ino)` InodeState.
    fn acquireFileNode(
        self: *Host,
        p: []const u8,
        subvol_id: u64,
        ino: u64,
        is_dir: bool,
        is_symlink: bool,
        is_dir_symlink: bool,
        is_stub: bool,
        stream_name: []const u8,
        granted_access: u32,
    ) !*FileNode {
        var prep = try self.prepareOpen(p, stream_name);
        errdefer prep.deinitIfUncommitted(self.allocator);
        return self.commitPreparedOpen(&prep, subvol_id, ino, is_dir, is_symlink, is_dir_symlink, is_stub, .{}, granted_access);
    }

    /// Writes `FullContext { user_context, user_context2 }` using process-restart-stable opaque integer IDs:
    /// - `user_context` holds shared `InodeState.fcb_id` (main streams share Cache Manager FCB across opens!).
    /// - `user_context2` holds unique `FileNode.id` (survives Plan D cross-process live upgrade intact!).
    inline fn writeFullContext(p_file_ctx: *?*anyopaque, node: *FileNode) void {
        const fc: *abi.FullContext = @ptrCast(@alignCast(p_file_ctx));
        fc.user_context = if (node.stream_name.len == 0) node.inode.fcb_id else node.id;
        fc.user_context2 = node.id;
    }

    fn nodeFromCtx(self: *Host, ctx: ?*anyopaque) ?*FileNode {
        const p = ctx orelse return null;
        const fc: *const abi.FullContext = @ptrCast(@alignCast(p));
        // Support both Zig FullContext (user_context2 == handle.id) AND handles inherited via
        // cross-engine live upgrade from Go/C# (which store handle.id in user_context with user_context2 == 0)!
        const lookup_id = if (fc.user_context2 != 0) fc.user_context2 else fc.user_context;
        if (lookup_id == 0) return null;
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();
        return self.handles_by_id.get(lookup_id);
    }

    fn markNodeDeleted(self: *Host, node: *FileNode) void {
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        node.deleted = true;
    }

    fn markOpenInoOrphan(self: *Host, subvol_id: u64, ino: u64) void {
        const key: NodeKey = .{ .subvol_id = subvol_id, .ino = ino };
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        if (self.inodes.get(key)) |st| {
            st.is_orphan.store(true, .release);
        }
    }

    /// Returns true iff ANY live open handle (main stream OR any ADS named stream!) references `(subvol_id, ino)`.
    fn hasOpenHandleForIno(self: *Host, subvol_id: u64, ino: u64) bool {
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();
        if (self.inodes.get(.{ .subvol_id = subvol_id, .ino = ino })) |st| {
            return st.open_count > 0;
        }
        return false;
    }

    fn openCountForIno(self: *Host, subvol_id: u64, ino: u64) u32 {
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();
        if (self.inodes.get(.{ .subvol_id = subvol_id, .ino = ino })) |st| {
            return st.open_count;
        }
        return 0;
    }

    fn releaseFileNode(self: *Host, ctx: ?*anyopaque) void {
        const node = self.nodeFromCtx(ctx) orelse return;
        var should_purge_orphan = false;
        var purge_sv: u64 = 0;
        var purge_ino: u64 = 0;
        var free_inode_st: ?*InodeState = null;
        {
            self.handle_lock.lockExclusive();
            defer self.handle_lock.unlockExclusive();
            const st = node.inode;
            // Preserve Go/C# multi-open refCount > 1 on shared handle IDs: keep node alive until last close!
            if (node.ref_count > 1) {
                node.ref_count -= 1;
                if (st.open_count > 1) st.open_count -= 1;
                return;
            }
            _ = self.handles.remove(node);
            _ = self.handles_by_id.remove(node.id);
            self.metrics.setOpenHandleCount(self.handles.count());
            if (st.open_count > 1) {
                st.open_count -= 1;
            } else {
                st.open_count = 0;
                const key: NodeKey = .{ .subvol_id = st.subvol_id, .ino = st.ino };
                if (self.inodes.get(key)) |cur| {
                    if (cur == st) _ = self.inodes.remove(key);
                }
                if (st.is_orphan.swap(false, .acq_rel) and !self.read_only) {
                    should_purge_orphan = true;
                    purge_sv = st.subvol_id;
                    purge_ino = st.ino;
                }
                free_inode_st = st;
            }
        }
        if (should_purge_orphan) {
            self.fs.purgeOrphanInode(purge_sv, purge_ino) catch {};
        }
        if (free_inode_st) |st| {
            if (st.last_win_path.len > 0) self.allocator.free(st.last_win_path);
            self.allocator.destroy(st);
        }
        node.deinit(self.allocator);
        self.allocator.destroy(node);
    }

    fn recordWinPathForIno(self: *Host, subvol_id: u64, ino: u64, win_path: []const u8, granted_access: u32) void {
        if (win_path.len == 0) return;
        const write_rights: u32 = abi.file_write_data | abi.file_append_data | abi.generic_write | abi.generic_all;
        const is_writer = (granted_access & write_rights) != 0;
        const dup = self.allocator.dupe(u8, win_path) catch return;
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        if (self.inodes.get(.{ .subvol_id = subvol_id, .ino = ino })) |st| {
            if (is_writer) st.had_writer = true;
            if (st.last_win_path.len > 0) self.allocator.free(st.last_win_path);
            st.last_win_path = dup;
        } else {
            self.allocator.free(dup);
        }
    }

    fn syncKernelAliasOnOpen(self: *Host, subvol_id: u64, ino: u64, requested_win_path: []const u8, is_dir: bool) bool {
        if (is_dir or self.read_only or self.fs_ptr == null or !self.hasActiveDispatcher() or requested_win_path.len == 0) return false;
        var prev_owned: ?[]u8 = null;
        {
            self.handle_lock.lockShared();
            defer self.handle_lock.unlockShared();
            if (self.inodes.get(.{ .subvol_id = subvol_id, .ino = ino })) |st| {
                if (st.had_writer and st.last_win_path.len > 0 and !std.mem.eql(u8, st.last_win_path, requested_win_path)) {
                    prev_owned = self.allocator.dupe(u8, st.last_win_path) catch null;
                }
            }
        }
        const prev_win = prev_owned orelse return false;
        defer self.allocator.free(prev_win);

        if (self.alias_flush_busy.swap(true, .acq_rel)) return false;
        defer self.alias_flush_busy.store(false, .release);

        const mp_raw = self.effectiveMountPoint(self.allocator) catch return false;
        defer self.allocator.free(mp_raw);
        const mp = std.mem.trimEnd(u8, mp_raw, "\\/");
        if (mp.len == 0) return false;
        const full_path = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ mp, prev_win }) catch return false;
        defer self.allocator.free(full_path);
        const full_w = std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, full_path) catch return false;
        defer self.allocator.free(full_w);

        const fh = CreateFileW(
            full_w.ptr,
            GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            null,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (fh == INVALID_HANDLE_VALUE) return false;
        defer _ = CloseHandle(fh);
        _ = FlushFileBuffers(fh);
        return true;
    }

    fn updateNodesOnRename(self: *Host, old_path: []const u8, new_path: []const u8) void {
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();
        var it = self.handles.keyIterator();
        while (it.next()) |node_ptr| {
            const node = node_ptr.*;
            node.lock.lockExclusive();
            defer node.lock.unlockExclusive();
            if (std.mem.eql(u8, node.path, old_path)) {
                if (self.allocator.dupe(u8, new_path)) |np| {
                    self.allocator.free(node.path);
                    node.path = np;
                    node.is_hidden.store(isHiddenName(np), .monotonic);
                    if (node.dir_snap) |*snap| {
                        snap.deinit(self.allocator);
                        node.dir_snap = null;
                    }
                } else |_| {}
            } else if (node.path.len > old_path.len and std.mem.startsWith(u8, node.path, old_path) and node.path[old_path.len] == '/') {
                if (std.mem.concat(self.allocator, u8, &.{ new_path, node.path[old_path.len..] })) |np| {
                    self.allocator.free(node.path);
                    node.path = np;
                    node.is_hidden.store(isHiddenName(np), .monotonic);
                    if (node.dir_snap) |*snap| {
                        snap.deinit(self.allocator);
                        node.dir_snap = null;
                    }
                } else |_| {}
            }
        }
    }

    fn copySDBytes(sd: []const u8, sd_buf: ?[*]u8, p_sd_size: ?*usize) abi.NTSTATUS {
        const p_size = p_sd_size orelse return abi.status_success;
        const need = sd.len;
        if (sd_buf == null) {
            p_size.* = need;
            return abi.status_success;
        }
        if (p_size.* < need) {
            p_size.* = need;
            return abi.status_buffer_overflow;
        }
        @memcpy(sd_buf.?[0..need], sd);
        p_size.* = need;
        return abi.status_success;
    }

    fn copySD(self: *const Host, sd_buf: ?[*]u8, p_sd_size: ?*usize) abi.NTSTATUS {
        return copySDBytes(self.default_sd, sd_buf, p_sd_size);
    }

    fn copySecurityForIno(self: *Host, subvol_id: u64, ino: u64, is_stub: bool, sd_buf: ?[*]u8, p_sd_size: ?*usize) abi.NTSTATUS {
        if (is_stub) return self.copySD(sd_buf, p_sd_size);
        if (self.enable_acl) {
            // ZIG-WIN-ACL-READ: Strictly distinguish genuine NotFound (no security.NTACL set) from I/O,
            // parse, OOM, or corrupted self-relative SD errors — NEVER fail open to uid-map or Everyone Full Access!
            const acl_opt: ?[]u8 = self.fs.getXattrByIno(self.allocator, subvol_id, ino, is_stub, abi.nt_acl_xattr_name) catch |err| blk: {
                if (err == btrfs.FsError.NotFound) break :blk null;
                return abi.mapErrorToNtStatus(err);
            };
            if (acl_opt) |acl| {
                defer self.allocator.free(acl);
                if (!validateSelfRelativeSdBytes(acl)) {
                    return abi.status_invalid_security_descr;
                }
                return copySDBytes(acl, sd_buf, p_sd_size);
            }
        }
        if (self.uid_map) |um| {
            if (self.fs.statByIno(subvol_id, ino, is_stub)) |st| {
                if (um.synthesizeSdCopyForInode(self.allocator, st.uid, st.gid) catch null) |syn_sd| {
                    defer self.allocator.free(syn_sd);
                    return copySDBytes(syn_sd, sd_buf, p_sd_size);
                }
            } else |_| {}
        }
        return self.copySD(sd_buf, p_sd_size);
    }

    pub fn getDirCaseSensitiveByPath(self: *Host, allocator: std.mem.Allocator, raw_path: []const u8) !bool {
        const win_p = try abi.btrfsPathToWin(allocator, raw_path);
        defer allocator.free(win_p);
        var resolved = try self.resolveCaseInsensitive(allocator, win_p);
        defer resolved.deinit(allocator);
        if (!resolved.stat.isDir()) return btrfs.FsError.NotDir;
        return self.fs.getDirCaseSensitiveByIno(resolved.stat.subvol_id, resolved.stat.ino, resolved.is_empty_subvol_stub);
    }

    pub fn setDirCaseSensitiveByPath(self: *Host, allocator: std.mem.Allocator, raw_path: []const u8, enable: bool) !void {
        if (self.read_only) return btrfs.FsError.ReadOnlyFs;
        const win_p = try abi.btrfsPathToWin(allocator, raw_path);
        defer allocator.free(win_p);
        var resolved = try self.resolveCaseInsensitive(allocator, win_p);
        defer resolved.deinit(allocator);
        if (!resolved.stat.isDir()) return btrfs.FsError.NotDir;
        if (resolved.is_empty_subvol_stub) return btrfs.FsError.ReadOnlyFs;
        try self.fs.setDirCaseSensitiveByIno(resolved.stat.subvol_id, resolved.stat.ino, enable);
        self.case_cache.invalidateDir(resolved.stat.subvol_id, resolved.stat.ino);
    }

    fn dirCaseHookLookup(
        self: *Host,
        out_alloc: std.mem.Allocator,
        fs: *btrfs.FS,
        subvol_id: u64,
        dir_ino: u64,
        stamp: btrfs.fs.DirStamp,
        requested_name: []const u8,
    ) anyerror!?[]u8 {
        const ScanCtx = struct {
            fs: *btrfs.FS,
            subvol_id: u64,
            dir_ino: u64,
            fn loadCs(ctx: @This()) bool {
                return ctx.fs.isDirCaseSensitiveByInoLocked(ctx.subvol_id, ctx.dir_ino);
            }
            fn scan(ctx: @This(), a: std.mem.Allocator) anyerror![][]u8 {
                const entries = try ctx.fs.readDirByInoLocked(a, ctx.subvol_id, ctx.dir_ino);
                defer btrfs.freeDirEntries(a, entries);
                var names = try a.alloc([]u8, entries.len);
                var filled: usize = 0;
                errdefer {
                    for (0..filled) |i| a.free(names[i]);
                    a.free(names);
                }
                for (entries, 0..) |e, i| {
                    names[i] = try a.dupe(u8, e.name);
                    filled += 1;
                }
                return names;
            }
        };
        return self.case_cache.lookupOrLoadWithCaseFlag(
            out_alloc,
            subvol_id,
            dir_ino,
            stamp,
            requested_name,
            ScanCtx{ .fs = fs, .subvol_id = subvol_id, .dir_ino = dir_ino },
            ScanCtx.loadCs,
            ScanCtx.scan,
        );
    }

    /// Resolves a Windows path honoring `-case-sensitive` (or bounded LRU `DirCaseCache` when off).
    fn resolveCaseInsensitive(self: *Host, allocator: std.mem.Allocator, raw_win_path: []const u8) !btrfs.fs.ResolvedCI {
        const p = try abi.winPathToBtrfs(allocator, raw_win_path);
        defer allocator.free(p);
        return self.fs.resolvePathWithCaseHook(allocator, p, self.case_sensitive, !self.case_sensitive, self, dirCaseHookLookup);
    }

    fn resolveParentCaseInsensitive(self: *Host, allocator: std.mem.Allocator, raw_win_path: []const u8) ![]u8 {
        const p = try abi.winPathToBtrfs(allocator, raw_win_path);
        defer allocator.free(p);
        if (std.mem.eql(u8, p, "/")) return allocator.dupe(u8, "/");

        const last_slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse 0;
        const dir = if (last_slash == 0) "/" else p[0..last_slash];
        const base = p[last_slash + 1 ..];

        var resolved_dir = self.fs.resolvePathWithCaseHook(allocator, dir, self.case_sensitive, !self.case_sensitive, self, dirCaseHookLookup) catch |err| {
            if (err == btrfs.FsError.NotFound) return btrfs.fs.ResolveCIError.ParentPathNotFound;
            return err;
        };
        defer resolved_dir.deinit(allocator);
        return joinPosix(allocator, resolved_dir.path, base);
    }

    fn syncCaseCacheAdd(self: *Host, target_posix: []const u8) void {
        if (self.case_sensitive) return;
        const parent_p = dirNamePosix(target_posix);
        const base = baseNameOf(target_posix);
        const id = self.fs.getDirStampByPath(self.allocator, parent_p) catch return;
        self.case_cache.onEntryAdded(id.subvol_id, id.dir_ino, id.stamp, base);
    }

    fn syncCaseCacheRemove(self: *Host, target_posix: []const u8) void {
        if (self.case_sensitive) return;
        const parent_p = dirNamePosix(target_posix);
        const base = baseNameOf(target_posix);
        const id = self.fs.getDirStampByPath(self.allocator, parent_p) catch return;
        self.case_cache.onEntryRemoved(id.subvol_id, id.dir_ino, id.stamp, base);
    }

    fn syncCaseCacheRename(self: *Host, old_posix: []const u8, new_posix: []const u8) void {
        if (self.case_sensitive) return;
        const old_parent = dirNamePosix(old_posix);
        const new_parent = dirNamePosix(new_posix);
        if (std.mem.eql(u8, old_parent, new_parent)) {
            const id = self.fs.getDirStampByPath(self.allocator, old_parent) catch return;
            self.case_cache.onEntryRenamedSameDir(id.subvol_id, id.dir_ino, id.stamp, baseNameOf(old_posix), baseNameOf(new_posix));
        } else {
            self.syncCaseCacheRemove(old_posix);
            self.syncCaseCacheAdd(new_posix);
        }
    }

    // --- Plan D Zero-Downtime Cross-Process Live Upgrade Implementation ---

    fn hasActiveDispatcher(self: *Host) bool {
        if (self.fs_ptr == null) return false;
        if (self.use_custom_dispatcher) {
            if (self.custom_draining.load(.acquire)) return false;
            self.custom_gate_lock.lockShared();
            const is_go = (self.custom_gate_state == .go);
            self.custom_gate_lock.unlockShared();
            if (!is_go) return false;
            for (0..self.custom_thread_count) |i| {
                if (self.custom_thread_alive[i].load(.acquire)) return true;
            }
            return false;
        }
        return self.standard_dispatcher_active.load(.acquire);
    }

    /// Spawns all custom OVERLAPPED worker threads held behind a startup gate so that partial spawn
    /// failures cleanly abort & join all already-spawned threads before returning (zero UAF!).
    fn prepareCustomOverlappedThreads(self: *Host, thread_count_in: usize) !void {
        const count = std.math.clamp(thread_count_in, 2, 16);
        self.custom_draining.store(false, .release);
        self.custom_gate_lock.lockExclusive();
        self.custom_gate_state = .waiting;
        self.custom_gate_lock.unlockExclusive();
        self.custom_thread_count = 0;

        var spawned: usize = 0;
        errdefer {
            self.custom_gate_lock.lockExclusive();
            self.custom_gate_state = .abort;
            self.custom_gate_cond.broadcast();
            self.custom_gate_lock.unlockExclusive();
            for (0..spawned) |j| {
                if (self.custom_threads[j]) |th| {
                    th.join();
                    self.custom_threads[j] = null;
                }
                self.custom_thread_alive[j].store(false, .release);
            }
            self.custom_thread_count = 0;
        }

        for (0..count) |i| {
            self.custom_thread_alive[i].store(true, .release);
            self.custom_threads[i] = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, customOverlappedDispatcherLoop, .{ self, i });
            spawned += 1;
        }
        self.custom_thread_count = spawned;
    }

    pub fn releaseCustomOverlappedGate(self: *Host) void {
        self.custom_gate_lock.lockExclusive();
        self.custom_gate_state = .go;
        self.custom_gate_cond.broadcast();
        self.custom_gate_lock.unlockExclusive();
        self.maybeStartFlusherThread();
    }

    /// Aborts a staged standby takeover BEFORE the gate was released (e.g., if sending `OK` over the
    /// takeover pipe failed): joins all paused worker threads, closes duplicated kernel handles without
    /// calling FspFsctlStop0/Stop, and marks `handed_off` so `deinit` won't disturb the live volume!
    pub fn abortTakeoverBeforeRelease(self: *Host) void {
        self.custom_gate_lock.lockExclusive();
        self.custom_gate_state = .abort;
        self.custom_gate_cond.broadcast();
        self.custom_gate_lock.unlockExclusive();
        for (0..self.custom_thread_count) |i| {
            if (self.custom_threads[i]) |th| {
                th.join();
                self.custom_threads[i] = null;
            }
            self.custom_thread_alive[i].store(false, .release);
        }
        self.custom_thread_count = 0;
        // Detach without calling FspFsctlStop0/Stop or MountRemove (closes ONLY our duplicated local handles).
        self.completeHandoffAndDetach();
    }

    fn startCustomOverlappedThreads(self: *Host, thread_count_in: usize) !void {
        try self.prepareCustomOverlappedThreads(thread_count_in);
        self.releaseCustomOverlappedGate();
    }

    fn customOverlappedDispatcherLoop(self: *Host, thread_idx: usize) void {
        defer self.custom_thread_alive[thread_idx].store(false, .release);

        // Wait on startup gate until all sibling threads have spawned (or abort cleanly on spawn/ACK failure).
        {
            self.custom_gate_lock.lockExclusive();
            defer self.custom_gate_lock.unlockExclusive();
            while (self.custom_gate_state == .waiting) {
                _ = self.custom_gate_cond.timedWaitMs(&self.custom_gate_lock, 50);
            }
            if (self.custom_gate_state == .abort) return;
        }

        const fp = self.fs_ptr orelse return;
        const vol_handle_raw = fp.volume_handle orelse return;
        const vol_handle: HANDLE = @ptrCast(vol_handle_raw);
        const ioctl_code = self.api.transact_control_code;

        const req_buf = self.allocator.alignedAlloc(u8, .@"16", abi.transact_req_size_max) catch return;
        defer self.allocator.free(req_buf);
        const rsp_buf = self.allocator.alignedAlloc(u8, .@"16", abi.transact_rsp_size_max) catch return;
        defer self.allocator.free(rsp_buf);
        @memset(req_buf, 0);
        @memset(rsp_buf, 0);

        const io_event = CreateEventW(null, 1, 0, null) orelse return;
        defer _ = CloseHandle(io_event);

        const op_enter_ptr = fp.enter_operation orelse return;
        const op_leave_ptr = fp.leave_operation orelse return;
        const op_enter: FnFsOp = @ptrCast(@alignCast(op_enter_ptr));
        const op_leave: FnFsOp = @ptrCast(@alignCast(op_leave_ptr));

        const req_hdr: *abi.FspTransactReqHeader = @ptrCast(@alignCast(req_buf.ptr));
        const rsp_hdr: *abi.FspTransactRspHeader = @ptrCast(@alignCast(rsp_buf.ptr));
        var has_pending_rsp = false;
        var unexpected_exit = false;

        while (true) {
            if (self.custom_draining.load(.acquire)) {
                if (has_pending_rsp) {
                    sendResponseOnly(vol_handle, ioctl_code, rsp_buf.ptr, rsp_hdr.size, io_event);
                    has_pending_rsp = false;
                }
                break;
            }

            var req_bytes: u32 = 0;
            var cancelled_by_drain = false;
            if (!self.transactOnce(
                vol_handle,
                ioctl_code,
                if (has_pending_rsp) rsp_buf.ptr else null,
                if (has_pending_rsp) rsp_hdr.size else 0,
                req_buf.ptr,
                abi.transact_req_size_max,
                io_event,
                &req_bytes,
                &cancelled_by_drain,
            )) {
                if (!cancelled_by_drain and !self.custom_draining.load(.acquire)) {
                    unexpected_exit = true;
                }
                break;
            }

            has_pending_rsp = false;
            @memset(rsp_buf[0..abi.transact_rsp_header_size], 0);
            if (req_bytes == 0) continue;

            const kind = req_hdr.kind;
            rsp_hdr.size = abi.transact_rsp_header_size;
            rsp_hdr.kind = kind;
            rsp_hdr.hint = req_hdr.hint;

            if (kind < abi.fsp_fsctl_transact_kind_count and fp.operations[kind] != null) {
                const op_fn: FnFsOp = @ptrCast(@alignCast(fp.operations[kind].?));
                if (shouldBypassOpGuard(kind, req_bytes, req_buf)) {
                    rsp_hdr.io_status_status = op_fn(fp, req_buf.ptr, rsp_buf.ptr);
                } else {
                    const enter_st = op_enter(fp, req_buf.ptr, rsp_buf.ptr);
                    rsp_hdr.io_status_status = enter_st;
                    if (@as(i32, @bitCast(enter_st)) >= 0) {
                        rsp_hdr.io_status_status = op_fn(fp, req_buf.ptr, rsp_buf.ptr);
                        _ = op_leave(fp, req_buf.ptr, rsp_buf.ptr);
                    }
                }
            } else {
                rsp_hdr.io_status_status = abi.status_invalid_device_request;
            }

            const aligned_size: u32 = (@as(u32, rsp_hdr.size) + 7) & ~@as(u32, 7);
            if (aligned_size > abi.transact_rsp_size_max) {
                @memset(rsp_buf[0..abi.transact_rsp_header_size], 0);
                rsp_hdr.size = abi.transact_rsp_header_size;
                rsp_hdr.kind = kind;
                rsp_hdr.hint = req_hdr.hint;
                rsp_hdr.io_status_status = abi.status_invalid_device_request;
                has_pending_rsp = true;
            } else if (rsp_hdr.io_status_status == abi.status_pending) {
                @memset(rsp_buf[0..abi.transact_rsp_header_size], 0);
                has_pending_rsp = false;
            } else {
                if (aligned_size > rsp_hdr.size) {
                    @memset(rsp_buf[rsp_hdr.size..aligned_size], 0);
                }
                rsp_hdr.size = @intCast(aligned_size);
                has_pending_rsp = true;
            }
        }

        if (unexpected_exit and !self.custom_draining.load(.acquire) and !self.handed_off.load(.acquire)) {
            self.stopping.store(true, .release);
            _ = SetEvent(self.stopped_event);
        }
    }

    fn transactOnce(
        self: *Host,
        vol_handle: HANDLE,
        ioctl_code: u32,
        rsp_ptr: ?*const anyopaque,
        rsp_size: u32,
        req_ptr: *anyopaque,
        req_cap: u32,
        io_event: HANDLE,
        out_req_bytes: *u32,
        out_cancelled_by_drain: *bool,
    ) bool {
        out_req_bytes.* = 0;
        out_cancelled_by_drain.* = false;
        _ = ResetEvent(io_event);
        var ov: WinOverlapped = .{ .h_event = io_event };
        var transferred: DWORD = 0;

        if (DeviceIoControl(vol_handle, ioctl_code, rsp_ptr, rsp_size, req_ptr, req_cap, &transferred, &ov) != 0) {
            out_req_bytes.* = transferred;
            return true;
        }
        var err = GetLastError();
        if (err == ERROR_IO_PENDING) {
            if (GetOverlappedResult(vol_handle, &ov, &transferred, 1) != 0) {
                out_req_bytes.* = transferred;
                return true;
            }
            err = GetLastError();
        }
        out_cancelled_by_drain.* = self.custom_draining.load(.acquire) and err == ERROR_OPERATION_ABORTED;
        return false;
    }

    fn sendResponseOnly(vol_handle: HANDLE, ioctl_code: u32, rsp_ptr: *const anyopaque, rsp_size: u32, io_event: HANDLE) void {
        _ = ResetEvent(io_event);
        var ov: WinOverlapped = .{ .h_event = io_event };
        var transferred: DWORD = 0;
        if (DeviceIoControl(vol_handle, ioctl_code, rsp_ptr, rsp_size, null, 0, &transferred, &ov) == 0) {
            if (GetLastError() == ERROR_IO_PENDING) {
                _ = GetOverlappedResult(vol_handle, &ov, &transferred, 1);
            }
        }
    }

    var g_drain_probes_inflight: std.atomic.Value(usize) = .init(0);

    fn tryAcquireDrainProbeSlot(max_inflight: usize) bool {
        var cur = g_drain_probes_inflight.load(.acquire);
        while (cur < max_inflight) {
            if (g_drain_probes_inflight.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire)) |observed| {
                cur = observed;
            } else {
                return true;
            }
        }
        return false;
    }

    fn fireDrainWakeupProbes(self: *Host, count: usize) void {
        if (count == 0) return;
        const max_inflight = @max(self.custom_thread_count, 1);
        if (g_drain_probes_inflight.load(.acquire) >= max_inflight) return;

        const vol_name = self.kernelVolumeNameAlloc(self.allocator) catch return;
        defer self.allocator.free(vol_name);

        const base_prefix = if (vol_name.len > 0)
            std.fmt.allocPrint(self.allocator, "\\\\?\\GLOBALROOT{s}", .{vol_name}) catch return
        else if (self.mount_point_req.len >= 2 and self.mount_point_req[1] == ':')
            std.fmt.allocPrint(self.allocator, "\\\\?\\{s}", .{self.mount_point_req[0..2]}) catch return
        else
            return;
        defer self.allocator.free(base_prefix);

        const ProbeWorker = struct {
            wpath: [:0]u16,
            alloc: std.mem.Allocator,
            fn run(ctx: @This()) void {
                defer _ = g_drain_probes_inflight.fetchSub(1, .release);
                defer ctx.alloc.free(ctx.wpath);
                _ = GetFileAttributesW(ctx.wpath.ptr);
            }
        };

        for (0..count) |_| {
            if (!tryAcquireDrainProbeSlot(max_inflight)) break;
            const seq = self.drain_probe_seq.fetchAdd(1, .monotonic) + 1;
            const p = std.fmt.allocPrint(self.allocator, "{s}\\__btrfs_win_drain_{d}", .{ base_prefix, seq }) catch {
                _ = g_drain_probes_inflight.fetchSub(1, .release);
                continue;
            };
            defer self.allocator.free(p);
            const wp = std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, p) catch {
                _ = g_drain_probes_inflight.fetchSub(1, .release);
                continue;
            };
            if (std.Thread.spawn(.{ .stack_size = 512 * 1024 }, ProbeWorker.run, .{ProbeWorker{ .wpath = wp, .alloc = self.allocator }})) |th| {
                th.detach();
            } else |_| {
                self.allocator.free(wp);
                _ = g_drain_probes_inflight.fetchSub(1, .release);
            }
        }
    }

    fn drainAndJoinCustomThreads(self: *Host, for_unmount: bool) void {
        if (self.custom_thread_count == 0) return;
        self.custom_draining.store(true, .release);

        if (for_unmount) {
            if (self.fs_ptr) |fp| {
                if (fp.volume_handle) |vh| {
                    if (self.api.fsctl_stop0) |stop0| {
                        _ = stop0(@ptrCast(vh));
                    }
                }
            }
        } else {
            // Live handoff drain WITHOUT FspFsctlStop0/Stop: wake idle threads blocked inside FSP_IOCTL_TRANSACT
            // by posting lightweight non-cached lookup probes; each thread replies via sendResponseOnly and exits
            // cleanly while real client IRPs stay safely queued inside WinFsp's kernel FspIoq!
            const t0 = btrfs_metrics.monotonicNs();
            var last_probe_ns: u64 = 0;
            var polls: usize = 0;
            while (true) : (polls += 1) {
                var alive: usize = 0;
                for (0..self.custom_thread_count) |i| {
                    if (self.custom_thread_alive[i].load(.acquire)) alive += 1;
                }
                if (alive == 0) break;
                if (polls == 0 or btrfs_metrics.elapsedNs(last_probe_ns) >= 3 * 1_000_000) {
                    self.fireDrainWakeupProbes(alive);
                    last_probe_ns = btrfs_metrics.monotonicNs();
                }
                const elapsed_ms = btrfs_metrics.elapsedNs(t0) / 1_000_000;
                if (polls < 32) {
                    std.atomic.spinLoopHint();
                } else if (elapsed_ms < 5) {
                    Sleep(0);
                } else if (elapsed_ms < 50) {
                    Sleep(1);
                } else {
                    Sleep(5);
                }
            }
        }

        for (0..self.custom_thread_count) |i| {
            if (self.custom_threads[i]) |th| {
                th.join();
                self.custom_threads[i] = null;
            }
        }
        self.custom_thread_count = 0;
    }

    fn stopCustomDispatcherForUnmount(self: *Host, fp: *abi.FileSystem) void {
        self.drainAndJoinCustomThreads(true);
        if (fp.volume_handle) |vh| {
            if (self.api.fsctl_stop) |stop_fn| {
                _ = stop_fn(@ptrCast(vh));
            }
        }
    }

    fn cleanupOwnedCustomFsStruct(self: *Host, fp: *abi.FileSystem) void {
        if (self.api.mount_remove) |rm_fn| {
            if (fp.mount_point != null) {
                var desc: abi.FspMountDesc = .{
                    .volume_handle = fp.volume_handle,
                    .volume_name = @ptrCast(&fp.volume_name),
                    .mount_point = fp.mount_point,
                    .mount_handle = fp.mount_handle,
                };
                _ = rm_fn(&desc);
            }
        }
        if (fp.volume_handle) |vh| {
            const h: HANDLE = @ptrCast(vh);
            if (h != INVALID_HANDLE_VALUE) _ = CloseHandle(h);
        }
        fp.user_context = null;
        self.allocator.destroy(fp);
        if (self.custom_mount_point_buf) |mpb| {
            self.allocator.free(mpb);
            self.custom_mount_point_buf = null;
        }
    }

    /// Exports a point-in-time snapshot of all open WinFsp handles for Plan D cross-process handoff.
    pub fn exportOpenHandlesAlloc(self: *Host, allocator: std.mem.Allocator) !struct {
        handles: []live_upgrade.OpenHandleState,
        next_handle_id: u64,
    } {
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();

        const list = try allocator.alloc(live_upgrade.OpenHandleState, self.handles.count());
        var filled: usize = 0;
        errdefer {
            for (0..filled) |i| {
                allocator.free(list[i].path);
                allocator.free(list[i].name);
                if (list[i].streamName) |sn| allocator.free(sn);
                if (list[i].streamXattrKey) |sk| allocator.free(sk);
            }
            allocator.free(list);
        }

        var it = self.handles.keyIterator();
        while (it.next()) |node_ptr| {
            const node = node_ptr.*;
            node.lock.lockShared();
            const p_dup = try allocator.dupe(u8, node.path);
            node.lock.unlockShared();
            errdefer allocator.free(p_dup);
            const n_dup = try allocator.dupe(u8, baseNameOf(p_dup));
            errdefer allocator.free(n_dup);
            const sn_dup: ?[]u8 = if (node.stream_name.len > 0) try allocator.dupe(u8, node.stream_name) else null;
            errdefer if (sn_dup) |s| allocator.free(s);
            const sk_dup: ?[]u8 = if (node.stream_name.len > 0) try adsXattrKeyAlloc(allocator, self.ads_layout, node.stream_name) else null;
            errdefer if (sk_dup) |s| allocator.free(s);

            list[filled] = .{
                .id = node.id,
                .fcbId = node.inode.fcb_id,
                .path = p_dup,
                .name = n_dup,
                .subvolId = node.subvol_id,
                .ino = node.ino,
                .isDir = node.is_dir,
                .isSymlink = node.isSymlink(),
                .isDirSymlink = node.isDirSymlink(),
                .isEmptySubvolStub = node.is_empty_subvol_stub,
                .streamName = sn_dup,
                .streamXattrKey = sk_dup,
                .grantedAccess = node.granted_access,
                .deletePending = node.delete_pending.load(.acquire),
                .isOrphaned = node.isOrphan(),
                .refCount = node.ref_count,
            };
            filled += 1;
        }
        return .{
            .handles = list,
            .next_handle_id = self.next_handle_id.load(.acquire),
        };
    }

    pub fn freeExportedHandles(allocator: std.mem.Allocator, handles: []const live_upgrade.OpenHandleState) void {
        for (handles) |h| {
            allocator.free(h.path);
            allocator.free(h.name);
            if (h.streamName) |sn| allocator.free(sn);
            if (h.streamXattrKey) |sk| allocator.free(sk);
        }
        allocator.free(handles);
    }

    pub fn importOpenHandles(self: *Host, records: []const live_upgrade.OpenHandleState, next_id_in: u64) !void {
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();

        try self.handles.ensureTotalCapacity(self.allocator, @intCast(records.len));
        try self.handles_by_id.ensureTotalCapacity(self.allocator, @intCast(records.len));
        try self.inodes.ensureTotalCapacity(self.allocator, @intCast(records.len));

        var max_id: u64 = next_id_in;
        for (records) |r| {
            const rc: u32 = @max(@as(u32, 1), r.refCount);
            const key: NodeKey = .{ .subvol_id = r.subvolId, .ino = r.ino };
            const gop = self.inodes.getOrPutAssumeCapacity(key);
            const st: *InodeState = if (gop.found_existing) blk: {
                const existing = gop.value_ptr.*;
                existing.open_count += rc;
                if (r.isOrphaned) existing.is_orphan.store(true, .release);
                break :blk existing;
            } else blk: {
                const fresh = try self.allocator.create(InodeState);
                fresh.* = .{
                    .fcb_id = if (r.fcbId != 0) r.fcbId else r.id,
                    .subvol_id = r.subvolId,
                    .ino = r.ino,
                    .open_count = rc,
                    .is_orphan = .init(r.isOrphaned),
                    .is_symlink = .init(r.isSymlink),
                    .is_dir_symlink = .init(r.isDirSymlink),
                    .xattr_meta_packed = .init(0),
                };
                gop.value_ptr.* = fresh;
                break :blk fresh;
            };

            const path_dup = try self.allocator.dupe(u8, r.path);
            errdefer self.allocator.free(path_dup);
            const stream_dup: []u8 = if (r.streamName) |sn|
                (if (sn.len > 0) try self.allocator.dupe(u8, sn) else &.{})
            else
                &.{};
            errdefer if (stream_dup.len > 0) self.allocator.free(stream_dup);

            const node = try self.allocator.create(FileNode);
            node.* = .{
                .id = r.id,
                .inode = st,
                .ref_count = rc,
                .deleted = r.isOrphaned,
                .delete_pending = .init(r.deletePending),
                .path = path_dup,
                .stream_name = stream_dup,
                .subvol_id = r.subvolId,
                .ino = r.ino,
                .is_dir = r.isDir,
                .is_empty_subvol_stub = r.isEmptySubvolStub,
                .is_hidden = .init(isHiddenName(path_dup)),
                .granted_access = r.grantedAccess,
            };
            self.handles.putAssumeCapacity(node, {});
            self.handles_by_id.putAssumeCapacity(r.id, node);
            if (r.id >= max_id) max_id = r.id + 1;
            if (st.fcb_id >= max_id) max_id = st.fcb_id + 1;
        }
        self.next_handle_id.store(max_id, .release);
        self.metrics.setOpenHandleCount(self.handles.count());
    }

    /// Duplicates VolumeHandle and MountHandle (preserving low service-context bit 0 on MountHandle!) into `target_pid`.
    pub fn duplicateKernelHandlesToProcess(self: *Host, target_pid: u32) WinFspError!struct {
        volume_handle: i64,
        mount_handle: i64,
    } {
        if (!self.use_custom_dispatcher or self.fs_ptr == null) return WinFspError.LiveUpgradeNotActive;
        const fp = self.fs_ptr.?;
        const h_target = OpenProcess(PROCESS_DUP_HANDLE, 0, target_pid) orelse return WinFspError.HandleDuplicateFailed;
        defer _ = CloseHandle(h_target);

        const self_proc = GetCurrentProcess();
        const vh_raw = fp.volume_handle orelse return WinFspError.HandleDuplicateFailed;
        var dup_vol: HANDLE = INVALID_HANDLE_VALUE;
        if (DuplicateHandle(self_proc, @ptrCast(vh_raw), h_target, &dup_vol, 0, 0, DUPLICATE_SAME_ACCESS) == 0) {
            return WinFspError.HandleDuplicateFailed;
        }

        var dup_mount_i64: i64 = 0;
        if (fp.mount_handle) |mh_raw| {
            const mh_u: usize = @intFromPtr(mh_raw);
            const tag: usize = mh_u & 1;
            const clean_u: usize = mh_u & ~@as(usize, 1);
            if (clean_u != 0 and clean_u != std.math.maxInt(usize)) {
                var dup_mh: HANDLE = INVALID_HANDLE_VALUE;
                if (DuplicateHandle(self_proc, @ptrFromInt(clean_u), h_target, &dup_mh, 0, 0, DUPLICATE_SAME_ACCESS) == 0) {
                    return WinFspError.HandleDuplicateFailed;
                }
                dup_mount_i64 = @intCast(@as(isize, @bitCast(@intFromPtr(dup_mh) | tag)));
            }
        }
        return .{
            .volume_handle = @intCast(@as(isize, @bitCast(@intFromPtr(dup_vol)))),
            .mount_handle = dup_mount_i64,
        };
    }

    /// Marks the underlying FS/Device engine detached (about to be closed for handoff) so any
    /// subsequent error-unwind `Host.stop()` will never dereference a closed FS pointer.
    pub fn detachEngineForHandoff(self: *Host) void {
        self.engine_attached.store(false, .release);
    }

    /// Drains all custom OVERLAPPED transact threads WITHOUT calling FspFsctlStop0/Stop so client IRPs queue safely.
    /// Does NOT set terminal `stopping` so a successful rollback never causes the mount loop to unmount!
    pub fn drainForLiveHandoff(self: *Host) WinFspError!void {
        if (!self.use_custom_dispatcher) return WinFspError.LiveUpgradeNotActive;
        self.flusher_stop.store(true, .release);
        if (self.flusher_thread) |th| {
            th.join();
            self.flusher_thread = null;
        }
        self.drainAndJoinCustomThreads(false);
    }

    /// Rolls back a failed handoff: rebinds reopened FS/Device, clears caches, and resumes OVERLAPPED transact threads.
    pub fn resumeAfterHandoffRollback(self: *Host, reopened_fs: *btrfs.FS, reopened_dev: blockdev.Device) !void {
        if (!self.use_custom_dispatcher) return WinFspError.LiveUpgradeNotActive;
        self.fs = reopened_fs;
        self.dev = reopened_dev;
        self.engine_attached.store(true, .release);
        self.flusher_stop.store(false, .release);
        self.case_cache.clear();
        {
            self.handle_lock.lockShared();
            defer self.handle_lock.unlockShared();
            var it = self.handles.keyIterator();
            while (it.next()) |node_ptr| {
                const node = node_ptr.*;
                node.lock.lockExclusive();
                if (node.dir_snap) |*snap| {
                    snap.deinit(self.allocator);
                    node.dir_snap = null;
                }
                node.lock.unlockExclusive();
            }
        }
        try self.startCustomOverlappedThreads(defaultDispatcherThreadCount());
        self.maybeStartFlusherThread();
    }

    /// Finalizes a confirmed handoff: closes ONLY this process's local copies of VolumeHandle & MountHandle
    /// (refcount 2 -> 1, kernel volume stays alive in standby!) WITHOUT calling FspFsctlStop0/Stop/MountRemove.
    pub fn completeHandoffAndDetach(self: *Host) void {
        if (self.handed_off.swap(true, .acq_rel)) return;
        self.stopping.store(true, .release);
        self.cleanup_started.store(true, .release);
        self.case_cache.clear();

        if (self.fs_ptr) |fp| {
            const vh = fp.volume_handle;
            const mh = fp.mount_handle;
            fp.volume_handle = null;
            fp.mount_handle = null;
            fp.user_context = null;

            if (vh) |v| {
                const h: HANDLE = @ptrCast(v);
                if (h != INVALID_HANDLE_VALUE) _ = CloseHandle(h);
            }
            if (mh) |m| {
                const raw_u: usize = @intFromPtr(m) & ~@as(usize, 1);
                if (raw_u != 0 and raw_u != std.math.maxInt(usize)) {
                    _ = CloseHandle(@ptrFromInt(raw_u));
                }
            }
            if (self.owns_custom_fs_struct) {
                self.allocator.destroy(fp);
            }
            self.fs_ptr = null;
        }
        self.stopped.store(true, .release);
        _ = SetEvent(self.stopped_event);
    }

    /// Standby takeover entry point: attaches to an already-mounted WinFsp kernel volume using duplicated
    /// VolumeHandle + MountHandle and serialized handles, starting OVERLAPPED transact threads immediately!
    pub fn attachForLiveTakeover(
        allocator: std.mem.Allocator,
        fs: *btrfs.FS,
        dev: blockdev.Device,
        payload: live_upgrade.LiveUpgradeHandoffPayload,
        out_import_ms: *f64,
        out_start_threads_ms: *f64,
    ) !*Host {
        out_import_ms.* = 0;
        out_start_threads_ms.* = 0;
        if (payload.protocolVersion != live_upgrade.current_protocol_version) return WinFspError.LiveUpgradeUnsupported;

        const api = try loadWinFspApi(allocator);
        if (!api.live_upgrade_supported) return WinFspError.LiveUpgradeUnsupported;

        const sd_bytes = try buildDefaultSD(allocator);
        errdefer allocator.free(sd_bytes);

        const cfg = payload.config;
        const tuning = cfg.resolveTuning();
        const sb = fs.superblock();
        const read_only = cfg.readOnly or dev.readOnly() or fs.isReadOnly();
        const sync_mode = cfg.syncMode;
        const writeback = !read_only and !sync_mode;
        fs.setWriteback(writeback);
        if (cfg.compression != btrfs.constants.compress_none) {
            fs.setDefaultCompress(cfg.compression);
        }

        const raw_label = if (payload.volumeLabel.len > 0)
            payload.volumeLabel
        else if (cfg.volumeName.len > 0)
            cfg.volumeName
        else if (sb.labelSlice().len > 0)
            sb.labelSlice()
        else
            "Btrfs";
        const vol_label = try allocator.dupe(u8, raw_label);
        errdefer allocator.free(vol_label);

        const norm_unc = if (cfg.uncPrefix.len > 0)
            abi.normalizeUncPrefix(allocator, cfg.uncPrefix) catch try allocator.alloc(u8, 0)
        else
            try allocator.alloc(u8, 0);
        errdefer allocator.free(norm_unc);

        const mp_req = try allocator.dupe(u8, payload.mountPoint);
        errdefer allocator.free(mp_req);

        const ev = CreateEventW(null, 1, 0, null) orelse return WinFspError.EventCreationFailed;
        errdefer _ = CloseHandle(ev);

        const fs_struct = try allocator.create(abi.FileSystem);
        errdefer allocator.destroy(fs_struct);
        fs_struct.* = .{};

        var mp_w: ?[:0]u16 = null;
        errdefer if (mp_w) |m| allocator.free(m);
        if (payload.mountPoint.len > 0) {
            mp_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, payload.mountPoint) catch return WinFspError.InvalidPath;
        }

        var owned_uid_map: ?*uid_map_mod.UidMap = null;
        errdefer if (owned_uid_map) |um| {
            um.deinit();
            allocator.destroy(um);
        };
        {
            var threaded = std.Io.Threaded.init(allocator, .{});
            defer threaded.deinit();
            owned_uid_map = try uid_map_mod.UidMap.load(allocator, threaded.io(), cfg.uidMapPath, cfg.defaultUid, cfg.defaultGid);
        }

        const host = try allocator.create(Host);
        errdefer allocator.destroy(host);

        const eff_timeout: u32 = tuning.file_info_timeout_ms orelse
            (if (!read_only and sync_mode) @as(u32, 1000) else INFINITE);

        host.* = .{
            .allocator = allocator,
            .api = api,
            .fs = fs,
            .dev = dev,
            .read_only = read_only,
            .writeback = writeback,
            .sync_mode = sync_mode,
            .discard_on_unmount = cfg.discard and !read_only,
            .hide_dot_files = cfg.hideDotFiles,
            .case_sensitive = cfg.caseSensitive,
            .enable_streams = cfg.enableStreams,
            .ads_layout = cfg.effectiveAdsLayout(),
            .enable_acl = cfg.enableAcl,
            .uid_map = owned_uid_map,
            .owns_uid_map = owned_uid_map != null,
            .flush_interval_ms = tuning.flush_interval_ms,
            .sector_size = sb.sectorsize,
            .vol_label = vol_label,
            .unc_prefix = norm_unc,
            .mount_point_req = mp_req,
            .default_sd = sd_bytes,
            .fs_ptr = fs_struct,
            .iface = makeInterface(cfg.enableStreams),
            .case_cache_max_dirs = tuning.dir_case_cache_max_dirs,
            .case_cache_max_entries = tuning.dir_case_cache_max_entries,
            .effective_file_info_timeout_ms = eff_timeout,
            .use_custom_dispatcher = true,
            .owns_custom_fs_struct = true,
            .custom_mount_point_buf = mp_w,
            .stopped_event = ev,
        };
        host.case_cache = dir_case_cache.DirCaseCache.init(
            allocator,
            &host.metrics,
            tuning.dir_case_cache_max_dirs,
            tuning.dir_case_cache_max_entries,
        );
        errdefer host.case_cache.deinit();

        // Populate 792-byte FSP_FILE_SYSTEM struct matching WinFsp 2.x ABI!
        fs_struct.user_context = host;
        fs_struct.volume_handle = @ptrFromInt(@as(usize, @bitCast(@as(isize, @intCast(payload.volumeHandle)))));
        _ = abi.copyUtf16Fixed(&fs_struct.volume_name, payload.volumeName);
        fs_struct.operations = api.operations;
        fs_struct.interface = &host.iface;
        fs_struct.op_guard_strategy = abi.op_guard_strategy_fine;
        fs_struct.op_guard_lock = null; // SRWLOCK_INIT == 0
        fs_struct.enter_operation = api.op_enter;
        fs_struct.leave_operation = api.op_leave;
        fs_struct.debug_log = if (cfg.debugLog) 0xFFFFFFFF else 0;
        fs_struct.um_file_context_is_user_context2 = 0;
        fs_struct.um_file_context_is_full_context = 1; // Matches VolFlagUmFileContextIsFullContext!
        fs_struct.um_flags = 1; // UmNoReparsePointsDirCheck = 1
        if (mp_w) |m| fs_struct.mount_point = m.ptr;
        if (payload.mountHandle != 0) {
            fs_struct.mount_handle = @ptrFromInt(@as(usize, @bitCast(@as(isize, @intCast(payload.mountHandle)))));
        }

        const imp_t0 = btrfs_metrics.monotonicNs();
        try host.importOpenHandles(payload.handleSlice(), payload.nextHandleId);
        out_import_ms.* = btrfs_metrics.nsToMsF64(btrfs_metrics.elapsedNs(imp_t0));

        const thr_t0 = btrfs_metrics.monotonicNs();
        // Prepare all worker threads paused at the startup gate; caller releases gate ONLY after
        // sending `OK` over the takeover pipe succeeds (eliminates dual-dispatcher split-brain!).
        try host.prepareCustomOverlappedThreads(defaultDispatcherThreadCount());
        out_start_threads_ms.* = btrfs_metrics.nsToMsF64(btrfs_metrics.elapsedNs(thr_t0));
        return host;
    }
};

fn joinPosix(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) std.mem.Allocator.Error![]u8 {
    if (std.mem.eql(u8, dir, "/")) {
        return std.fmt.allocPrint(allocator, "/{s}", .{name});
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
}

fn dirNamePosix(p: []const u8) []const u8 {
    if (p.len <= 1) return "/";
    const idx = std.mem.lastIndexOfScalar(u8, p, '/') orelse return "/";
    if (idx == 0) return "/";
    return p[0..idx];
}

fn readWideStringAlloc(allocator: std.mem.Allocator, ptr: ?[*:0]const u16) ![]u8 {
    const p = ptr orelse return allocator.alloc(u8, 0);
    const slice = std.mem.span(p);
    return std.unicode.wtf16LeToWtf8Alloc(allocator, slice);
}

fn lookupHost(fs_ptr: *abi.FileSystem) ?*Host {
    const uc = fs_ptr.user_context orelse return null;
    return @ptrCast(@alignCast(uc));
}

fn adsXattrKeyAlloc(allocator: std.mem.Allocator, layout: btrfs.AdsLayout, stream_name: []const u8) ![]u8 {
    return btrfs.ads.xattrKeyAlloc(allocator, layout, stream_name);
}

fn findAdsXattrKeyByIno(h: *Host, subvol_id: u64, ino: u64, is_stub: bool, stream_name: []const u8) !?[]u8 {
    if (!btrfs.ads.isValidStreamName(stream_name, h.ads_layout)) return null;
    // Fast path: exact match.
    const exact = try adsXattrKeyAlloc(h.allocator, h.ads_layout, stream_name);
    if (h.fs.getXattrByIno(h.allocator, subvol_id, ino, is_stub, exact)) |v| {
        h.allocator.free(v);
        return exact;
    } else |_| {
        h.allocator.free(exact);
    }
    if (h.case_sensitive) return null;

    // Case-insensitive match across existing layout-specific ADS xattrs (strictly filtering WinBtrfs reserved keys).
    const entries = h.fs.listXattrsWithValuesByIno(h.allocator, subvol_id, ino, is_stub) catch return null;
    defer btrfs.freeXattrEntries(h.allocator, entries);
    for (entries) |e| {
        if (btrfs.ads.extractStreamName(e.name, h.ads_layout)) |cand| {
            if (std.ascii.eqlIgnoreCase(cand, stream_name)) {
                return try h.allocator.dupe(u8, e.name);
            }
        }
    }
    return null;
}

fn fillStreamFileInfo(dst: ?*abi.FileInfo, base_st: btrfs.StatInfo, base_name: []const u8, sector_size: u64, xattr_meta: btrfs.XattrMeta, hide_dot_files: bool, stream_len: u64) void {
    const out = dst orelse return;
    abi.fillFileInfoEx(out, base_st, base_name, sector_size, xattr_meta, hide_dot_files);
    out.file_attributes &= ~abi.file_attribute_directory;
    if (out.file_attributes == 0) out.file_attributes = abi.file_attribute_normal;
    out.file_size = stream_len;
    const ss = if (sector_size == 0) 4096 else sector_size;
    out.allocation_size = if (stream_len == 0) 0 else ((stream_len + ss - 1) / ss) * ss;
}

fn fillOpenFileInfoFromStat(
    allocator: std.mem.Allocator,
    ofi_opt: ?*abi.OpenFileInfo,
    resolved_btrfs_path: []const u8,
    st: btrfs.StatInfo,
    name_hint: []const u8,
    sector_size: u64,
    xattr_meta: btrfs.XattrMeta,
    hide_dot_files: bool,
    is_dir_symlink: bool,
) void {
    const ofi = ofi_opt orelse return;
    abi.fillFileInfoFull(&ofi.file_info, st, name_hint, sector_size, xattr_meta, hide_dot_files, is_dir_symlink);
    if (ofi.normalized_name) |dst_ptr| {
        if (ofi.normalized_name_size > 0) {
            const win_path = abi.btrfsPathToWin(allocator, resolved_btrfs_path) catch return;
            defer allocator.free(win_path);
            const u16_slice = std.unicode.wtf8ToWtf16LeAlloc(allocator, win_path) catch return;
            defer allocator.free(u16_slice);
            const byte_len = u16_slice.len * 2;
            if (byte_len <= ofi.normalized_name_size) {
                @memcpy(dst_ptr[0..u16_slice.len], u16_slice);
                ofi.normalized_name_size = @intCast(byte_len);
            }
        }
    }
}

// --- WinFsp FSP_FILE_SYSTEM_INTERFACE Callbacks (callconv(.winapi)) ---

fn cbGetVolumeInfo(fs_ptr: *abi.FileSystem, vol_info: *abi.VolumeInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const st = h.fs.statFS();
    vol_info.* = .{
        .total_size = st.total_bytes,
        .free_size = st.free_bytes,
    };
    h.label_lock.lockShared();
    defer h.label_lock.unlockShared();
    vol_info.volume_label_length = abi.copyUtf16Fixed(&vol_info.volume_label, h.vol_label);
    return abi.status_success;
}

fn cbSetVolumeLabel(
    fs_ptr: *abi.FileSystem,
    volume_label_w: [*:0]const u16,
    vol_info: *abi.VolumeInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;

    // ZIG-WIN-LABEL-PUBLISH: Own the converted buffer before committing to disk so post-commit
    // cache update is an infallible pointer handoff (never splits committed vs cached label!).
    const new_label = readWideStringAlloc(h.allocator, volume_label_w) catch return abi.status_internal_error;
    var label_owned = true;
    defer if (label_owned) h.allocator.free(new_label);

    h.fs.setVolumeLabel(new_label) catch |err| return abi.mapErrorToNtStatus(err);

    {
        h.label_lock.lockExclusive();
        defer h.label_lock.unlockExclusive();
        h.allocator.free(h.vol_label);
        h.vol_label = new_label;
        label_owned = false;
    }

    return cbGetVolumeInfo(fs_ptr, vol_info);
}

fn cbGetSecurityByName(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    p_file_attrs: ?*u32,
    sec_desc: ?[*]u8,
    p_sec_desc_size: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.get_sec_by_name_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.get_sec_by_name_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    const sp = abi.splitStreamPath(raw);
    if (sp.is_named_stream and (!h.enable_streams or !btrfs.ads.isValidStreamName(sp.stream_name, h.ads_layout))) return abi.status_object_name_invalid;

    var resolved = h.resolveCaseInsensitive(h.allocator, sp.base_win_path) catch |err| {
        // When an intermediate component is a symlink (NotDir), ask WinFsp to locate the reparse
        // point along the path so it invokes ResolveReparsePoints for transparent directory symlink traversal.
        if (!sp.is_named_stream and err == btrfs.FsError.NotDir) {
            if (h.api.fs_find_reparse_point) |find_fn| {
                var dummy_idx: u32 = 0;
                if (find_fn(fs_ptr, cbGetReparsePointByName, null, file_name_w, p_file_attrs orelse &dummy_idx) != 0) {
                    return abi.status_reparse;
                }
            }
        }
        return abi.mapErrorToNtStatus(err);
    };
    defer resolved.deinit(h.allocator);

    if (sp.is_named_stream) {
        const ads_key = (findAdsXattrKeyByIno(h, resolved.stat.subvol_id, resolved.stat.ino, resolved.is_empty_subvol_stub, sp.stream_name) catch return abi.status_internal_error) orelse {
            return abi.status_object_name_not_found;
        };
        h.allocator.free(ads_key);
    }

    if (p_file_attrs) |pa| {
        var fsp_fi: abi.FileInfo = .{};
        abi.fillFileInfoFull(&fsp_fi, resolved.stat, baseNameOf(resolved.path), h.sector_size, resolved.xattr_meta, h.hide_dot_files, resolved.is_dir_symlink);
        pa.* = fsp_fi.file_attributes;
    }
    return h.copySecurityForIno(resolved.stat.subvol_id, resolved.stat.ino, resolved.is_empty_subvol_stub, sec_desc, p_sec_desc_size);
}

fn cbOpen(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    create_options: u32,
    granted_access: u32,
    p_file_ctx: *?*anyopaque,
    open_file_info: ?*abi.OpenFileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.open_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.open_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    const sp = abi.splitStreamPath(raw);
    if (sp.is_named_stream and (!h.enable_streams or !btrfs.ads.isValidStreamName(sp.stream_name, h.ads_layout))) return abi.status_object_name_invalid;

    var resolved = h.resolveCaseInsensitive(h.allocator, sp.base_win_path) catch |err| return abi.mapErrorToNtStatus(err);
    defer resolved.deinit(h.allocator);

    if (sp.is_named_stream) {
        if ((create_options & abi.file_directory_file) != 0) return abi.status_not_a_directory;
        const ads_key = (findAdsXattrKeyByIno(h, resolved.stat.subvol_id, resolved.stat.ino, resolved.is_empty_subvol_stub, sp.stream_name) catch return abi.status_internal_error) orelse {
            return abi.status_object_name_not_found;
        };
        defer h.allocator.free(ads_key);
        const val = h.fs.getXattrByIno(h.allocator, resolved.stat.subvol_id, resolved.stat.ino, resolved.is_empty_subvol_stub, ads_key) catch |err| return abi.mapErrorToNtStatus(err);
        defer h.allocator.free(val);

        const actual_stream = btrfs.ads.extractStreamName(ads_key, h.ads_layout) orelse return abi.status_object_name_invalid;
        const node = h.acquireFileNode(
            resolved.path,
            resolved.stat.subvol_id,
            resolved.stat.ino,
            false,
            resolved.stat.isSymlink(),
            resolved.is_dir_symlink,
            resolved.is_empty_subvol_stub,
            actual_stream,
            granted_access,
        ) catch return abi.status_internal_error;
        node.setXattrMeta(resolved.xattr_meta);
        Host.writeFullContext(p_file_ctx, node);
        if (open_file_info) |ofi| {
            fillStreamFileInfo(&ofi.file_info, resolved.stat, baseNameOf(resolved.path), h.sector_size, resolved.xattr_meta, h.hide_dot_files, val.len);
        }
        return abi.status_success;
    }

    const eff_is_dir = resolved.stat.isDir() or (resolved.stat.isSymlink() and resolved.is_dir_symlink);
    if ((create_options & abi.file_directory_file) != 0 and !eff_is_dir) {
        return abi.status_not_a_directory;
    }
    if ((create_options & abi.file_non_directory_file) != 0 and eff_is_dir) {
        return abi.status_file_is_a_directory;
    }

    if (h.syncKernelAliasOnOpen(resolved.stat.subvol_id, resolved.stat.ino, sp.base_win_path, eff_is_dir)) {
        if (h.fs.statByIno(resolved.stat.subvol_id, resolved.stat.ino, resolved.is_empty_subvol_stub)) |fresh_st| {
            resolved.stat = fresh_st;
        } else |_| {}
    }

    const node = h.acquireFileNode(
        resolved.path,
        resolved.stat.subvol_id,
        resolved.stat.ino,
        resolved.stat.isDir(),
        resolved.stat.isSymlink(),
        resolved.is_dir_symlink,
        resolved.is_empty_subvol_stub,
        "",
        granted_access,
    ) catch return abi.status_internal_error;
    h.recordWinPathForIno(resolved.stat.subvol_id, resolved.stat.ino, sp.base_win_path, granted_access);
    node.setXattrMeta(resolved.xattr_meta);
    Host.writeFullContext(p_file_ctx, node);
    fillOpenFileInfoFromStat(
        h.allocator,
        open_file_info,
        resolved.path,
        resolved.stat,
        baseNameOf(resolved.path),
        h.sector_size,
        resolved.xattr_meta,
        h.hide_dot_files,
        resolved.is_dir_symlink,
    );
    return abi.status_success;
}

fn cbCreate(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    create_options: u32,
    granted_access: u32,
    file_attrs: u32,
    sec_desc: ?*anyopaque,
    alloc_size: u64,
    p_file_ctx: *?*anyopaque,
    open_file_info: ?*abi.OpenFileInfo,
) callconv(.winapi) abi.NTSTATUS {
    return cbCreateEx(
        fs_ptr,
        file_name_w,
        create_options,
        granted_access,
        file_attrs,
        sec_desc,
        alloc_size,
        null,
        0,
        0,
        p_file_ctx,
        open_file_info,
    );
}

fn cbCreateEx(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    create_options: u32,
    granted_access: u32,
    file_attrs: u32,
    sec_desc: ?*anyopaque,
    _: u64,
    extra_buf: ?*const anyopaque,
    extra_len: u32,
    extra_is_reparse: abi.BOOLEAN,
    p_file_ctx: *?*anyopaque,
    open_file_info: ?*abi.OpenFileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.create_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.create_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (h.read_only) return abi.status_media_write_protected;

    // 1. Pre-validate optional extra buffer (either EA buffer OR ReparsePoint buffer!) BEFORE creating any inode.
    var parsed_eas: []abi.ParsedEa = &.{};
    defer if (parsed_eas.len > 0) h.allocator.free(parsed_eas);
    var ea_ops: []btrfs.EaOp = &.{};
    defer if (ea_ops.len > 0) h.allocator.free(ea_ops);
    var reparse_symlink_target: ?[]u8 = null;
    defer if (reparse_symlink_target) |rt| h.allocator.free(rt);

    if (extra_is_reparse != 0) {
        // ZIG-WIN-REPARSE-CREATE: Strictly parse & validate reparse buffer; reject unsupported tags or invalid buffers!
        const raw_ptr = extra_buf orelse return abi.status_io_reparse_data_invalid;
        if (extra_len == 0) return abi.status_io_reparse_data_invalid;
        const raw_rp: [*]const u8 = @ptrCast(raw_ptr);
        reparse_symlink_target = abi.decodeSymlinkReparseData(h.allocator, raw_rp[0..extra_len]) catch |err| switch (err) {
            error.UnsupportedReparseTag => return abi.status_io_reparse_tag_invalid,
            else => return abi.status_io_reparse_data_invalid,
        };
    } else if (extra_buf != null and extra_len > 0) {
        const raw_ea: [*]const u8 = @ptrCast(extra_buf.?);
        parsed_eas = abi.parseEaBuffer(h.allocator, raw_ea[0..extra_len]) catch return abi.status_invalid_parameter;
        // ZIG-WIN-EA-REQUIRED: Never silently discard FILE_NEED_EA (or any non-zero EA flags)!
        for (parsed_eas) |ea| {
            if (ea.flags != 0) return abi.status_eas_not_supported;
        }
        if (parsed_eas.len > 0) {
            ea_ops = h.allocator.alloc(btrfs.EaOp, parsed_eas.len) catch return abi.status_internal_error;
            for (parsed_eas, 0..) |ea, idx| {
                ea_ops[idx] = .{ .name = ea.name, .value = ea.value };
            }
        }
    }

    // 2. When -acl or -uid-map is enabled and a SecurityDescriptor is provided, validate & serialize it BEFORE creation!
    var raw_create_sd: ?[]u8 = null;
    defer if (raw_create_sd) |rsd| h.allocator.free(rsd);
    if ((h.enable_acl or h.uid_map != null) and sec_desc != null) {
        if (h.enable_acl) {
            raw_create_sd = serializeSelfRelativeSD(h.allocator, sec_desc.?) catch return abi.status_invalid_security_descr;
        } else {
            raw_create_sd = serializeSelfRelativeSD(h.allocator, sec_desc.?) catch null;
        }
    }
    const acl_bytes: ?[]const u8 = if (h.enable_acl) raw_create_sd else null;

    var create_uid: u32 = 0;
    var create_gid: u32 = 0;
    if (h.uid_map) |um| {
        var parties: uid_map_mod.SdParties = .{};
        defer parties.deinit(h.allocator);
        if (raw_create_sd) |rsd| {
            parties = uid_map_mod.extractSdParties(h.allocator, rsd) catch .{};
        }
        const resolved_owner = um.resolveForCreate(
            if (parties.owner) |*o| o else null,
            if (parties.group) |*g| g else null,
        );
        create_uid = resolved_owner.uid;
        create_gid = resolved_owner.gid;
    }

    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    const sp = abi.splitStreamPath(raw);
    if (sp.is_named_stream) {
        if (!h.enable_streams or !btrfs.ads.isValidStreamName(sp.stream_name, h.ads_layout)) return abi.status_object_name_invalid;
        if (reparse_symlink_target != null) return abi.status_invalid_parameter;
        if ((create_options & abi.file_directory_file) != 0) return abi.status_not_a_directory;
        var base_res = h.resolveCaseInsensitive(h.allocator, sp.base_win_path) catch |err| blk: {
            if (err != btrfs.FsError.NotFound) return abi.mapErrorToNtStatus(err);
            // Match NTFS semantics: creating a named stream on a non-existent base file in an existing parent
            // creates an empty regular base file first.
            const target_p = h.resolveParentCaseInsensitive(h.allocator, sp.base_win_path) catch |perr| return abi.mapErrorToNtStatus(perr);
            defer h.allocator.free(target_p);
            const created = h.fs.createInodeFullWithOwner(target_p, 0o644, false, null, &.{}, null, create_uid, create_gid) catch |cerr| return abi.mapErrorToNtStatus(cerr);
            h.syncCaseCacheAdd(target_p);
            break :blk btrfs.fs.ResolvedCI{
                .path = h.allocator.dupe(u8, target_p) catch return abi.status_internal_error,
                .stat = created.stat,
                .xattr_meta = created.xattr_meta,
                .is_dir_symlink = false,
                .is_empty_subvol_stub = false,
            };
        };
        defer base_res.deinit(h.allocator);
        if (base_res.is_empty_subvol_stub) return abi.status_media_write_protected;

        const existing_key = findAdsXattrKeyByIno(h, base_res.stat.subvol_id, base_res.stat.ino, false, sp.stream_name) catch return abi.status_internal_error;
        if (existing_key) |ek| {
            h.allocator.free(ek);
            return abi.status_object_name_collision;
        }
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, sp.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);

        // ZIG-WIN-CREATE-PUBLISH: Pre-allocate open handle & table capacity BEFORE committing ADS xattr!
        var prep = h.prepareOpen(base_res.path, sp.stream_name) catch return abi.status_internal_error;
        errdefer prep.deinitIfUncommitted(h.allocator);

        h.fs.setXattrByIno(base_res.stat.subvol_id, base_res.stat.ino, ads_key, &.{}) catch |err| {
            prep.deinitIfUncommitted(h.allocator);
            return abi.mapErrorToNtStatus(err);
        };

        const node = h.commitPreparedOpen(
            &prep,
            base_res.stat.subvol_id,
            base_res.stat.ino,
            false,
            base_res.stat.isSymlink(),
            base_res.is_dir_symlink,
            false,
            base_res.xattr_meta,
            granted_access,
        );
        Host.writeFullContext(p_file_ctx, node);
        if (open_file_info) |ofi| {
            fillStreamFileInfo(&ofi.file_info, base_res.stat, baseNameOf(base_res.path), h.sector_size, base_res.xattr_meta, h.hide_dot_files, 0);
        }
        return abi.status_success;
    }

    const target_path = h.resolveParentCaseInsensitive(h.allocator, sp.base_win_path) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(target_path);

    const is_dir = (create_options & abi.file_directory_file) != 0;
    var mode: u32 = if (is_dir) 0o755 else 0o644;
    var dos_update: ?u32 = null;
    if (file_attrs != abi.invalid_file_attributes and file_attrs != 0) {
        if ((file_attrs & abi.file_attribute_readonly) != 0) mode &= ~@as(u32, 0o222);
        const persist_special = file_attrs & (abi.file_attribute_hidden | abi.file_attribute_system | abi.file_attribute_readonly);
        if (persist_special != 0) {
            dos_update = if (is_dir)
                (file_attrs & abi.dos_attrib_persist_mask)
            else
                ((file_attrs | abi.file_attribute_archive) & abi.dos_attrib_persist_mask);
        }
    }

    // ZIG-WIN-CREATE-PUBLISH: Pre-allocate FileNode, InodeState, path copy & hash-map capacity BEFORE disk commit!
    var prep = h.prepareOpen(target_path, "") catch return abi.status_internal_error;
    defer prep.deinitIfUncommitted(h.allocator);

    if (reparse_symlink_target) |sym_tgt| {
        const created = h.fs.createSymlinkFullWithOwner(target_path, sym_tgt, is_dir, dos_update, acl_bytes, create_uid, create_gid) catch |err| return abi.mapErrorToNtStatus(err);
        const node = h.commitPreparedOpen(
            &prep,
            created.stat.subvol_id,
            created.stat.ino,
            false,
            true,
            is_dir,
            false,
            created.xattr_meta,
            granted_access,
        );
        Host.writeFullContext(p_file_ctx, node);
        h.syncCaseCacheAdd(target_path);
        fillOpenFileInfoFromStat(h.allocator, open_file_info, target_path, created.stat, baseNameOf(target_path), h.sector_size, created.xattr_meta, h.hide_dot_files, is_dir);
        return abi.status_success;
    }

    // Single atomic COW transaction: creates inode + optional DOSATTRIB + initial EAs + optional security.NTACL!
    const created = if (dos_update == null and ea_ops.len == 0 and acl_bytes == null) blk: {
        // Fast path for plain files/dirs (zero extra xattr overhead).
        const st = if (is_dir)
            h.fs.mkdirReturningStatWithOwner(target_path, mode, create_uid, create_gid) catch |err| return abi.mapErrorToNtStatus(err)
        else
            h.fs.createFileReturningStatWithOwner(target_path, mode, create_uid, create_gid) catch |err| return abi.mapErrorToNtStatus(err);
        break :blk btrfs.CreateFullResult{ .stat = st, .xattr_meta = .{} };
    } else h.fs.createInodeFullWithOwner(target_path, mode, is_dir, dos_update, ea_ops, acl_bytes, create_uid, create_gid) catch |err| return abi.mapErrorToNtStatus(err);

    const node = h.commitPreparedOpen(
        &prep,
        created.stat.subvol_id,
        created.stat.ino,
        created.stat.isDir(),
        false,
        false,
        false,
        created.xattr_meta,
        granted_access,
    );
    h.recordWinPathForIno(created.stat.subvol_id, created.stat.ino, sp.base_win_path, granted_access);
    Host.writeFullContext(p_file_ctx, node);
    h.syncCaseCacheAdd(target_path);
    fillOpenFileInfoFromStat(h.allocator, open_file_info, target_path, created.stat, baseNameOf(target_path), h.sector_size, created.xattr_meta, h.hide_dot_files, false);
    return abi.status_success;
}

fn cbOverwrite(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_attrs: u32,
    replace_attrs: abi.BOOLEAN,
    alloc_size: u64,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    return cbOverwriteEx(fs_ptr, file_ctx, file_attrs, replace_attrs, alloc_size, null, 0, file_info);
}

fn cbOverwriteEx(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_attrs: u32,
    replace_attrs: abi.BOOLEAN,
    _: u64,
    ea_buf: ?*const anyopaque,
    ea_len: u32,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;

    // 1. Validate replacement EA buffer BEFORE touching/truncating the existing file!
    var parsed_eas: []abi.ParsedEa = &.{};
    defer if (parsed_eas.len > 0) h.allocator.free(parsed_eas);
    var ea_ops_opt: ?[]btrfs.EaOp = null;
    defer if (ea_ops_opt) |ops| h.allocator.free(ops);
    if (ea_buf != null and ea_len > 0) {
        const raw_ea: [*]const u8 = @ptrCast(ea_buf.?);
        parsed_eas = abi.parseEaBuffer(h.allocator, raw_ea[0..ea_len]) catch return abi.status_invalid_parameter;
        // ZIG-WIN-EA-REQUIRED: Reject FILE_NEED_EA / non-zero flags before modifying existing data!
        for (parsed_eas) |ea| {
            if (ea.flags != 0) return abi.status_eas_not_supported;
        }
        const ops = h.allocator.alloc(btrfs.EaOp, parsed_eas.len) catch return abi.status_internal_error;
        for (parsed_eas, 0..) |ea, idx| ops[idx] = .{ .name = ea.name, .value = ea.value };
        ea_ops_opt = ops;
    }

    if (node.stream_name.len > 0) {
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);
        h.fs.setXattrByIno(node.subvol_id, node.ino, ads_key, &.{}) catch |err| return abi.mapErrorToNtStatus(err);
        if (file_info != null) {
            const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
            fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, 0);
        }
        return abi.status_success;
    }

    var dos_update: ?u32 = null;
    var new_perm: ?u32 = null;
    if (file_attrs != abi.invalid_file_attributes and file_attrs != 0) {
        const cur_meta = node.getXattrMeta();
        const base_dos: u32 = if (replace_attrs != 0) 0 else (if (cur_meta.has_dos_attrib) cur_meta.dos_attrib else abi.file_attribute_archive);
        const merged = (base_dos | (file_attrs & abi.dos_attrib_persist_mask) | abi.file_attribute_archive) & abi.dos_attrib_persist_mask;
        if (replace_attrs != 0 or (file_attrs & (abi.file_attribute_hidden | abi.file_attribute_system | abi.file_attribute_readonly)) != 0) {
            dos_update = merged;
        }
        if ((merged & abi.file_attribute_readonly) != 0) {
            new_perm = 0o444;
        } else if (replace_attrs != 0) {
            new_perm = 0o644;
        }
    }

    if (dos_update == null and new_perm == null and ea_ops_opt == null) {
        const st = h.fs.truncateByIno(node.subvol_id, node.ino, 0, false) catch |err| return abi.mapErrorToNtStatus(err);
        abi.fillFileInfoFull(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, node.isDirSymlink());
        return abi.status_success;
    }

    const res = h.fs.overwriteInodeFull(node.subvol_id, node.ino, new_perm, dos_update, ea_ops_opt) catch |err| return abi.mapErrorToNtStatus(err);
    node.setXattrMeta(res.xattr_meta);
    abi.fillFileInfoFull(file_info, res.stat, node.baseNameHint(), h.sector_size, res.xattr_meta, h.hide_dot_files, node.isDirSymlink());
    return abi.status_success;
}

fn cbCleanup(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_name_w: ?[*:0]const u16,
    flags: u32,
) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.cleanup_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.cleanup_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if ((flags & abi.fsp_cleanup_delete) != 0 and !h.read_only) {
        const node = h.nodeFromCtx(file_ctx) orelse return;
        if (node.deleted) return;

        // ADS named stream deletion: only removes layout-specific ADS xattr, never unlinks or orphans parent inode!
        if (node.stream_name.len > 0) {
            const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            };
            defer h.allocator.free(ads_key);
            _ = h.fs.removeXattrByIno(node.subvol_id, node.ino, ads_key) catch {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            };
            h.markNodeDeleted(node);
            return;
        }

        // ZIG-WIN-NAME-IDENTITY: If callback supplies an explicit FileName, NEVER fall back to another
        // handle's path on parse/resolve failure! Only use this handle's own path when `file_name_w == null`.
        var target_owned: ?[]u8 = null;
        defer if (target_owned) |tp| h.allocator.free(tp);
        if (file_name_w) |fnw| {
            const raw_w = readWideStringAlloc(h.allocator, fnw) catch {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            };
            defer h.allocator.free(raw_w);
            const sp = abi.splitStreamPath(raw_w);
            var res = h.resolveCaseInsensitive(h.allocator, sp.base_win_path) catch {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            };
            defer res.deinit(h.allocator);
            if (res.stat.subvol_id != node.subvol_id or res.stat.ino != node.ino) {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            }
            target_owned = h.allocator.dupe(u8, res.path) catch {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            };
        } else {
            target_owned = node.copyPath(h.allocator) catch {
                _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
                return;
            };
        }
        const p = target_owned.?;
        if (std.mem.eql(u8, p, "/")) return;

        // ZIG-WIN-ADS-ORPHAN: openCountForIno counts BOTH main-stream AND all ADS named-stream handles!
        const keep_orphan = !node.is_dir and (h.openCountForIno(node.subvol_id, node.ino) > 1);
        if (h.fs.unlinkPathKeepOrphanExpected(p, node.subvol_id, node.ino, keep_orphan)) |ur| {
            h.markNodeDeleted(node);
            h.syncCaseCacheRemove(p);
            if (ur.became_orphan) {
                h.markOpenInoOrphan(ur.subvol_id, ur.ino);
            }
        } else |_| {
            _ = h.cleanup_failed_count.fetchAdd(1, .monotonic);
        }
    }
}

fn cbClose(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    const t0 = btrfs_metrics.monotonicNs();
    h.releaseFileNode(file_ctx);
    _ = h.metrics.close_calls.fetchAdd(1, .monotonic);
    _ = h.metrics.close_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
}

/// Zero-copy, lock-free-node, zero-path-resolution Read callback (with ADS support when `-streams` is enabled)!
fn cbRead(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    buf_ptr: [*]u8,
    offset: u64,
    length: u32,
    p_bytes_transferred: *u32,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.read_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.read_bytes.fetchAdd(p_bytes_transferred.*, .monotonic);
        _ = h.metrics.read_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;
    if (length == 0) return abi.status_success;

    if (node.stream_name.len > 0) {
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);
        const val = h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub, ads_key) catch |err| return abi.mapErrorToNtStatus(err);
        defer h.allocator.free(val);
        if (offset >= val.len) return abi.status_end_of_file;
        const off_u: usize = @intCast(offset);
        const take: usize = @min(@as(usize, length), val.len - off_u);
        @memcpy(buf_ptr[0..take], val[off_u .. off_u + take]);
        p_bytes_transferred.* = @intCast(take);
        return abi.status_success;
    }

    const res = h.fs.readAtByIno(node.subvol_id, node.ino, buf_ptr[0..length], offset) catch |err| return abi.mapErrorToNtStatus(err);
    if (res.bytes_read == 0 and res.eof) return abi.status_end_of_file;
    p_bytes_transferred.* = @intCast(res.bytes_read);
    return abi.status_success;
}

/// Zero-copy, zero-path-resolution Write callback backed by writeback coalescing (with ADS support)!
fn cbWrite(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    buf_ptr: [*]const u8,
    offset: u64,
    length: u32,
    write_to_eof: abi.BOOLEAN,
    constrained_io: abi.BOOLEAN,
    p_bytes_transferred: *u32,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        const dt = btrfs_metrics.elapsedNs(t0);
        _ = h.metrics.write_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.write_bytes.fetchAdd(p_bytes_transferred.*, .monotonic);
        _ = h.metrics.write_ns.fetchAdd(dt, .monotonic);
        h.metrics.write_latency.recordNs(dt);
        if (p_bytes_transferred.* > 0) h.metrics.recordWriteSizeBucket(p_bytes_transferred.*);
    }
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;

    if (node.stream_name.len > 0) {
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);
        const cur = h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, false, ads_key) catch |err| switch (err) {
            btrfs.FsError.NotFound => h.allocator.alloc(u8, 0) catch return abi.status_internal_error,
            else => return abi.mapErrorToNtStatus(err),
        };
        defer h.allocator.free(cur);

        const node_sz: u64 = h.fs.superblock().nodesize;
        const max_ads_bytes: u64 = if (node_sz > 512) node_sz - 512 else 3584;
        if (write_to_eof == 0 and offset > max_ads_bytes) {
            if (constrained_io != 0) {
                if (file_info != null) {
                    const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
                    fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, cur.len);
                }
                return abi.status_success;
            }
            return abi.status_disk_full;
        }
        const w_off: usize = if (write_to_eof != 0) cur.len else @intCast(offset);
        var req_len: usize = length;
        if (constrained_io != 0) {
            if (w_off >= cur.len) {
                if (file_info != null) {
                    const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
                    fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, cur.len);
                }
                return abi.status_success;
            }
            req_len = @min(req_len, cur.len - w_off);
        }
        const end_off: u64 = @as(u64, w_off) + @as(u64, req_len);
        if (end_off > max_ads_bytes) return abi.status_disk_full;
        const new_len: usize = @max(cur.len, @as(usize, @intCast(end_off)));
        const next_val = h.allocator.alloc(u8, new_len) catch return abi.status_internal_error;
        defer h.allocator.free(next_val);
        @memset(next_val, 0);
        if (cur.len > 0) @memcpy(next_val[0..cur.len], cur);
        if (req_len > 0) @memcpy(next_val[w_off .. w_off + req_len], buf_ptr[0..req_len]);

        h.fs.setXattrByIno(node.subvol_id, node.ino, ads_key, next_val) catch |err| return abi.mapErrorToNtStatus(err);
        p_bytes_transferred.* = @intCast(req_len);
        if (file_info != null) {
            const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
            fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, new_len);
        }
        return abi.status_success;
    }

    const res = h.fs.writeAtByInoExt(
        node.subvol_id,
        node.ino,
        buf_ptr[0..length],
        offset,
        write_to_eof != 0,
        constrained_io != 0,
    ) catch |err| return abi.mapErrorToNtStatus(err);

    p_bytes_transferred.* = @intCast(res.written);
    abi.fillFileInfoFull(file_info, res.stat, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, node.isDirSymlink());
    return abi.status_success;
}

fn cbFlush(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, file_info: ?*abi.FileInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.flush_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.flush_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (!h.read_only) {
        btrfs.write.flushWithTrigger(h.fs, true, .winfsp_flush) catch |err| return abi.mapErrorToNtStatus(err);
    }
    if (file_ctx != null and file_info != null) {
        if (h.nodeFromCtx(file_ctx)) |node| {
            if (h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub)) |st| {
                if (node.stream_name.len > 0) {
                    if (adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name)) |ads_key| {
                        defer h.allocator.free(ads_key);
                        const slen: u64 = if (h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub, ads_key)) |val| blk: {
                            defer h.allocator.free(val);
                            break :blk val.len;
                        } else |_| 0;
                        fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, slen);
                    } else |_| {}
                } else {
                    abi.fillFileInfoFull(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, node.isDirSymlink());
                }
            } else |_| {}
        }
    }
    return abi.status_success;
}

/// Returns true when the custom OVERLAPPED dispatcher may invoke `fp.operations[kind]` directly
/// without calling `FspFileSystemOpEnter`/`FspFileSystemOpLeave` (`OpGuardLock`).
/// Matches WinFsp 2.x `FSP_FILE_SYSTEM_OPERATION_GUARD_STRATEGY_FINE` (`src/dll/fsop.c`):
/// `Read`, `Write`, and handle-bound `FlushBuffers` (`user_context != 0 || user_context2 != 0`)
/// never require the coarse WinFsp `OpGuardLock` (our callbacks protect shared state via internal
/// atomics + `FS` locks), whereas volume-level `FlushBuffers` (both contexts zero) keeps the guard.
fn shouldBypassOpGuard(kind: u32, req_bytes: usize, req_buf: []const u8) bool {
    if (kind == abi.transact_kind_read or kind == abi.transact_kind_write) return true;
    if (kind == abi.transact_kind_flush_buffers) {
        const min_sz = @sizeOf(abi.FspTransactHandleReq);
        if (req_bytes < min_sz or req_buf.len < min_sz) return false;
        const uc1 = std.mem.readInt(u64, req_buf[@offsetOf(abi.FspTransactHandleReq, "user_context")..][0..8], .little);
        const uc2 = std.mem.readInt(u64, req_buf[@offsetOf(abi.FspTransactHandleReq, "user_context2")..][0..8], .little);
        return uc1 != 0 or uc2 != 0;
    }
    return false;
}

/// Zero-allocation, zero-path-resolution GetFileInfo callback!
fn cbGetFileInfo(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, file_info: *abi.FileInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.get_file_info_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.get_file_info_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
    if (node.stream_name.len > 0) {
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);
        const val = h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub, ads_key) catch |err| return abi.mapErrorToNtStatus(err);
        defer h.allocator.free(val);
        fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, val.len);
        return abi.status_success;
    }
    abi.fillFileInfoFull(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, node.isDirSymlink());
    return abi.status_success;
}

fn cbSetBasicInfo(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_attrs: u32,
    _: u64,
    last_access_time: u64,
    last_write_time: u64,
    change_time: u64,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.set_basic_info_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.set_basic_info_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    const atime = abi.fileTimeToTimespec(last_access_time);
    const mtime = abi.fileTimeToTimespec(last_write_time);
    const ctime = abi.fileTimeToTimespec(change_time);

    if (node.stream_name.len > 0) {
        const st = if (atime != null or mtime != null or ctime != null)
            h.fs.setBasicByIno(node.subvol_id, node.ino, atime, mtime, ctime, null) catch |err| return abi.mapErrorToNtStatus(err)
        else
            h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        if (file_info != null) {
            const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
            defer h.allocator.free(ads_key);
            const slen: u64 = if (h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub, ads_key)) |val| blk: {
                defer h.allocator.free(val);
                break :blk val.len;
            } else |_| 0;
            fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, slen);
        }
        return abi.status_success;
    }

    var new_perm: ?u32 = null;
    var dos_update: ?u32 = null;
    if (file_attrs != abi.invalid_file_attributes and file_attrs != 0) {
        const dos_val = file_attrs & abi.dos_attrib_persist_mask;
        dos_update = dos_val;
        const cur = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        var perm = cur.mode & 0o7777;
        if ((dos_val & abi.file_attribute_readonly) != 0) {
            perm &= ~@as(u32, 0o222);
        } else {
            perm |= 0o200;
        }
        if (perm != (cur.mode & 0o7777)) new_perm = perm;
    }

    if (dos_update != null) {
        const res = h.fs.setBasicWithDosAttribByIno(node.subvol_id, node.ino, atime, mtime, ctime, new_perm, dos_update) catch |err| return abi.mapErrorToNtStatus(err);
        node.setXattrMeta(res.xattr_meta);
        abi.fillFileInfoEx(file_info, res.stat, node.baseNameHint(), h.sector_size, res.xattr_meta, h.hide_dot_files);
        return abi.status_success;
    }

    const st = if (atime != null or mtime != null or ctime != null or new_perm != null)
        h.fs.setBasicByIno(node.subvol_id, node.ino, atime, mtime, ctime, new_perm) catch |err| return abi.mapErrorToNtStatus(err)
    else
        h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);

    abi.fillFileInfoEx(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files);
    return abi.status_success;
}

fn cbSetFileSize(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    new_size: u64,
    set_alloc_size: abi.BOOLEAN,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.set_file_size_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.set_file_size_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;

    if (node.stream_name.len > 0) {
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);
        const cur = h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, false, ads_key) catch |err| switch (err) {
            btrfs.FsError.NotFound => h.allocator.alloc(u8, 0) catch return abi.status_internal_error,
            else => return abi.mapErrorToNtStatus(err),
        };
        defer h.allocator.free(cur);
        if (set_alloc_size != 0 and new_size >= cur.len) {
            if (file_info != null) {
                const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
                fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, cur.len);
            }
            return abi.status_success;
        }
        const node_sz: u64 = h.fs.superblock().nodesize;
        const max_ads_bytes: u64 = if (node_sz > 512) node_sz - 512 else 3584;
        if (new_size > max_ads_bytes) return abi.status_disk_full;
        const target_len: usize = @intCast(new_size);
        const next_val = h.allocator.alloc(u8, target_len) catch return abi.status_internal_error;
        defer h.allocator.free(next_val);
        @memset(next_val, 0);
        const copy_n = @min(cur.len, target_len);
        if (copy_n > 0) @memcpy(next_val[0..copy_n], cur[0..copy_n]);
        h.fs.setXattrByIno(node.subvol_id, node.ino, ads_key, next_val) catch |err| return abi.mapErrorToNtStatus(err);
        if (file_info != null) {
            const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
            fillStreamFileInfo(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, target_len);
        }
        return abi.status_success;
    }

    const st = h.fs.truncateByIno(node.subvol_id, node.ino, new_size, set_alloc_size != 0) catch |err| return abi.mapErrorToNtStatus(err);
    abi.fillFileInfoFull(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files, node.isDirSymlink());
    return abi.status_success;
}

fn cbCanDelete(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, _: [*:0]const u16) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.can_delete_or_set_delete_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.can_delete_or_set_delete_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    if (node.stream_name.len > 0) return abi.status_success;

    {
        node.lock.lockShared();
        defer node.lock.unlockShared();
        if (std.mem.eql(u8, node.path, "/")) return abi.status_access_denied;
    }

    if (node.is_dir) {
        const empty = h.fs.isDirEmptyByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        if (!empty) return abi.status_directory_not_empty;
    }
    return abi.status_success;
}

/// WinFsp SetDelete callback (slot 26) — ZIG-WIN-SETDELETE:
/// Per WinFsp 2.2 semantics, `SetDelete` validates delete eligibility and records/cancels the
/// pending disposition (honoring `delete_file == 0` cancel!), NEVER unlinking eagerly on disk.
/// Actual deletion happens in `cbCleanup` when WinFsp delivers `FspCleanupDelete` (covering
/// traditional close, delete-on-close, AND POSIX early-Cleanup disposition!).
fn cbSetDelete(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_name_w: [*:0]const u16,
    delete_file: abi.BOOLEAN,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.can_delete_or_set_delete_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.can_delete_or_set_delete_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_empty_subvol_stub) return abi.status_media_write_protected;

    if (delete_file == 0) {
        node.delete_pending.store(false, .release);
        return abi.status_success;
    }

    if (node.stream_name.len > 0) {
        // Verify the ADS stream still exists without deleting it yet.
        const ads_key = adsXattrKeyAlloc(h.allocator, h.ads_layout, node.stream_name) catch return abi.status_internal_error;
        defer h.allocator.free(ads_key);
        const val = h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, false, ads_key) catch |err| return abi.mapErrorToNtStatus(err);
        h.allocator.free(val);
        node.delete_pending.store(true, .release);
        return abi.status_success;
    }

    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);
    const sp = abi.splitStreamPath(raw);
    var resolved = h.resolveCaseInsensitive(h.allocator, sp.base_win_path) catch |err| return abi.mapErrorToNtStatus(err);
    defer resolved.deinit(h.allocator);
    if (std.mem.eql(u8, resolved.path, "/")) return abi.status_access_denied;
    if (resolved.stat.subvol_id != node.subvol_id or resolved.stat.ino != node.ino) {
        return abi.status_object_name_not_found;
    }
    if (node.is_dir and !node.isSymlink()) {
        const empty = h.fs.isDirEmptyByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        if (!empty) return abi.status_directory_not_empty;
    }

    node.delete_pending.store(true, .release);
    return abi.status_success;
}

fn cbRename(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_name_w: [*:0]const u16,
    new_file_name_w: [*:0]const u16,
    replace_if_exists: abi.BOOLEAN,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.rename_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.rename_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.stream_name.len > 0) return abi.status_not_supported;

    // ZIG-WIN-NAME-IDENTITY: Strictly resolve explicit `file_name_w` and verify it maps to `(node.subvol_id, node.ino)`.
    // NEVER fall back to another handle's path on parse/resolve failure!
    const old_raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(old_raw);
    var old_res = h.resolveCaseInsensitive(h.allocator, abi.splitStreamPath(old_raw).base_win_path) catch |err| return abi.mapErrorToNtStatus(err);
    defer old_res.deinit(h.allocator);
    if (old_res.stat.subvol_id != node.subvol_id or old_res.stat.ino != node.ino) {
        return abi.status_object_name_not_found;
    }
    const old_path = old_res.path;

    const new_raw = readWideStringAlloc(h.allocator, new_file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(new_raw);

    var new_path = h.resolveParentCaseInsensitive(h.allocator, new_raw) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(new_path);

    var victim_open = false;
    if (h.resolveCaseInsensitive(h.allocator, new_raw)) |existing_val| {
        var existing = existing_val;
        defer existing.deinit(h.allocator);
        if (!std.mem.eql(u8, existing.path, old_path)) {
            if (replace_if_exists == 0) return abi.status_object_name_collision;
            const replacement = h.allocator.dupe(u8, existing.path) catch return abi.status_internal_error;
            h.allocator.free(new_path);
            new_path = replacement;
            // hasOpenHandleForIno counts BOTH main-stream AND ADS named-stream handles (ZIG-WIN-ADS-ORPHAN)!
            if (!existing.stat.isDir() and h.hasOpenHandleForIno(existing.stat.subvol_id, existing.stat.ino)) {
                victim_open = true;
            }
        }
    } else |err| {
        if (err != btrfs.FsError.NotFound) return abi.mapErrorToNtStatus(err);
    }

    const rres = h.fs.renameKeepOrphanExpected(old_path, new_path, node.subvol_id, node.ino, victim_open) catch |err| return abi.mapErrorToNtStatus(err);
    // ZIG-WIN-RENAME-VICTIM: ONLY mark victim as orphan when the transaction explicitly reports `became_orphan == true`!
    // Never mark still-linked hardlinks or same-inode no-op renames as orphan!
    if (rres.became_orphan) {
        h.markOpenInoOrphan(rres.replaced_subvol, rres.replaced_ino);
    }
    h.updateNodesOnRename(old_path, new_path);
    h.syncCaseCacheRename(old_path, new_path);
    return abi.status_success;
}

fn cbGetSecurity(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    sec_desc: ?[*]u8,
    p_sec_desc_size: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.get_security_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.get_security_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    const node = h.nodeFromCtx(file_ctx) orelse return h.copySD(sec_desc, p_sec_desc_size);
    return h.copySecurityForIno(node.subvol_id, node.ino, node.is_empty_subvol_stub, sec_desc, p_sec_desc_size);
}

fn cbSetSecurity(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    security_info: u32,
    mod_sd_opt: ?*anyopaque,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const uid_map_active = (h.uid_map != null);
    if (!h.enable_acl and !uid_map_active) return abi.status_success;

    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    const mod_sd = mod_sd_opt orelse return abi.status_invalid_security_descr;
    if (IsValidSecurityDescriptor(mod_sd) == 0) return abi.status_invalid_security_descr;

    const owner_group_mask = uid_map_mod.owner_security_information | uid_map_mod.group_security_information;
    var mod_parties: uid_map_mod.SdParties = .{};
    defer mod_parties.deinit(h.allocator);
    if (uid_map_active and (security_info & owner_group_mask) != 0) {
        if (serializeSelfRelativeSD(h.allocator, mod_sd)) |mod_bytes| {
            defer h.allocator.free(mod_bytes);
            mod_parties = uid_map_mod.extractSdParties(h.allocator, mod_bytes) catch .{};
        } else |_| {}
    }

    if (h.enable_acl) {
        // ZIG-WIN-ACL-READ: Strictly require WinFsp's SD merge & free helpers (never fall back to
        // overwriting the entire descriptor with a partial `mod_sd`!).
        const set_sd_fn = h.api.fsp_set_sd orelse return abi.status_not_supported;
        const del_sd_fn = h.api.fsp_delete_sd orelse return abi.status_not_supported;

        // Load current SD: distinguish NotFound from read/parse/corruption errors (fail closed!).
        var cur_owned: ?[]u8 = null;
        defer if (cur_owned) |co| h.allocator.free(co);
        const cur_sd: []const u8 = blk: {
            const acl = h.fs.getXattrByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub, abi.nt_acl_xattr_name) catch |err| {
                if (err == btrfs.FsError.NotFound) {
                    if (h.uid_map) |um| {
                        if (h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub)) |st| {
                            if (um.synthesizeSdCopyForInode(h.allocator, st.uid, st.gid) catch null) |syn| {
                                cur_owned = syn;
                                break :blk syn;
                            }
                        } else |_| {}
                    }
                    break :blk h.default_sd;
                }
                return abi.mapErrorToNtStatus(err);
            };
            if (!validateSelfRelativeSdBytes(acl)) {
                h.allocator.free(acl);
                return abi.status_invalid_security_descr;
            }
            cur_owned = acl;
            break :blk acl;
        };

        var new_sd_ptr: ?*anyopaque = null;
        const st = set_sd_fn(cur_sd.ptr, security_info, mod_sd, &new_sd_ptr);
        if (st != abi.status_success or new_sd_ptr == null) return if (st != abi.status_success) st else abi.status_invalid_security_descr;
        defer del_sd_fn(new_sd_ptr, @ptrCast(set_sd_fn));

        const serialized = serializeSelfRelativeSD(h.allocator, new_sd_ptr.?) catch return abi.status_invalid_security_descr;
        defer h.allocator.free(serialized);
        h.fs.setXattrByIno(node.subvol_id, node.ino, abi.nt_acl_xattr_name, serialized) catch |err| return abi.mapErrorToNtStatus(err);

        if (h.uid_map) |um| {
            if ((security_info & owner_group_mask) != 0) {
                const upd = um.resolveForSetSecurity(
                    security_info,
                    if (mod_parties.owner) |*o| o else null,
                    if (mod_parties.group) |*g| g else null,
                );
                if (upd.uid != null or upd.gid != null) {
                    h.fs.chownByIno(node.subvol_id, node.ino, upd.uid, upd.gid) catch |err| return abi.mapErrorToNtStatus(err);
                }
            }
        }
        return abi.status_success;
    }

    // Only -uid/-gid/-uid-map is active (without -acl): update INODE_ITEM uid/gid.
    if (h.uid_map) |um| {
        if ((security_info & owner_group_mask) != 0) {
            const upd = um.resolveForSetSecurity(
                security_info,
                if (mod_parties.owner) |*o| o else null,
                if (mod_parties.group) |*g| g else null,
            );
            if (upd.uid != null or upd.gid != null) {
                h.fs.chownByIno(node.subvol_id, node.ino, upd.uid, upd.gid) catch |err| return abi.mapErrorToNtStatus(err);
            }
        }
    }
    return abi.status_success;
}

fn dirRank(name: []const u8) u8 {
    if (std.mem.eql(u8, name, ".")) return 0;
    if (std.mem.eql(u8, name, "..")) return 1;
    return 2;
}

fn compareDirName(a: []const u8, b: []const u8) std.math.Order {
    const ra = dirRank(a);
    const rb = dirRank(b);
    if (ra != rb) return std.math.order(ra, rb);
    return std.mem.order(u8, a, b);
}

fn buildDirSnapshot(h: *Host, node: *FileNode) !DirSnapshot {
    const cur_path = node.path; // caller holds node.lock exclusively
    const entries = try h.fs.readDirWithStatsByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub);
    defer btrfs.freeDirEntryStats(h.allocator, entries);
    std.mem.sort(btrfs.DirEntryStat, entries, {}, btrfs.DirEntryStat.lessThan);

    var rows: std.ArrayList(DirRow) = .empty;
    errdefer {
        for (rows.items) |*r| r.deinit(h.allocator);
        rows.deinit(h.allocator);
    }
    try rows.ensureTotalCapacity(h.allocator, entries.len + 2);

    if (!std.mem.eql(u8, cur_path, "/")) {
        if (h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub)) |dot_st| {
            var fi: abi.FileInfo = .{};
            abi.fillFileInfoEx(&fi, dot_st, ".", h.sector_size, node.getXattrMeta(), h.hide_dot_files);
            const name_dup = try h.allocator.dupe(u8, ".");
            errdefer h.allocator.free(name_dup);
            const u16_dup = try std.unicode.wtf8ToWtf16LeAlloc(h.allocator, ".");
            rows.appendAssumeCapacity(.{ .name = name_dup, .name_u16 = u16_dup, .file_info = fi });
        } else |_| {}

        if (h.fs.stat(h.allocator, dirNamePosix(cur_path))) |dd_fi_val| {
            var dd_fi = dd_fi_val;
            defer dd_fi.deinit(h.allocator);
            const dd_meta = h.fs.queryXattrMetaByIno(dd_fi.subvol_id, dd_fi.ino, false);
            var fi: abi.FileInfo = .{};
            abi.fillFileInfoEx(&fi, dd_fi.toStatInfo(), "..", h.sector_size, dd_meta, h.hide_dot_files);
            const name_dup = try h.allocator.dupe(u8, "..");
            errdefer h.allocator.free(name_dup);
            const u16_dup = try std.unicode.wtf8ToWtf16LeAlloc(h.allocator, "..");
            rows.appendAssumeCapacity(.{ .name = name_dup, .name_u16 = u16_dup, .file_info = fi });
        } else |_| {}
    }

    for (entries) |e| {
        const u16_name = std.unicode.wtf8ToWtf16LeAlloc(h.allocator, e.name) catch continue;
        errdefer h.allocator.free(u16_name);
        const name_dup = try h.allocator.dupe(u8, e.name);
        const is_dir_sym = if (e.stat.isSymlink()) blk: {
            const full_p = joinPosix(h.allocator, cur_path, e.name) catch break :blk false;
            defer h.allocator.free(full_p);
            break :blk h.fs.isSymlinkDirByIno(e.stat.subvol_id, e.stat.ino, full_p);
        } else false;
        var fi: abi.FileInfo = .{};
        abi.fillFileInfoFull(&fi, e.stat, e.name, h.sector_size, e.xattr_meta, h.hide_dot_files, is_dir_sym);
        rows.appendAssumeCapacity(.{ .name = name_dup, .name_u16 = u16_name, .file_info = fi });
    }

    return .{
        .rows = try rows.toOwnedSlice(h.allocator),
        .last_idx = null,
    };
}

/// O(1) Marker-continuation directory listing via per-FileNode cached sorted DirSnapshot!
fn cbReadDirectory(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    _: ?[*:0]const u16,
    marker_w: ?[*:0]const u16,
    buf_ptr: [*]u8,
    length: u32,
    p_bytes_transferred: *u32,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const t0 = btrfs_metrics.monotonicNs();
    defer {
        _ = h.metrics.read_dir_calls.fetchAdd(1, .monotonic);
        _ = h.metrics.read_dir_ns.fetchAdd(btrfs_metrics.elapsedNs(t0), .monotonic);
    }
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (!node.is_dir) return abi.status_not_a_directory;

    const marker = readWideStringAlloc(h.allocator, marker_w) catch return abi.status_internal_error;
    defer h.allocator.free(marker);

    node.lock.lockExclusive();
    defer node.lock.unlockExclusive();

    if (marker.len == 0 or node.dir_snap == null) {
        if (node.dir_snap) |*old| old.deinit(h.allocator);
        node.dir_snap = buildDirSnapshot(h, node) catch |err| return abi.mapErrorToNtStatus(err);
    }

    const snap = &node.dir_snap.?;
    var start_idx: usize = 0;
    if (marker.len > 0) {
        if (snap.last_idx) |li| {
            if (li < snap.rows.len and std.mem.eql(u8, snap.rows[li].name, marker)) {
                start_idx = li + 1;
            } else {
                start_idx = upperBoundDirRows(snap.rows, marker);
            }
        } else {
            start_idx = upperBoundDirRows(snap.rows, marker);
        }
    }

    const hdr_size = @sizeOf(abi.DirInfoHeader);
    var scratch: [hdr_size + 512 * 2]u8 align(8) = undefined;

    for (start_idx..snap.rows.len) |i| {
        const r = &snap.rows[i];
        const name_bytes = r.name_u16.len * 2;
        const total_size = hdr_size + name_bytes;
        if (total_size > scratch.len) continue;

        @memset(scratch[0..total_size], 0);
        const hdr: *abi.DirInfoHeader = @ptrCast(@alignCast(&scratch[0]));
        hdr.size = @intCast(total_size);
        hdr.file_info = r.file_info;

        const dst_u16: [*]u16 = @ptrCast(@alignCast(&scratch[hdr_size]));
        @memcpy(dst_u16[0..r.name_u16.len], r.name_u16);

        const ok_add = h.api.fs_add_dir_info(&scratch[0], buf_ptr, length, p_bytes_transferred);
        if (ok_add == 0) {
            return abi.status_success;
        }
        snap.last_idx = i;
    }

    _ = h.api.fs_add_dir_info(null, buf_ptr, length, p_bytes_transferred);
    return abi.status_success;
}

fn cbGetReparsePointByName(
    fs_ptr: *abi.FileSystem,
    _: ?*anyopaque,
    file_name_w: [*:0]const u16,
    is_directory: abi.BOOLEAN,
    buf_opt: ?[*]u8,
    p_size_opt: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    var resolved = h.resolveCaseInsensitive(h.allocator, abi.splitStreamPath(raw).base_win_path) catch |err| return abi.mapErrorToNtStatus(err);
    defer resolved.deinit(h.allocator);

    if (!resolved.stat.isSymlink()) {
        if (is_directory != 0 and !resolved.stat.isDir()) return abi.status_not_a_directory;
        return abi.status_not_a_reparse_point;
    }

    const target = h.fs.readLinkByIno(h.allocator, resolved.stat.subvol_id, resolved.stat.ino) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(target);
    const rep_buf = abi.encodeSymlinkReparseData(h.allocator, target) catch return abi.status_io_reparse_data_invalid;
    defer h.allocator.free(rep_buf);

    if (p_size_opt) |p_size| {
        if (buf_opt == null or p_size.* < rep_buf.len) {
            p_size.* = rep_buf.len;
            return abi.status_buffer_too_small;
        }
        @memcpy(buf_opt.?[0..rep_buf.len], rep_buf);
        p_size.* = rep_buf.len;
    }
    return abi.status_success;
}

/// WinFsp ResolveReparsePoints callback (slot 19).
fn cbResolveReparsePoints(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    reparse_point_index: u32,
    resolve_last_component: abi.BOOLEAN,
    p_io_status: *abi.IoStatusBlock,
    buf_opt: ?*anyopaque,
    p_size_opt: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.api.fs_resolve_reparse_points) |resolve_fn| {
        return resolve_fn(
            fs_ptr,
            cbGetReparsePointByName,
            null,
            file_name_w,
            reparse_point_index,
            resolve_last_component,
            p_io_status,
            buf_opt,
            p_size_opt,
        );
    }
    // Pure-Zig fallback for offline unit tests without winfsp DLL loaded.
    const st = cbGetReparsePointByName(fs_ptr, null, file_name_w, 0, @ptrCast(buf_opt), p_size_opt);
    if (st == abi.status_success) {
        p_io_status.status = abi.status_reparse;
        p_io_status.information = abi.io_reparse_tag_symlink;
        return abi.status_reparse;
    }
    return st;
}

/// WinFsp GetReparsePoint callback (slot 20).
fn cbGetReparsePoint(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    _: [*:0]const u16,
    buf_opt: ?[*]u8,
    p_size_opt: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (!node.isSymlink()) return abi.status_not_a_reparse_point;

    const target = h.fs.readLinkByIno(h.allocator, node.subvol_id, node.ino) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(target);
    const rep_buf = abi.encodeSymlinkReparseData(h.allocator, target) catch return abi.status_io_reparse_data_invalid;
    defer h.allocator.free(rep_buf);

    if (p_size_opt) |p_size| {
        if (buf_opt == null or p_size.* < rep_buf.len) {
            p_size.* = rep_buf.len;
            return abi.status_buffer_too_small;
        }
        @memcpy(buf_opt.?[0..rep_buf.len], rep_buf);
        p_size.* = rep_buf.len;
    }
    return abi.status_success;
}

/// WinFsp SetReparsePoint callback (slot 21): converts an empty file/dir into a Btrfs symlink.
/// Strictly refuses converting non-empty regular files or non-empty directories.
fn cbSetReparsePoint(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    file_name_w: [*:0]const u16,
    buf_opt: ?[*]const u8,
    size: usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    const buf = buf_opt orelse return abi.status_io_reparse_data_invalid;

    const target = abi.decodeSymlinkReparseData(h.allocator, buf[0..size]) catch |err| switch (err) {
        error.UnsupportedReparseTag => return abi.status_io_reparse_tag_invalid,
        else => return abi.status_io_reparse_data_invalid,
    };
    defer h.allocator.free(target);

    var link_path = node.copyPath(h.allocator) catch return abi.status_internal_error;
    defer h.allocator.free(link_path);
    if (readWideStringAlloc(h.allocator, file_name_w)) |raw| {
        defer h.allocator.free(raw);
        if (h.resolveCaseInsensitive(h.allocator, abi.splitStreamPath(raw).base_win_path)) |r_val| {
            var r = r_val;
            if (h.allocator.dupe(u8, r.path)) |dup| {
                h.allocator.free(link_path);
                link_path = dup;
            } else |_| {}
            r.deinit(h.allocator);
        } else |_| {}
    } else |_| {}

    const mark_dir = node.is_dir or node.isDirSymlink();
    const xmeta = h.fs.convertInodeToSymlink(node.subvol_id, node.ino, link_path, target, mark_dir) catch |err| {
        if (err == btrfs.FsError.NotEmpty) return abi.status_access_denied;
        return abi.mapErrorToNtStatus(err);
    };
    node.setSymlink(true);
    node.setDirSymlink(mark_dir);
    node.setXattrMeta(xmeta);
    return abi.status_success;
}

/// WinFsp DeleteReparsePoint callback (slot 22).
fn cbDeleteReparsePoint(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    _: [*:0]const u16,
    buf_opt: ?[*]const u8,
    size: usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (!node.isSymlink()) return abi.status_not_a_reparse_point;

    if (buf_opt) |buf| {
        if (size < 8) return abi.status_io_reparse_data_invalid;
        const tag = std.mem.readInt(u32, buf[0..4], .little);
        if (tag != abi.io_reparse_tag_symlink) return abi.status_io_reparse_tag_mismatch;
    }

    const link_path = node.copyPath(h.allocator) catch return abi.status_internal_error;
    defer h.allocator.free(link_path);

    const restore_dir = node.isDirSymlink();
    const xmeta = h.fs.clearSymlinkReparse(node.subvol_id, node.ino, link_path, restore_dir) catch |err| return abi.mapErrorToNtStatus(err);
    node.setSymlink(false);
    node.setDirSymlink(false);
    node.setXattrMeta(xmeta);
    return abi.status_success;
}

/// WinFsp GetStreamInfo callback (slot 23, enabled only when `-streams` is set).
fn cbGetStreamInfo(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    buf_opt: ?[*]u8,
    length: u32,
    p_bytes_transferred: *u32,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (!h.enable_streams) return abi.status_invalid_device_request;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    const buf = buf_opt orelse return abi.status_buffer_too_small;

    const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
    const ss = if (h.sector_size == 0) 4096 else h.sector_size;
    const hdr_sz = @sizeOf(abi.StreamInfoHeader);
    var scratch: [hdr_sz + 512 * 2]u8 align(8) = undefined;

    const emitStream = struct {
        fn call(host: *Host, sbuf: []align(8) u8, out_ptr: [*]u8, out_len: u32, p_xfer: *u32, name_utf8: []const u8, sz: u64, sector_sz: u64) !bool {
            const u16s = try std.unicode.wtf8ToWtf16LeAlloc(host.allocator, name_utf8);
            defer host.allocator.free(u16s);
            const total = @sizeOf(abi.StreamInfoHeader) + u16s.len * 2;
            if (total > sbuf.len) return true;
            @memset(sbuf[0..total], 0);
            const sh: *abi.StreamInfoHeader = @ptrCast(sbuf.ptr);
            sh.size = @intCast(total);
            sh.stream_size = sz;
            sh.stream_allocation_size = if (sz == 0) 0 else ((sz + sector_sz - 1) / sector_sz) * sector_sz;
            const dst_u16: [*]u16 = @ptrCast(@alignCast(&sbuf[@sizeOf(abi.StreamInfoHeader)]));
            @memcpy(dst_u16[0..u16s.len], u16s);
            return host.api.fs_add_stream_info(sbuf.ptr, out_ptr, out_len, p_xfer) != 0;
        }
    }.call;

    // 1. Default unnamed data stream `::$DATA` for non-directories (standard NTFS/WinFsp convention).
    if (!st.isDir()) {
        const ok = emitStream(h, &scratch, buf, length, p_bytes_transferred, "", st.size, ss) catch return abi.status_internal_error;
        if (!ok) return abi.status_success;
    }

    // 2. Named ADS streams according to active ads_layout (filtering all WinBtrfs reserved keys).
    const entries = h.fs.listXattrsWithValuesByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
    defer btrfs.freeXattrEntries(h.allocator, entries);

    for (entries) |e| {
        const stream_name = btrfs.ads.extractStreamName(e.name, h.ads_layout) orelse continue;
        const ok = emitStream(h, &scratch, buf, length, p_bytes_transferred, stream_name, e.value.len, ss) catch return abi.status_internal_error;
        if (!ok) return abi.status_success;
    }

    _ = h.api.fs_add_stream_info(null, buf, length, p_bytes_transferred);
    return abi.status_success;
}

/// WinFsp GetDirInfoByName callback (slot 24): O(1) single-entry directory lookup without full dir scan.
fn cbGetDirInfoByName(
    fs_ptr: *abi.FileSystem,
    parent_ctx: ?*anyopaque,
    file_name_w: [*:0]const u16,
    dir_info: *abi.DirInfoHeader,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const parent = h.nodeFromCtx(parent_ctx) orelse return abi.status_invalid_parameter;
    if (!parent.is_dir) return abi.status_not_a_directory;

    const name = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(name);
    if (name.len == 0) return abi.status_object_name_not_found;

    const parent_path = parent.copyPath(h.allocator) catch return abi.status_internal_error;
    defer h.allocator.free(parent_path);

    var found = h.fs.lookupDirEntryByNameWithHook(
        h.allocator,
        parent.subvol_id,
        parent.ino,
        parent_path,
        parent.is_empty_subvol_stub,
        name,
        h.case_sensitive,
        !h.case_sensitive,
        h,
        Host.dirCaseHookLookup,
    ) catch |err| return abi.mapErrorToNtStatus(err);
    defer found.deinit(h.allocator);

    const u16_name = std.unicode.wtf8ToWtf16LeAlloc(h.allocator, found.name) catch return abi.status_internal_error;
    defer h.allocator.free(u16_name);
    const total_size = @sizeOf(abi.DirInfoHeader) + u16_name.len * 2;
    if (total_size > std.math.maxInt(u16)) return abi.status_object_name_invalid;

    dir_info.* = .{ .size = @intCast(total_size) };
    abi.fillFileInfoFull(&dir_info.file_info, found.stat, found.name, h.sector_size, found.xattr_meta, h.hide_dot_files, found.is_dir_symlink);

    const raw_dst: [*]u8 = @ptrCast(dir_info);
    const dst_u16: [*]u16 = @ptrCast(@alignCast(raw_dst + @sizeOf(abi.DirInfoHeader)));
    @memcpy(dst_u16[0..u16_name.len], u16_name);
    return abi.status_success;
}

/// DeviceIoControl / FSCTL callback supporting zero-copy Reflink extent cloning:
/// - `IOCTL_BTRFS_CLONE_RANGE` (`0x80422004`): [0..8] srcOff, [8..16] dstOff, [16..24] byteCount,
///   [24..28] srcPathByteLen, [28..28+srcPathByteLen] UTF-16LE srcRelWinPath (e.g. `\win_zstd.bin`).
/// - `IOCTL_BTRFS_DUPLICATE_EXTENTS` (`0x80098344`) & `FSCTL_DUPLICATE_EXTENTS_TO_FILE` (`0x00098344`):
///   32B Windows `DUPLICATE_EXTENTS_DATA` + optional `[32..36]` CallerPid (u32 LE) for cross-process handle resolution.
fn cbControl(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    control_code: u32,
    in_buf: ?*const anyopaque,
    in_len: u32,
    out_buf: ?*anyopaque,
    out_len: u32,
    p_bytes_transferred: *u32,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const dst_node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    if (abi.isMaintenanceIoctl(control_code)) {
        return handleMaintenanceIoctl(h, dst_node, control_code, in_buf, in_len, out_buf, out_len, p_bytes_transferred);
    }

    if (control_code == abi.ioctl_btrfs_get_case_sensitive) {
        if (!dst_node.is_dir or dst_node.stream_name.len > 0) return abi.status_not_a_directory;
        const ob = out_buf orelse return abi.status_buffer_too_small;
        if (out_len < 4) return abi.status_buffer_too_small;
        const dir_cs = h.fs.getDirCaseSensitiveByIno(dst_node.subvol_id, dst_node.ino, dst_node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        const flags: u32 = if (h.case_sensitive or dir_cs) abi.file_cs_flag_case_sensitive_dir else 0;
        const out_bytes: [*]u8 = @ptrCast(ob);
        std.mem.writeInt(u32, out_bytes[0..4], flags, .little);
        p_bytes_transferred.* = 4;
        return abi.status_success;
    }

    if (control_code == abi.ioctl_btrfs_set_case_sensitive) {
        if (h.read_only) return abi.status_media_write_protected;
        if (!dst_node.is_dir or dst_node.stream_name.len > 0) return abi.status_not_a_directory;
        const attr_write_rights: u32 = abi.file_write_attributes | abi.file_write_data | abi.file_append_data | abi.generic_write | abi.generic_all;
        if ((dst_node.granted_access & attr_write_rights) == 0) return abi.status_access_denied;
        const ib = in_buf orelse return abi.status_invalid_parameter;
        if (in_len < 4) return abi.status_invalid_parameter;
        const in_bytes: [*]const u8 = @ptrCast(ib);
        const flags = std.mem.readInt(u32, in_bytes[0..4], .little);
        if ((flags & ~abi.file_cs_flag_case_sensitive_dir) != 0) return abi.status_invalid_parameter;
        const enable = (flags & abi.file_cs_flag_case_sensitive_dir) != 0;
        h.fs.setDirCaseSensitiveByIno(dst_node.subvol_id, dst_node.ino, enable) catch |err| return abi.mapErrorToNtStatus(err);
        h.case_cache.invalidateDir(dst_node.subvol_id, dst_node.ino);
        return abi.status_success;
    }

    // ZIG-WIN-FSCTL-ROUTING & ZIG-WIN-CLONE-AUTH:
    // Vanilla WinFsp 2.2 only forwards custom METHOD_BUFFERED DeviceIoControl codes (device type >= 0x8000)
    // to user-mode `cbControl`; standard `FSCTL_DUPLICATE_EXTENTS_TO_FILE` is NOT forwarded by WinFsp 2.2.
    // Supported custom buffered IOCTLs (aligned with Go f593f1a / C# e738717):
    // 1. `ioctl_btrfs_clone_range` (0x80422004): requires main-stream target with explicit write access,
    //    and is strictly denied (`STATUS_ACCESS_DENIED`) when `-acl` is enabled (since path strings cannot
    //    prove caller read access against source ACLs).
    // 2. `ioctl_btrfs_duplicate_extents` (0x80098344): requires main-stream target with explicit write access
    //    and a live same-mount main-stream source handle with explicit read access (works with `-acl` too).
    const write_rights: u32 = abi.file_write_data | abi.file_append_data | abi.generic_write | abi.generic_all;

    if (control_code == abi.ioctl_btrfs_clone_range) {
        if (h.read_only) return abi.status_media_write_protected;
        if (dst_node.is_dir) return abi.status_file_is_a_directory;
        if (dst_node.stream_name.len > 0) return abi.status_invalid_device_request;
        if ((dst_node.granted_access & write_rights) == 0) {
            return abi.status_access_denied;
        }
        // Under -acl, reject path-based clone because a path string cannot prove source ACL read rights.
        if (h.enable_acl) {
            return abi.status_access_denied;
        }
        const raw_ptr = in_buf orelse return abi.status_invalid_parameter;
        if (in_len < 28) return abi.status_buffer_too_small;

        const bytes: [*]const u8 = @ptrCast(raw_ptr);
        const src_off = std.mem.readInt(u64, bytes[0..8], .little);
        const dst_off = std.mem.readInt(u64, bytes[8..16], .little);
        const byte_count = std.mem.readInt(u64, bytes[16..24], .little);
        const path_byte_len = std.mem.readInt(u32, bytes[24..28], .little);
        if (path_byte_len == 0 or (path_byte_len & 1) != 0 or 28 + @as(usize, path_byte_len) > in_len) {
            return abi.status_invalid_parameter;
        }
        if (byte_count == 0) return abi.status_success;

        const u16_count = path_byte_len / 2;
        const u16_buf = h.allocator.alloc(u16, u16_count) catch return abi.status_internal_error;
        defer h.allocator.free(u16_buf);
        for (0..u16_count) |idx| {
            u16_buf[idx] = std.mem.readInt(u16, bytes[28 + idx * 2 ..][0..2], .little);
        }
        var trimmed_len = u16_count;
        while (trimmed_len > 0 and u16_buf[trimmed_len - 1] == 0) : (trimmed_len -= 1) {}
        if (trimmed_len == 0) return abi.status_invalid_parameter;

        const src_utf8 = std.unicode.wtf16LeToWtf8Alloc(h.allocator, u16_buf[0..trimmed_len]) catch return abi.status_invalid_parameter;
        defer h.allocator.free(src_utf8);

        const sp = abi.splitStreamPath(src_utf8);
        if (sp.is_named_stream) return abi.status_invalid_device_request;

        var resolved = h.resolveCaseInsensitive(h.allocator, sp.base_win_path) catch |err| return abi.mapErrorToNtStatus(err);
        defer resolved.deinit(h.allocator);
        if (resolved.stat.isDir()) return abi.status_file_is_a_directory;

        h.fs.cloneRangeByIno(
            resolved.stat.subvol_id,
            resolved.stat.ino,
            dst_node.subvol_id,
            dst_node.ino,
            src_off,
            dst_off,
            byte_count,
        ) catch |err| return abi.mapErrorToNtStatus(err);
        return abi.status_success;
    }

    if (control_code == abi.ioctl_btrfs_duplicate_extents) {
        if (h.read_only) return abi.status_media_write_protected;
        if (dst_node.is_dir) return abi.status_file_is_a_directory;
        if (dst_node.stream_name.len > 0) return abi.status_invalid_device_request;

        // Require explicit write permission on THIS open handle (0 mask is rejected!).
        if ((dst_node.granted_access & write_rights) == 0) {
            return abi.status_access_denied;
        }

        const raw_ptr = in_buf orelse return abi.status_invalid_parameter;
        if (in_len < @sizeOf(abi.DuplicateExtentsData)) return abi.status_buffer_too_small;

        var req: abi.DuplicateExtentsData = undefined;
        const src_bytes: [*]const u8 = @ptrCast(raw_ptr);
        @memcpy(std.mem.asBytes(&req), src_bytes[0..@sizeOf(abi.DuplicateExtentsData)]);

        if (req.source_file_offset < 0 or req.target_file_offset < 0 or req.byte_count < 0) {
            return abi.status_invalid_parameter;
        }
        if (req.file_handle == 0) return abi.status_invalid_parameter;
        if (req.byte_count == 0) return abi.status_success;

        // Validate source handle: MUST be a live, non-dir, main-stream open handle belonging to THIS Host
        // with explicit read permission granted on THAT open instance!
        const src_resolved = resolveAuthorizedSourceHandle(h, req.file_handle) catch |err| switch (err) {
            error.AccessDenied => return abi.status_access_denied,
            error.IsDir => return abi.status_file_is_a_directory,
            error.NamedStream => return abi.status_invalid_device_request,
            error.InvalidHandle => return abi.status_invalid_parameter,
        };

        h.fs.cloneRangeByIno(
            src_resolved.subvol_id,
            src_resolved.ino,
            dst_node.subvol_id,
            dst_node.ino,
            @intCast(req.source_file_offset),
            @intCast(req.target_file_offset),
            @intCast(req.byte_count),
        ) catch |err| return abi.mapErrorToNtStatus(err);
        return abi.status_success;
    }

    return abi.status_invalid_device_request;
}

fn handleMaintenanceIoctl(
    h: *Host,
    node: *FileNode,
    control_code: u32,
    in_buf: ?*const anyopaque,
    in_len: u32,
    out_buf: ?*anyopaque,
    out_len: u32,
    p_bytes_transferred: *u32,
) abi.NTSTATUS {
    _ = h.fs.metrics.maint_ioctl_calls.fetchAdd(1, .monotonic);

    const write_rights: u32 = abi.file_write_data | abi.file_append_data | abi.generic_write | abi.generic_all;
    const has_write = (node.granted_access & write_rights) != 0;

    const in_slice: []const u8 = if (in_buf != null and in_len > 0)
        @as([*]const u8, @ptrCast(in_buf.?))[0..in_len]
    else
        &.{};
    const out_slice: []u8 = if (out_buf != null and out_len > 0)
        @as([*]u8, @ptrCast(out_buf.?))[0..out_len]
    else
        &.{};

    const mgr = h.fs.maintenance() catch return abi.status_internal_error;

    switch (control_code) {
        abi.fsctl_btrfs_pause_balance, abi.ioctl_btrfs_pause_balance,
        abi.fsctl_btrfs_resume_balance, abi.ioctl_btrfs_resume_balance,
        abi.fsctl_btrfs_pause_scrub, abi.ioctl_btrfs_pause_scrub,
        abi.fsctl_btrfs_resume_scrub, abi.ioctl_btrfs_resume_scrub => return abi.status_not_supported,

        abi.fsctl_btrfs_start_balance, abi.ioctl_btrfs_start_balance => {
            if (h.read_only or h.fs.isReadOnlyAtomic()) {
                _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                if (h.fs.event_log) |el| el.logMaintenanceRejected("balance", "ioctl", "read_only");
                return abi.status_media_write_protected;
            }
            if (!has_write) {
                _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                if (h.fs.event_log) |el| el.logMaintenanceRejected("balance", "ioctl", "access_denied");
                return abi.status_access_denied;
            }
            const parsed = abi.parseWinBtrfsStartBalance(in_slice);
            if (parsed.status != abi.status_success) return parsed.status;
            if (parsed.noop) return abi.status_success;
            _ = mgr.start(parsed.req, "ioctl", parsed.raw_opts) catch |err| return abi.mapErrorToNtStatus(err);
            return abi.status_success;
        },

        abi.fsctl_btrfs_query_balance, abi.ioctl_btrfs_query_balance => {
            return abi.marshalWinBtrfsQueryBalance(out_slice, mgr.balanceQuerySnapshot(), p_bytes_transferred);
        },

        abi.fsctl_btrfs_stop_balance, abi.ioctl_btrfs_stop_balance => {
            if (h.read_only or h.fs.isReadOnlyAtomic()) {
                _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                if (h.fs.event_log) |el| el.logMaintenanceRejected("balance", "ioctl", "read_only");
                return abi.status_media_write_protected;
            }
            if (!has_write) {
                _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                if (h.fs.event_log) |el| el.logMaintenanceRejected("balance", "ioctl", "access_denied");
                return abi.status_access_denied;
            }
            _ = mgr.cancel(btrfs.maintenance.type_balance) catch |err| return abi.mapErrorToNtStatus(err);
            return abi.status_success;
        },

        abi.fsctl_btrfs_start_scrub, abi.ioctl_btrfs_start_scrub => {
            var repair = true;
            if (in_slice.len > 0) {
                if (in_slice.len < 4) return abi.status_invalid_parameter;
                const flags = std.mem.readInt(u32, in_slice[0..4], .little);
                if ((flags & ~abi.btrfs_scrub_flag_readonly) != 0) return abi.status_invalid_parameter;
                if ((flags & abi.btrfs_scrub_flag_readonly) != 0) repair = false;
            }
            if (repair) {
                if (h.read_only or h.fs.isReadOnlyAtomic()) {
                    _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                    if (h.fs.event_log) |el| el.logMaintenanceRejected("scrub", "ioctl", "read_only");
                    return abi.status_media_write_protected;
                }
                if (!has_write) {
                    _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                    if (h.fs.event_log) |el| el.logMaintenanceRejected("scrub", "ioctl", "access_denied");
                    return abi.status_access_denied;
                }
            }
            _ = mgr.start(.{ .type = btrfs.maintenance.type_scrub, .repair = repair }, "ioctl", null) catch |err| return abi.mapErrorToNtStatus(err);
            return abi.status_success;
        },

        abi.fsctl_btrfs_query_scrub, abi.ioctl_btrfs_query_scrub => {
            return abi.marshalWinBtrfsQueryScrub(out_slice, mgr.scrubQuerySnapshot(), p_bytes_transferred);
        },

        abi.fsctl_btrfs_stop_scrub, abi.ioctl_btrfs_stop_scrub => {
            _ = mgr.cancelAuthorized(btrfs.maintenance.type_scrub, has_write, h.read_only) catch |err| {
                if (err == btrfs.FsError.ReadOnlyFs or err == btrfs.FsError.MaintenanceAccessDenied) {
                    _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                    if (h.fs.event_log) |el| {
                        el.logMaintenanceRejected("scrub", "ioctl", if (err == btrfs.FsError.ReadOnlyFs) "read_only" else "access_denied");
                    }
                }
                return abi.mapErrorToNtStatus(err);
            };
            return abi.status_success;
        },

        abi.fsctl_file_level_trim, abi.ioctl_btrfs_discard => {
            if (h.read_only or h.fs.isReadOnlyAtomic()) {
                _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                if (h.fs.event_log) |el| el.logMaintenanceRejected("discard", "ioctl", "read_only");
                return abi.status_media_write_protected;
            }
            if (!has_write) {
                _ = h.fs.metrics.maint_ioctl_denied.fetchAdd(1, .monotonic);
                if (h.fs.event_log) |el| el.logMaintenanceRejected("discard", "ioctl", "access_denied");
                return abi.status_access_denied;
            }
            const parsed = abi.parseFileLevelTrim(in_slice);
            if (parsed.status != abi.status_success) return parsed.status;
            if (out_slice.len > 0 and out_slice.len < abi.sizeof_file_level_trim_output) {
                return abi.status_buffer_too_small;
            }
            if (!parsed.full_volume and parsed.num_ranges == 0) {
                if (out_slice.len >= abi.sizeof_file_level_trim_output) {
                    std.mem.writeInt(u32, out_slice[0..4], 0, .little);
                    p_bytes_transferred.* = abi.sizeof_file_level_trim_output;
                }
                return abi.status_success;
            }
            const rep = mgr.runDiscardSync("ioctl") catch |err| return abi.mapErrorToNtStatus(err);
            if (out_slice.len >= abi.sizeof_file_level_trim_output) {
                const processed: u32 = if (parsed.full_volume) @intCast(rep.extents_discarded) else parsed.num_ranges;
                std.mem.writeInt(u32, out_slice[0..4], processed, .little);
                p_bytes_transferred.* = abi.sizeof_file_level_trim_output;
            }
            return abi.status_success;
        },

        else => return abi.status_invalid_device_request,
    }
}

const SourceHandleError = error{
    AccessDenied,
    IsDir,
    NamedStream,
    InvalidHandle,
};

/// Resolves a verified live source open handle belonging exclusively to `h` (same mount!)
/// and enforces per-open read authorization (`FILE_READ_DATA | GENERIC_READ | GENERIC_ALL`).
fn resolveAuthorizedSourceHandle(h: *Host, handle_val: u64) SourceHandleError!NodeKey {
    const read_rights: u32 = abi.file_read_data | abi.generic_read | abi.generic_all;
    h.handle_lock.lockShared();
    defer h.handle_lock.unlockShared();

    const node = h.handles_by_id.get(handle_val) orelse return SourceHandleError.InvalidHandle;
    if (node.is_dir) return SourceHandleError.IsDir;
    if (node.stream_name.len > 0) return SourceHandleError.NamedStream;
    if ((node.granted_access & read_rights) == 0) return SourceHandleError.AccessDenied;
    return .{ .subvol_id = node.subvol_id, .ino = node.ino };
}

fn upperBoundDirRows(rows: []const DirRow, marker: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (compareDirName(rows[mid].name, marker) != .gt) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// WinFsp GetEa callback (slot 29): bridges Btrfs `user.*` xattrs (excluding internal `user.DOSATTRIB`)
/// to Windows `FILE_FULL_EA_INFORMATION` entries via `FspFileSystemAddEa`.
fn cbGetEa(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    ea_buf: ?[*]u8,
    ea_len: u32,
    p_bytes_transferred: *u32,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    const entries = h.fs.listXattrsWithValuesByIno(h.allocator, node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| {
        return abi.mapErrorToNtStatus(err);
    };
    defer btrfs.freeXattrEntries(h.allocator, entries);

    var any_emitted = false;
    var rec_buf: std.ArrayList(u8) = .empty;
    defer rec_buf.deinit(h.allocator);

    if (h.ads_layout == .winbtrfs) {
        for (entries) |e| {
            if (!std.ascii.eqlIgnoreCase(e.name, btrfs.ads.xattr_winbtrfs_ea) or e.value.len == 0) continue;
            const parsed_items = btrfs.ads.parsePackedEaBlob(h.allocator, e.value) catch break;
            defer btrfs.ads.freePackedEaItems(h.allocator, parsed_items);
            for (parsed_items) |it| {
                if (it.name.len == 0 or it.name.len > 255 or it.value.len > 65535) continue;
                const out_buf = ea_buf orelse return abi.status_buffer_overflow;
                const rec_len = @sizeOf(abi.FileFullEaInformation) + it.name.len + 1 + it.value.len;
                rec_buf.clearRetainingCapacity();
                rec_buf.resize(h.allocator, rec_len) catch return abi.status_internal_error;
                std.mem.writeInt(u32, rec_buf.items[0..4], 0, .little);
                rec_buf.items[4] = it.flags;
                rec_buf.items[5] = @intCast(it.name.len);
                std.mem.writeInt(u16, rec_buf.items[6..8], @intCast(it.value.len), .little);
                @memcpy(rec_buf.items[8 .. 8 + it.name.len], it.name);
                rec_buf.items[8 + it.name.len] = 0;
                if (it.value.len > 0) @memcpy(rec_buf.items[8 + it.name.len + 1 .. rec_len], it.value);
                const ok = h.api.fs_add_ea(rec_buf.items.ptr, out_buf, ea_len, p_bytes_transferred);
                if (ok == 0) return abi.status_buffer_overflow;
                any_emitted = true;
            }
            break;
        }
    } else {
        for (entries) |e| {
            if (!std.mem.startsWith(u8, e.name, "user.") or e.name.len <= 5) continue;
            if (std.ascii.eqlIgnoreCase(e.name, "user.DOSATTRIB")) continue;
            if (e.name.len > abi.ads_xattr_prefix.len and std.ascii.eqlIgnoreCase(e.name[0..abi.ads_xattr_prefix.len], abi.ads_xattr_prefix)) continue;
            if (std.ascii.eqlIgnoreCase(e.name, btrfs.ads.xattr_winbtrfs_case_sensitive)) continue;
            const ea_name = e.name[5..];
            if (ea_name.len > 255 or e.value.len > 65535) continue;

            const out_buf = ea_buf orelse return abi.status_buffer_overflow;
            const rec_len = @sizeOf(abi.FileFullEaInformation) + ea_name.len + 1 + e.value.len;
            rec_buf.clearRetainingCapacity();
            rec_buf.resize(h.allocator, rec_len) catch return abi.status_internal_error;

            std.mem.writeInt(u32, rec_buf.items[0..4], 0, .little);
            rec_buf.items[4] = 0; // flags
            rec_buf.items[5] = @intCast(ea_name.len);
            std.mem.writeInt(u16, rec_buf.items[6..8], @intCast(e.value.len), .little);
            @memcpy(rec_buf.items[8 .. 8 + ea_name.len], ea_name);
            rec_buf.items[8 + ea_name.len] = 0;
            if (e.value.len > 0) {
                @memcpy(rec_buf.items[8 + ea_name.len + 1 .. rec_len], e.value);
            }

            const ok = h.api.fs_add_ea(rec_buf.items.ptr, out_buf, ea_len, p_bytes_transferred);
            if (ok == 0) return abi.status_buffer_overflow;
            any_emitted = true;
        }
    }

    if (any_emitted) {
        if (ea_buf) |out_buf| {
            _ = h.api.fs_add_ea(null, out_buf, ea_len, p_bytes_transferred);
        }
    }
    return abi.status_success;
}

/// WinFsp SetEa callback (slot 30): atomically applies Windows `FILE_FULL_EA_INFORMATION` entries
/// onto Btrfs `user.*` xattrs (ASCII case-insensitive match, upper-case new keys, empty value deletes,
/// internal `user.DOSATTRIB` protected).
fn cbSetEa(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    ea_buf: ?[*]const u8,
    ea_len: u32,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = h.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    if (ea_len > 0) {
        const src = ea_buf orelse return abi.status_invalid_parameter;
        const parsed = abi.parseEaBuffer(h.allocator, src[0..ea_len]) catch return abi.status_invalid_parameter;
        defer h.allocator.free(parsed);
        // ZIG-WIN-EA-REQUIRED: Reject FILE_NEED_EA / non-zero flags rather than silently stripping them!
        for (parsed) |ea| {
            if (ea.flags != 0) return abi.status_eas_not_supported;
        }

        const ops = h.allocator.alloc(btrfs.EaOp, parsed.len) catch return abi.status_internal_error;
        defer h.allocator.free(ops);
        for (parsed, 0..) |ea, idx| {
            ops[idx] = .{ .name = ea.name, .value = ea.value };
        }

        const new_meta = h.fs.applyEaBatchByIno(node.subvol_id, node.ino, ops) catch |err| return abi.mapErrorToNtStatus(err);
        node.setXattrMeta(new_meta);
    }

    if (file_info != null) {
        const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        abi.fillFileInfoEx(file_info, st, node.baseNameHint(), h.sector_size, node.getXattrMeta(), h.hide_dot_files);
    }
    return abi.status_success;
}

fn cbDispatcherStopped(fs_ptr: *abi.FileSystem, _: abi.BOOLEAN) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    // ZIG-WIN-UNMOUNT-WRITEBACK: Signal stop notification ONLY — never set `cleanup_started` or `stopped`
    // here so `host.stop()` still executes final orphan purge + `fs.flush(true)` and propagates errors!
    h.stopping.store(true, .release);
    _ = SetEvent(h.stopped_event);
}

// --- Offline WinFsp FileNode, Cache Manager V1 params, O(1) DirCaseCache & pagination tests ---

fn mockAddDirInfo(dir_info_opt: ?*const anyopaque, buf_ptr: [*]u8, length: u32, p_transferred: *u32) callconv(.winapi) abi.BOOLEAN {
    const dir_info = dir_info_opt orelse return 1;
    const hdr: *const abi.DirInfoHeader = @ptrCast(@alignCast(dir_info));
    const entry_size: usize = hdr.size;
    const aligned_size: usize = (entry_size + 7) & ~@as(usize, 7);
    const cur: usize = p_transferred.*;
    if (cur + aligned_size > length) return 0;
    const src: [*]const u8 = @ptrCast(dir_info);
    @memcpy(buf_ptr[cur .. cur + entry_size], src[0..entry_size]);
    if (aligned_size > entry_size) @memset(buf_ptr[cur + entry_size .. cur + aligned_size], 0);
    p_transferred.* = @intCast(cur + aligned_size);
    return 1;
}

fn dummyFsCreate(_: [*:0]const u16, _: *const abi.VolumeParams, _: *const abi.FileSystemInterface, _: *?*abi.FileSystem) callconv(.winapi) abi.NTSTATUS {
    return abi.status_success;
}
fn dummyFsDelete(_: *abi.FileSystem) callconv(.winapi) void {}
fn dummyFsSetMountPoint(_: *abi.FileSystem, _: ?[*:0]const u16) callconv(.winapi) abi.NTSTATUS {
    return abi.status_success;
}
fn dummyFsRemoveMountPoint(_: *abi.FileSystem) callconv(.winapi) void {}
fn dummyFsStartDispatcher(_: *abi.FileSystem, _: u32) callconv(.winapi) abi.NTSTATUS {
    return abi.status_success;
}
fn dummyFsStopDispatcher(_: *abi.FileSystem) callconv(.winapi) void {}

fn mockSetSecurityDescriptor(
    input_sd: *const anyopaque,
    _: u32,
    mod_sd: *const anyopaque,
    p_new_sd: *?*anyopaque,
) callconv(.winapi) abi.NTSTATUS {
    _ = input_sd;
    const bytes = serializeSelfRelativeSD(std.heap.page_allocator, mod_sd) catch return abi.status_invalid_security_descr;
    // Store length prefix in a page_allocator block or copy via raw malloc-like page_allocator slice?
    // Even simpler: copy into a fixed 4096-byte page allocation so mockDeleteSecurityDescriptor frees cleanly!
    const page = std.heap.page_allocator.alloc(u8, 4096) catch {
        std.heap.page_allocator.free(bytes);
        return abi.status_internal_error;
    };
    defer std.heap.page_allocator.free(bytes);
    if (bytes.len > page.len) {
        std.heap.page_allocator.free(page);
        return abi.status_invalid_security_descr;
    }
    @memcpy(page[0..bytes.len], bytes);
    p_new_sd.* = page.ptr;
    return abi.status_success;
}

fn mockDeleteSecurityDescriptor(sd_opt: ?*anyopaque, _: ?*const anyopaque) callconv(.winapi) void {
    const p = sd_opt orelse return;
    const ptr: [*]u8 = @ptrCast(p);
    std.heap.page_allocator.free(ptr[0..4096]);
}

fn makeTestHost(alloc: std.mem.Allocator, fs: *btrfs.FS, dev: blockdev.Device, read_only: bool, sync_mode: bool) !struct { host: *Host, fsp_fs: abi.FileSystem } {
    const sd = try buildDefaultSD(alloc);
    errdefer alloc.free(sd);
    const ev = CreateEventW(null, 1, 0, null) orelse return WinFspError.EventCreationFailed;
    errdefer _ = CloseHandle(ev);

    const writeback = !read_only and !sync_mode;
    fs.setWriteback(writeback);

    const h = try alloc.create(Host);
    errdefer alloc.destroy(h);
    h.* = .{
        .allocator = alloc,
        .api = .{
            .module = @ptrFromInt(1),
            .fs_create = dummyFsCreate,
            .fs_delete = dummyFsDelete,
            .fs_set_mount_point = dummyFsSetMountPoint,
            .fs_remove_mount_point = dummyFsRemoveMountPoint,
            .fs_start_dispatcher = dummyFsStartDispatcher,
            .fs_stop_dispatcher = dummyFsStopDispatcher,
            .fs_add_dir_info = mockAddDirInfo,
            .fs_add_ea = abi.appendEaToBuffer,
            .fs_add_stream_info = abi.appendStreamInfoToBuffer,
            .fsp_set_sd = mockSetSecurityDescriptor,
            .fsp_delete_sd = mockDeleteSecurityDescriptor,
            .fs_mount_point_f = null,
            .fs_set_guard_strategy_f = null,
            .fs_set_debug_log_f = null,
        },
        .fs = fs,
        .dev = dev,
        .read_only = read_only,
        .writeback = writeback,
        .sync_mode = sync_mode,
        .flush_interval_ms = 1000,
        .sector_size = fs.superblock().sectorsize,
        .vol_label = try alloc.dupe(u8, "BtrfsTest"),
        .mount_point_req = try alloc.dupe(u8, "Z:"),
        .default_sd = sd,
        .params = Host.buildVolumeParams(fs.superblock(), read_only, sync_mode),
        .stopped_event = ev,
    };
    h.case_cache = dir_case_cache.DirCaseCache.init(
        alloc,
        &h.metrics,
        dir_case_cache.DirCaseCache.default_max_dirs,
        dir_case_cache.DirCaseCache.default_max_total_entries,
    );
    var fsp_fs: abi.FileSystem = .{};
    fsp_fs.user_context = h;
    return .{ .host = h, .fsp_fs = fsp_fs };
}

test "WinFsp FileNode sharing, Cache Manager V1 INFINITE params, O(1) pagination, Writeback Flush, and DeleteOnClose" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. RO callbacks, V1 Cache Manager params, FileNode refcount sharing, & multi-page pagination
    {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, "..\\tests\\fixtures\\default_crc32c.img", alloc, .limited(256 * 1024 * 1024)) catch {
            return error.SkipZigTest;
        };
        defer alloc.free(raw);

        var mem_dev = blockdev.MemoryDevice.init(raw, 512, true);
        const fs = try btrfs.FS.open(alloc, mem_dev.device());
        defer fs.close();

        var th = try makeTestHost(alloc, fs, mem_dev.device(), true, false);
        defer th.host.deinit();

        // Verify full Windows Cache Manager V1 VolumeParams configuration + UmFileContextIsFullContext!
        try std.testing.expectEqual(@as(u16, 504), th.host.params.version);
        try std.testing.expectEqual(INFINITE, th.host.params.file_info_timeout);
        try std.testing.expect((th.host.params.flags & abi.vol_flag_um_file_context_is_full_context) != 0);
        try std.testing.expectEqual(@as(u32, 0), th.host.params.flags & abi.vol_flag_um_file_context_is_user_context2);
        try std.testing.expectEqual(@as(u32, 0), th.host.params.flags & abi.vol_flag_flush_and_purge_on_cleanup);
        try std.testing.expect((th.host.params.flags & abi.vol_flag_allow_open_in_kernel_mode) != 0);
        try std.testing.expect((th.host.params.flags & abi.vol_flag_post_disposition_when_necessary_only) != 0);
        try std.testing.expect((th.host.params.flags & abi.vol_flag_device_control) != 0);
        try std.testing.expectEqual(abi.vol_flag_v1_volume_info_timeout_valid, th.host.params.flags_v1);
        try std.testing.expectEqual(@as(u32, 1000), th.host.params.volume_info_timeout);

        // Sync-mode RW params must fall back to 1000ms file_info_timeout
        const sync_params = Host.buildVolumeParams(fs.superblock(), false, true);
        try std.testing.expectEqual(@as(u32, 1000), sync_params.file_info_timeout);

        var vi: abi.VolumeInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbGetVolumeInfo(&th.fsp_fs, &vi));
        try std.testing.expect(vi.total_size > 0);
        try std.testing.expectEqual(@as(u16, 18), vi.volume_label_length);

        // Two opens of the same file share UserContext (*InodeState for Cache Manager FCB sharing!)
        // while keeping distinct per-open UserContext2 (*FileNode for per-handle path/access isolation)!
        const deep_w1 = std.unicode.utf8ToUtf16LeStringLiteral("\\DIR1\\DIR2\\DIR3\\DEEP.TXT");
        const deep_w2 = std.unicode.utf8ToUtf16LeStringLiteral("\\dir1\\dir2\\dir3\\deep.txt");
        var fc1: abi.FullContext = .{};
        var fc2: abi.FullContext = .{};
        var norm_buf: [64]u16 = @splat(0);
        var ofi: abi.OpenFileInfo = .{
            .normalized_name = &norm_buf,
            .normalized_name_size = norm_buf.len * 2,
        };
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, deep_w1, 0, abi.generic_read, fc1.asOutPtr(), &ofi));
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, deep_w2, 0, abi.generic_read, fc2.asOutPtr(), null));
        try std.testing.expectEqual(fc1.user_context, fc2.user_context);
        try std.testing.expect(fc1.user_context != 0);
        try std.testing.expect(fc1.user_context2 != fc2.user_context2);
        const n1 = th.host.nodeFromCtx(fc1.asCtx()).?;
        const n2 = th.host.nodeFromCtx(fc2.asCtx()).?;
        try std.testing.expectEqual(n1.inode, n2.inode);
        try std.testing.expectEqual(@as(u32, 2), th.host.openCountForIno(n1.subvol_id, n1.ino));

        const norm_utf8 = try std.unicode.wtf16LeToWtf8Alloc(alloc, norm_buf[0 .. ofi.normalized_name_size / 2]);
        defer alloc.free(norm_utf8);
        try std.testing.expectEqualStrings("\\dir1\\dir2\\dir3\\deep.txt", norm_utf8);

        // Closing fc1 decrements refcount to 1; fc2 remains valid!
        cbClose(&th.fsp_fs, fc1.asCtx());
        var rbuf: [64]u8 = undefined;
        var transferred: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, fc2.asCtx(), &rbuf, 0, rbuf.len, &transferred));
        try std.testing.expectEqualStrings("deeply nested content\n", rbuf[0..transferred]);
        cbClose(&th.fsp_fs, fc2.asCtx());

        // Volume flush with FullContext{0, 0} must succeed safely without dereferencing null!
        var zero_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbFlush(&th.fsp_fs, zero_fc.asCtx(), null));

        const bad_parent = std.unicode.utf8ToUtf16LeStringLiteral("\\no_such_dir\\file.txt");
        const bad_leaf = std.unicode.utf8ToUtf16LeStringLiteral("\\no_such_file.txt");
        try std.testing.expectEqual(abi.status_object_path_not_found, cbGetSecurityByName(&th.fsp_fs, bad_parent, null, null, null));
        try std.testing.expectEqual(abi.status_object_name_not_found, cbGetSecurityByName(&th.fsp_fs, bad_leaf, null, null, null));

        var ro_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_media_write_protected, cbCreate(&th.fsp_fs, bad_leaf, 0, 0, 0, null, 0, ro_fc.asOutPtr(), null));

        // Multi-page O(1) ReadDirectory Marker pagination on \many_files (160 files + "." + ".." = 162 entries)
        const many_w = std.unicode.utf8ToUtf16LeStringLiteral("\\many_files");
        var dir_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, many_w, abi.file_directory_file, 0, dir_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, dir_fc.asCtx());

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var kit = seen.keyIterator();
            while (kit.next()) |k| alloc.free(k.*);
            seen.deinit(alloc);
        }

        var page_buf: [1024]u8 align(8) = undefined;
        var marker_w: ?[:0]u16 = null;
        defer if (marker_w) |m| alloc.free(m);

        var pages: usize = 0;
        while (pages < 100) : (pages += 1) {
            var nbytes: u32 = 0;
            const st = cbReadDirectory(
                &th.fsp_fs,
                dir_fc.asCtx(),
                null,
                if (marker_w) |m| m.ptr else null,
                &page_buf,
                page_buf.len,
                &nbytes,
            );
            try std.testing.expectEqual(abi.status_success, st);
            if (nbytes == 0) break;

            var off: usize = 0;
            var last_name: ?[]u8 = null;
            defer if (last_name) |ln| alloc.free(ln);

            while (off < nbytes) {
                const hdr: *const abi.DirInfoHeader = @ptrCast(@alignCast(&page_buf[off]));
                const name_bytes = hdr.size - @sizeOf(abi.DirInfoHeader);
                const name_u16: [*]const u16 = @ptrCast(@alignCast(&page_buf[off + @sizeOf(abi.DirInfoHeader)]));
                const name_utf8 = try std.unicode.wtf16LeToWtf8Alloc(alloc, name_u16[0 .. name_bytes / 2]);
                if (seen.contains(name_utf8)) {
                    alloc.free(name_utf8);
                    return error.DuplicateDirEntry;
                }
                try seen.put(alloc, name_utf8, {});
                if (last_name) |old| alloc.free(old);
                last_name = try alloc.dupe(u8, name_utf8);
                off += (hdr.size + 7) & ~@as(usize, 7);
            }
            if (marker_w) |old_m| alloc.free(old_m);
            marker_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, last_name.?);
        }
        try std.testing.expect(pages > 10);
        try std.testing.expectEqual(@as(usize, 162), seen.count());
    }

    // 2. RW callbacks with writeback + INFINITE Cache Manager params: Create, Write (RYOW), SetBasicInfo, Case-only Rename, Flush, DeleteOnClose
    {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, "..\\tests\\fixtures\\rw_base_default.img", alloc, .limited(256 * 1024 * 1024)) catch {
            return error.SkipZigTest;
        };
        defer alloc.free(raw);

        var mem_dev = blockdev.MemoryDevice.init(raw, 512, false);
        const fs = try btrfs.FS.open(alloc, mem_dev.device());
        defer fs.close();

        var th = try makeTestHost(alloc, fs, mem_dev.device(), false, false);
        defer th.host.deinit();

        try std.testing.expectEqual(INFINITE, th.host.params.file_info_timeout);

        const f1_w = std.unicode.utf8ToUtf16LeStringLiteral("\\win_case.txt");
        const f2_w = std.unicode.utf8ToUtf16LeStringLiteral("\\WIN_CASE.TXT");
        var fc: abi.FullContext = .{};
        var ofi: abi.OpenFileInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, f1_w, 0, abi.generic_all, abi.file_attribute_archive, null, 0, fc.asOutPtr(), &ofi));

        const payload = "case-rename-payload";
        var written: u32 = 0;
        var fi_out: abi.FileInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, fc.asCtx(), payload.ptr, 0, payload.len, 1, 0, &written, &fi_out));
        try std.testing.expectEqual(@as(u32, payload.len), written);

        var rbuf: [64]u8 = undefined;
        var rlen: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, fc.asCtx(), &rbuf, 0, rbuf.len, &rlen));
        try std.testing.expectEqualStrings(payload, rbuf[0..rlen]);

        try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, fc.asCtx(), abi.file_attribute_readonly, 0, 0, 0, 0, &fi_out));
        try std.testing.expect((fi_out.file_attributes & abi.file_attribute_readonly) != 0);
        try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, fc.asCtx(), abi.file_attribute_normal, 0, 0, 0, 0, &fi_out));
        try std.testing.expect((fi_out.file_attributes & abi.file_attribute_readonly) == 0);

        // Case-only rename while buffered in writeback (exercises DirCaseCache incremental update!)
        try std.testing.expectEqual(abi.status_success, cbRename(&th.fsp_fs, fc.asCtx(), f1_w, f2_w, 0));
        try std.testing.expectEqual(abi.status_success, cbFlush(&th.fsp_fs, fc.asCtx(), &fi_out));

        var st_upper = try fs.stat(alloc, "/WIN_CASE.TXT");
        defer st_upper.deinit(alloc);
        try std.testing.expectEqual(@as(u64, payload.len), st_upper.size);
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/win_case.txt"));

        // Verify case-insensitive lookup finds updated WIN_CASE.TXT via DirCaseCache
        var ci_hit = try fs.resolveCaseInsensitive(alloc, "/win_case.txt");
        defer ci_hit.deinit(alloc);
        try std.testing.expectEqualStrings("/WIN_CASE.TXT", ci_hit.path);

        // Simulate DeleteOnClose (marks FileNode deleted so inode reuse never collides)
        try std.testing.expectEqual(abi.status_success, cbCanDelete(&th.fsp_fs, fc.asCtx(), f2_w));
        cbCleanup(&th.fsp_fs, fc.asCtx(), f2_w, abi.fsp_cleanup_delete);
        cbClose(&th.fsp_fs, fc.asCtx());
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/WIN_CASE.TXT"));
        try std.testing.expectError(btrfs.FsError.NotFound, fs.resolveCaseInsensitive(alloc, "/win_case.txt"));

        const ed_w = std.unicode.utf8ToUtf16LeStringLiteral("\\existing_dir");
        var ed_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ed_w, abi.file_directory_file, 0, ed_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, ed_fc.asCtx());
        try std.testing.expectEqual(abi.status_directory_not_empty, cbCanDelete(&th.fsp_fs, ed_fc.asCtx(), ed_w));

        // 3. Test WinFsp cbControl:
        //    - Standard FSCTL_DUPLICATE_EXTENTS_TO_FILE rejected (not forwarded by WinFsp 2.2)
        //    - Custom IOCTL_BTRFS_DUPLICATE_EXTENTS (0x80098344) works with verified source & target handles
        //    - Custom IOCTL_BTRFS_CLONE_RANGE (0x80422004) works in non-ACL mode with write-authorized target,
        //      and is strictly denied when target lacks write access or `-acl` is enabled!
        const src_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ref_src.bin");
        const dst_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ref_dst.bin");
        var src_fc: abi.FullContext = .{};
        var dst_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, src_w, 0, abi.generic_read | abi.generic_write, abi.file_attribute_archive, null, 0, src_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, src_fc.asCtx());
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, dst_w, 0, abi.generic_read | abi.generic_write, abi.file_attribute_archive, null, 0, dst_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, dst_fc.asCtx());

        const src_data = try alloc.alloc(u8, 16384);
        defer alloc.free(src_data);
        for (src_data, 0..) |*b, idx| b.* = @truncate((idx *% 29) +% 7);

        var w_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, src_fc.asCtx(), src_data.ptr, 0, @intCast(src_data.len), 0, 0, &w_n, null));
        try std.testing.expectEqual(abi.status_success, cbFlush(&th.fsp_fs, src_fc.asCtx(), null));

        var dup_req: abi.DuplicateExtentsData = .{
            .file_handle = src_fc.user_context2,
            .source_file_offset = 0,
            .target_file_offset = 0,
            .byte_count = @intCast(src_data.len),
        };
        var ctrl_bytes: u32 = 0;
        try std.testing.expectEqual(
            abi.status_invalid_device_request,
            cbControl(&th.fsp_fs, dst_fc.asCtx(), abi.fsctl_duplicate_extents_to_file, &dup_req, @sizeOf(abi.DuplicateExtentsData), null, 0, &ctrl_bytes),
        );
        try std.testing.expectEqual(
            abi.status_success,
            cbControl(&th.fsp_fs, dst_fc.asCtx(), abi.ioctl_btrfs_duplicate_extents, &dup_req, @sizeOf(abi.DuplicateExtentsData), null, 0, &ctrl_bytes),
        );

        const dst_read = try alloc.alloc(u8, src_data.len);
        defer alloc.free(dst_read);
        var r_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, dst_fc.asCtx(), dst_read.ptr, 0, @intCast(dst_read.len), &r_n));
        try std.testing.expectEqual(@as(u32, @intCast(src_data.len)), r_n);
        try std.testing.expectEqualSlices(u8, src_data, dst_read);

        // Test IOCTL_BTRFS_CLONE_RANGE (0x80422004) in non-ACL mode + rejection under -acl or read-only target!
        const dst2_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ref_dst2.bin");
        var dst2_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, dst2_w, 0, abi.generic_read | abi.generic_write, abi.file_attribute_archive, null, 0, dst2_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, dst2_fc.asCtx());

        const src_rel_u16 = std.unicode.utf8ToUtf16LeStringLiteral("\\REF_SRC.BIN");
        const path_bytes_len: u32 = @intCast(src_rel_u16.len * 2);
        const ioctl_buf = try alloc.alloc(u8, 28 + path_bytes_len);
        defer alloc.free(ioctl_buf);
        std.mem.writeInt(u64, ioctl_buf[0..8], 4096, .little);
        std.mem.writeInt(u64, ioctl_buf[8..16], 0, .little);
        std.mem.writeInt(u64, ioctl_buf[16..24], 8192, .little);
        std.mem.writeInt(u32, ioctl_buf[24..28], path_bytes_len, .little);
        for (src_rel_u16, 0..) |ch, idx| {
            std.mem.writeInt(u16, ioctl_buf[28 + idx * 2 ..][0..2], ch, .little);
        }
        try std.testing.expectEqual(
            abi.status_success,
            cbControl(&th.fsp_fs, dst2_fc.asCtx(), abi.ioctl_btrfs_clone_range, ioctl_buf.ptr, @intCast(ioctl_buf.len), null, 0, &ctrl_bytes),
        );
        var dst2_read: [8192]u8 = undefined;
        var r2_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, dst2_fc.asCtx(), &dst2_read, 0, dst2_read.len, &r2_n));
        try std.testing.expectEqual(@as(u32, 8192), r2_n);
        try std.testing.expectEqualSlices(u8, src_data[4096 .. 4096 + 8192], &dst2_read);

        // Read-only handle to dst2 MUST be denied IOCTL_BTRFS_CLONE_RANGE even while dst2_fc holds generic_write!
        var dst2_ro_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, dst2_w, 0, abi.file_read_data, dst2_ro_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, dst2_ro_fc.asCtx());
        try std.testing.expectEqual(
            abi.status_access_denied,
            cbControl(&th.fsp_fs, dst2_ro_fc.asCtx(), abi.ioctl_btrfs_clone_range, ioctl_buf.ptr, @intCast(ioctl_buf.len), null, 0, &ctrl_bytes),
        );

        // When -acl is enabled, path-based IOCTL_BTRFS_CLONE_RANGE MUST return STATUS_ACCESS_DENIED!
        th.host.enable_acl = true;
        defer th.host.enable_acl = false;
        try std.testing.expectEqual(
            abi.status_access_denied,
            cbControl(&th.fsp_fs, dst2_fc.asCtx(), abi.ioctl_btrfs_clone_range, ioctl_buf.ptr, @intCast(ioctl_buf.len), null, 0, &ctrl_bytes),
        );
    }
}

fn buildEaChain(alloc: std.mem.Allocator, items: []const struct { name: []const u8, value: []const u8 }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (items, 0..) |it, idx| {
        const start = out.items.len;
        const rec_len = @sizeOf(abi.FileFullEaInformation) + it.name.len + 1 + it.value.len;
        const padded_len = if (idx + 1 < items.len) std.mem.alignForward(usize, rec_len, 4) else rec_len;
        try out.resize(alloc, start + padded_len);
        @memset(out.items[start .. start + padded_len], 0);
        const next_off: u32 = if (idx + 1 < items.len) @intCast(padded_len) else 0;
        std.mem.writeInt(u32, out.items[start..][0..4], next_off, .little);
        out.items[start + 4] = 0;
        out.items[start + 5] = @intCast(it.name.len);
        std.mem.writeInt(u16, out.items[start + 6 ..][0..2], @intCast(it.value.len), .little);
        @memcpy(out.items[start + 8 .. start + 8 + it.name.len], it.name);
        out.items[start + 8 + it.name.len] = 0;
        if (it.value.len > 0) {
            @memcpy(out.items[start + 8 + it.name.len + 1 .. start + rec_len], it.value);
        }
    }
    return out.toOwnedSlice(alloc);
}

test "Phase 8: WinFsp GetEa/SetEa/CreateEx, user.DOSATTRIB (hex & Samba NDR v3/v4), -hide-dot-files, and 16K/64K VolumeParams" {
    const alloc = std.testing.allocator;

    // 1. Verify VolumeParams safe mapping for 4 KiB, 16 KiB, and 64 KiB sectors + extended_attributes flag.
    {
        var sb: btrfs.ondisk.Superblock = .{};
        sb.sectorsize = 4096;
        const p4 = Host.buildVolumeParams(sb, false, false);
        try std.testing.expectEqual(@as(u16, 4096), p4.sector_size);
        try std.testing.expectEqual(@as(u16, 1), p4.sectors_per_allocation_unit);
        try std.testing.expect((p4.flags & abi.vol_flag_extended_attributes) != 0);

        sb.sectorsize = 16384;
        const p16 = Host.buildVolumeParams(sb, false, false);
        try std.testing.expectEqual(@as(u16, 4096), p16.sector_size);
        try std.testing.expectEqual(@as(u16, 4), p16.sectors_per_allocation_unit);

        sb.sectorsize = 65536;
        const p64 = Host.buildVolumeParams(sb, true, false);
        try std.testing.expectEqual(@as(u16, 4096), p64.sector_size);
        try std.testing.expectEqual(@as(u16, 16), p64.sectors_per_allocation_unit);
        try std.testing.expect((p64.flags & abi.vol_flag_read_only_volume) != 0);
    }

    // 2. Format a fresh 32 MiB in-memory Btrfs volume (zero fixture / zero WSL dependency!).
    const img_buf = try alloc.alloc(u8, 32 * 1024 * 1024);
    defer alloc.free(img_buf);
    @memset(img_buf, 0);
    var mem_dev = blockdev.MemoryDevice.init(img_buf, 512, false);
    _ = try btrfs.mkfs.format(alloc, &.{mem_dev.device()}, btrfs.mkfs.defaultMkfsOptions());

    const fs = try btrfs.FS.open(alloc, mem_dev.device());
    defer fs.close();

    var th = try makeTestHost(alloc, fs, mem_dev.device(), false, false);
    defer th.host.deinit();

    // 3. CreateEx with initial EAs -> upper-cased user.* storage, exact FileInfo.ea_size, GetEa/SetEa roundtrip.
    const init_ea = try buildEaChain(alloc, &.{
        .{ .name = "foo", .value = "bar" },
        .{ .name = "MixedKey", .value = "12345" },
    });
    defer alloc.free(init_ea);

    const f_ea_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ea_test.txt");
    var ea_fc: abi.FullContext = .{};
    var ofi: abi.OpenFileInfo = .{};
    try std.testing.expectEqual(
        abi.status_success,
        cbCreateEx(&th.fsp_fs, f_ea_w, 0, 0, abi.file_attribute_archive, null, 0, init_ea.ptr, @intCast(init_ea.len), 0, ea_fc.asOutPtr(), &ofi),
    );
    defer cbClose(&th.fsp_fs, ea_fc.asCtx());

    // ea_size = (5 + 3 + 3) + (5 + 8 + 5) = 11 + 18 = 29
    try std.testing.expectEqual(@as(u32, 29), ofi.file_info.ea_size);

    const v_foo = try fs.getXattr(alloc, "/ea_test.txt", "user.FOO");
    defer alloc.free(v_foo);
    try std.testing.expectEqualStrings("bar", v_foo);
    const v_mix = try fs.getXattr(alloc, "/ea_test.txt", "user.MIXEDKEY");
    defer alloc.free(v_mix);
    try std.testing.expectEqualStrings("12345", v_mix);

    // GetEa with undersized buffer returns STATUS_BUFFER_OVERFLOW.
    var tiny_ea: [8]u8 = undefined;
    var ea_xfer: u32 = 0;
    try std.testing.expectEqual(abi.status_buffer_overflow, cbGetEa(&th.fsp_fs, ea_fc.asCtx(), &tiny_ea, tiny_ea.len, &ea_xfer));

    // GetEa with sufficient buffer returns both EAs.
    var big_ea: [256]u8 = undefined;
    try std.testing.expectEqual(abi.status_success, cbGetEa(&th.fsp_fs, ea_fc.asCtx(), &big_ea, big_ea.len, &ea_xfer));
    const got_eas = try abi.parseEaBuffer(alloc, big_ea[0..ea_xfer]);
    defer alloc.free(got_eas);
    try std.testing.expectEqual(@as(usize, 2), got_eas.len);

    // Set lower-case xattr directly on Btrfs, then update via SetEa case-insensitively and delete FOO via empty value.
    try fs.setXattr("/ea_test.txt", "user.lower_key", "orig");
    const upd_ea = try buildEaChain(alloc, &.{
        .{ .name = "LOWER_KEY", .value = "updated" },
        .{ .name = "foo", .value = "" }, // delete user.FOO
        .{ .name = "dosattrib", .value = "ignored" }, // must not overwrite user.DOSATTRIB
    });
    defer alloc.free(upd_ea);
    var fi_after: abi.FileInfo = .{};
    try std.testing.expectEqual(abi.status_success, cbSetEa(&th.fsp_fs, ea_fc.asCtx(), upd_ea.ptr, @intCast(upd_ea.len), &fi_after));
    // Remaining EAs: MIXEDKEY (5+8+5=18) + lower_key (5+9+7=21) = 39
    try std.testing.expectEqual(@as(u32, 39), fi_after.ea_size);
    try std.testing.expectError(btrfs.FsError.NotFound, fs.getXattr(alloc, "/ea_test.txt", "user.FOO"));
    const v_low = try fs.getXattr(alloc, "/ea_test.txt", "user.lower_key");
    defer alloc.free(v_low);
    try std.testing.expectEqualStrings("updated", v_low);

    // 4. user.DOSATTRIB persistence (hex write + POSIX write-bit sync + hidden from GetEa/ea_size) & Samba NDR v3/v4 read.
    const want_dos = abi.file_attribute_hidden | abi.file_attribute_system | abi.file_attribute_archive | abi.file_attribute_readonly;
    try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, ea_fc.asCtx(), want_dos, 0, 0, 0, 0, &fi_after));
    try std.testing.expectEqual(want_dos, fi_after.file_attributes);
    try std.testing.expectEqual(@as(u32, 39), fi_after.ea_size); // user.DOSATTRIB excluded from ea_size!

    const dos_raw = try fs.getXattr(alloc, "/ea_test.txt", "user.DOSATTRIB");
    defer alloc.free(dos_raw);
    try std.testing.expectEqualStrings("0x27", dos_raw);
    var st_ro = try fs.stat(alloc, "/ea_test.txt");
    defer st_ro.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 0), st_ro.mode & 0o222);

    // Clear attributes via FILE_ATTRIBUTE_NORMAL -> clears DOS flags & restores POSIX write bit!
    try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, ea_fc.asCtx(), abi.file_attribute_normal, 0, 0, 0, 0, &fi_after));
    try std.testing.expectEqual(abi.file_attribute_normal, fi_after.file_attributes);
    var st_rw = try fs.stat(alloc, "/ea_test.txt");
    defer st_rw.deinit(alloc);
    try std.testing.expect((st_rw.mode & 0o200) != 0);

    // Samba NDR v3 & v4 binary user.DOSATTRIB compatibility!
    var ndr_v3: [48]u8 = @splat(0);
    std.mem.writeInt(u16, ndr_v3[0..2], 3, .little);
    std.mem.writeInt(u16, ndr_v3[2..4], 3, .little);
    std.mem.writeInt(u32, ndr_v3[4..8], 1, .little); // XATTR_DOSINFO_ATTRIB
    std.mem.writeInt(u32, ndr_v3[8..12], abi.file_attribute_hidden | abi.file_attribute_system, .little);
    try fs.writeFile("/ndr_v3.bin", "v3", 0o644);
    try fs.setXattr("/ndr_v3.bin", "user.DOSATTRIB", &ndr_v3);
    const ndr3_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ndr_v3.bin");
    var ndr3_fc: abi.FullContext = .{};
    var ndr3_ofi: abi.OpenFileInfo = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ndr3_w, 0, 0, ndr3_fc.asOutPtr(), &ndr3_ofi));
    defer cbClose(&th.fsp_fs, ndr3_fc.asCtx());
    try std.testing.expectEqual(abi.file_attribute_hidden | abi.file_attribute_system, ndr3_ofi.file_info.file_attributes);
    try std.testing.expectEqual(@as(u32, 0), ndr3_ofi.file_info.ea_size);

    var ndr_v4: [56]u8 = @splat(0);
    std.mem.writeInt(u16, ndr_v4[0..2], 4, .little);
    std.mem.writeInt(u16, ndr_v4[2..4], 4, .little);
    std.mem.writeInt(u32, ndr_v4[4..8], 1, .little);
    std.mem.writeInt(u32, ndr_v4[8..12], abi.file_attribute_hidden | abi.file_attribute_archive, .little);
    try std.testing.expectEqual(@as(?u32, abi.file_attribute_hidden | abi.file_attribute_archive), btrfs.parseDosAttrib(&ndr_v4));

    // 5. -hide-dot-files toggle: off by default, overlays FILE_ATTRIBUTE_HIDDEN when enabled!
    try fs.writeFile("/.dotfile", "secret", 0o644);
    const dot_w = std.unicode.utf8ToUtf16LeStringLiteral("\\.dotfile");
    var dot_attrs: u32 = 0;
    try std.testing.expectEqual(abi.status_success, cbGetSecurityByName(&th.fsp_fs, dot_w, &dot_attrs, null, null));
    try std.testing.expectEqual(@as(u32, 0), dot_attrs & abi.file_attribute_hidden);

    th.host.hide_dot_files = true;
    try std.testing.expectEqual(abi.status_success, cbGetSecurityByName(&th.fsp_fs, dot_w, &dot_attrs, null, null));
    try std.testing.expect((dot_attrs & abi.file_attribute_hidden) != 0);
}

test "Phase 9: WinFsp 2.2 full features (UNC, -subvol, symlinks, SetVolumeLabel, GetDirInfoByName, POSIX SetDelete/Rename/orphan, CreateEx/OverwriteEx, -case-sensitive, -streams, -acl, Clone ACL)" {
    const alloc = std.testing.allocator;

    // 1. UNC prefix normalization & strict >191 UTF-16 length rejection.
    {
        const unc1 = try abi.normalizeUncPrefix(alloc, "\\btrfs\\p9test\\");
        defer alloc.free(unc1);
        try std.testing.expectEqualStrings("\\btrfs\\p9test", unc1);
        const unc2 = try abi.normalizeUncPrefix(alloc, "//btrfs/share");
        defer alloc.free(unc2);
        try std.testing.expectEqualStrings("\\btrfs\\share", unc2);
        try std.testing.expectError(error.InvalidUncPrefix, abi.normalizeUncPrefix(alloc, "\\onlyone"));
        var long_share: [210]u8 = undefined;
        @memcpy(long_share[0..7], "\\btrfs\\");
        @memset(long_share[7..], 'a');
        try std.testing.expectError(error.UncPrefixTooLong, abi.normalizeUncPrefix(alloc, &long_share));
    }

    // 2. Reparse data encode/decode: SubstituteName is authoritative over PrintName!
    {
        const enc = try abi.encodeSymlinkReparseData(alloc, "dir/target_file.txt");
        defer alloc.free(enc);
        const dec = try abi.decodeSymlinkReparseData(alloc, enc);
        defer alloc.free(dec);
        try std.testing.expectEqualStrings("dir/target_file.txt", dec);

        // Craft buffer where SubstituteName="real\\path" and PrintName="display\\path" -> must pick SubstituteName!
        var custom: [20 + 18 + 24]u8 = @splat(0);
        std.mem.writeInt(u32, custom[0..4], abi.io_reparse_tag_symlink, .little);
        std.mem.writeInt(u16, custom[4..6], @intCast(12 + 18 + 24), .little);
        std.mem.writeInt(u16, custom[8..10], 0, .little);
        std.mem.writeInt(u16, custom[10..12], 18, .little);
        std.mem.writeInt(u16, custom[12..14], 18, .little);
        std.mem.writeInt(u16, custom[14..16], 24, .little);
        std.mem.writeInt(u32, custom[16..20], abi.symlink_flag_relative, .little);
        const sub_u16 = std.unicode.utf8ToUtf16LeStringLiteral("real\\path");
        const prt_u16 = std.unicode.utf8ToUtf16LeStringLiteral("display\\path");
        for (sub_u16, 0..) |cu, i| std.mem.writeInt(u16, custom[20 + i * 2 ..][0..2], cu, .little);
        for (prt_u16, 0..) |cu, i| std.mem.writeInt(u16, custom[20 + 18 + i * 2 ..][0..2], cu, .little);
        const dec2 = try abi.decodeSymlinkReparseData(alloc, &custom);
        defer alloc.free(dec2);
        try std.testing.expectEqualStrings("real/path", dec2);
    }

    // 3. Format fresh 32 MiB in-memory Btrfs volume and test all callbacks end-to-end.
    const img_buf = try alloc.alloc(u8, 32 * 1024 * 1024);
    defer alloc.free(img_buf);
    @memset(img_buf, 0);
    var mem_dev = blockdev.MemoryDevice.init(img_buf, 512, false);
    _ = try btrfs.mkfs.format(alloc, &.{mem_dev.device()}, btrfs.mkfs.defaultMkfsOptions());

    const fs = try btrfs.FS.open(alloc, mem_dev.device());
    defer fs.close();

    // Seed target file, target dir, Linux-style symlinks, @work subvol + RO snapshot.
    try fs.writeFile("/target_file.txt", "sym-payload", 0o644);
    try fs.mkdir("/target_dir", 0o755);
    try fs.symlink("target_dir", "/linux_dir_link");
    _ = try fs.createSubvolume("/@work");
    try fs.writeFile("/@work/work.txt", "work-only", 0o644);
    _ = try fs.createSnapshot("/@work", "/@work_ro", true);

    var th = try makeTestHost(alloc, fs, mem_dev.device(), false, false);
    defer th.host.deinit();

    // 3a. SetVolumeLabel updates both VolumeInfo and on-disk superblock with matching generation!
    {
        const lbl_w = std.unicode.utf8ToUtf16LeStringLiteral("P9_LABEL");
        var vi: abi.VolumeInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbSetVolumeLabel(&th.fsp_fs, lbl_w, &vi));
        try std.testing.expectEqualStrings("P9_LABEL", fs.superblock().labelSlice());
        try std.testing.expectEqual(@as(u16, 16), vi.volume_label_length);
    }

    // 3b. Symlink reparse points: Linux dir symlink gets DIRECTORY|REPARSE_POINT; non-empty file conversion strictly rejected!
    {
        const ldl_w = std.unicode.utf8ToUtf16LeStringLiteral("\\linux_dir_link");
        var attrs: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbGetSecurityByName(&th.fsp_fs, ldl_w, &attrs, null, null));
        try std.testing.expect((attrs & abi.file_attribute_reparse_point) != 0);
        try std.testing.expect((attrs & abi.file_attribute_directory) != 0);

        var rbuf: [256]u8 = undefined;
        var rlen: usize = rbuf.len;
        var iosb: abi.IoStatusBlock = .{};
        try std.testing.expectEqual(abi.status_reparse, cbResolveReparsePoints(&th.fsp_fs, ldl_w, 0, 1, &iosb, &rbuf, &rlen));
        const decoded = try abi.decodeSymlinkReparseData(alloc, rbuf[0..rlen]);
        defer alloc.free(decoded);
        try std.testing.expectEqualStrings("target_dir", decoded);

        // Non-empty regular file MUST NOT be convertible into a symlink!
        const tf_w = std.unicode.utf8ToUtf16LeStringLiteral("\\target_file.txt");
        var tf_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, tf_w, 0, abi.generic_read | abi.generic_write, tf_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, tf_fc.asCtx());
        const bad_rep = try abi.encodeSymlinkReparseData(alloc, "target_dir");
        defer alloc.free(bad_rep);
        try std.testing.expectEqual(abi.status_access_denied, cbSetReparsePoint(&th.fsp_fs, tf_fc.asCtx(), tf_w, bad_rep.ptr, bad_rep.len));

        // Empty directory -> SetReparsePoint creates dir symlink with persisted DIRECTORY bit, DeleteReparsePoint restores it!
        const wdl_w = std.unicode.utf8ToUtf16LeStringLiteral("\\win_dir_link");
        var wdl_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, wdl_w, abi.file_directory_file, abi.generic_all, 0, null, 0, wdl_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, wdl_fc.asCtx());
        try std.testing.expectEqual(abi.status_success, cbSetReparsePoint(&th.fsp_fs, wdl_fc.asCtx(), wdl_w, bad_rep.ptr, bad_rep.len));
        var fi_sym: abi.FileInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbGetFileInfo(&th.fsp_fs, wdl_fc.asCtx(), &fi_sym));
        try std.testing.expect((fi_sym.file_attributes & abi.file_attribute_reparse_point) != 0);
        try std.testing.expect((fi_sym.file_attributes & abi.file_attribute_directory) != 0);
        try std.testing.expectEqual(abi.io_reparse_tag_symlink, fi_sym.reparse_tag);
        try std.testing.expectEqual(abi.status_success, cbDeleteReparsePoint(&th.fsp_fs, wdl_fc.asCtx(), wdl_w, bad_rep.ptr, bad_rep.len));
        try std.testing.expectEqual(abi.status_success, cbGetFileInfo(&th.fsp_fs, wdl_fc.asCtx(), &fi_sym));
        try std.testing.expectEqual(@as(u32, 0), fi_sym.file_attributes & abi.file_attribute_reparse_point);
    }

    // 3c. GetDirInfoByName O(1) lookup.
    {
        const root_w = std.unicode.utf8ToUtf16LeStringLiteral("\\");
        var root_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, root_w, abi.file_directory_file, 0, root_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, root_fc.asCtx());

        var dir_buf: [@sizeOf(abi.DirInfoHeader) + 256]u8 align(8) = undefined;
        const dh: *abi.DirInfoHeader = @ptrCast(&dir_buf[0]);
        const q_w = std.unicode.utf8ToUtf16LeStringLiteral("TARGET_FILE.TXT");
        try std.testing.expectEqual(abi.status_success, cbGetDirInfoByName(&th.fsp_fs, root_fc.asCtx(), q_w, dh));
        try std.testing.expectEqual(@as(u64, 11), dh.file_info.file_size);
    }

    // 3d. ZIG-WIN-SETDELETE: SetDelete TRUE is cancelable via SetDelete FALSE; actual unlink occurs on Cleanup(FspCleanupDelete)!
    //     When another handle stays open, Cleanup retains an orphan inode so the surviving handle keeps reading old data
    //     while POSIX recreate at the same path allocates a new inode; last Close purges the orphan!
    {
        const pu_w = std.unicode.utf8ToUtf16LeStringLiteral("\\posix_u.txt");
        try fs.writeFile("/posix_u.txt", "old-data", 0o644);
        var old_fc: abi.FullContext = .{};
        var del_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, pu_w, 0, abi.generic_read, old_fc.asOutPtr(), null));
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, pu_w, 0, abi.generic_read, del_fc.asOutPtr(), null));
        try std.testing.expectEqual(old_fc.user_context, del_fc.user_context);
        try std.testing.expect(old_fc.user_context2 != del_fc.user_context2);

        // SetDelete TRUE followed by SetDelete FALSE MUST cancel without removing the file!
        try std.testing.expectEqual(abi.status_success, cbSetDelete(&th.fsp_fs, del_fc.asCtx(), pu_w, 1));
        var still_there = try fs.stat(alloc, "/posix_u.txt");
        still_there.deinit(alloc);
        try std.testing.expectEqual(abi.status_success, cbSetDelete(&th.fsp_fs, del_fc.asCtx(), pu_w, 0));
        var still_after_cancel = try fs.stat(alloc, "/posix_u.txt");
        still_after_cancel.deinit(alloc);

        // Now mark delete TRUE and deliver WinFsp Cleanup(FspCleanupDelete) + Close on del_fc while old_fc stays open!
        try std.testing.expectEqual(abi.status_success, cbSetDelete(&th.fsp_fs, del_fc.asCtx(), pu_w, 1));
        cbCleanup(&th.fsp_fs, del_fc.asCtx(), pu_w, abi.fsp_cleanup_delete);
        cbClose(&th.fsp_fs, del_fc.asCtx());
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/posix_u.txt"));

        // Immediately recreate with brand-new content at same path while old_fc stays open!
        var new_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, pu_w, 0, abi.generic_all, abi.file_attribute_archive, null, 0, new_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, new_fc.asCtx());
        var nw: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, new_fc.asCtx(), "new-data".ptr, 0, 8, 0, 0, &nw, null));

        // Old handle STILL reads "old-data" and new handle reads "new-data"!
        var obuf: [16]u8 = undefined;
        var orlen: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, old_fc.asCtx(), &obuf, 0, obuf.len, &orlen));
        try std.testing.expectEqualStrings("old-data", obuf[0..orlen]);
        var nbuf: [16]u8 = undefined;
        var nrlen: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, new_fc.asCtx(), &nbuf, 0, nbuf.len, &nrlen));
        try std.testing.expectEqualStrings("new-data", nbuf[0..nrlen]);

        // Closing last handle (old_fc) purges orphan inode cleanly.
        cbClose(&th.fsp_fs, old_fc.asCtx());
    }

    // 3e. CreateEx bad EA leaves ZERO partial file; OverwriteEx bad EA does NOT truncate existing file,
    //     and valid OverwriteEx preserves user.DOSATTRIB & user.ads.*!
    {
        const bad_ea = [_]u8{ 0, 0, 0, 0, 0, 10, 0, 0 }; // truncated EA buffer
        const ghost_w = std.unicode.utf8ToUtf16LeStringLiteral("\\never_created.txt");
        var gfc: abi.FullContext = .{};
        try std.testing.expectEqual(
            abi.status_invalid_parameter,
            cbCreateEx(&th.fsp_fs, ghost_w, 0, abi.generic_all, 0, null, 0, &bad_ea, bad_ea.len, 0, gfc.asOutPtr(), null),
        );
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/never_created.txt"));

        try fs.writeFile("/ov_test.txt", "keep-me-intact", 0o644);
        try fs.setXattr("/ov_test.txt", "user.DOSATTRIB", "0x22");
        try fs.setXattr("/ov_test.txt", "user.ads.KeepStream", "ads-data");
        try fs.setXattr("/ov_test.txt", "user.OLDEA", "old");
        const ov_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ov_test.txt");
        var ov_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ov_w, 0, abi.generic_all, ov_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, ov_fc.asCtx());

        try std.testing.expectEqual(abi.status_invalid_parameter, cbOverwriteEx(&th.fsp_fs, ov_fc.asCtx(), 0, 0, 0, &bad_ea, bad_ea.len, null));
        const still = try fs.readFile(alloc, "/ov_test.txt");
        defer alloc.free(still);
        try std.testing.expectEqualStrings("keep-me-intact", still);

        const good_ea = try buildEaChain(alloc, &.{.{ .name = "NEWEA", .value = "yes" }});
        defer alloc.free(good_ea);
        try std.testing.expectEqual(abi.status_success, cbOverwriteEx(&th.fsp_fs, ov_fc.asCtx(), 0, 0, 0, good_ea.ptr, @intCast(good_ea.len), null));
        const kept_dos = try fs.getXattr(alloc, "/ov_test.txt", "user.DOSATTRIB");
        defer alloc.free(kept_dos);
        try std.testing.expectEqualStrings("0x22", kept_dos);
        const kept_ads = try fs.getXattr(alloc, "/ov_test.txt", "user.ads.KeepStream");
        defer alloc.free(kept_ads);
        try std.testing.expectEqualStrings("ads-data", kept_ads);
        try std.testing.expectError(btrfs.FsError.NotFound, fs.getXattr(alloc, "/ov_test.txt", "user.OLDEA"));
    }

    // 3f. Default-enabled streams (ADS) + -no-streams opt-out + hidden from GetEa/ea_size + -case-sensitive + -acl!
    {
        try std.testing.expect(th.host.enable_streams);
        try std.testing.expect((th.host.params.flags & abi.vol_flag_named_streams) != 0);
        th.host.case_sensitive = true;
        const cs1_w = std.unicode.utf8ToUtf16LeStringLiteral("\\CaseA.txt");
        const cs2_w = std.unicode.utf8ToUtf16LeStringLiteral("\\casea.txt");
        var c1: abi.FullContext = .{};
        var c2: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, cs1_w, 0, abi.generic_all, 0, null, 0, c1.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, c1.asCtx());
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, cs2_w, 0, abi.generic_all, 0, null, 0, c2.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, c2.asCtx());
        try std.testing.expect(c1.user_context != c2.user_context);

        const ads_w = std.unicode.utf8ToUtf16LeStringLiteral("\\CaseA.txt:Zone.Identifier:$DATA");
        // Verify opt-out (-no-streams / enable_streams = false) cleanly rejects ADS.
        th.host.enable_streams = false;
        var blocked_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_object_name_invalid, cbCreate(&th.fsp_fs, ads_w, 0, abi.generic_all, 0, null, 0, blocked_fc.asOutPtr(), null));
        th.host.enable_streams = true;

        var ads_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, ads_w, 0, abi.generic_all, 0, null, 0, ads_fc.asOutPtr(), null));
        // ADS stream has isolated UserContext (separate stream cache) while sharing InodeState with c1!
        try std.testing.expect(ads_fc.user_context != c1.user_context);
        try std.testing.expectEqual(th.host.nodeFromCtx(c1.asCtx()).?.inode, th.host.nodeFromCtx(ads_fc.asCtx()).?.inode);

        var aw: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, ads_fc.asCtx(), "ZoneId=3".ptr, 0, 8, 0, 0, &aw, null));
        var ar_buf: [16]u8 = undefined;
        var ar_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, ads_fc.asCtx(), &ar_buf, 0, ar_buf.len, &ar_n));
        try std.testing.expectEqualStrings("ZoneId=3", ar_buf[0..ar_n]);

        var sbuf: [512]u8 align(8) = undefined;
        var sxfer: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbGetStreamInfo(&th.fsp_fs, c1.asCtx(), &sbuf, sbuf.len, &sxfer));
        try std.testing.expect(sxfer > @sizeOf(abi.StreamInfoHeader));

        // Verify user.ads.* never leaks into GetEa!
        var eabuf: [256]u8 = undefined;
        var eaxfer: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbGetEa(&th.fsp_fs, c1.asCtx(), &eabuf, eabuf.len, &eaxfer));
        try std.testing.expectEqual(@as(u32, 0), eaxfer);

        // Delete ADS stream via SetDelete + Cleanup(FspCleanupDelete) without deleting main file.
        try std.testing.expectEqual(abi.status_success, cbSetDelete(&th.fsp_fs, ads_fc.asCtx(), ads_w, 1));
        cbCleanup(&th.fsp_fs, ads_fc.asCtx(), ads_w, abi.fsp_cleanup_delete);
        cbClose(&th.fsp_fs, ads_fc.asCtx());
        try std.testing.expectError(btrfs.FsError.NotFound, fs.getXattr(alloc, "/CaseA.txt", "user.ads.Zone.Identifier"));

        // ZIG-WIN-CLONE-AUTH: Even while c2 has a generic_all handle open, a SEPARATE read-only open of
        // the SAME file MUST be denied write clone, and a write-only source open MUST be denied read clone!
        var ro_dst: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, cs2_w, 0, abi.file_read_data, ro_dst.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, ro_dst.asCtx());
        var wo_src: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, cs1_w, 0, abi.file_write_data, wo_src.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, wo_src.asCtx());

        var dup_req: abi.DuplicateExtentsData = .{
            .file_handle = c1.user_context2,
            .source_file_offset = 0,
            .target_file_offset = 0,
            .byte_count = 4096,
        };
        var ctrl_n: u32 = 0;
        // Read-only target handle denied even though c2 (another open of same inode) has generic_all!
        try std.testing.expectEqual(
            abi.status_access_denied,
            cbControl(&th.fsp_fs, ro_dst.asCtx(), abi.ioctl_btrfs_duplicate_extents, &dup_req, @sizeOf(abi.DuplicateExtentsData), null, 0, &ctrl_n),
        );
        // Write-only source handle denied read access!
        dup_req.file_handle = wo_src.user_context2;
        try std.testing.expectEqual(
            abi.status_access_denied,
            cbControl(&th.fsp_fs, c2.asCtx(), abi.ioctl_btrfs_duplicate_extents, &dup_req, @sizeOf(abi.DuplicateExtentsData), null, 0, &ctrl_n),
        );
        // Zero granted_access handle denied!
        var zero_dst: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, cs2_w, 0, 0, zero_dst.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, zero_dst.asCtx());
        dup_req.file_handle = c1.user_context2;
        try std.testing.expectEqual(
            abi.status_access_denied,
            cbControl(&th.fsp_fs, zero_dst.asCtx(), abi.ioctl_btrfs_duplicate_extents, &dup_req, @sizeOf(abi.DuplicateExtentsData), null, 0, &ctrl_n),
        );

        // Opt-in -acl: default off never writes security.NTACL; opt-in on persists, rejects invalid SD, and FAILS CLOSED on corrupt persisted ACL!
        try std.testing.expectEqual(abi.status_success, cbSetSecurity(&th.fsp_fs, c1.asCtx(), 4, th.host.default_sd.ptr));
        try std.testing.expectError(btrfs.FsError.NotFound, fs.getXattr(alloc, "/CaseA.txt", abi.nt_acl_xattr_name));

        th.host.enable_acl = true;
        var invalid_sd = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF };
        try std.testing.expectEqual(abi.status_invalid_security_descr, cbSetSecurity(&th.fsp_fs, c1.asCtx(), 4, &invalid_sd));
        try std.testing.expectEqual(abi.status_success, cbSetSecurity(&th.fsp_fs, c1.asCtx(), 4, th.host.default_sd.ptr));
        const saved_acl = try fs.getXattr(alloc, "/CaseA.txt", abi.nt_acl_xattr_name);
        defer alloc.free(saved_acl);
        try std.testing.expect(saved_acl.len >= 20);

        // ZIG-WIN-ACL-READ: Corrupt persisted security.NTACL MUST fail closed (NEVER fall back to default Everyone Full Access)!
        try fs.setXattr("/CaseA.txt", abi.nt_acl_xattr_name, "TOO_SHORT");
        var sd_out: [256]u8 = undefined;
        var sd_sz: usize = sd_out.len;
        try std.testing.expectEqual(abi.status_invalid_security_descr, cbGetSecurity(&th.fsp_fs, c1.asCtx(), &sd_out, &sd_sz));
        try std.testing.expectEqual(abi.status_invalid_security_descr, cbSetSecurity(&th.fsp_fs, c1.asCtx(), 4, th.host.default_sd.ptr));
        // Also corrupt a >=20B SD with out-of-bounds DACL offset -> MUST fail closed!
        var bad_oobs_sd: [24]u8 = @splat(0);
        bad_oobs_sd[0] = 1;
        std.mem.writeInt(u16, bad_oobs_sd[2..4], 0x8004, .little); // SE_SELF_RELATIVE | SE_DACL_PRESENT
        std.mem.writeInt(u32, bad_oobs_sd[16..20], 9999, .little); // out-of-bounds dacl offset
        try fs.setXattr("/CaseA.txt", abi.nt_acl_xattr_name, &bad_oobs_sd);
        try std.testing.expectEqual(abi.status_invalid_security_descr, cbGetSecurity(&th.fsp_fs, c1.asCtx(), &sd_out, &sd_sz));
        th.host.enable_acl = false;
    }

    // 3g. Review regressions: ZIG-WIN-RENAME-VICTIM (hardlinked victim NOT orphaned!), ZIG-WIN-ADS-ORPHAN
    //     (ADS keeps inode alive when main unlinked), ZIG-WIN-REPARSE-CREATE, ZIG-WIN-EA-REQUIRED (FILE_NEED_EA),
    //     ZIG-WIN-NAME-IDENTITY (explicit bad callback name never touches sibling hardlink), ZIG-WIN-UNMOUNT-WRITEBACK!
    {
        @setEvalBranchQuota(10000);
        // (1) ZIG-WIN-RENAME-VICTIM: Victim has 2 hardlinks; overwrite-rename over link1 while open MUST NOT orphan or delete inode on Close!
        try fs.writeFile("/hl_v1.txt", "hardlink-survivor", 0o644);
        try fs.link("/hl_v1.txt", "/hl_v2.txt");
        try fs.writeFile("/hl_src.txt", "replacement", 0o644);

        const v1_w = std.unicode.utf8ToUtf16LeStringLiteral("\\hl_v1.txt");
        const src_w = std.unicode.utf8ToUtf16LeStringLiteral("\\hl_src.txt");
        var v1_fc: abi.FullContext = .{};
        var src_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, v1_w, 0, abi.generic_read, v1_fc.asOutPtr(), null));
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, src_w, 0, abi.generic_all, src_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, src_fc.asCtx());

        try std.testing.expectEqual(abi.status_success, cbRename(&th.fsp_fs, src_fc.asCtx(), src_w, v1_w, 1));
        // Closing v1_fc MUST NOT purge the inode because /hl_v2.txt still links to it!
        cbClose(&th.fsp_fs, v1_fc.asCtx());
        const survived = try fs.readFile(alloc, "/hl_v2.txt");
        defer alloc.free(survived);
        try std.testing.expectEqualStrings("hardlink-survivor", survived);

        // (2) ZIG-WIN-ADS-ORPHAN: Open ONLY an ADS stream on `/ads_life.txt`, then overwrite-rename over `/ads_life.txt` ->
        //     ADS handle MUST keep inode alive until ADS Close, then Close purges the orphan!
        th.host.enable_streams = true;
        try fs.writeFile("/ads_life.txt", "base-body", 0o644);
        try fs.setXattr("/ads_life.txt", "user.ads.S1", "stream-secret");
        const ads_life_s_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ads_life.txt:S1:$DATA");
        const ads_life_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ads_life.txt");
        var ads_only_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ads_life_s_w, 0, abi.generic_read, ads_only_fc.asOutPtr(), null));
        try fs.writeFile("/ads_repl.txt", "new-base", 0o644);
        const ads_repl_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ads_repl.txt");
        var repl_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ads_repl_w, 0, abi.generic_all, repl_fc.asOutPtr(), null));
        defer cbClose(&th.fsp_fs, repl_fc.asCtx());

        try std.testing.expectEqual(abi.status_success, cbRename(&th.fsp_fs, repl_fc.asCtx(), ads_repl_w, ads_life_w, 1));
        // ADS handle STILL reads "stream-secret" while open!
        var s_out: [32]u8 = undefined;
        var s_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, ads_only_fc.asCtx(), &s_out, 0, s_out.len, &s_n));
        try std.testing.expectEqualStrings("stream-secret", s_out[0..s_n]);
        cbClose(&th.fsp_fs, ads_only_fc.asCtx());

        // (3) ZIG-WIN-REPARSE-CREATE: CreateEx with ExtraBufferIsReparsePoint=1 creates atomic symlink,
        //     and unsupported reparse tag rejects cleanly leaving ZERO regular file!
        const sym_create_w = std.unicode.utf8ToUtf16LeStringLiteral("\\atomic_sym");
        const sym_buf = try abi.encodeSymlinkReparseData(alloc, "target_file.txt");
        defer alloc.free(sym_buf);
        var sym_fc: abi.FullContext = .{};
        var sym_ofi: abi.OpenFileInfo = .{};
        try std.testing.expectEqual(
            abi.status_success,
            cbCreateEx(&th.fsp_fs, sym_create_w, 0, abi.generic_all, 0, null, 0, sym_buf.ptr, @intCast(sym_buf.len), 1, sym_fc.asOutPtr(), &sym_ofi),
        );
        defer cbClose(&th.fsp_fs, sym_fc.asCtx());
        try std.testing.expect((sym_ofi.file_info.file_attributes & abi.file_attribute_reparse_point) != 0);
        try std.testing.expectEqual(abi.io_reparse_tag_symlink, sym_ofi.file_info.reparse_tag);

        var bad_tag_buf = [_]u8{ 0x03, 0x00, 0x00, 0xA0, 0, 0, 0, 0 }; // mount-point tag (unsupported)
        const bad_sym_w = std.unicode.utf8ToUtf16LeStringLiteral("\\bad_reparse_ghost");
        var bad_sym_fc: abi.FullContext = .{};
        try std.testing.expectEqual(
            abi.status_io_reparse_tag_invalid,
            cbCreateEx(&th.fsp_fs, bad_sym_w, 0, abi.generic_all, 0, null, 0, &bad_tag_buf, bad_tag_buf.len, 1, bad_sym_fc.asOutPtr(), null),
        );
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/bad_reparse_ghost"));

        // (4) ZIG-WIN-EA-REQUIRED: FILE_NEED_EA (flags=0x80) MUST be rejected on CreateEx, OverwriteEx, and SetEa!
        var need_ea_buf: [16]u8 = @splat(0);
        need_ea_buf[4] = abi.file_need_ea; // flags = FILE_NEED_EA
        need_ea_buf[5] = 3; // EaNameLength = 3 ("REQ")
        std.mem.writeInt(u16, need_ea_buf[6..8], 2, .little); // EaValueLength = 2
        @memcpy(need_ea_buf[8..11], "REQ");
        need_ea_buf[11] = 0;
        @memcpy(need_ea_buf[12..14], "ok");
        const ea_ghost_w = std.unicode.utf8ToUtf16LeStringLiteral("\\need_ea_ghost");
        var ea_gfc: abi.FullContext = .{};
        try std.testing.expectEqual(
            abi.status_eas_not_supported,
            cbCreateEx(&th.fsp_fs, ea_ghost_w, 0, abi.generic_all, 0, null, 0, &need_ea_buf, 14, 0, ea_gfc.asOutPtr(), null),
        );
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/need_ea_ghost"));
        try std.testing.expectEqual(
            abi.status_eas_not_supported,
            cbSetEa(&th.fsp_fs, repl_fc.asCtx(), &need_ea_buf, 14, null),
        );

        // (5) ZIG-WIN-NAME-IDENTITY: Explicit wrong callback path on Rename MUST fail and NEVER move sibling hardlink!
        const missing_w = std.unicode.utf8ToUtf16LeStringLiteral("\\does_not_exist_link");
        const dst_mv_w = std.unicode.utf8ToUtf16LeStringLiteral("\\should_not_move");
        try std.testing.expectEqual(
            abi.status_object_name_not_found,
            cbRename(&th.fsp_fs, repl_fc.asCtx(), missing_w, dst_mv_w, 0),
        );
        var repl_still = try fs.stat(alloc, "/ads_life.txt");
        repl_still.deinit(alloc);
    }

    // 4. -subvol mount root isolation + RO subvol auto-inheritance!
    {
        const sv_id = try fs.setMountSubvol("@work");
        try std.testing.expect(sv_id >= 256);
        const wdata = try fs.readFile(alloc, "/work.txt");
        defer alloc.free(wdata);
        try std.testing.expectEqualStrings("work-only", wdata);
        // `..` escape must remain clamped at @work root!
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/../../target_file.txt"));

        _ = try fs.setMountSubvol("/@work_ro");
        try std.testing.expect(fs.isReadOnly());
        try std.testing.expect(fs.isReadOnlyForced());
        try std.testing.expectError(btrfs.FsError.ReadOnlyFs, fs.writeFile("/denied.txt", "no", 0o644));
    }
}

test "ZIG-WIN-UNMOUNT-WRITEBACK: dispatcher self-stop still runs final flush and propagates sync failure" {
    const alloc = std.testing.allocator;
    const mkfs = btrfs.mkfs;

    const img = try alloc.alloc(u8, 48 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md = blockdev.MemoryDevice.init(img, 512, false);
    _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

    const FailSyncDev = struct {
        const Self = @This();
        inner: blockdev.Device,
        fail_sync: bool = false,
        fn device(self: *Self) blockdev.Device {
            return .{ .ptr = self, .vtable = &vt };
        }
        fn readAtImpl(p: *anyopaque, b: []u8, o: u64) blockdev.Error!usize {
            const s: *Self = @ptrCast(@alignCast(p));
            return s.inner.readAt(b, o);
        }
        fn writeAtImpl(p: *anyopaque, d: []const u8, o: u64) blockdev.Error!usize {
            const s: *Self = @ptrCast(@alignCast(p));
            return s.inner.writeAt(d, o);
        }
        fn discardImpl(p: *anyopaque, o: u64, l: u64) blockdev.Error!void {
            const s: *Self = @ptrCast(@alignCast(p));
            return s.inner.discard(o, l);
        }
        fn sizeImpl(p: *anyopaque) u64 {
            const s: *Self = @ptrCast(@alignCast(p));
            return s.inner.size();
        }
        fn sectorSizeImpl(p: *anyopaque) usize {
            const s: *Self = @ptrCast(@alignCast(p));
            return s.inner.sectorSize();
        }
        fn readOnlyImpl(p: *anyopaque) bool {
            const s: *Self = @ptrCast(@alignCast(p));
            return s.inner.readOnly();
        }
        fn syncImpl(p: *anyopaque) blockdev.Error!void {
            const s: *Self = @ptrCast(@alignCast(p));
            if (s.fail_sync) return blockdev.Error.IoFailed;
            return s.inner.sync();
        }
        fn closeImpl(_: *anyopaque) void {}
        const vt: blockdev.Device.VTable = .{
            .readAt = readAtImpl,
            .writeAt = writeAtImpl,
            .discard = discardImpl,
            .size = sizeImpl,
            .sectorSize = sectorSizeImpl,
            .readOnly = readOnlyImpl,
            .sync = syncImpl,
            .close = closeImpl,
        };
    };

    var fdev: FailSyncDev = .{ .inner = md.device() };
    const fs = try btrfs.FS.openWithOptions(alloc, fdev.device(), .{ .writeback = true });
    defer fs.close();

    var th = try makeTestHost(alloc, fs, fdev.device(), false, false);
    defer th.host.deinit();

    // Buffer dirty writeback data, inject sync failure, trigger cbDispatcherStopped (self-stop),
    // and verify host.stop() STILL runs final flush and surfaces the IoFailed error!
    try fs.writeFile("/dirty_unmount.txt", "must-not-silently-drop", 0o644);
    fdev.fail_sync = true;
    cbDispatcherStopped(&th.fsp_fs, 0);
    try std.testing.expect(th.host.isStopped());
    try std.testing.expectError(blockdev.Error.IoFailed, th.host.stop());
    // Subsequent stop() returns the exact latched failure.
    try std.testing.expectError(blockdev.Error.IoFailed, th.host.stop());
}

test "Cross-engine importOpenHandles preserves refCount across closes and orphan purge" {
    const alloc = std.testing.allocator;
    const mkfs = btrfs.mkfs;

    const img = try alloc.alloc(u8, 48 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md = blockdev.MemoryDevice.init(img, 512, false);
    _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

    const fs = try btrfs.FS.openWithOptions(alloc, md.device(), .{ .writeback = true, .async_writeback = false });
    defer fs.close();

    try fs.writeFile("/multi_ref.txt", "hello-refcount", 0o644);
    var st = try fs.stat(alloc, "/multi_ref.txt");
    defer st.deinit(alloc);
    // Unlink path into orphan inode (mimicking an open unlinked file transferred from Go/C# with refCount=2).
    _ = try fs.unlinkPathKeepOrphan("/multi_ref.txt", true);

    var th = try makeTestHost(alloc, fs, md.device(), false, false);
    defer th.host.deinit();

    const recs = [_]live_upgrade.OpenHandleState{.{
        .id = 77,
        .path = "/multi_ref.txt",
        .name = "multi_ref.txt",
        .subvolId = st.subvol_id,
        .ino = st.ino,
        .isOrphaned = true,
        .refCount = 2,
        .grantedAccess = abi.generic_all,
    }};
    try th.host.importOpenHandles(&recs, 100);
    try std.testing.expectEqual(@as(u32, 2), th.host.openCountForIno(st.subvol_id, st.ino));

    // Simulate Go/C# UserContext-only handle (user_context = 77, user_context2 = 0).
    var fc: abi.FullContext = .{ .user_context = 77, .user_context2 = 0 };
    try std.testing.expect(th.host.nodeFromCtx(&fc) != null);

    // 1st close: ref_count drops 2 -> 1; handle MUST stay alive, readable/writable, and orphan NOT purged yet!
    th.host.releaseFileNode(&fc);
    try std.testing.expectEqual(@as(u32, 1), th.host.openCountForIno(st.subvol_id, st.ino));
    try std.testing.expect(th.host.nodeFromCtx(&fc) != null);

    var rbuf: [32]u8 = undefined;
    var rlen: u32 = 0;
    try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, &fc, &rbuf, 0, rbuf.len, &rlen));
    try std.testing.expectEqualStrings("hello-refcount", rbuf[0..rlen]);

    var wlen: u32 = 0;
    const more = "-still-alive";
    try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, &fc, more.ptr, rlen, more.len, 0, 0, &wlen, null));
    try std.testing.expectEqual(@as(u32, more.len), wlen);

    // Exported refCount must reflect remaining ref_count == 1!
    const exp = try th.host.exportOpenHandlesAlloc(alloc);
    defer Host.freeExportedHandles(alloc, exp.handles);
    try std.testing.expectEqual(@as(usize, 1), exp.handles.len);
    try std.testing.expectEqual(@as(u32, 1), exp.handles[0].refCount);

    // 2nd close: ref_count hits 0 -> handle removed & orphan inode purged cleanly!
    th.host.releaseFileNode(&fc);
    try std.testing.expectEqual(@as(u32, 0), th.host.openCountForIno(st.subvol_id, st.ino));
    try std.testing.expect(th.host.nodeFromCtx(&fc) == null);
    try std.testing.expectError(btrfs.FsError.NotFound, fs.statByIno(st.subvol_id, st.ino, false));
}

test "Host maybeStartFlusherThread respects disabled flush_interval_ms == 0 and never overwrites live thread" {
    const alloc = std.testing.allocator;
    const mkfs = btrfs.mkfs;

    const img = try alloc.alloc(u8, 48 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md = blockdev.MemoryDevice.init(img, 512, false);
    _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

    const fs = try btrfs.FS.openWithOptions(alloc, md.device(), .{
        .writeback = true,
        .async_writeback = false,
        .flush_interval_ms = 0,
    });
    defer fs.close();

    var th = try makeTestHost(alloc, fs, md.device(), false, false);
    defer {
        th.host.stopping.store(true, .release);
        if (th.host.flusher_thread) |ft| {
            ft.join();
            th.host.flusher_thread = null;
        }
        th.host.deinit();
    }

    // 1. Disabled flusher (`flush_interval_ms == 0`, e.g. from `-flush-interval-ms -1` across takeover/rollback):
    //    releaseCustomOverlappedGate() and maybeStartFlusherThread() MUST NOT spawn a flusher thread!
    th.host.flush_interval_ms = 0;
    th.host.releaseCustomOverlappedGate();
    try std.testing.expect(th.host.flusher_thread == null);
    th.host.maybeStartFlusherThread();
    try std.testing.expect(th.host.flusher_thread == null);

    // 2. Positive interval spawns exactly one flusher thread; repeated calls MUST NOT overwrite the existing handle!
    th.host.flush_interval_ms = 500;
    th.host.maybeStartFlusherThread();
    try std.testing.expect(th.host.flusher_thread != null);
    const first_handle = th.host.flusher_thread.?.getHandle();
    th.host.maybeStartFlusherThread();
    th.host.releaseCustomOverlappedGate();
    try std.testing.expect(th.host.flusher_thread != null);
    try std.testing.expectEqual(first_handle, th.host.flusher_thread.?.getHandle());

    // 3. Stopping flusher via `flusher_stop` (handoff drain) MUST NOT set `isStopped()`;
    //    detaching the engine allows `stop()` to tear down cleanly without touching FS.
    th.host.flusher_stop.store(true, .release);
    if (th.host.flusher_thread) |ft| {
        ft.join();
        th.host.flusher_thread = null;
    }
    try std.testing.expect(!th.host.isStopped());
    th.host.detachEngineForHandoff();
    try th.host.stop();
}

test "Custom OVERLAPPED dispatcher OpGuard bypass & GetFileInfo/GetSecurity atomic metrics" {
    // 1. Verify shouldBypassOpGuard for Read, Write, handle-bound FlushBuffers, volume-level FlushBuffers,
    //    truncated FlushBuffers request, and metadata ops (Create/Rename).
    var req_bytes: [64]u8 = @splat(0);
    try std.testing.expect(shouldBypassOpGuard(abi.transact_kind_read, 32, &req_bytes));
    try std.testing.expect(shouldBypassOpGuard(abi.transact_kind_write, 32, &req_bytes));
    // Volume-level FlushBuffers (both user_context and user_context2 == 0) MUST keep OpGuardLock!
    try std.testing.expect(!shouldBypassOpGuard(abi.transact_kind_flush_buffers, 32, &req_bytes));
    // Truncated FlushBuffers buffer MUST conservatively keep OpGuardLock!
    std.mem.writeInt(u64, req_bytes[16..24], 0x1001, .little);
    try std.testing.expect(!shouldBypassOpGuard(abi.transact_kind_flush_buffers, 24, &req_bytes));
    // Handle-bound FlushBuffers (user_context != 0) bypasses OpGuardLock!
    try std.testing.expect(shouldBypassOpGuard(abi.transact_kind_flush_buffers, 32, &req_bytes));
    // Handle-bound FlushBuffers (only user_context2 != 0) also bypasses OpGuardLock!
    std.mem.writeInt(u64, req_bytes[16..24], 0, .little);
    std.mem.writeInt(u64, req_bytes[24..32], 0x2002, .little);
    try std.testing.expect(shouldBypassOpGuard(abi.transact_kind_flush_buffers, 32, &req_bytes));
    // Metadata operations (Create = 1, SetInformation = 10) MUST keep OpGuardLock!
    try std.testing.expect(!shouldBypassOpGuard(1, 32, &req_bytes));
    try std.testing.expect(!shouldBypassOpGuard(10, 32, &req_bytes));

    // 2. Verify cbGetFileInfo and cbGetSecurity increment zero-allocation atomic counters.
    const alloc = std.testing.allocator;
    const mkfs = btrfs.mkfs;
    const img = try alloc.alloc(u8, 48 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md = blockdev.MemoryDevice.init(img, 512, false);
    _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

    const fs = try btrfs.FS.openWithOptions(alloc, md.device(), .{ .writeback = true, .async_writeback = false });
    defer fs.close();
    try fs.writeFile("/m_test.txt", "metrics", 0o644);

    var th = try makeTestHost(alloc, fs, md.device(), false, false);
    defer th.host.deinit();

    const p_w = std.unicode.utf8ToUtf16LeStringLiteral("\\m_test.txt");
    var fc: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, p_w, 0, abi.generic_read, fc.asOutPtr(), null));
    defer cbClose(&th.fsp_fs, fc.asCtx());

    try std.testing.expectEqual(@as(u64, 0), th.host.metrics.get_file_info_calls.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), th.host.metrics.get_security_calls.load(.monotonic));

    var fi: abi.FileInfo = .{};
    try std.testing.expectEqual(abi.status_success, cbGetFileInfo(&th.fsp_fs, fc.asCtx(), &fi));
    try std.testing.expectEqual(@as(u64, 7), fi.file_size);
    try std.testing.expectEqual(@as(u64, 1), th.host.metrics.get_file_info_calls.load(.monotonic));

    var sd_buf: [256]u8 = undefined;
    var sd_sz: usize = sd_buf.len;
    try std.testing.expectEqual(abi.status_success, cbGetSecurity(&th.fsp_fs, fc.asCtx(), &sd_buf, &sd_sz));
    try std.testing.expectEqual(@as(u64, 1), th.host.metrics.get_security_calls.load(.monotonic));
}

test "WinBtrfs v1.10 IOCTL fail-closed security, live trigger, metrics, and control-pipe online maintenance" {
    const alloc = std.testing.allocator;
    const mkfs = btrfs.mkfs;

    const img = try alloc.alloc(u8, 96 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md_rw = blockdev.MemoryDevice.init(img, 512, false);
    var mk_opts = mkfs.defaultMkfsOptions();
    mk_opts.data_profile = btrfs.constants.block_group_dup;
    mk_opts.metadata_profile = btrfs.constants.block_group_dup;
    _ = try mkfs.format(alloc, &.{md_rw.device()}, mk_opts);

    {
        const fs_seed = try btrfs.FS.openWithOptions(alloc, md_rw.device(), .{});
        defer fs_seed.close();
        var payload: [64 * 1024]u8 = undefined;
        for (&payload, 0..) |*b, idx| b.* = @intCast((idx * 17 + 5) & 0xFF);
        for (0..6) |i| {
            var pbuf: [32]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "/seed_{d}.bin", .{i}) catch unreachable;
            try fs_seed.writeFile(p, &payload, 0o644);
        }
        try fs_seed.flush(true);
    }

    var bal_in: [abi.sizeof_btrfs_start_balance]u8 = @splat(0);
    std.mem.writeInt(u64, bal_in[0..8], abi.btrfs_balance_opts_enabled | abi.btrfs_balance_opts_usage, .little);
    bal_in[77] = 100;
    var transferred: u32 = 0;

    // 1. Read-only mount rejects all write/repair maintenance IOCTLs with STATUS_MEDIA_WRITE_PROTECTED.
    {
        var md_ro = blockdev.MemoryDevice.init(img, 512, true);
        const fs_ro = try btrfs.FS.openWithOptions(alloc, md_ro.device(), .{ .read_only = true });
        defer fs_ro.close();
        var th_ro = try makeTestHost(alloc, fs_ro, md_ro.device(), false, false);
        defer th_ro.host.deinit();

        const f_w = std.unicode.utf8ToUtf16LeStringLiteral("\\seed_0.bin");
        var rw_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th_ro.fsp_fs, f_w, 0, abi.generic_all, rw_fc.asOutPtr(), null));
        defer cbClose(&th_ro.fsp_fs, rw_fc.asCtx());

        for ([_]u32{ abi.fsctl_btrfs_start_balance, abi.ioctl_btrfs_start_balance }) |code| {
            try std.testing.expectEqual(abi.status_media_write_protected, cbControl(&th_ro.fsp_fs, rw_fc.asCtx(), code, &bal_in, bal_in.len, null, 0, &transferred));
        }
        for ([_]u32{ abi.fsctl_btrfs_start_scrub, abi.ioctl_btrfs_start_scrub }) |code| {
            try std.testing.expectEqual(abi.status_media_write_protected, cbControl(&th_ro.fsp_fs, rw_fc.asCtx(), code, null, 0, null, 0, &transferred));
        }
        for ([_]u32{ abi.fsctl_file_level_trim, abi.ioctl_btrfs_discard }) |code| {
            try std.testing.expectEqual(abi.status_media_write_protected, cbControl(&th_ro.fsp_fs, rw_fc.asCtx(), code, null, 0, null, 0, &transferred));
        }

        // Read-only scrub flag IS allowed on RO mount.
        var ro_flag: [4]u8 = undefined;
        std.mem.writeInt(u32, &ro_flag, abi.btrfs_scrub_flag_readonly, .little);
        try std.testing.expectEqual(abi.status_success, cbControl(&th_ro.fsp_fs, rw_fc.asCtx(), abi.ioctl_btrfs_start_scrub, &ro_flag, 4, null, 0, &transferred));
        const mgr_ro = try fs_ro.maintenance();
        while (mgr_ro.isRunning()) Sleep(10);
        try std.testing.expectEqual(btrfs.maintenance.StoredStatus.State.completed, mgr_ro.statusSnapshot("scrub").state);
    }

    // 2. RW mount with read-only handle rejects write/repair IOCTLs with STATUS_ACCESS_DENIED (WFS-06);
    //    RW handle succeeds for scrub, balance (DUP -> single via BTRFS_AVAIL_ALLOC_BIT_SINGLE), and FILE_LEVEL_TRIM!
    {
        const fs_rw = try btrfs.FS.openWithOptions(alloc, md_rw.device(), .{ .writeback = true, .async_writeback = false });
        defer fs_rw.close();

        // Pre-cancelled control methods return MaintenanceCancelled cleanly.
        var pre_cancel = std.atomic.Value(bool).init(true);
        try std.testing.expectError(btrfs.FsError.MaintenanceCancelled, btrfs.ops.scrubWithControl(fs_rw, false, &pre_cancel, null));
        try std.testing.expectError(btrfs.FsError.MaintenanceCancelled, btrfs.ops.balanceWithControl(fs_rw, .{ .data_profile = 0 }, &pre_cancel, null));
        try std.testing.expectError(btrfs.FsError.MaintenanceCancelled, btrfs.ops.discardWithControl(fs_rw, &pre_cancel, null));

        var th_rw = try makeTestHost(alloc, fs_rw, md_rw.device(), false, false);
        defer th_rw.host.deinit();

        const root_w = std.unicode.utf8ToUtf16LeStringLiteral("\\");
        const f_w = std.unicode.utf8ToUtf16LeStringLiteral("\\seed_0.bin");
        var ro_fc: abi.FullContext = .{};
        var rw_fc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_success, cbOpen(&th_rw.fsp_fs, root_w, 0, abi.file_read_data | abi.generic_read, ro_fc.asOutPtr(), null));
        defer cbClose(&th_rw.fsp_fs, ro_fc.asCtx());
        try std.testing.expectEqual(abi.status_success, cbOpen(&th_rw.fsp_fs, f_w, 0, abi.file_read_data | abi.file_write_data | abi.generic_write, rw_fc.asOutPtr(), null));
        defer cbClose(&th_rw.fsp_fs, rw_fc.asCtx());

        for ([_]u32{ abi.fsctl_btrfs_start_balance, abi.ioctl_btrfs_start_balance }) |code| {
            try std.testing.expectEqual(abi.status_access_denied, cbControl(&th_rw.fsp_fs, ro_fc.asCtx(), code, &bal_in, bal_in.len, null, 0, &transferred));
        }
        for ([_]u32{ abi.fsctl_btrfs_start_scrub, abi.ioctl_btrfs_start_scrub }) |code| {
            try std.testing.expectEqual(abi.status_access_denied, cbControl(&th_rw.fsp_fs, ro_fc.asCtx(), code, null, 0, null, 0, &transferred));
        }
        for ([_]u32{ abi.fsctl_file_level_trim, abi.ioctl_btrfs_discard }) |code| {
            try std.testing.expectEqual(abi.status_access_denied, cbControl(&th_rw.fsp_fs, ro_fc.asCtx(), code, null, 0, null, 0, &transferred));
        }

        const mgr = try fs_rw.maintenance();

        // Scrub via FSCTL_BTRFS_START_SCRUB -> FSCTL_BTRFS_QUERY_SCRUB
        try std.testing.expectEqual(abi.status_success, cbControl(&th_rw.fsp_fs, rw_fc.asCtx(), abi.fsctl_btrfs_start_scrub, null, 0, null, 0, &transferred));
        while (mgr.isRunning()) Sleep(10);
        try std.testing.expectEqual(btrfs.maintenance.StoredStatus.State.completed, mgr.statusSnapshot("scrub").state);

        var q_scrub: [abi.sizeof_btrfs_query_scrub]u8 = @splat(0);
        transferred = 0;
        try std.testing.expectEqual(abi.status_success, cbControl(&th_rw.fsp_fs, ro_fc.asCtx(), abi.fsctl_btrfs_query_scrub, null, 0, &q_scrub, q_scrub.len, &transferred));
        try std.testing.expectEqual(@as(u32, abi.sizeof_btrfs_query_scrub), transferred);
        try std.testing.expectEqual(abi.btrfs_scrub_stopped, std.mem.readInt(u32, q_scrub[0..4], .little));
        try std.testing.expect(std.mem.readInt(u64, q_scrub[40..48], .little) > 0);

        // Balance DATA DUP -> SINGLE via IOCTL_BTRFS_START_BALANCE -> FSCTL_BTRFS_QUERY_BALANCE
        var bal_conv: [abi.sizeof_btrfs_start_balance]u8 = @splat(0);
        std.mem.writeInt(u64, bal_conv[0..8], abi.btrfs_balance_opts_enabled | abi.btrfs_balance_opts_convert, .little);
        std.mem.writeInt(u64, bal_conv[80..88], abi.btrfs_avail_alloc_bit_single, .little);
        try std.testing.expectEqual(abi.status_success, cbControl(&th_rw.fsp_fs, rw_fc.asCtx(), abi.ioctl_btrfs_start_balance, &bal_conv, bal_conv.len, null, 0, &transferred));
        while (mgr.isRunning()) Sleep(10);
        const bal_st = mgr.statusSnapshot("balance");
        try std.testing.expectEqual(btrfs.maintenance.StoredStatus.State.completed, bal_st.state);
        try std.testing.expect(bal_st.balance.dataChunksRelocated > 0);

        var q_bal: [abi.sizeof_btrfs_query_balance]u8 = @splat(0);
        transferred = 0;
        try std.testing.expectEqual(abi.status_success, cbControl(&th_rw.fsp_fs, ro_fc.asCtx(), abi.fsctl_btrfs_query_balance, null, 0, &q_bal, q_bal.len, &transferred));
        try std.testing.expectEqual(@as(u32, abi.sizeof_btrfs_query_balance), transferred);
        try std.testing.expectEqual(abi.btrfs_avail_alloc_bit_single, std.mem.readInt(u64, q_bal[32 + 80 .. 32 + 88], .little));

        // FILE_LEVEL_TRIM / IOCTL_BTRFS_DISCARD
        var trim_in: [abi.sizeof_file_level_trim_header + abi.sizeof_file_level_trim_range]u8 = @splat(0);
        std.mem.writeInt(u32, trim_in[4..8], 1, .little);
        std.mem.writeInt(u64, trim_in[16..24], 65536, .little);
        var trim_out: [abi.sizeof_file_level_trim_output]u8 = @splat(0);
        transferred = 0;
        try std.testing.expectEqual(abi.status_success, cbControl(&th_rw.fsp_fs, rw_fc.asCtx(), abi.ioctl_btrfs_discard, &trim_in, trim_in.len, &trim_out, trim_out.len, &transferred));
        try std.testing.expectEqual(@as(u32, abi.sizeof_file_level_trim_output), transferred);
        try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, &trim_out, .little));

        // Verify control pipe RPC dispatch (MAINT_START, MAINT_STATUS, MAINT_CANCEL) over a real local NamedPipe!
        var pipe_buf: [64]u8 = undefined;
        const pipe_name = std.fmt.bufPrint(&pipe_buf, "btrfs-win-zig-maint-{d}", .{btrfs.metrics.monotonicNs()}) catch unreachable;
        const cancel_ev = try live_upgrade.createCancelEvent();
        defer live_upgrade.closeCancelEvent(cancel_ev);
        var srv_stop = std.atomic.Value(bool).init(false);

        const PipeSrv = struct {
            alloc: std.mem.Allocator,
            fs: *btrfs.FS,
            pipe: []const u8,
            stop: *std.atomic.Value(bool),
            ev: live_upgrade.CancelEvent,

            fn run(ctx: *@This()) void {
                while (!ctx.stop.load(.acquire)) {
                    const srv = live_upgrade.createPipeServer(ctx.alloc, ctx.pipe) catch {
                        Sleep(10);
                        continue;
                    };
                    defer live_upgrade.disconnectAndClosePipeCancelable(srv, ctx.ev, 200);
                    live_upgrade.waitForPipeClientCancelable(srv, ctx.ev, 0xFFFFFFFF) catch continue;
                    if (ctx.stop.load(.acquire)) break;
                    const frame = (live_upgrade.readFrameAllocCancelable(ctx.alloc, srv, ctx.ev, 5000) catch continue) orelse continue;
                    defer ctx.alloc.free(frame);
                    const tp = std.mem.indexOfScalar(u8, frame[0..@min(frame.len, 32)], '\t');
                    const cmd = if (tp) |p| frame[0..p] else frame;
                    const arg = if (tp) |p| frame[p + 1 ..] else "";
                    if (live_upgrade.handleMaintenanceControlCommandAlloc(ctx.alloc, ctx.fs, cmd, arg) catch null) |reply| {
                        defer ctx.alloc.free(reply);
                        live_upgrade.writeFrameCancelable(srv, reply, ctx.ev, 5000) catch {};
                    }
                }
            }
        };
        var pctx: PipeSrv = .{ .alloc = alloc, .fs = fs_rw, .pipe = pipe_name, .stop = &srv_stop, .ev = cancel_ev };
        const pth = try std.Thread.spawn(.{}, PipeSrv.run, .{&pctx});
        defer {
            srv_stop.store(true, .release);
            live_upgrade.signalCancelEvent(cancel_ev);
            pth.join();
        }

        // Concurrent writer thread during pipe-driven online balance/scrub/discard!
        var w_stop = std.atomic.Value(bool).init(false);
        var w_failed = std.atomic.Value(bool).init(false);
        const WriterCtx = struct {
            fs: *btrfs.FS,
            stop: *std.atomic.Value(bool),
            failed: *std.atomic.Value(bool),
            fn run(ctx: *@This()) void {
                var wbuf: [16 * 1024]u8 = @splat(0x5A);
                var i: usize = 0;
                while (!ctx.stop.load(.acquire)) : (i += 1) {
                    var np: [32]u8 = undefined;
                    const p = std.fmt.bufPrint(&np, "/live_{d}.bin", .{i % 8}) catch unreachable;
                    ctx.fs.writeFile(p, &wbuf, 0o644) catch {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    Sleep(5);
                }
            }
        };
        var wctx: WriterCtx = .{ .fs = fs_rw, .stop = &w_stop, .failed = &w_failed };
        const wth = try std.Thread.spawn(.{}, WriterCtx.run, .{&wctx});
        defer {
            w_stop.store(true, .release);
            wth.join();
        }

        var r1 = try live_upgrade.runMaintenanceViaPipe(alloc, pipe_name, .{ .type = "scrub", .repair = true }, 30_000);
        defer r1.deinit(alloc);
        try std.testing.expect(r1 == .ok);
        try std.testing.expectEqualStrings("completed", r1.ok.value.state);

        var r2 = try live_upgrade.runMaintenanceViaPipe(alloc, pipe_name, .{ .type = "balance", .dconvert = "dup" }, 30_000);
        defer r2.deinit(alloc);
        try std.testing.expect(r2 == .ok);
        try std.testing.expectEqualStrings("completed", r2.ok.value.state);

        var r3 = try live_upgrade.runMaintenanceViaPipe(alloc, pipe_name, .{ .type = "discard" }, 30_000);
        defer r3.deinit(alloc);
        try std.testing.expect(r3 == .ok);
        try std.testing.expectEqualStrings("completed", r3.ok.value.state);

        var r_cancel = try live_upgrade.sendMaintenanceCancel(alloc, pipe_name, "balance", 5000);
        defer r_cancel.deinit(alloc);
        try std.testing.expect(r_cancel == .err);
        try std.testing.expectEqualStrings("NOT_RUNNING", r_cancel.err.code);

        w_stop.store(true, .release);
        try std.testing.expect(!w_failed.load(.acquire));

        try std.testing.expect(fs_rw.metrics.maint_scrub_runs.load(.monotonic) >= 2);
        try std.testing.expect(fs_rw.metrics.maint_balance_runs.load(.monotonic) >= 2);
        try std.testing.expect(fs_rw.metrics.maint_discard_runs.load(.monotonic) >= 2);
        try std.testing.expect(fs_rw.metrics.maint_ioctl_denied.load(.monotonic) >= 6);

        try fs_rw.flush(true);
        var chk = try btrfs.check.checkVolume(alloc, &.{md_rw.device()}, .{ .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.remaining);
    }
}

test "WinBtrfs ADS layout (-ads-layout winbtrfs): reserved key protection, user.EA isolation, and live-upgrade config" {
    const alloc = std.testing.allocator;
    const mkfs = btrfs.mkfs;
    const img = try alloc.alloc(u8, 48 * 1024 * 1024);
    defer alloc.free(img);
    @memset(img, 0);
    var md = blockdev.MemoryDevice.init(img, 512, false);
    _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

    const fs = try btrfs.FS.openWithOptions(alloc, md.device(), .{ .ads_layout = .winbtrfs });
    defer fs.close();

    try fs.writeFile("/f.txt", "body", 0o644);
    try fs.setXattr("/f.txt", "user.DOSATTRIB", "0x22");
    try fs.setXattr("/f.txt", "user.reparse", "rp");
    try fs.setXattr("/f.txt", "user.casesensitive", "1");
    try fs.setXattr("/f.txt", "user.ads.Legacy", "old");

    var th = try makeTestHost(alloc, fs, md.device(), false, false);
    defer th.host.deinit();
    th.host.enable_streams = true;
    th.host.ads_layout = .winbtrfs;

    // 1. Opening or creating any WinBtrfs reserved key or user.ads.* as ADS MUST fail with StatusObjectNameInvalid.
    const bad_streams = [_][]const u8{
        "\\f.txt:DOSATTRIB:$DATA",
        "\\f.txt:dosattrib",
        "\\f.txt:EA",
        "\\f.txt:reparse",
        "\\f.txt:casesensitive",
        "\\f.txt:ads.Legacy",
    };
    for (bad_streams) |bs| {
        const bw = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, bs);
        defer alloc.free(bw);
        var bfc: abi.FullContext = .{};
        try std.testing.expectEqual(abi.status_object_name_invalid, cbCreateEx(&th.fsp_fs, bw.ptr, 0, abi.generic_all, 0, null, 0, null, 0, 0, bfc.asOutPtr(), null));
        try std.testing.expectEqual(abi.status_object_name_invalid, cbOpen(&th.fsp_fs, bw.ptr, 0, abi.generic_read, bfc.asOutPtr(), null));
    }

    // 2. Create and write ADS :Zone.Identifier -> persisted directly as user.Zone.Identifier!
    const z_create = std.unicode.utf8ToUtf16LeStringLiteral("\\f.txt:Zone.Identifier:$DATA");
    var z_fc: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbCreateEx(&th.fsp_fs, z_create, 0, abi.generic_all, 0, null, 0, null, 0, 0, z_fc.asOutPtr(), null));
    defer cbClose(&th.fsp_fs, z_fc.asCtx());

    const z_payload = "[ZoneTransfer]\r\nZoneId=3\r\n";
    var wlen: u32 = 0;
    try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, z_fc.asCtx(), z_payload.ptr, 0, z_payload.len, 0, 0, &wlen, null));
    try std.testing.expectEqual(@as(u32, z_payload.len), wlen);

    const z_disk = try fs.getXattr(alloc, "/f.txt", "user.Zone.Identifier");
    defer alloc.free(z_disk);
    try std.testing.expectEqualStrings(z_payload, z_disk);
    try std.testing.expectError(btrfs.FsError.NotFound, fs.getXattr(alloc, "/f.txt", "user.ads.Zone.Identifier"));

    // 3. Set NT EA -> stored inside user.EA (NOT user.AUTHOR!), never leaking into GetStreamInfo!
    const f_w = std.unicode.utf8ToUtf16LeStringLiteral("\\f.txt");
    var f_fc: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, f_w, 0, abi.generic_all, f_fc.asOutPtr(), null));
    defer cbClose(&th.fsp_fs, f_fc.asCtx());

    const ea_in = try buildEaChain(alloc, &.{.{ .name = "Author", .value = "bob" }});
    defer alloc.free(ea_in);
    var fi_ea: abi.FileInfo = .{};
    try std.testing.expectEqual(abi.status_success, cbSetEa(&th.fsp_fs, f_fc.asCtx(), ea_in.ptr, @intCast(ea_in.len), &fi_ea));
    try std.testing.expectEqual(@as(u32, 5 + 6 + 3), fi_ea.ea_size);

    const raw_ea_disk = try fs.getXattr(alloc, "/f.txt", "user.EA");
    defer alloc.free(raw_ea_disk);
    try std.testing.expect(raw_ea_disk.len > 0);
    try std.testing.expectError(btrfs.FsError.NotFound, fs.getXattr(alloc, "/f.txt", "user.AUTHOR"));

    var ea_out: [256]u8 = undefined;
    var ea_xfer: u32 = 0;
    try std.testing.expectEqual(abi.status_success, cbGetEa(&th.fsp_fs, f_fc.asCtx(), &ea_out, ea_out.len, &ea_xfer));
    const got_eas = try abi.parseEaBuffer(alloc, ea_out[0..ea_xfer]);
    defer alloc.free(got_eas);
    try std.testing.expectEqual(@as(usize, 1), got_eas.len);
    try std.testing.expectEqualStrings("AUTHOR", got_eas[0].name);
    try std.testing.expectEqualStrings("bob", got_eas[0].value);

    // 4. GetStreamInfo enumerates ONLY "" + "Zone.Identifier" (zero reserved/EA/legacy leak!).
    var sbuf: [4096]u8 = undefined;
    var sxfer: u32 = 0;
    try std.testing.expectEqual(abi.status_success, cbGetStreamInfo(&th.fsp_fs, f_fc.asCtx(), &sbuf, sbuf.len, &sxfer));
    var stream_count: usize = 0;
    var saw_zone = false;
    var off: usize = 0;
    while (off + @sizeOf(abi.StreamInfoHeader) <= sxfer) {
        const sz = std.mem.readInt(u16, sbuf[off..][0..2], .little);
        if (sz < @sizeOf(abi.StreamInfoHeader)) break;
        const name_bytes = sbuf[off + @sizeOf(abi.StreamInfoHeader) .. off + sz];
        if (name_bytes.len > 0) {
            const u16_ptr: [*]const u16 = @ptrCast(@alignCast(name_bytes.ptr));
            const sname = try std.unicode.wtf16LeToWtf8Alloc(alloc, u16_ptr[0 .. name_bytes.len / 2]);
            defer alloc.free(sname);
            try std.testing.expectEqualStrings("Zone.Identifier", sname);
            saw_zone = true;
        }
        stream_count += 1;
        off = (off + sz + 7) & ~@as(usize, 7);
    }
    try std.testing.expectEqual(@as(usize, 2), stream_count);
    try std.testing.expect(saw_zone);

    // 5. ExportOpenHandles produces user.Zone.Identifier as streamXattrKey!
    const exp = try th.host.exportOpenHandlesAlloc(alloc);
    defer Host.freeExportedHandles(alloc, exp.handles);
    var saw_stream_key = false;
    for (exp.handles) |eh| {
        if (eh.streamXattrKey) |sk| {
            try std.testing.expectEqualStrings("user.Zone.Identifier", sk);
            saw_stream_key = true;
        }
    }
    try std.testing.expect(saw_stream_key);
}

test "WinFsp bidirectional SID<->UID/GID mapping, ACL precedence, and per-directory case sensitivity" {
    const alloc = std.testing.allocator;
    const buf = try alloc.alloc(u8, 128 * 1024 * 1024);
    defer alloc.free(buf);
    @memset(buf, 0);
    var mem_dev = blockdev.MemoryDevice.init(buf, 4096, false);
    const dev = mem_dev.device();
    const mk_opts: btrfs.MkfsOptions = .{ .label = "zig-uid-cs" };
    _ = try btrfs.mkfs.format(alloc, &[_]blockdev.Device{dev}, mk_opts);

    var fs = try btrfs.FS.openWithOptions(alloc, dev, .{ .read_only = false });
    defer fs.close();

    const map_json =
        \\{
        \\  "version": 1,
        \\  "default_uid": 5000,
        \\  "default_gid": 5001,
        \\  "users": [{ "sid": "S-1-5-21-1-2-3-1001", "uid": 1000, "gid": 1000 }],
        \\  "groups": [{ "sid": "S-1-5-21-1-2-3-513", "gid": 1000 }]
        \\}
    ;
    var um = try uid_map_mod.UidMap.parseJsonAndBuild(alloc, map_json, null, null);
    defer {
        um.deinit();
        alloc.destroy(um);
    }

    var th = try makeTestHost(alloc, fs, dev, false, false);
    defer th.host.deinit();
    th.host.enable_acl = true;
    th.host.uid_map = um;

    // 1. Windows -> Linux on Create with mapped Owner/Group SID
    var alice_sid = try uid_map_mod.WindowsSid.parse(alloc, "S-1-5-21-1-2-3-1001");
    defer alice_sid.deinit(alloc);
    var grp_sid = try uid_map_mod.WindowsSid.parse(alloc, "S-1-5-21-1-2-3-513");
    defer grp_sid.deinit(alloc);
    const alice_sd = try uid_map_mod.synthesizeSelfRelativeSd(alloc, alice_sid.binary, grp_sid.binary);
    defer alloc.free(alice_sd);

    const alice_w = std.unicode.utf8ToUtf16LeStringLiteral("\\alice.txt");
    var alice_fc: abi.FullContext = .{};
    try std.testing.expectEqual(
        abi.status_success,
        cbCreateEx(&th.fsp_fs, alice_w, 0, abi.generic_all, abi.file_attribute_archive, alice_sd.ptr, 0, null, 0, 0, alice_fc.asOutPtr(), null),
    );
    defer cbClose(&th.fsp_fs, alice_fc.asCtx());
    var st_alice = try fs.stat(alloc, "/alice.txt");
    defer st_alice.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 1000), st_alice.uid);
    try std.testing.expectEqual(@as(u32, 1000), st_alice.gid);

    // Fallback default_uid/default_gid when SD absent
    const fb_w = std.unicode.utf8ToUtf16LeStringLiteral("\\fallback.txt");
    var fb_fc: abi.FullContext = .{};
    try std.testing.expectEqual(
        abi.status_success,
        cbCreateEx(&th.fsp_fs, fb_w, 0, abi.generic_all, abi.file_attribute_archive, null, 0, null, 0, 0, fb_fc.asOutPtr(), null),
    );
    defer cbClose(&th.fsp_fs, fb_fc.asCtx());
    var st_fb = try fs.stat(alloc, "/fallback.txt");
    defer st_fb.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 5000), st_fb.uid);
    try std.testing.expectEqual(@as(u32, 5001), st_fb.gid);

    // 2. Linux -> Windows reverse SD synthesis when security.NTACL absent, plus fail-closed on corrupt NTACL
    _ = try fs.createFileReturningStatWithOwner("/linux_owned.txt", 0o644, 1000, 1000);
    const lo_w = std.unicode.utf8ToUtf16LeStringLiteral("\\linux_owned.txt");
    var sd_out: [512]u8 = undefined;
    var sd_sz: usize = sd_out.len;
    try std.testing.expectEqual(abi.status_success, cbGetSecurityByName(&th.fsp_fs, lo_w, null, &sd_out, &sd_sz));
    var lo_parties = try uid_map_mod.extractSdParties(alloc, sd_out[0..sd_sz]);
    defer lo_parties.deinit(alloc);
    try std.testing.expectEqualStrings("S-1-5-21-1-2-3-1001", lo_parties.owner.?.canonical);
    try std.testing.expectEqualStrings("S-1-5-21-1-2-3-513", lo_parties.group.?.canonical);

    var lo_st = try fs.stat(alloc, "/linux_owned.txt");
    defer lo_st.deinit(alloc);
    try fs.setXattrByIno(lo_st.subvol_id, lo_st.ino, abi.nt_acl_xattr_name, "corrupt-ntacl-payload");
    sd_sz = sd_out.len;
    try std.testing.expectEqual(abi.status_invalid_security_descr, cbGetSecurityByName(&th.fsp_fs, lo_w, null, &sd_out, &sd_sz));

    // 3. Per-directory case sensitivity via IOCTL, DirCaseCache, and EA/ADS hiding
    try fs.mkdir("/cs", 0o755);
    try fs.mkdir("/normal", 0o755);
    try fs.createFile("/normal/Hello.txt", 0o644);

    // Regular file -> STATUS_NOT_A_DIRECTORY
    var io_out: [4]u8 = undefined;
    var io_xfer: u32 = 0;
    try std.testing.expectEqual(abi.status_not_a_directory, cbControl(&th.fsp_fs, alice_fc.asCtx(), abi.ioctl_btrfs_get_case_sensitive, null, 0, &io_out, 4, &io_xfer));

    // Non-empty dir -> STATUS_DIRECTORY_NOT_EMPTY
    const norm_w = std.unicode.utf8ToUtf16LeStringLiteral("\\normal");
    var norm_fc: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, norm_w, abi.file_directory_file, abi.generic_all, norm_fc.asOutPtr(), null));
    defer cbClose(&th.fsp_fs, norm_fc.asCtx());
    var enable_flag: [4]u8 = undefined;
    std.mem.writeInt(u32, &enable_flag, abi.file_cs_flag_case_sensitive_dir, .little);
    try std.testing.expectEqual(abi.status_directory_not_empty, cbControl(&th.fsp_fs, norm_fc.asCtx(), abi.ioctl_btrfs_set_case_sensitive, &enable_flag, 4, null, 0, &io_xfer));

    // Empty /cs dir -> enable succeeds via IOCTL, persists user.casesensitive="1", hidden from EA & ADS
    const cs_w = std.unicode.utf8ToUtf16LeStringLiteral("\\cs");
    var cs_fc: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, cs_w, abi.file_directory_file, abi.generic_all, cs_fc.asOutPtr(), null));
    defer cbClose(&th.fsp_fs, cs_fc.asCtx());
    try std.testing.expectEqual(abi.status_success, cbControl(&th.fsp_fs, cs_fc.asCtx(), abi.ioctl_btrfs_set_case_sensitive, &enable_flag, 4, null, 0, &io_xfer));
    try std.testing.expectEqual(abi.status_success, cbControl(&th.fsp_fs, cs_fc.asCtx(), abi.ioctl_btrfs_get_case_sensitive, null, 0, &io_out, 4, &io_xfer));
    try std.testing.expectEqual(@as(u32, 4), io_xfer);
    try std.testing.expectEqual(abi.file_cs_flag_case_sensitive_dir, std.mem.readInt(u32, &io_out, .little));

    const cs_xattr = try fs.getXattr(alloc, "/cs", btrfs.ads.xattr_winbtrfs_case_sensitive);
    defer alloc.free(cs_xattr);
    try std.testing.expectEqualStrings("1", cs_xattr);
    var cs_st = try fs.stat(alloc, "/cs");
    defer cs_st.deinit(alloc);
    const cs_xmeta = fs.queryXattrMetaByIno(cs_st.subvol_id, cs_st.ino, false);
    try std.testing.expectEqual(@as(u32, 0), cs_xmeta.ea_size);

    // Sibling Alpha.txt & alpha.txt coexist in /cs; /normal stays case-insensitive
    const a_up_w = std.unicode.utf8ToUtf16LeStringLiteral("\\cs\\Alpha.txt");
    const a_lo_w = std.unicode.utf8ToUtf16LeStringLiteral("\\cs\\alpha.txt");
    const a_bad_w = std.unicode.utf8ToUtf16LeStringLiteral("\\cs\\ALPHA.TXT");
    const norm_ci_w = std.unicode.utf8ToUtf16LeStringLiteral("\\NORMAL\\hello.TXT");

    var fc_a: abi.FullContext = .{};
    var fc_b: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbCreateEx(&th.fsp_fs, a_up_w, 0, abi.generic_all, abi.file_attribute_archive, null, 0, null, 0, 0, fc_a.asOutPtr(), null));
    cbClose(&th.fsp_fs, fc_a.asCtx());
    try std.testing.expectEqual(abi.status_success, cbCreateEx(&th.fsp_fs, a_lo_w, 0, abi.generic_all, abi.file_attribute_archive, null, 0, null, 0, 0, fc_b.asOutPtr(), null));
    cbClose(&th.fsp_fs, fc_b.asCtx());

    var fc_norm_ci: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, norm_ci_w, 0, abi.generic_read, fc_norm_ci.asOutPtr(), null));
    cbClose(&th.fsp_fs, fc_norm_ci.asCtx());

    var fc_miss: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_object_name_not_found, cbOpen(&th.fsp_fs, a_bad_w, 0, abi.generic_read, fc_miss.asOutPtr(), null));

    // Disabling /cs while Alpha.txt and alpha.txt collide fails closed with STATUS_OBJECT_NAME_COLLISION!
    var disable_flag: [4]u8 = @splat(0);
    try std.testing.expectEqual(abi.status_object_name_collision, cbControl(&th.fsp_fs, cs_fc.asCtx(), abi.ioctl_btrfs_set_case_sensitive, &disable_flag, 4, null, 0, &io_xfer));

    // Remove collision -> disabling succeeds -> /cs/ALPHA.TXT now resolves to /cs/Alpha.txt!
    try fs.remove("/cs/alpha.txt");
    try std.testing.expectEqual(abi.status_success, cbControl(&th.fsp_fs, cs_fc.asCtx(), abi.ioctl_btrfs_set_case_sensitive, &disable_flag, 4, null, 0, &io_xfer));
    var fc_after: abi.FullContext = .{};
    try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, a_bad_w, 0, abi.generic_read, fc_after.asOutPtr(), null));
    cbClose(&th.fsp_fs, fc_after.asCtx());
}


