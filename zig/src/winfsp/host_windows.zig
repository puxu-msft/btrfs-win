const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const btrfs = @import("../btrfs/btrfs.zig");
const abi = @import("abi.zig");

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

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateEventW(lpAttr: ?*anyopaque, bManualReset: BOOL, bInitialState: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;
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

pub const MountOptions = struct {
    mount_point: []const u8 = "",
    volume_name: []const u8 = "",
    read_only: bool = false,
    writeback: bool = true,
    sync_mode: bool = false,
    discard: bool = false,
    compress: u8 = btrfs.constants.compress_none,
    flush_interval_ms: u64 = 1000,
    debug_log: bool = false,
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
    OutOfMemory,
};

const FnFsCreate = *const fn ([*:0]const u16, *const abi.VolumeParams, *const abi.FileSystemInterface, *?*abi.FileSystem) callconv(.winapi) abi.NTSTATUS;
const FnFsDelete = *const fn (*abi.FileSystem) callconv(.winapi) void;
const FnFsSetMountPoint = *const fn (*abi.FileSystem, ?[*:0]const u16) callconv(.winapi) abi.NTSTATUS;
const FnFsRemoveMountPoint = *const fn (*abi.FileSystem) callconv(.winapi) void;
const FnFsStartDispatcher = *const fn (*abi.FileSystem, u32) callconv(.winapi) abi.NTSTATUS;
const FnFsStopDispatcher = *const fn (*abi.FileSystem) callconv(.winapi) void;
const FnFsAddDirInfo = *const fn (?*const anyopaque, [*]u8, u32, *u32) callconv(.winapi) abi.BOOLEAN;
const FnFsMountPointF = *const fn (*abi.FileSystem) callconv(.winapi) ?[*:0]const u16;
const FnFsSetGuardStrategyF = *const fn (*abi.FileSystem, u32) callconv(.winapi) void;
const FnFsSetDebugLogF = *const fn (*abi.FileSystem, u32) callconv(.winapi) void;

const WinFspApi = struct {
    module: HMODULE,
    fs_create: FnFsCreate,
    fs_delete: FnFsDelete,
    fs_set_mount_point: FnFsSetMountPoint,
    fs_remove_mount_point: FnFsRemoveMountPoint,
    fs_start_dispatcher: FnFsStartDispatcher,
    fs_stop_dispatcher: FnFsStopDispatcher,
    fs_add_dir_info: FnFsAddDirInfo,
    fs_mount_point_f: ?FnFsMountPointF,
    fs_set_guard_strategy_f: ?FnFsSetGuardStrategyF,
    fs_set_debug_log_f: ?FnFsSetDebugLogF,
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
    return .{
        .module = mod,
        .fs_create = try getProc(FnFsCreate, mod, "FspFileSystemCreate"),
        .fs_delete = try getProc(FnFsDelete, mod, "FspFileSystemDelete"),
        .fs_set_mount_point = try getProc(FnFsSetMountPoint, mod, "FspFileSystemSetMountPoint"),
        .fs_remove_mount_point = try getProc(FnFsRemoveMountPoint, mod, "FspFileSystemRemoveMountPoint"),
        .fs_start_dispatcher = try getProc(FnFsStartDispatcher, mod, "FspFileSystemStartDispatcher"),
        .fs_stop_dispatcher = try getProc(FnFsStopDispatcher, mod, "FspFileSystemStopDispatcher"),
        .fs_add_dir_info = try getProc(FnFsAddDirInfo, mod, "FspFileSystemAddDirInfo"),
        .fs_mount_point_f = getProcOpt(FnFsMountPointF, mod, "FspFileSystemMountPointF"),
        .fs_set_guard_strategy_f = getProcOpt(FnFsSetGuardStrategyF, mod, "FspFileSystemSetOperationGuardStrategyF"),
        .fs_set_debug_log_f = getProcOpt(FnFsSetDebugLogF, mod, "FspFileSystemSetDebugLogF"),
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

/// Refcounted WinFsp FileNode uniquely identifying one open (subvol_id, ino).
/// Returning the exact same *FileNode pointer across concurrent or repeated opens lets
/// WinFsp FSD and Windows Cache Manager share FCB state, retain clean page cache across opens,
/// and accelerate I/O via CcReadAhead + FspFastIoRead/Write!
const FileNode = struct {
    lock: blockdev.RwLock = .{}, // only protects mutable `path` and `dir_snap`
    ref_count: u32 = 1, // protected by Host.handle_lock
    deleted: bool = false, // protected by Host.handle_lock
    path: []u8,
    subvol_id: u64,
    ino: u64,
    is_dir: bool,
    is_empty_subvol_stub: bool,
    is_hidden: std.atomic.Value(bool),
    dir_snap: ?DirSnapshot = null,

    fn baseNameHint(self: *const FileNode) []const u8 {
        return if (self.is_hidden.load(.monotonic)) ".h" else "f";
    }

    fn copyPath(self: *FileNode, allocator: std.mem.Allocator) ![]u8 {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return allocator.dupe(u8, self.path);
    }

    fn setPath(self: *FileNode, allocator: std.mem.Allocator, new_path: []const u8) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (std.mem.eql(u8, self.path, new_path)) return;
        if (allocator.dupe(u8, new_path)) |np| {
            allocator.free(self.path);
            self.path = np;
            self.is_hidden.store(isHiddenName(np), .monotonic);
            if (self.dir_snap) |*snap| {
                snap.deinit(allocator);
                self.dir_snap = null;
            }
        } else |_| {}
    }

    fn deinit(self: *FileNode, allocator: std.mem.Allocator) void {
        if (self.dir_snap) |*snap| snap.deinit(allocator);
        allocator.free(self.path);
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
    flush_interval_ms: u64,
    sector_size: u64,
    vol_label: []u8,
    mount_point_req: []u8,
    default_sd: []u8,

    fs_ptr: ?*abi.FileSystem = null,
    params: abi.VolumeParams = .{},
    iface: abi.FileSystemInterface = .{},

    // Registry of live *FileNode objects (shared by NodeKey{subvol_id, ino}); untouched on Read/Write/GetFileInfo!
    handle_lock: blockdev.RwLock = .{},
    handles: std.AutoHashMapUnmanaged(*FileNode, void) = .empty,
    nodes_by_ino: std.AutoHashMapUnmanaged(NodeKey, *FileNode) = .empty,

    flusher_thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    stopped_event: HANDLE,
    stopped: std.atomic.Value(bool) = .init(false),

    pub fn buildVolumeParams(sb: btrfs.ondisk.Superblock, read_only: bool, sync_mode: bool) abi.VolumeParams {
        // Standard WinFsp FileNode model (UmFileContextIsUserContext2 = 0) + AllowOpenInKernelMode +
        // PostDispositionWhenNecessaryOnly, without FlushAndPurgeOnCleanup so Windows Cache Manager
        // retains clean pages across opens and activates CcReadAhead + FspFastIoRead/Write!
        var flags: u32 = abi.vol_flag_case_preserved_names |
            abi.vol_flag_unicode_on_disk |
            abi.vol_flag_post_cleanup_when_modified_only |
            abi.vol_flag_post_disposition_when_necessary_only |
            abi.vol_flag_allow_open_in_kernel_mode |
            abi.vol_flag_device_control;
        if (read_only) flags |= abi.vol_flag_read_only_volume;

        // FileInfoTimeout = INFINITE (0xFFFFFFFF) enables full Windows Cache Manager (FO_CACHE_SUPPORTED)
        // because our Btrfs engine exclusively owns the backing image/device (just like NTFS & memfs).
        // In -sync mode, use 1000ms so writes bypass Cache Manager lazy writer and commit synchronously.
        // Keep VolumeInfoTimeout at 1000ms via V1 flags so free-space queries stay fresh.
        const file_info_timeout: u32 = if (!read_only and sync_mode) 1000 else INFINITE;
        var params: abi.VolumeParams = .{
            .version = @sizeOf(abi.VolumeParams), // V1 VolumeParams (504 bytes)
            .sector_size = @intCast(sb.sectorsize),
            .sectors_per_allocation_unit = 1,
            .max_component_length = 255,
            .volume_creation_time = abi.timespecToFileTime(btrfs.ondisk.Timespec.nowUtc()),
            .volume_serial_number = std.mem.readInt(u32, sb.fsid[0..4], .little),
            .file_info_timeout = file_info_timeout,
            .flags = flags,
            .flags_v1 = abi.vol_flag_v1_volume_info_timeout_valid,
            .volume_info_timeout = 1000,
        };
        _ = abi.copyUtf16Fixed(&params.file_system_name, "Btrfs");
        return params;
    }

    pub fn mount(allocator: std.mem.Allocator, fs: *btrfs.FS, dev: blockdev.Device, opts: MountOptions) !*Host {
        const api = try loadWinFspApi(allocator);
        const sd_bytes = try buildDefaultSD(allocator);
        errdefer allocator.free(sd_bytes);

        const sb = fs.superblock();
        const read_only = opts.read_only or dev.readOnly();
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

        const host = try allocator.create(Host);
        errdefer allocator.destroy(host);

        host.* = .{
            .allocator = allocator,
            .api = api,
            .fs = fs,
            .dev = dev,
            .read_only = read_only,
            .writeback = writeback,
            .sync_mode = sync_mode,
            .discard_on_unmount = opts.discard and !read_only,
            .flush_interval_ms = if (opts.flush_interval_ms == 0) 1000 else opts.flush_interval_ms,
            .sector_size = sb.sectorsize,
            .vol_label = vol_label,
            .mount_point_req = mp_req,
            .default_sd = sd_bytes,
            .params = buildVolumeParams(sb, read_only, sync_mode),
            .iface = .{
                .get_volume_info = cbGetVolumeInfo,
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
                .control = cbControl,
                .dispatcher_stopped = cbDispatcherStopped,
            },
            .stopped_event = ev,
        };

        var fs_ptr: ?*abi.FileSystem = null;
        const st_create = api.fs_create(abi.disk_device_name_w, &host.params, &host.iface, &fs_ptr);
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

        // Fine-grained guard strategy allows multi-threaded concurrent reads across WinFsp worker threads.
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

        const st_mp = api.fs_set_mount_point(fs_ptr.?, if (mp_w) |w| w.ptr else null);
        if (st_mp != abi.status_success) {
            return WinFspError.SetMountPointFailed;
        }

        const st_start = api.fs_start_dispatcher(fs_ptr.?, 0);
        if (st_start != abi.status_success) {
            api.fs_remove_mount_point(fs_ptr.?);
            return WinFspError.StartDispatcherFailed;
        }

        if (writeback) {
            host.flusher_thread = std.Thread.spawn(.{}, flusherLoop, .{host}) catch null;
        }

        return host;
    }

    fn flusherLoop(self: *Host) void {
        while (!self.stopping.load(.acquire)) {
            Sleep(50);
            if (self.stopping.load(.acquire)) break;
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
        return allocator.dupe(u8, self.mount_point_req);
    }

    pub fn wait(self: *Host) void {
        _ = WaitForSingleObject(self.stopped_event, INFINITE);
    }

    pub fn isStopped(self: *Host) bool {
        return self.stopped.load(.acquire);
    }

    /// Sends IRP_MJ_FLUSH_BUFFERS to the mounted volume/root while WinFsp dispatcher is still active,
    /// forcing Windows Cache Manager to drain all lazy-writer dirty pages through cbWrite + cbFlush
    /// before unmount tears down the dispatcher.
    fn flushVolumeCache(self: *Host) void {
        if (self.read_only) return;
        const mp = self.effectiveMountPoint(self.allocator) catch return;
        defer self.allocator.free(mp);
        if (mp.len == 0) return;

        const Target = struct { path: []u8, flags: DWORD };
        var targets: [2]?Target = .{ null, null };
        defer for (targets) |t_opt| {
            if (t_opt) |t| self.allocator.free(t.path);
        };

        if (mp.len >= 2 and mp[1] == ':') {
            targets[0] = .{
                .path = std.fmt.allocPrint(self.allocator, "\\\\.\\{s}", .{mp[0..2]}) catch return,
                .flags = FILE_ATTRIBUTE_NORMAL,
            };
            targets[1] = .{
                .path = std.fmt.allocPrint(self.allocator, "{s}\\", .{mp[0..2]}) catch return,
                .flags = FILE_FLAG_BACKUP_SEMANTICS,
            };
        } else {
            const trimmed = std.mem.trimEnd(u8, mp, "\\");
            targets[0] = .{
                .path = std.fmt.allocPrint(self.allocator, "{s}\\", .{trimmed}) catch return,
                .flags = FILE_FLAG_BACKUP_SEMANTICS,
            };
        }

        const share: DWORD = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
        for (targets) |t_opt| {
            const t = t_opt orelse continue;
            const wpath = std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, t.path) catch continue;
            defer self.allocator.free(wpath);
            const vh = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, share, null, OPEN_EXISTING, t.flags, null);
            if (vh == INVALID_HANDLE_VALUE) continue;
            const ok = FlushFileBuffers(vh);
            _ = CloseHandle(vh);
            if (ok != 0) return;
        }
    }

    pub fn stop(self: *Host) void {
        if (self.stopped.swap(true, .acq_rel)) return;
        self.stopping.store(true, .release);

        // 1. Force Windows Cache Manager to flush every dirty page while WinFsp dispatcher is live.
        if (self.fs_ptr != null) {
            self.flushVolumeCache();
        }

        // 2. Stop WinFsp dispatcher so all in-flight callbacks complete cleanly.
        if (self.fs_ptr) |fp| {
            self.api.fs_stop_dispatcher(fp);
        }

        // 3. Join background writeback flusher thread cleanly.
        if (self.flusher_thread) |th| {
            th.join();
            self.flusher_thread = null;
        }

        // 4. Atomically commit and sync all remaining buffered writeback data to disk (plus optional discard).
        if (!self.read_only) {
            self.fs.flush(true) catch {};
            if (self.discard_on_unmount) {
                _ = self.fs.discard() catch {};
            }
        }

        // 5. Remove mount point and free WinFsp object.
        if (self.fs_ptr) |fp| {
            self.api.fs_remove_mount_point(fp);
            fp.user_context = null;
            self.api.fs_delete(fp);
            self.fs_ptr = null;
        }
        _ = SetEvent(self.stopped_event);
    }

    pub fn deinit(self: *Host) void {
        self.stop();
        const alloc = self.allocator;
        {
            self.handle_lock.lockExclusive();
            defer self.handle_lock.unlockExclusive();
            var it = self.handles.keyIterator();
            while (it.next()) |node_ptr| {
                node_ptr.*.deinit(alloc);
                alloc.destroy(node_ptr.*);
            }
            self.handles.deinit(alloc);
            self.nodes_by_ino.deinit(alloc);
        }
        _ = CloseHandle(self.stopped_event);
        alloc.free(self.default_sd);
        alloc.free(self.vol_label);
        alloc.free(self.mount_point_req);
        alloc.destroy(self);
    }

    /// Acquires or creates the unique refcounted FileNode for `(subvol_id, ino)`.
    fn acquireFileNode(self: *Host, p: []const u8, subvol_id: u64, ino: u64, is_dir: bool, is_stub: bool) !?*anyopaque {
        const key: NodeKey = .{ .subvol_id = subvol_id, .ino = ino };
        {
            self.handle_lock.lockExclusive();
            defer self.handle_lock.unlockExclusive();
            if (self.nodes_by_ino.get(key)) |existing| {
                if (!existing.deleted) {
                    existing.ref_count += 1;
                    existing.setPath(self.allocator, p);
                    return existing;
                }
            }
            const node = try self.allocator.create(FileNode);
            errdefer self.allocator.destroy(node);
            node.* = .{
                .ref_count = 1,
                .deleted = false,
                .path = try self.allocator.dupe(u8, p),
                .subvol_id = subvol_id,
                .ino = ino,
                .is_dir = is_dir,
                .is_empty_subvol_stub = is_stub,
                .is_hidden = .init(isHiddenName(p)),
            };
            errdefer self.allocator.free(node.path);

            try self.handles.put(self.allocator, node, {});
            errdefer _ = self.handles.remove(node);
            try self.nodes_by_ino.put(self.allocator, key, node);
            return node;
        }
    }

    inline fn nodeFromCtx(ctx: ?*anyopaque) ?*FileNode {
        const p = ctx orelse return null;
        return @ptrCast(@alignCast(p));
    }

    fn markNodeDeleted(self: *Host, node: *FileNode) void {
        const key: NodeKey = .{ .subvol_id = node.subvol_id, .ino = node.ino };
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        node.deleted = true;
        if (self.nodes_by_ino.get(key)) |cur| {
            if (cur == node) _ = self.nodes_by_ino.remove(key);
        }
    }

    fn releaseFileNode(self: *Host, ctx: ?*anyopaque) void {
        const node = nodeFromCtx(ctx) orelse return;
        var should_destroy = false;
        {
            self.handle_lock.lockExclusive();
            defer self.handle_lock.unlockExclusive();
            if (node.ref_count > 1) {
                node.ref_count -= 1;
            } else {
                node.ref_count = 0;
                _ = self.handles.remove(node);
                const key: NodeKey = .{ .subvol_id = node.subvol_id, .ino = node.ino };
                if (self.nodes_by_ino.get(key)) |cur| {
                    if (cur == node) _ = self.nodes_by_ino.remove(key);
                }
                should_destroy = true;
            }
        }
        if (should_destroy) {
            node.deinit(self.allocator);
            self.allocator.destroy(node);
        }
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

    fn copySD(self: *const Host, sd_buf: ?[*]u8, p_sd_size: ?*usize) abi.NTSTATUS {
        const p_size = p_sd_size orelse return abi.status_success;
        const need = self.default_sd.len;
        if (sd_buf == null) {
            p_size.* = need;
            return abi.status_success;
        }
        if (p_size.* < need) {
            p_size.* = need;
            return abi.status_buffer_overflow;
        }
        @memcpy(sd_buf.?[0..need], self.default_sd);
        p_size.* = need;
        return abi.status_success;
    }

    /// Resolves a Windows path via Btrfs FS's single-lock O(1) cached case-insensitive resolver.
    fn resolveCaseInsensitive(self: *Host, allocator: std.mem.Allocator, raw_win_path: []const u8) !btrfs.fs.ResolvedCI {
        const p = try abi.winPathToBtrfs(allocator, raw_win_path);
        defer allocator.free(p);
        return self.fs.resolveCaseInsensitive(allocator, p);
    }

    fn resolveParentCaseInsensitive(self: *Host, allocator: std.mem.Allocator, raw_win_path: []const u8) ![]u8 {
        const p = try abi.winPathToBtrfs(allocator, raw_win_path);
        defer allocator.free(p);
        if (std.mem.eql(u8, p, "/")) return allocator.dupe(u8, "/");

        const last_slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse 0;
        const dir = if (last_slash == 0) "/" else p[0..last_slash];
        const base = p[last_slash + 1 ..];

        var resolved_dir = self.fs.resolveCaseInsensitive(allocator, dir) catch |err| {
            if (err == btrfs.FsError.NotFound) return btrfs.fs.ResolveCIError.ParentPathNotFound;
            return err;
        };
        defer resolved_dir.deinit(allocator);
        return joinPosix(allocator, resolved_dir.path, base);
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

fn fillOpenFileInfoFromStat(allocator: std.mem.Allocator, ofi_opt: ?*abi.OpenFileInfo, resolved_btrfs_path: []const u8, st: btrfs.StatInfo, name_hint: []const u8, sector_size: u64) void {
    const ofi = ofi_opt orelse return;
    abi.fillFileInfoFromStat(&ofi.file_info, st, name_hint, sector_size);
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
    vol_info.volume_label_length = abi.copyUtf16Fixed(&vol_info.volume_label, h.vol_label);
    return abi.status_success;
}

fn cbGetSecurityByName(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    p_file_attrs: ?*u32,
    sec_desc: ?[*]u8,
    p_sec_desc_size: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    var resolved = h.resolveCaseInsensitive(h.allocator, raw) catch |err| return abi.mapErrorToNtStatus(err);
    defer resolved.deinit(h.allocator);

    if (p_file_attrs) |pa| {
        var fsp_fi: abi.FileInfo = .{};
        abi.fillFileInfoFromStat(&fsp_fi, resolved.stat, baseNameOf(resolved.path), h.sector_size);
        pa.* = fsp_fi.file_attributes;
    }
    return h.copySD(sec_desc, p_sec_desc_size);
}

fn cbOpen(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    create_options: u32,
    _: u32,
    p_file_ctx: *?*anyopaque,
    open_file_info: ?*abi.OpenFileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    var resolved = h.resolveCaseInsensitive(h.allocator, raw) catch |err| return abi.mapErrorToNtStatus(err);
    defer resolved.deinit(h.allocator);

    if ((create_options & abi.file_directory_file) != 0 and !resolved.stat.isDir()) {
        return abi.status_not_a_directory;
    }
    if ((create_options & abi.file_non_directory_file) != 0 and resolved.stat.isDir()) {
        return abi.status_file_is_a_directory;
    }

    const node = h.acquireFileNode(
        resolved.path,
        resolved.stat.subvol_id,
        resolved.stat.ino,
        resolved.stat.isDir(),
        resolved.is_empty_subvol_stub,
    ) catch return abi.status_internal_error;
    p_file_ctx.* = node;
    fillOpenFileInfoFromStat(h.allocator, open_file_info, resolved.path, resolved.stat, baseNameOf(resolved.path), h.sector_size);
    return abi.status_success;
}

fn cbCreate(
    fs_ptr: *abi.FileSystem,
    file_name_w: [*:0]const u16,
    create_options: u32,
    _: u32,
    file_attrs: u32,
    _: ?*anyopaque,
    _: u64,
    p_file_ctx: *?*anyopaque,
    open_file_info: ?*abi.OpenFileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;

    const raw = readWideStringAlloc(h.allocator, file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(raw);

    const target_path = h.resolveParentCaseInsensitive(h.allocator, raw) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(target_path);

    const is_dir = (create_options & abi.file_directory_file) != 0;
    const st = if (is_dir)
        h.fs.mkdirReturningStat(target_path, 0o755) catch |err| return abi.mapErrorToNtStatus(err)
    else blk: {
        const mode: u32 = if ((file_attrs & abi.file_attribute_readonly) != 0) 0o444 else 0o644;
        break :blk h.fs.createFileReturningStat(target_path, mode) catch |err| return abi.mapErrorToNtStatus(err);
    };

    const node = h.acquireFileNode(target_path, st.subvol_id, st.ino, st.isDir(), false) catch return abi.status_internal_error;
    p_file_ctx.* = node;
    fillOpenFileInfoFromStat(h.allocator, open_file_info, target_path, st, baseNameOf(target_path), h.sector_size);
    return abi.status_success;
}

fn cbOverwrite(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    _: u32,
    _: abi.BOOLEAN,
    _: u64,
    file_info: ?*abi.FileInfo,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;

    const st = h.fs.truncateByIno(node.subvol_id, node.ino, 0, false) catch |err| return abi.mapErrorToNtStatus(err);
    abi.fillFileInfoFromStat(file_info, st, node.baseNameHint(), h.sector_size);
    return abi.status_success;
}

fn cbCleanup(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    _: ?[*:0]const u16,
    flags: u32,
) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    if ((flags & abi.fsp_cleanup_delete) != 0 and !h.read_only) {
        const node = Host.nodeFromCtx(file_ctx) orelse return;
        const p = node.copyPath(h.allocator) catch return;
        defer h.allocator.free(p);
        if (h.fs.remove(p)) {
            h.markNodeDeleted(node);
        } else |_| {}
    }
}

fn cbClose(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    h.releaseFileNode(file_ctx);
}

/// Zero-copy, lock-free-node, zero-path-resolution Read callback!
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
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;
    if (length == 0) return abi.status_success;

    const res = h.fs.readAtByIno(node.subvol_id, node.ino, buf_ptr[0..length], offset) catch |err| return abi.mapErrorToNtStatus(err);
    if (res.bytes_read == 0 and res.eof) return abi.status_end_of_file;
    p_bytes_transferred.* = @intCast(res.bytes_read);
    return abi.status_success;
}

/// Zero-copy, zero-path-resolution Write callback backed by writeback coalescing!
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
    if (h.read_only) return abi.status_media_write_protected;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;

    const res = h.fs.writeAtByInoExt(
        node.subvol_id,
        node.ino,
        buf_ptr[0..length],
        offset,
        write_to_eof != 0,
        constrained_io != 0,
    ) catch |err| return abi.mapErrorToNtStatus(err);

    p_bytes_transferred.* = @intCast(res.written);
    abi.fillFileInfoFromStat(file_info, res.stat, node.baseNameHint(), h.sector_size);
    return abi.status_success;
}

fn cbFlush(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, file_info: ?*abi.FileInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (!h.read_only) {
        h.fs.flush(true) catch return abi.status_internal_error;
    }
    if (file_ctx != null and file_info != null) {
        if (Host.nodeFromCtx(file_ctx)) |node| {
            if (h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub)) |st| {
                abi.fillFileInfoFromStat(file_info, st, node.baseNameHint(), h.sector_size);
            } else |_| {}
        }
    }
    return abi.status_success;
}

/// Zero-allocation, zero-path-resolution GetFileInfo callback!
fn cbGetFileInfo(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, file_info: *abi.FileInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    const st = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
    abi.fillFileInfoFromStat(file_info, st, node.baseNameHint(), h.sector_size);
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
    if (h.read_only) return abi.status_media_write_protected;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    const atime = abi.fileTimeToTimespec(last_access_time);
    const mtime = abi.fileTimeToTimespec(last_write_time);
    const ctime = abi.fileTimeToTimespec(change_time);

    var new_perm: ?u32 = null;
    if (file_attrs != abi.invalid_file_attributes and file_attrs != 0 and !node.is_dir) {
        const cur = h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);
        var perm = cur.mode & 0o7777;
        if ((file_attrs & abi.file_attribute_readonly) != 0) {
            perm &= ~@as(u32, 0o222);
        } else {
            perm |= 0o200;
        }
        if (perm != (cur.mode & 0o7777)) new_perm = perm;
    }

    const st = if (atime != null or mtime != null or ctime != null or new_perm != null)
        h.fs.setBasicByIno(node.subvol_id, node.ino, atime, mtime, ctime, new_perm) catch |err| return abi.mapErrorToNtStatus(err)
    else
        h.fs.statByIno(node.subvol_id, node.ino, node.is_empty_subvol_stub) catch |err| return abi.mapErrorToNtStatus(err);

    abi.fillFileInfoFromStat(file_info, st, node.baseNameHint(), h.sector_size);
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
    if (h.read_only) return abi.status_media_write_protected;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
    if (node.is_dir) return abi.status_file_is_a_directory;

    const st = h.fs.truncateByIno(node.subvol_id, node.ino, new_size, set_alloc_size != 0) catch |err| return abi.mapErrorToNtStatus(err);
    abi.fillFileInfoFromStat(file_info, st, node.baseNameHint(), h.sector_size);
    return abi.status_success;
}

fn cbCanDelete(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, _: [*:0]const u16) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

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

fn cbRename(
    fs_ptr: *abi.FileSystem,
    file_ctx: ?*anyopaque,
    _: [*:0]const u16,
    new_file_name_w: [*:0]const u16,
    replace_if_exists: abi.BOOLEAN,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    const old_path = node.copyPath(h.allocator) catch return abi.status_internal_error;
    defer h.allocator.free(old_path);

    const new_raw = readWideStringAlloc(h.allocator, new_file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(new_raw);

    var new_path = h.resolveParentCaseInsensitive(h.allocator, new_raw) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(new_path);

    if (h.resolveCaseInsensitive(h.allocator, new_raw)) |existing_val| {
        var existing = existing_val;
        defer existing.deinit(h.allocator);
        if (!std.mem.eql(u8, existing.path, old_path)) {
            if (replace_if_exists == 0) return abi.status_object_name_collision;
            const replacement = h.allocator.dupe(u8, existing.path) catch return abi.status_internal_error;
            h.allocator.free(new_path);
            new_path = replacement;
        }
    } else |_| {}

    h.fs.rename(old_path, new_path) catch |err| return abi.mapErrorToNtStatus(err);
    h.updateNodesOnRename(old_path, new_path);
    return abi.status_success;
}

fn cbGetSecurity(
    fs_ptr: *abi.FileSystem,
    _: ?*anyopaque,
    sec_desc: ?[*]u8,
    p_sec_desc_size: ?*usize,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    return h.copySD(sec_desc, p_sec_desc_size);
}

fn cbSetSecurity(
    fs_ptr: *abi.FileSystem,
    _: ?*anyopaque,
    _: u32,
    _: ?*anyopaque,
) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;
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
            abi.fillFileInfoFromStat(&fi, dot_st, ".", h.sector_size);
            const name_dup = try h.allocator.dupe(u8, ".");
            errdefer h.allocator.free(name_dup);
            const u16_dup = try std.unicode.wtf8ToWtf16LeAlloc(h.allocator, ".");
            rows.appendAssumeCapacity(.{ .name = name_dup, .name_u16 = u16_dup, .file_info = fi });
        } else |_| {}

        if (h.fs.stat(h.allocator, dirNamePosix(cur_path))) |dd_fi_val| {
            var dd_fi = dd_fi_val;
            defer dd_fi.deinit(h.allocator);
            var fi: abi.FileInfo = .{};
            abi.fillFileInfoFromStat(&fi, dd_fi.toStatInfo(), "..", h.sector_size);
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
        var fi: abi.FileInfo = .{};
        abi.fillFileInfoFromStat(&fi, e.stat, e.name, h.sector_size);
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
    const node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;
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
    _: ?*anyopaque,
    _: u32,
    p_bytes_transferred: *u32,
) callconv(.winapi) abi.NTSTATUS {
    p_bytes_transferred.* = 0;
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const dst_node = Host.nodeFromCtx(file_ctx) orelse return abi.status_invalid_parameter;

    if (control_code == abi.ioctl_btrfs_clone_range) {
        if (h.read_only) return abi.status_media_write_protected;
        if (dst_node.is_dir) return abi.status_file_is_a_directory;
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

        var resolved = h.resolveCaseInsensitive(h.allocator, src_utf8) catch |err| return abi.mapErrorToNtStatus(err);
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

    if (control_code == abi.fsctl_duplicate_extents_to_file or control_code == abi.ioctl_btrfs_duplicate_extents) {
        if (h.read_only) return abi.status_media_write_protected;
        if (dst_node.is_dir) return abi.status_file_is_a_directory;
        const raw_ptr = in_buf orelse return abi.status_invalid_parameter;
        if (in_len < @sizeOf(abi.DuplicateExtentsData)) return abi.status_buffer_too_small;

        var req: abi.DuplicateExtentsData = undefined;
        const src_bytes: [*]const u8 = @ptrCast(raw_ptr);
        @memcpy(std.mem.asBytes(&req), src_bytes[0..@sizeOf(abi.DuplicateExtentsData)]);

        if (req.source_file_offset < 0 or req.target_file_offset < 0 or req.byte_count < 0) {
            return abi.status_invalid_parameter;
        }
        if (req.byte_count == 0) return abi.status_success;

        const caller_pid: u32 = if (in_len >= 36) std.mem.readInt(u32, src_bytes[32..36], .little) else 0;
        const src_ids = resolveSourceForDuplicateExtents(h, dst_node.subvol_id, req.file_handle, caller_pid) orelse {
            return abi.status_invalid_parameter;
        };

        h.fs.cloneRangeByIno(
            src_ids.subvol_id,
            src_ids.ino,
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

fn resolveWinHandleToNodeKey(h: *Host, win_h: HANDLE) ?NodeKey {
    var wbuf: [1024]u16 = undefined;
    const n = GetFinalPathNameByHandleW(win_h, &wbuf, wbuf.len, 0);
    if (n == 0 or n >= wbuf.len) return null;

    const full_utf8 = std.unicode.wtf16LeToWtf8Alloc(h.allocator, wbuf[0..n]) catch return null;
    defer h.allocator.free(full_utf8);

    // Strip \\?\ prefix and drive letter (X:) or mount point prefix to obtain volume-relative path.
    var rel: []const u8 = full_utf8;
    if (std.mem.startsWith(u8, rel, "\\\\?\\")) rel = rel[4..];
    if (h.effectiveMountPoint(h.allocator)) |mp| {
        defer h.allocator.free(mp);
        const mp_trim = std.mem.trimEnd(u8, mp, "\\/");
        if (mp_trim.len > 0 and rel.len >= mp_trim.len and std.ascii.eqlIgnoreCase(rel[0..mp_trim.len], mp_trim)) {
            rel = rel[mp_trim.len..];
        } else if (rel.len >= 2 and rel[1] == ':') {
            rel = rel[2..];
        }
    } else |_| {
        if (rel.len >= 2 and rel[1] == ':') rel = rel[2..];
    }

    if (rel.len == 0) rel = "\\";
    var res = h.resolveCaseInsensitive(h.allocator, rel) catch return null;
    defer res.deinit(h.allocator);
    if (res.stat.isDir()) return null;
    return .{ .subvol_id = res.stat.subvol_id, .ino = res.stat.ino };
}

fn resolveSourceForDuplicateExtents(h: *Host, fallback_subvol: u64, handle_val: u64, caller_pid: u32) ?NodeKey {
    if (handle_val == 0) return null;

    // 1. Cross-process Win32 HANDLE via OpenProcess + DuplicateHandle + GetFinalPathNameByHandleW.
    if (caller_pid != 0) {
        if (OpenProcess(PROCESS_DUP_HANDLE, 0, caller_pid)) |proc_h| {
            defer _ = CloseHandle(proc_h);
            var dup_h: HANDLE = INVALID_HANDLE_VALUE;
            if (DuplicateHandle(proc_h, @ptrFromInt(handle_val), GetCurrentProcess(), &dup_h, 0, 0, DUPLICATE_SAME_ACCESS) != 0) {
                defer _ = CloseHandle(dup_h);
                if (resolveWinHandleToNodeKey(h, dup_h)) |nk| return nk;
            }
        }
    }

    // 2. Direct FileNode pointer (live FileContext) or open FileNode inode match.
    {
        h.handle_lock.lockShared();
        defer h.handle_lock.unlockShared();
        var it = h.handles.keyIterator();
        while (it.next()) |node_ptr| {
            const node = node_ptr.*;
            if (@intFromPtr(node) == handle_val or node.ino == handle_val) {
                if (node.is_dir) return null;
                return .{ .subvol_id = node.subvol_id, .ino = node.ino };
            }
        }
    }

    // 3. In-process Win32 HANDLE fallback.
    if (resolveWinHandleToNodeKey(h, @ptrFromInt(handle_val))) |nk| return nk;

    // 4. Fallback: inode number within the same subvolume.
    if (h.fs.statByIno(fallback_subvol, handle_val, false)) |st| {
        if (!st.isDir()) return .{ .subvol_id = fallback_subvol, .ino = handle_val };
    } else |_| {}

    return null;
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

fn cbDispatcherStopped(fs_ptr: *abi.FileSystem, _: abi.BOOLEAN) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    h.stopping.store(true, .release);
    h.stopped.store(true, .release);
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

        // Verify full Windows Cache Manager V1 VolumeParams configuration!
        try std.testing.expectEqual(@as(u16, 504), th.host.params.version);
        try std.testing.expectEqual(INFINITE, th.host.params.file_info_timeout);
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

        // Two opens of the same file (different cases!) MUST share the exact same FileNode pointer!
        const deep_w1 = std.unicode.utf8ToUtf16LeStringLiteral("\\DIR1\\DIR2\\DIR3\\DEEP.TXT");
        const deep_w2 = std.unicode.utf8ToUtf16LeStringLiteral("\\dir1\\dir2\\dir3\\deep.txt");
        var ctx1: ?*anyopaque = null;
        var ctx2: ?*anyopaque = null;
        var norm_buf: [64]u16 = @splat(0);
        var ofi: abi.OpenFileInfo = .{
            .normalized_name = &norm_buf,
            .normalized_name_size = norm_buf.len * 2,
        };
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, deep_w1, 0, 0, &ctx1, &ofi));
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, deep_w2, 0, 0, &ctx2, null));
        try std.testing.expectEqual(ctx1, ctx2);

        const norm_utf8 = try std.unicode.wtf16LeToWtf8Alloc(alloc, norm_buf[0 .. ofi.normalized_name_size / 2]);
        defer alloc.free(norm_utf8);
        try std.testing.expectEqualStrings("\\dir1\\dir2\\dir3\\deep.txt", norm_utf8);

        // Closing ctx1 decrements refcount to 1; ctx2 remains valid!
        cbClose(&th.fsp_fs, ctx1);
        var rbuf: [64]u8 = undefined;
        var transferred: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, ctx2, &rbuf, 0, rbuf.len, &transferred));
        try std.testing.expectEqualStrings("deeply nested content\n", rbuf[0..transferred]);
        cbClose(&th.fsp_fs, ctx2);

        const bad_parent = std.unicode.utf8ToUtf16LeStringLiteral("\\no_such_dir\\file.txt");
        const bad_leaf = std.unicode.utf8ToUtf16LeStringLiteral("\\no_such_file.txt");
        try std.testing.expectEqual(abi.status_object_path_not_found, cbGetSecurityByName(&th.fsp_fs, bad_parent, null, null, null));
        try std.testing.expectEqual(abi.status_object_name_not_found, cbGetSecurityByName(&th.fsp_fs, bad_leaf, null, null, null));

        var ro_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_media_write_protected, cbCreate(&th.fsp_fs, bad_leaf, 0, 0, 0, null, 0, &ro_ctx, null));

        // Multi-page O(1) ReadDirectory Marker pagination on \many_files (160 files + "." + ".." = 162 entries)
        const many_w = std.unicode.utf8ToUtf16LeStringLiteral("\\many_files");
        var dir_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, many_w, abi.file_directory_file, 0, &dir_ctx, null));
        defer cbClose(&th.fsp_fs, dir_ctx);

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
                dir_ctx,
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
        var ctx: ?*anyopaque = null;
        var ofi: abi.OpenFileInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, f1_w, 0, 0, abi.file_attribute_archive, null, 0, &ctx, &ofi));

        const payload = "case-rename-payload";
        var written: u32 = 0;
        var fi_out: abi.FileInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, ctx, payload.ptr, 0, payload.len, 1, 0, &written, &fi_out));
        try std.testing.expectEqual(@as(u32, payload.len), written);

        var rbuf: [64]u8 = undefined;
        var rlen: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, ctx, &rbuf, 0, rbuf.len, &rlen));
        try std.testing.expectEqualStrings(payload, rbuf[0..rlen]);

        try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, ctx, abi.file_attribute_readonly, 0, 0, 0, 0, &fi_out));
        try std.testing.expect((fi_out.file_attributes & abi.file_attribute_readonly) != 0);
        try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, ctx, abi.file_attribute_normal, 0, 0, 0, 0, &fi_out));
        try std.testing.expect((fi_out.file_attributes & abi.file_attribute_readonly) == 0);

        // Case-only rename while buffered in writeback (exercises DirCaseCache incremental update!)
        try std.testing.expectEqual(abi.status_success, cbRename(&th.fsp_fs, ctx, f1_w, f2_w, 0));
        try std.testing.expectEqual(abi.status_success, cbFlush(&th.fsp_fs, ctx, &fi_out));

        var st_upper = try fs.stat(alloc, "/WIN_CASE.TXT");
        defer st_upper.deinit(alloc);
        try std.testing.expectEqual(@as(u64, payload.len), st_upper.size);
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/win_case.txt"));

        // Verify case-insensitive lookup finds updated WIN_CASE.TXT via DirCaseCache
        var ci_hit = try fs.resolveCaseInsensitive(alloc, "/win_case.txt");
        defer ci_hit.deinit(alloc);
        try std.testing.expectEqualStrings("/WIN_CASE.TXT", ci_hit.path);

        // Simulate DeleteOnClose (marks FileNode deleted so inode reuse never collides)
        try std.testing.expectEqual(abi.status_success, cbCanDelete(&th.fsp_fs, ctx, f2_w));
        cbCleanup(&th.fsp_fs, ctx, f2_w, abi.fsp_cleanup_delete);
        cbClose(&th.fsp_fs, ctx);
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/WIN_CASE.TXT"));
        try std.testing.expectError(btrfs.FsError.NotFound, fs.resolveCaseInsensitive(alloc, "/win_case.txt"));

        const ed_w = std.unicode.utf8ToUtf16LeStringLiteral("\\existing_dir");
        var ed_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ed_w, abi.file_directory_file, 0, &ed_ctx, null));
        defer cbClose(&th.fsp_fs, ed_ctx);
        try std.testing.expectEqual(abi.status_directory_not_empty, cbCanDelete(&th.fsp_fs, ed_ctx, ed_w));

        // 3. Test WinFsp cbControl with FSCTL_DUPLICATE_EXTENTS_TO_FILE (0x00098344) zero-copy Reflink!
        const src_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ref_src.bin");
        const dst_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ref_dst.bin");
        var src_ctx: ?*anyopaque = null;
        var dst_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, src_w, 0, 0, abi.file_attribute_archive, null, 0, &src_ctx, null));
        defer cbClose(&th.fsp_fs, src_ctx);
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, dst_w, 0, 0, abi.file_attribute_archive, null, 0, &dst_ctx, null));
        defer cbClose(&th.fsp_fs, dst_ctx);

        const src_data = try alloc.alloc(u8, 16384);
        defer alloc.free(src_data);
        for (src_data, 0..) |*b, idx| b.* = @truncate((idx *% 29) +% 7);

        var w_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbWrite(&th.fsp_fs, src_ctx, src_data.ptr, 0, @intCast(src_data.len), 0, 0, &w_n, null));
        try std.testing.expectEqual(abi.status_success, cbFlush(&th.fsp_fs, src_ctx, null));

        var dup_req: abi.DuplicateExtentsData = .{
            .file_handle = @intFromPtr(src_ctx.?),
            .source_file_offset = 0,
            .target_file_offset = 0,
            .byte_count = @intCast(src_data.len),
        };
        var ctrl_bytes: u32 = 0;
        try std.testing.expectEqual(
            abi.status_success,
            cbControl(&th.fsp_fs, dst_ctx, abi.fsctl_duplicate_extents_to_file, &dup_req, @sizeOf(abi.DuplicateExtentsData), null, 0, &ctrl_bytes),
        );

        const dst_read = try alloc.alloc(u8, src_data.len);
        defer alloc.free(dst_read);
        var r_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, dst_ctx, dst_read.ptr, 0, @intCast(dst_read.len), &r_n));
        try std.testing.expectEqual(@as(u32, @intCast(src_data.len)), r_n);
        try std.testing.expectEqualSlices(u8, src_data, dst_read);

        // 4. Test WinFsp IOCTL_BTRFS_CLONE_RANGE (0x80422004) with UTF-16LE srcRelWinPath!
        const dst2_w = std.unicode.utf8ToUtf16LeStringLiteral("\\ref_dst2.bin");
        var dst2_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_success, cbCreate(&th.fsp_fs, dst2_w, 0, 0, abi.file_attribute_archive, null, 0, &dst2_ctx, null));
        defer cbClose(&th.fsp_fs, dst2_ctx);

        const src_rel_u16 = std.unicode.utf8ToUtf16LeStringLiteral("\\REF_SRC.BIN");
        const path_bytes_len: u32 = @intCast(src_rel_u16.len * 2);
        const ioctl_buf = try alloc.alloc(u8, 28 + path_bytes_len);
        defer alloc.free(ioctl_buf);
        std.mem.writeInt(u64, ioctl_buf[0..8], 4096, .little); // srcOff = 4096
        std.mem.writeInt(u64, ioctl_buf[8..16], 0, .little); // dstOff = 0
        std.mem.writeInt(u64, ioctl_buf[16..24], 8192, .little); // byteCount = 8192
        std.mem.writeInt(u32, ioctl_buf[24..28], path_bytes_len, .little);
        for (src_rel_u16, 0..) |ch, idx| {
            std.mem.writeInt(u16, ioctl_buf[28 + idx * 2 ..][0..2], ch, .little);
        }
        try std.testing.expectEqual(
            abi.status_success,
            cbControl(&th.fsp_fs, dst2_ctx, abi.ioctl_btrfs_clone_range, ioctl_buf.ptr, @intCast(ioctl_buf.len), null, 0, &ctrl_bytes),
        );
        var dst2_read: [8192]u8 = undefined;
        var r2_n: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, dst2_ctx, &dst2_read, 0, dst2_read.len, &r2_n));
        try std.testing.expectEqual(@as(u32, 8192), r2_n);
        try std.testing.expectEqualSlices(u8, src_data[4096 .. 4096 + 8192], &dst2_read);
    }
}
