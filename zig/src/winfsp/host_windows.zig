const std = @import("std");
const blockdev = @import("../blockdev.zig");
const btrfs = @import("../btrfs/btrfs.zig");
const abi = @import("abi.zig");

const HANDLE = std.os.windows.HANDLE;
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

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateEventW(lpAttr: ?*anyopaque, bManualReset: BOOL, bInitialState: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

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
    // Strip trailing NULs
    var end: usize = out_len / 2;
    while (end > 0 and buf[end - 1] == 0) : (end -= 1) {}
    const trimmed = allocator.realloc(buf, end) catch buf[0..end];
    return trimmed;
}

/// Loads winfsp-x64.dll following official WinFsp order:
/// 1. Standard LoadLibraryW("winfsp-x64.dll") (PATH / System32);
/// 2. HKLM\SOFTWARE\WOW6432Node\WinFsp\InstallDir + \bin\winfsp-x64.dll;
/// 3. Standard fallback install paths.
fn loadWinFspApi(allocator: std.mem.Allocator) WinFspError!WinFspApi {
    var mod_opt: ?HMODULE = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("winfsp-x64.dll"));

    if (mod_opt == null) {
        const reg_specs = [_]struct { key: [*:0]const u16, sam: DWORD }{
            .{ .key = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\WOW6432Node\\WinFsp"), .sam = KEY_QUERY_VALUE },
            .{ .key = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\WinFsp"), .sam = KEY_QUERY_VALUE | KEY_WOW64_32KEY },
            .{ .key = std.unicode.utf8ToUtf16LeStringLiteral("SOFTWARE\\WinFsp"), .sam = KEY_QUERY_VALUE },
        };
        const suffix = std.unicode.utf8ToUtf16LeStringLiteral("bin\\winfsp-x64.dll");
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
            std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files (x86)\\WinFsp\\bin\\winfsp-x64.dll"),
            std.unicode.utf8ToUtf16LeStringLiteral("C:\\Program Files\\WinFsp\\bin\\winfsp-x64.dll"),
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

const OpenHandle = struct {
    path: []u8,
    is_dir: bool,
};

const ResolveError = error{ParentPathNotFound};

pub const Host = struct {
    allocator: std.mem.Allocator,
    api: WinFspApi,
    fs: *btrfs.FS,
    dev: blockdev.Device,
    read_only: bool,
    sector_size: u64,
    vol_label: []u8,
    mount_point_req: []u8,
    default_sd: []u8,

    fs_ptr: ?*abi.FileSystem = null,
    params: abi.VolumeParams = .{},
    iface: abi.FileSystemInterface = .{},

    handle_lock: blockdev.RwLock = .{},
    next_handle: std.atomic.Value(usize) = .init(0),
    handles: std.AutoHashMapUnmanaged(usize, *OpenHandle) = .empty,

    stopped_event: HANDLE,
    stopped: std.atomic.Value(bool) = .init(false),

    pub fn mount(allocator: std.mem.Allocator, fs: *btrfs.FS, dev: blockdev.Device, opts: MountOptions) !*Host {
        const api = try loadWinFspApi(allocator);
        const sd_bytes = try buildDefaultSD(allocator);
        errdefer allocator.free(sd_bytes);

        const sb = fs.superblock();
        const read_only = opts.read_only or dev.readOnly();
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

        var flags: u32 = abi.vol_flag_case_preserved_names |
            abi.vol_flag_unicode_on_disk |
            abi.vol_flag_post_cleanup_when_modified_only |
            abi.vol_flag_flush_and_purge_on_cleanup |
            abi.vol_flag_um_file_context_is_user_context2;
        if (read_only) flags |= abi.vol_flag_read_only_volume;

        var params: abi.VolumeParams = .{
            .version = 0,
            .sector_size = @intCast(sb.sectorsize),
            .sectors_per_allocation_unit = 1,
            .max_component_length = 255,
            .volume_creation_time = abi.timespecToFileTime(btrfs.ondisk.Timespec.nowUtc()),
            .volume_serial_number = std.mem.readInt(u32, sb.fsid[0..4], .little),
            .file_info_timeout = 1000,
            .flags = flags,
        };
        _ = abi.copyUtf16Fixed(&params.file_system_name, "Btrfs");

        host.* = .{
            .allocator = allocator,
            .api = api,
            .fs = fs,
            .dev = dev,
            .read_only = read_only,
            .sector_size = sb.sectorsize,
            .vol_label = vol_label,
            .mount_point_req = mp_req,
            .default_sd = sd_bytes,
            .params = params,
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

        if (api.fs_set_guard_strategy_f) |set_guard| {
            set_guard(fs_ptr.?, abi.op_guard_strategy_coarse);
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

        return host;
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

    pub fn stop(self: *Host) void {
        if (self.stopped.swap(true, .acq_rel)) return;
        if (self.fs_ptr) |fp| {
            self.api.fs_stop_dispatcher(fp);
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
            var it = self.handles.valueIterator();
            while (it.next()) |oh_ptr| {
                alloc.free(oh_ptr.*.path);
                alloc.destroy(oh_ptr.*);
            }
            self.handles.deinit(alloc);
        }
        _ = CloseHandle(self.stopped_event);
        alloc.free(self.default_sd);
        alloc.free(self.vol_label);
        alloc.free(self.mount_point_req);
        alloc.destroy(self);
    }

    fn allocHandle(self: *Host, p: []const u8, is_dir: bool) !?*anyopaque {
        const id = self.next_handle.fetchAdd(1, .acq_rel) + 1;
        const oh = try self.allocator.create(OpenHandle);
        errdefer self.allocator.destroy(oh);
        oh.* = .{
            .path = try self.allocator.dupe(u8, p),
            .is_dir = is_dir,
        };
        errdefer self.allocator.free(oh.path);

        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        try self.handles.put(self.allocator, id, oh);
        return @ptrFromInt(id);
    }

    fn getHandleCopy(self: *Host, ctx: ?*anyopaque, allocator: std.mem.Allocator) !?OpenHandle {
        const id = @intFromPtr(ctx);
        if (id == 0) return null;
        self.handle_lock.lockShared();
        defer self.handle_lock.unlockShared();
        const oh = self.handles.get(id) orelse return null;
        return .{
            .path = try allocator.dupe(u8, oh.path),
            .is_dir = oh.is_dir,
        };
    }

    fn freeHandle(self: *Host, ctx: ?*anyopaque) void {
        const id = @intFromPtr(ctx);
        if (id == 0) return;
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        if (self.handles.fetchRemove(id)) |kv| {
            self.allocator.free(kv.value.path);
            self.allocator.destroy(kv.value);
        }
    }

    fn updateHandlesOnRename(self: *Host, old_path: []const u8, new_path: []const u8) void {
        self.handle_lock.lockExclusive();
        defer self.handle_lock.unlockExclusive();
        var it = self.handles.valueIterator();
        while (it.next()) |oh_ptr| {
            const oh = oh_ptr.*;
            if (std.mem.eql(u8, oh.path, old_path)) {
                if (self.allocator.dupe(u8, new_path)) |np| {
                    self.allocator.free(oh.path);
                    oh.path = np;
                } else |_| {}
            } else if (oh.path.len > old_path.len and std.mem.startsWith(u8, oh.path, old_path) and oh.path[old_path.len] == '/') {
                if (std.mem.concat(self.allocator, u8, &.{ new_path, oh.path[old_path.len..] })) |np| {
                    self.allocator.free(oh.path);
                    oh.path = np;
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

    const ResolvedCI = struct {
        path: []u8,
        fi: btrfs.FileInfo,

        fn deinit(self: *ResolvedCI, allocator: std.mem.Allocator) void {
            allocator.free(self.path);
            self.fi.deinit(allocator);
        }
    };

    /// Resolves a Windows path with exact match first, falling back to case-insensitive match.
    /// Distinguishes missing parent directory (ParentPathNotFound) from missing leaf (NotFound).
    fn resolveCaseInsensitive(self: *Host, allocator: std.mem.Allocator, raw_win_path: []const u8) !ResolvedCI {
        const p = try abi.winPathToBtrfs(allocator, raw_win_path);
        errdefer allocator.free(p);

        if (self.fs.stat(allocator, p)) |fi| {
            return .{ .path = p, .fi = fi };
        } else |err| {
            if (err != btrfs.FsError.NotFound or std.mem.eql(u8, p, "/")) return err;
        }

        var parts = try btrfs.fs.splitPath(allocator, p);
        defer btrfs.fs.freeSplitPath(allocator, &parts);

        var cur = try allocator.dupe(u8, "/");
        errdefer allocator.free(cur);

        for (parts.items, 0..) |part, i| {
            const candidate = try joinPosix(allocator, cur, part);
            if (self.fs.stat(allocator, candidate)) |fi_tmp| {
                var f = fi_tmp;
                f.deinit(allocator);
                allocator.free(cur);
                cur = candidate;
                continue;
            } else |_| {
                allocator.free(candidate);
            }

            const entries = self.fs.readDir(allocator, cur) catch {
                if (i + 1 < parts.items.len) return ResolveError.ParentPathNotFound;
                return btrfs.FsError.NotFound;
            };
            defer btrfs.freeDirEntries(allocator, entries);

            var matched: ?[]const u8 = null;
            for (entries) |e| {
                if (eqlIgnoreCaseAscii(e.name, part)) {
                    matched = e.name;
                    break;
                }
            }
            const m = matched orelse {
                if (i + 1 < parts.items.len) return ResolveError.ParentPathNotFound;
                return btrfs.FsError.NotFound;
            };
            const next_cur = try joinPosix(allocator, cur, m);
            allocator.free(cur);
            cur = next_cur;
        }

        const fi = try self.fs.stat(allocator, cur);
        allocator.free(p);
        return .{ .path = cur, .fi = fi };
    }

    fn resolveParentCaseInsensitive(self: *Host, allocator: std.mem.Allocator, raw_win_path: []const u8) ![]u8 {
        const p = try abi.winPathToBtrfs(allocator, raw_win_path);
        defer allocator.free(p);
        if (std.mem.eql(u8, p, "/")) return allocator.dupe(u8, "/");

        const last_slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse 0;
        const dir = if (last_slash == 0) "/" else p[0..last_slash];
        const base = p[last_slash + 1 ..];

        var resolved_dir = self.resolveCaseInsensitive(allocator, dir) catch |err| {
            if (err == btrfs.FsError.NotFound) return ResolveError.ParentPathNotFound;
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

fn eqlIgnoreCaseAscii(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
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

fn fillOpenFileInfo(allocator: std.mem.Allocator, ofi_opt: ?*abi.OpenFileInfo, resolved_btrfs_path: []const u8, fi: btrfs.FileInfo, sector_size: u64) void {
    const ofi = ofi_opt orelse return;
    abi.fillFileInfo(&ofi.file_info, fi, sector_size);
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
        abi.fillFileInfo(&fsp_fi, resolved.fi, h.sector_size);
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

    if ((create_options & abi.file_directory_file) != 0 and !resolved.fi.isDir()) {
        return abi.status_not_a_directory;
    }
    if ((create_options & abi.file_non_directory_file) != 0 and resolved.fi.isDir()) {
        return abi.status_file_is_a_directory;
    }

    const handle = h.allocHandle(resolved.path, resolved.fi.isDir()) catch return abi.status_internal_error;
    p_file_ctx.* = handle;
    fillOpenFileInfo(h.allocator, open_file_info, resolved.path, resolved.fi, h.sector_size);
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
    if (is_dir) {
        h.fs.mkdir(target_path, 0o755) catch |err| return abi.mapErrorToNtStatus(err);
    } else {
        const mode: u32 = if ((file_attrs & abi.file_attribute_readonly) != 0) 0o444 else 0o644;
        h.fs.createFile(target_path, mode) catch |err| return abi.mapErrorToNtStatus(err);
    }

    var fi = h.fs.stat(h.allocator, target_path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi.deinit(h.allocator);

    const handle = h.allocHandle(target_path, fi.isDir()) catch return abi.status_internal_error;
    p_file_ctx.* = handle;
    fillOpenFileInfo(h.allocator, open_file_info, target_path, fi, h.sector_size);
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

    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);
    if (oh.is_dir) return abi.status_file_is_a_directory;

    h.fs.truncate(oh.path, 0) catch |err| return abi.mapErrorToNtStatus(err);
    var fi = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi.deinit(h.allocator);
    abi.fillFileInfo(file_info, fi, h.sector_size);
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
        const oh_opt = h.getHandleCopy(file_ctx, h.allocator) catch return;
        if (oh_opt) |oh| {
            defer h.allocator.free(oh.path);
            h.fs.remove(oh.path) catch {};
        }
    }
}

fn cbClose(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    h.freeHandle(file_ctx);
}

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
    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);
    if (oh.is_dir) return abi.status_file_is_a_directory;
    if (length == 0) return abi.status_success;

    const dst = buf_ptr[0..length];
    const res = h.fs.readAt(oh.path, dst, offset) catch |err| return abi.mapErrorToNtStatus(err);
    if (res.bytes_read == 0 and res.eof) return abi.status_end_of_file;
    p_bytes_transferred.* = @intCast(res.bytes_read);
    return abi.status_success;
}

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

    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);
    if (oh.is_dir) return abi.status_file_is_a_directory;

    var fi = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi.deinit(h.allocator);

    var write_off = offset;
    var req_len: u64 = length;
    if (write_to_eof != 0) write_off = fi.size;
    if (constrained_io != 0) {
        if (write_off >= fi.size) {
            abi.fillFileInfo(file_info, fi, h.sector_size);
            return abi.status_success;
        }
        if (write_off + req_len > fi.size) req_len = fi.size - write_off;
    }
    if (req_len == 0) {
        abi.fillFileInfo(file_info, fi, h.sector_size);
        return abi.status_success;
    }

    const src = buf_ptr[0..@intCast(req_len)];
    const n = h.fs.writeAt(oh.path, src, write_off) catch |err| return abi.mapErrorToNtStatus(err);
    p_bytes_transferred.* = @intCast(n);

    var fi2 = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi2.deinit(h.allocator);
    abi.fillFileInfo(file_info, fi2, h.sector_size);
    return abi.status_success;
}

fn cbFlush(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, file_info: ?*abi.FileInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (!h.read_only) {
        h.dev.sync() catch return abi.status_internal_error;
    }
    if (file_ctx != null and file_info != null) {
        const oh_opt = h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_success;
        if (oh_opt) |oh| {
            defer h.allocator.free(oh.path);
            if (h.fs.stat(h.allocator, oh.path)) |fi_tmp| {
                var fi = fi_tmp;
                defer fi.deinit(h.allocator);
                abi.fillFileInfo(file_info, fi, h.sector_size);
            } else |_| {}
        }
    }
    return abi.status_success;
}

fn cbGetFileInfo(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, file_info: *abi.FileInfo) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);

    var fi = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi.deinit(h.allocator);
    abi.fillFileInfo(file_info, fi, h.sector_size);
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

    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);

    const atime = abi.fileTimeToTimespec(last_access_time);
    const mtime = abi.fileTimeToTimespec(last_write_time);
    const ctime = abi.fileTimeToTimespec(change_time);
    if (atime != null or mtime != null or ctime != null) {
        h.fs.setTimes(oh.path, atime, mtime, ctime) catch |err| return abi.mapErrorToNtStatus(err);
    }

    if (file_attrs != abi.invalid_file_attributes and file_attrs != 0 and !oh.is_dir) {
        if (h.fs.stat(h.allocator, oh.path)) |fi_tmp| {
            var fi = fi_tmp;
            defer fi.deinit(h.allocator);
            var perm = fi.mode & 0o7777;
            if ((file_attrs & abi.file_attribute_readonly) != 0) {
                perm &= ~@as(u32, 0o222);
            } else {
                perm |= 0o200;
            }
            if (perm != (fi.mode & 0o7777)) {
                h.fs.chmod(oh.path, perm) catch |err| return abi.mapErrorToNtStatus(err);
            }
        } else |_| {}
    }

    var fi2 = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi2.deinit(h.allocator);
    abi.fillFileInfo(file_info, fi2, h.sector_size);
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

    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);
    if (oh.is_dir) return abi.status_file_is_a_directory;

    var fi = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi.deinit(h.allocator);

    if (set_alloc_size != 0) {
        if (new_size < fi.size) {
            h.fs.truncate(oh.path, new_size) catch |err| return abi.mapErrorToNtStatus(err);
        }
    } else {
        h.fs.truncate(oh.path, new_size) catch |err| return abi.mapErrorToNtStatus(err);
    }

    var fi2 = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi2.deinit(h.allocator);
    abi.fillFileInfo(file_info, fi2, h.sector_size);
    return abi.status_success;
}

fn cbCanDelete(fs_ptr: *abi.FileSystem, file_ctx: ?*anyopaque, _: [*:0]const u16) callconv(.winapi) abi.NTSTATUS {
    const h = lookupHost(fs_ptr) orelse return abi.status_invalid_parameter;
    if (h.read_only) return abi.status_media_write_protected;

    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);
    if (std.mem.eql(u8, oh.path, "/")) return abi.status_access_denied;

    var fi = h.fs.stat(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer fi.deinit(h.allocator);

    if (fi.isDir()) {
        const entries = h.fs.readDir(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
        defer btrfs.freeDirEntries(h.allocator, entries);
        if (entries.len > 0) return abi.status_directory_not_empty;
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

    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);

    const new_raw = readWideStringAlloc(h.allocator, new_file_name_w) catch return abi.status_internal_error;
    defer h.allocator.free(new_raw);

    var new_path = h.resolveParentCaseInsensitive(h.allocator, new_raw) catch |err| return abi.mapErrorToNtStatus(err);
    defer h.allocator.free(new_path);

    if (h.resolveCaseInsensitive(h.allocator, new_raw)) |existing_val| {
        var existing = existing_val;
        defer existing.deinit(h.allocator);
        if (!std.mem.eql(u8, existing.path, oh.path)) {
            if (replace_if_exists == 0) return abi.status_object_name_collision;
            const replacement = h.allocator.dupe(u8, existing.path) catch return abi.status_internal_error;
            h.allocator.free(new_path);
            new_path = replacement;
        }
    } else |_| {}

    h.fs.rename(oh.path, new_path) catch |err| return abi.mapErrorToNtStatus(err);
    h.updateHandlesOnRename(oh.path, new_path);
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
    const oh = (h.getHandleCopy(file_ctx, h.allocator) catch return abi.status_internal_error) orelse return abi.status_invalid_parameter;
    defer h.allocator.free(oh.path);
    if (!oh.is_dir) return abi.status_not_a_directory;

    const marker = readWideStringAlloc(h.allocator, marker_w) catch return abi.status_internal_error;
    defer h.allocator.free(marker);

    const entries = h.fs.readDir(h.allocator, oh.path) catch |err| return abi.mapErrorToNtStatus(err);
    defer btrfs.freeDirEntries(h.allocator, entries);
    std.mem.sort(btrfs.DirEntry, entries, {}, btrfs.DirEntry.lessThan);

    const Row = struct {
        name: []const u8,
        fi: btrfs.FileInfo,
    };
    var rows: std.ArrayList(Row) = .empty;
    defer {
        for (rows.items) |*r| r.fi.deinit(h.allocator);
        rows.deinit(h.allocator);
    }

    if (!std.mem.eql(u8, oh.path, "/")) {
        if (h.fs.stat(h.allocator, oh.path)) |dot_fi| {
            rows.append(h.allocator, .{ .name = ".", .fi = dot_fi }) catch {
                var f = dot_fi;
                f.deinit(h.allocator);
            };
        } else |_| {}
        if (h.fs.stat(h.allocator, dirNamePosix(oh.path))) |dd_fi| {
            rows.append(h.allocator, .{ .name = "..", .fi = dd_fi }) catch {
                var f = dd_fi;
                f.deinit(h.allocator);
            };
        } else |_| {}
    }

    for (entries) |e| {
        const child_path = joinPosix(h.allocator, oh.path, e.name) catch continue;
        defer h.allocator.free(child_path);
        if (h.fs.stat(h.allocator, child_path)) |fi| {
            rows.append(h.allocator, .{ .name = e.name, .fi = fi }) catch {
                var f = fi;
                f.deinit(h.allocator);
            };
        } else |_| {}
    }

    var start_idx: usize = 0;
    if (marker.len > 0) {
        const m_rank = dirRank(marker);
        start_idx = rows.items.len;
        for (rows.items, 0..) |r, i| {
            const r_rank = dirRank(r.name);
            if (r_rank > m_rank or (r_rank == m_rank and std.mem.order(u8, r.name, marker) == .gt)) {
                start_idx = i;
                break;
            }
        }
    }

    const hdr_size = @sizeOf(abi.DirInfoHeader);
    var scratch: [hdr_size + 512 * 2]u8 align(8) = undefined;

    for (rows.items[start_idx..]) |r| {
        const u16_name = std.unicode.wtf8ToWtf16LeAlloc(h.allocator, r.name) catch continue;
        defer h.allocator.free(u16_name);

        const name_bytes = u16_name.len * 2;
        const total_size = hdr_size + name_bytes;
        if (total_size > scratch.len) continue;

        @memset(scratch[0..total_size], 0);
        const hdr: *abi.DirInfoHeader = @ptrCast(@alignCast(&scratch[0]));
        hdr.size = @intCast(total_size);
        abi.fillFileInfo(&hdr.file_info, r.fi, h.sector_size);

        const dst_u16: [*]u16 = @ptrCast(@alignCast(&scratch[hdr_size]));
        @memcpy(dst_u16[0..u16_name.len], u16_name);

        const ok_add = h.api.fs_add_dir_info(&scratch[0], buf_ptr, length, p_bytes_transferred);
        if (ok_add == 0) {
            return abi.status_success;
        }
    }

    _ = h.api.fs_add_dir_info(null, buf_ptr, length, p_bytes_transferred);
    return abi.status_success;
}

fn cbDispatcherStopped(fs_ptr: *abi.FileSystem, _: abi.BOOLEAN) callconv(.winapi) void {
    const h = lookupHost(fs_ptr) orelse return;
    h.stopped.store(true, .release);
    _ = SetEvent(h.stopped_event);
}

// --- Offline WinFsp callback semantics & pagination tests (no WinFsp kernel driver required) ---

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

fn makeTestHost(alloc: std.mem.Allocator, fs: *btrfs.FS, dev: blockdev.Device, read_only: bool) !struct { host: *Host, fsp_fs: abi.FileSystem } {
    const sd = try buildDefaultSD(alloc);
    errdefer alloc.free(sd);
    const ev = CreateEventW(null, 1, 0, null) orelse return WinFspError.EventCreationFailed;
    errdefer _ = CloseHandle(ev);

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
        .sector_size = fs.superblock().sectorsize,
        .vol_label = try alloc.dupe(u8, "BtrfsTest"),
        .mount_point_req = try alloc.dupe(u8, "Z:"),
        .default_sd = sd,
        .stopped_event = ev,
    };
    var fsp_fs: abi.FileSystem = .{};
    fsp_fs.user_context = h;
    return .{ .host = h, .fsp_fs = fsp_fs };
}

test "WinFsp callbacks: case-insensitive lookup, multi-page ReadDirectory Marker pagination, RO enforcement, case-only rename, DeleteOnClose" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. Test RO callbacks & multi-page ReadDirectory Marker pagination on default_crc32c.img (160 files in many_files)
    {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, "..\\tests\\fixtures\\default_crc32c.img", alloc, .limited(256 * 1024 * 1024)) catch {
            return error.SkipZigTest;
        };
        defer alloc.free(raw);

        var mem_dev = blockdev.MemoryDevice.init(raw, 512, true);
        const fs = try btrfs.FS.open(alloc, mem_dev.device());
        defer fs.close();

        var th = try makeTestHost(alloc, fs, mem_dev.device(), true);
        defer th.host.deinit();

        // GetVolumeInfo
        var vi: abi.VolumeInfo = .{};
        try std.testing.expectEqual(abi.status_success, cbGetVolumeInfo(&th.fsp_fs, &vi));
        try std.testing.expect(vi.total_size > 0);
        try std.testing.expectEqual(@as(u16, 18), vi.volume_label_length); // "BtrfsTest" * 2

        // Case-insensitive Open + Read on \DIR1\DIR2\DIR3\DEEP.TXT
        const deep_w = std.unicode.utf8ToUtf16LeStringLiteral("\\DIR1\\DIR2\\DIR3\\DEEP.TXT");
        var ctx: ?*anyopaque = null;
        var norm_buf: [64]u16 = @splat(0);
        var ofi: abi.OpenFileInfo = .{
            .normalized_name = &norm_buf,
            .normalized_name_size = norm_buf.len * 2,
        };
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, deep_w, 0, 0, &ctx, &ofi));
        defer cbClose(&th.fsp_fs, ctx);

        const norm_utf8 = try std.unicode.wtf16LeToWtf8Alloc(alloc, norm_buf[0 .. ofi.normalized_name_size / 2]);
        defer alloc.free(norm_utf8);
        try std.testing.expectEqualStrings("\\dir1\\dir2\\dir3\\deep.txt", norm_utf8);

        var rbuf: [64]u8 = undefined;
        var transferred: u32 = 0;
        try std.testing.expectEqual(abi.status_success, cbRead(&th.fsp_fs, ctx, &rbuf, 0, rbuf.len, &transferred));
        try std.testing.expectEqualStrings("deeply nested content\n", rbuf[0..transferred]);

        // Missing parent vs missing leaf NTSTATUS distinction
        const bad_parent = std.unicode.utf8ToUtf16LeStringLiteral("\\no_such_dir\\file.txt");
        const bad_leaf = std.unicode.utf8ToUtf16LeStringLiteral("\\no_such_file.txt");
        try std.testing.expectEqual(abi.status_object_path_not_found, cbGetSecurityByName(&th.fsp_fs, bad_parent, null, null, null));
        try std.testing.expectEqual(abi.status_object_name_not_found, cbGetSecurityByName(&th.fsp_fs, bad_leaf, null, null, null));

        // RO mount rejects Create
        var ro_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_media_write_protected, cbCreate(&th.fsp_fs, bad_leaf, 0, 0, 0, null, 0, &ro_ctx, null));

        // Multi-page ReadDirectory Marker pagination on \many_files (160 files + "." + ".." = 162 entries)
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

        // Small 1024-byte page buffer forces ~25 pages across 162 entries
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

    // 2. Test RW callbacks: Create, Write (append), SetBasicInfo (ReadOnly toggle + timestamp), Case-only Rename, DeleteOnClose
    {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, "..\\tests\\fixtures\\rw_base_default.img", alloc, .limited(256 * 1024 * 1024)) catch {
            return error.SkipZigTest;
        };
        defer alloc.free(raw);

        var mem_dev = blockdev.MemoryDevice.init(raw, 512, false);
        const fs = try btrfs.FS.open(alloc, mem_dev.device());
        defer fs.close();

        var th = try makeTestHost(alloc, fs, mem_dev.device(), false);
        defer th.host.deinit();

        // Create \win_case.txt, write, then case-only rename to \WIN_CASE.TXT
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

        // Toggle ReadOnly attribute on and off
        try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, ctx, abi.file_attribute_readonly, 0, 0, 0, 0, &fi_out));
        try std.testing.expect((fi_out.file_attributes & abi.file_attribute_readonly) != 0);
        try std.testing.expectEqual(abi.status_success, cbSetBasicInfo(&th.fsp_fs, ctx, abi.file_attribute_normal, 0, 0, 0, 0, &fi_out));
        try std.testing.expect((fi_out.file_attributes & abi.file_attribute_readonly) == 0);

        // Case-only rename win_case.txt -> WIN_CASE.TXT (replace_if_exists = 0!)
        try std.testing.expectEqual(abi.status_success, cbRename(&th.fsp_fs, ctx, f1_w, f2_w, 0));

        // Verify exact casing updated on Btrfs
        var st_upper = try fs.stat(alloc, "/WIN_CASE.TXT");
        defer st_upper.deinit(alloc);
        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/win_case.txt"));

        // Simulate DeleteOnClose via CanDelete + Cleanup(FspCleanupDelete) + Close
        try std.testing.expectEqual(abi.status_success, cbCanDelete(&th.fsp_fs, ctx, f2_w));
        cbCleanup(&th.fsp_fs, ctx, f2_w, abi.fsp_cleanup_delete);
        cbClose(&th.fsp_fs, ctx);

        try std.testing.expectError(btrfs.FsError.NotFound, fs.stat(alloc, "/WIN_CASE.TXT"));

        // Non-empty directory CanDelete must return STATUS_DIRECTORY_NOT_EMPTY
        const ed_w = std.unicode.utf8ToUtf16LeStringLiteral("\\existing_dir");
        var ed_ctx: ?*anyopaque = null;
        try std.testing.expectEqual(abi.status_success, cbOpen(&th.fsp_fs, ed_w, abi.file_directory_file, 0, &ed_ctx, null));
        defer cbClose(&th.fsp_fs, ed_ctx);
        try std.testing.expectEqual(abi.status_directory_not_empty, cbCanDelete(&th.fsp_fs, ed_ctx, ed_w));
    }
}
