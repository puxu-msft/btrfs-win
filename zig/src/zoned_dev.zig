const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("blockdev.zig");

pub const ZonedModel = enum(u8) {
    none = 0,
    host_aware = 1,
    host_managed = 2,

    pub fn name(self: ZonedModel) []const u8 {
        return switch (self) {
            .host_managed => "host-managed",
            .host_aware => "host-aware",
            .none => "none",
        };
    }

    pub fn parse(s: []const u8) ?ZonedModel {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(t, "host-aware") or std.ascii.eqlIgnoreCase(t, "ha")) return .host_aware;
        if (std.ascii.eqlIgnoreCase(t, "host-managed") or std.ascii.eqlIgnoreCase(t, "hm") or std.ascii.eqlIgnoreCase(t, "hm-smr")) return .host_managed;
        return null;
    }
};

pub const ZoneType = enum(u8) {
    conventional = 0x01,
    seq_write_required = 0x02,
    seq_write_preferred = 0x03,

    pub fn isSequential(self: ZoneType) bool {
        return self == .seq_write_required;
    }

    pub fn name(self: ZoneType) []const u8 {
        return switch (self) {
            .conventional => "conventional",
            .seq_write_required => "swr",
            .seq_write_preferred => "swp",
        };
    }

    pub fn parse(s: []const u8) ?ZoneType {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(t, "conventional") or std.ascii.eqlIgnoreCase(t, "conv")) return .conventional;
        if (std.ascii.eqlIgnoreCase(t, "swr") or std.ascii.eqlIgnoreCase(t, "seq-write-required") or std.ascii.eqlIgnoreCase(t, "sequential_write_required")) return .seq_write_required;
        if (std.ascii.eqlIgnoreCase(t, "swp") or std.ascii.eqlIgnoreCase(t, "seq-write-preferred") or std.ascii.eqlIgnoreCase(t, "sequential_write_preferred")) return .seq_write_preferred;
        return null;
    }
};

pub const ZoneCondition = enum(u8) {
    not_write_pointer = 0x00,
    empty = 0x01,
    implicit_open = 0x02,
    explicit_open = 0x03,
    closed = 0x04,
    read_only = 0x0D,
    full = 0x0E,
    offline = 0x0F,

    pub fn isOpen(self: ZoneCondition) bool {
        return self == .implicit_open or self == .explicit_open;
    }

    pub fn isActive(self: ZoneCondition) bool {
        return self == .implicit_open or self == .explicit_open or self == .closed;
    }

    pub fn name(self: ZoneCondition) []const u8 {
        return switch (self) {
            .not_write_pointer => "not-wp",
            .empty => "empty",
            .implicit_open => "imp-open",
            .explicit_open => "exp-open",
            .closed => "closed",
            .read_only => "read-only",
            .full => "full",
            .offline => "offline",
        };
    }

    pub fn parse(s: []const u8) ?ZoneCondition {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(t, "not-wp") or std.ascii.eqlIgnoreCase(t, "not_wp")) return .not_write_pointer;
        if (std.ascii.eqlIgnoreCase(t, "empty")) return .empty;
        if (std.ascii.eqlIgnoreCase(t, "imp-open") or std.ascii.eqlIgnoreCase(t, "implicit-open") or std.ascii.eqlIgnoreCase(t, "imp_open")) return .implicit_open;
        if (std.ascii.eqlIgnoreCase(t, "exp-open") or std.ascii.eqlIgnoreCase(t, "explicit-open") or std.ascii.eqlIgnoreCase(t, "exp_open")) return .explicit_open;
        if (std.ascii.eqlIgnoreCase(t, "closed")) return .closed;
        if (std.ascii.eqlIgnoreCase(t, "read-only") or std.ascii.eqlIgnoreCase(t, "readonly") or std.ascii.eqlIgnoreCase(t, "ro")) return .read_only;
        if (std.ascii.eqlIgnoreCase(t, "full")) return .full;
        if (std.ascii.eqlIgnoreCase(t, "offline")) return .offline;
        return null;
    }
};

pub const ZoneInfo = struct {
    start: u64 = 0,
    length: u64 = 0,
    capacity: u64 = 0,
    write_pointer: u64 = 0,
    zone_type: ZoneType = .seq_write_required,
    condition: ZoneCondition = .empty,

    pub fn usedBytes(self: ZoneInfo) u64 {
        if (self.zone_type == .conventional or self.condition == .full) return self.capacity;
        if (self.write_pointer <= self.start) return 0;
        return @min(self.write_pointer - self.start, self.capacity);
    }
};

pub const ZonedInfo = struct {
    model: ZonedModel = .none,
    zone_size: u64 = 0,
    num_zones: u32 = 0,
    max_open_zones: u32 = 0,
    max_active_zones: u32 = 0,
    emulated: bool = false,
};

pub const ZonedVTable = struct {
    zonedInfo: *const fn (ctx: *anyopaque) ZonedInfo,
    reportZones: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, start_byte: u64, max_zones: u32) blockdev.Error![]ZoneInfo,
    resetZone: *const fn (ctx: *anyopaque, zone_start: u64) blockdev.Error!void,
    openZone: *const fn (ctx: *anyopaque, zone_start: u64) blockdev.Error!void,
    closeZone: *const fn (ctx: *anyopaque, zone_start: u64) blockdev.Error!void,
    finishZone: *const fn (ctx: *anyopaque, zone_start: u64) blockdev.Error!void,
    zoneAppend: *const fn (ctx: *anyopaque, zone_start: u64, data: []const u8) blockdev.Error!u64,
};

pub const sidecar_suffix = ".zoned.json";
pub const emu_prefix = "zoned-emu:";
pub const default_zoned_sector_size: usize = 4096;

pub fn stripEmuPrefix(spec: []const u8) ?[]const u8 {
    if (spec.len >= emu_prefix.len and std.ascii.eqlIgnoreCase(spec[0..emu_prefix.len], emu_prefix)) {
        return spec[emu_prefix.len..];
    }
    return null;
}

pub fn sidecarPathAlloc(allocator: std.mem.Allocator, data_path: []const u8) blockdev.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ data_path, sidecar_suffix }) catch return blockdev.Error.OutOfMemory;
}

// Low-level cross-platform file helpers (matching blockdev.zig / mkfs.zig Zig 0.17 conventions).
const WinFs = struct {
    const HANDLE = std.os.windows.HANDLE;
    const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
    const DWORD = u32;
    const BOOL = i32;
    const GENERIC_READ: DWORD = 0x80000000;
    const GENERIC_WRITE: DWORD = 0x40000000;
    const FILE_SHARE_READ: DWORD = 0x00000001;
    const FILE_SHARE_WRITE: DWORD = 0x00000002;
    const CREATE_ALWAYS: DWORD = 2;
    const OPEN_EXISTING: DWORD = 3;
    const FILE_ATTRIBUTE_NORMAL: DWORD = 0x00000080;
    const FILE_BEGIN: DWORD = 0;
    const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFFFFFF;
    const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
    const MOVEFILE_REPLACE_EXISTING: DWORD = 0x00000001;

    extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) DWORD;
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: DWORD, done: ?*DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, n: DWORD, done: ?*DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn SetFilePointerEx(h: HANDLE, dist: i64, new_pos: ?*i64, method: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetEndOfFile(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetFileSizeEx(h: HANDLE, sz: *i64) callconv(.winapi) BOOL;
    extern "kernel32" fn FlushFileBuffers(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn MoveFileExW(old_path: [*:0]const u16, new_path: [*:0]const u16, flags: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, sec: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
};

pub fn fileExists(allocator: std.mem.Allocator, path: []const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return false;
        defer allocator.free(w);
        const attr = WinFs.GetFileAttributesW(w.ptr);
        return attr != WinFs.INVALID_FILE_ATTRIBUTES and (attr & WinFs.FILE_ATTRIBUTE_DIRECTORY) == 0;
    } else if (comptime builtin.os.tag == .linux) {
        const z = allocator.allocSentinel(u8, path.len, 0) catch return false;
        defer allocator.free(z);
        @memcpy(z, path);
        var stx: std.os.linux.Statx = undefined;
        return std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &stx)) == .SUCCESS and
            (stx.mode & std.os.linux.S.IFMT) == std.os.linux.S.IFREG;
    } else {
        return false;
    }
}

pub fn hasSidecar(allocator: std.mem.Allocator, data_path: []const u8) bool {
    if (data_path.len == 0 or blockdev.isRawDevicePath(data_path)) return false;
    const sc = sidecarPathAlloc(allocator, data_path) catch return false;
    defer allocator.free(sc);
    return fileExists(allocator, sc);
}

fn readWholeFile(allocator: std.mem.Allocator, path: []const u8) blockdev.Error![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(w);
        const h = WinFs.CreateFileW(w.ptr, WinFs.GENERIC_READ, WinFs.FILE_SHARE_READ | WinFs.FILE_SHARE_WRITE, null, WinFs.OPEN_EXISTING, WinFs.FILE_ATTRIBUTE_NORMAL, null);
        if (h == WinFs.INVALID_HANDLE_VALUE) return blockdev.Error.OpenFailed;
        defer _ = WinFs.CloseHandle(h);
        var fsz: i64 = 0;
        if (WinFs.GetFileSizeEx(h, &fsz) == 0 or fsz < 0) return blockdev.Error.IoFailed;
        const len: usize = @intCast(fsz);
        const buf = allocator.alloc(u8, len) catch return blockdev.Error.OutOfMemory;
        errdefer allocator.free(buf);
        var total: usize = 0;
        while (total < len) {
            const step: u32 = @intCast(@min(len - total, 0x40000000));
            var done: u32 = 0;
            if (WinFs.ReadFile(h, buf[total..].ptr, step, &done, null) == 0 or done == 0) return blockdev.Error.IoFailed;
            total += done;
        }
        return buf;
    } else if (comptime builtin.os.tag == .linux) {
        const z = allocator.allocSentinel(u8, path.len, 0) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(z);
        @memcpy(z, path);
        const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (std.os.linux.errno(rc) != .SUCCESS) return blockdev.Error.OpenFailed;
        const fd: i32 = @intCast(rc);
        defer _ = std.os.linux.close(fd);
        const end_rc = std.os.linux.lseek(fd, 0, std.os.linux.SEEK.END);
        if (std.os.linux.errno(end_rc) != .SUCCESS) return blockdev.Error.IoFailed;
        const len: usize = @intCast(end_rc);
        const buf = allocator.alloc(u8, len) catch return blockdev.Error.OutOfMemory;
        errdefer allocator.free(buf);
        var total: usize = 0;
        while (total < len) {
            const r = std.os.linux.pread(fd, buf[total..].ptr, len - total, @intCast(total));
            if (std.os.linux.errno(r) != .SUCCESS or r == 0) return blockdev.Error.IoFailed;
            total += r;
        }
        return buf;
    } else {
        return blockdev.Error.OpenFailed;
    }
}

fn writeWholeFileAtomic(allocator: std.mem.Allocator, path: []const u8, data: []const u8, sync_file: bool) blockdev.Error!void {
    if (comptime builtin.os.tag == .windows) {
        const pid = WinFs.GetCurrentProcessId();
        const tmp = std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, pid }) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(tmp);
        const w_tmp = std.unicode.wtf8ToWtf16LeAllocZ(allocator, tmp) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(w_tmp);
        const w_dst = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(w_dst);

        {
            const h = WinFs.CreateFileW(w_tmp.ptr, WinFs.GENERIC_WRITE, 0, null, WinFs.CREATE_ALWAYS, WinFs.FILE_ATTRIBUTE_NORMAL, null);
            if (h == WinFs.INVALID_HANDLE_VALUE) return blockdev.Error.IoFailed;
            defer _ = WinFs.CloseHandle(h);
            var total: usize = 0;
            while (total < data.len) {
                const step: u32 = @intCast(@min(data.len - total, 0x40000000));
                var done: u32 = 0;
                if (WinFs.WriteFile(h, data[total..].ptr, step, &done, null) == 0 or done == 0) return blockdev.Error.IoFailed;
                total += done;
            }
            if (sync_file) _ = WinFs.FlushFileBuffers(h);
        }
        if (WinFs.MoveFileExW(w_tmp.ptr, w_dst.ptr, WinFs.MOVEFILE_REPLACE_EXISTING) == 0) {
            _ = WinFs.DeleteFileW(w_tmp.ptr);
            // Fallback in-place overwrite on transient sharing contention
            const h2 = WinFs.CreateFileW(w_dst.ptr, WinFs.GENERIC_WRITE, WinFs.FILE_SHARE_READ | WinFs.FILE_SHARE_WRITE, null, WinFs.CREATE_ALWAYS, WinFs.FILE_ATTRIBUTE_NORMAL, null);
            if (h2 == WinFs.INVALID_HANDLE_VALUE) return blockdev.Error.IoFailed;
            defer _ = WinFs.CloseHandle(h2);
            var total: usize = 0;
            while (total < data.len) {
                const step: u32 = @intCast(@min(data.len - total, 0x40000000));
                var done: u32 = 0;
                if (WinFs.WriteFile(h2, data[total..].ptr, step, &done, null) == 0 or done == 0) return blockdev.Error.IoFailed;
                total += done;
            }
            if (sync_file) _ = WinFs.FlushFileBuffers(h2);
        }
    } else if (comptime builtin.os.tag == .linux) {
        const pid = std.os.linux.getpid();
        const tmp = std.fmt.allocPrint(allocator, "{s}.tmp.{d}", .{ path, pid }) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(tmp);
        const z_tmp = allocator.allocSentinel(u8, tmp.len, 0) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(z_tmp);
        @memcpy(z_tmp, tmp);
        const z_dst = allocator.allocSentinel(u8, path.len, 0) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(z_dst);
        @memcpy(z_dst, path);

        const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, z_tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        if (std.os.linux.errno(rc) != .SUCCESS) return blockdev.Error.IoFailed;
        const fd: i32 = @intCast(rc);
        var total: usize = 0;
        while (total < data.len) {
            const w = std.os.linux.pwrite(fd, data[total..].ptr, data.len - total, @intCast(total));
            if (std.os.linux.errno(w) != .SUCCESS or w == 0) {
                _ = std.os.linux.close(fd);
                return blockdev.Error.IoFailed;
            }
            total += w;
        }
        if (sync_file) _ = std.os.linux.fsync(fd);
        _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.renameat(std.os.linux.AT.FDCWD, z_tmp.ptr, std.os.linux.AT.FDCWD, z_dst.ptr)) != .SUCCESS) {
            return blockdev.Error.IoFailed;
        }
    } else {
        return blockdev.Error.IoFailed;
    }
}

fn createSizedRawFile(allocator: std.mem.Allocator, path: []const u8, total_bytes: u64) blockdev.Error!void {
    if (comptime builtin.os.tag == .windows) {
        // Ensure parent directory exists
        if (std.fs.path.dirname(path)) |parent| {
            if (parent.len > 0) {
                const wp = std.unicode.wtf8ToWtf16LeAllocZ(allocator, parent) catch return blockdev.Error.OutOfMemory;
                defer allocator.free(wp);
                _ = WinFs.CreateDirectoryW(wp.ptr, null);
            }
        }
        const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(w);
        const h = WinFs.CreateFileW(w.ptr, WinFs.GENERIC_READ | WinFs.GENERIC_WRITE, WinFs.FILE_SHARE_READ | WinFs.FILE_SHARE_WRITE, null, WinFs.CREATE_ALWAYS, WinFs.FILE_ATTRIBUTE_NORMAL, null);
        if (h == WinFs.INVALID_HANDLE_VALUE) return blockdev.Error.OpenFailed;
        defer _ = WinFs.CloseHandle(h);
        if (WinFs.SetFilePointerEx(h, @intCast(total_bytes), null, WinFs.FILE_BEGIN) == 0) return blockdev.Error.IoFailed;
        if (WinFs.SetEndOfFile(h) == 0) return blockdev.Error.IoFailed;
    } else if (comptime builtin.os.tag == .linux) {
        const z = allocator.allocSentinel(u8, path.len, 0) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(z);
        @memcpy(z, path);
        const rc = std.os.linux.openat(std.os.linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
        if (std.os.linux.errno(rc) != .SUCCESS) return blockdev.Error.OpenFailed;
        const fd: i32 = @intCast(rc);
        defer _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(total_bytes))) != .SUCCESS) return blockdev.Error.IoFailed;
    } else {
        return blockdev.Error.OpenFailed;
    }
}

pub const EmulatedZonedOptions = struct {
    model: ZonedModel = .host_managed,
    zone_size: u64 = 16 * 1024 * 1024,
    sector_size: usize = default_zoned_sector_size,
    conv_zones: u32 = 0,
    max_open_zones: u32 = 16,
    max_active_zones: u32 = 0,
};

const BackingStore = union(enum) {
    file: blockdev.FileDevice,
    mem: struct {
        dev: blockdev.MemoryDevice,
        buf: []u8,
    },

    fn device(self: *BackingStore) blockdev.Device {
        return switch (self.*) {
            .file => |*f| f.device(),
            .mem => |*m| m.dev.device(),
        };
    }

    fn close(self: *BackingStore, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .file => |*f| f.close(),
            .mem => |*m| allocator.free(m.buf),
        }
    }
};

/// Strict virtual Host-Managed SMR device enforcing zero-tolerance T10 ZBC write-pointer,
/// sector alignment, zone boundary, capacity, open/active resource quotas, and URSWRZ read semantics.
pub const EmulatedZonedDevice = struct {
    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    backing: BackingStore,
    sidecar_path: ?[]u8 = null,
    info: ZonedInfo,
    sector_size: usize,
    read_only: bool,
    zones: []ZoneInfo,
    dirty_meta: bool = false,
    closed: bool = false,

    fn validateOpts(total_bytes: u64, opts_in: EmulatedZonedOptions) blockdev.Error!struct { opts: EmulatedZonedOptions, nr_zones: u32 } {
        var opts = opts_in;
        if (opts.model == .none) opts.model = .host_managed;
        if (opts.sector_size == 0) opts.sector_size = default_zoned_sector_size;
        if (opts.sector_size < 512 or (opts.sector_size & (opts.sector_size - 1)) != 0) return blockdev.Error.InvalidPath;
        if (opts.zone_size == 0 or (opts.zone_size & (opts.zone_size - 1)) != 0 or opts.zone_size < opts.sector_size) return blockdev.Error.InvalidPath;
        if (total_bytes < opts.zone_size or total_bytes % opts.zone_size != 0) return blockdev.Error.InvalidPath;
        const nr64 = total_bytes / opts.zone_size;
        if (nr64 == 0 or nr64 > std.math.maxInt(u32)) return blockdev.Error.InvalidPath;
        const nr: u32 = @intCast(nr64);
        if (opts.conv_zones > nr) return blockdev.Error.InvalidPath;
        return .{ .opts = opts, .nr_zones = nr };
    }

    fn buildInitialZones(allocator: std.mem.Allocator, nr: u32, opts: EmulatedZonedOptions) blockdev.Error![]ZoneInfo {
        const zones = allocator.alloc(ZoneInfo, nr) catch return blockdev.Error.OutOfMemory;
        for (0..nr) |i| {
            const start = @as(u64, i) * opts.zone_size;
            if (i < opts.conv_zones) {
                zones[i] = .{
                    .start = start,
                    .length = opts.zone_size,
                    .capacity = opts.zone_size,
                    .write_pointer = start + opts.zone_size,
                    .zone_type = .conventional,
                    .condition = .not_write_pointer,
                };
            } else {
                zones[i] = .{
                    .start = start,
                    .length = opts.zone_size,
                    .capacity = opts.zone_size,
                    .write_pointer = start,
                    .zone_type = .seq_write_required,
                    .condition = .empty,
                };
            }
        }
        return zones;
    }

    pub fn createMemory(allocator: std.mem.Allocator, total_bytes: u64, opts_in: EmulatedZonedOptions) blockdev.Error!*EmulatedZonedDevice {
        const v = try validateOpts(total_bytes, opts_in);
        const buf = allocator.alloc(u8, @intCast(total_bytes)) catch return blockdev.Error.OutOfMemory;
        errdefer allocator.free(buf);
        @memset(buf, 0);
        const zones = try buildInitialZones(allocator, v.nr_zones, v.opts);
        errdefer allocator.free(zones);
        const self = allocator.create(EmulatedZonedDevice) catch return blockdev.Error.OutOfMemory;
        self.* = .{
            .allocator = allocator,
            .backing = .{ .mem = .{
                .dev = blockdev.MemoryDevice.init(buf, v.opts.sector_size, false),
                .buf = buf,
            } },
            .sidecar_path = null,
            .info = .{
                .model = v.opts.model,
                .zone_size = v.opts.zone_size,
                .num_zones = v.nr_zones,
                .max_open_zones = v.opts.max_open_zones,
                .max_active_zones = v.opts.max_active_zones,
                .emulated = true,
            },
            .sector_size = v.opts.sector_size,
            .read_only = false,
            .zones = zones,
        };
        return self;
    }

    pub fn createFile(allocator: std.mem.Allocator, path: []const u8, total_bytes: u64, opts_in: EmulatedZonedOptions) blockdev.Error!*EmulatedZonedDevice {
        const v = try validateOpts(total_bytes, opts_in);
        try createSizedRawFile(allocator, path, total_bytes);
        var fdev = try blockdev.FileDevice.open(allocator, path, false);
        errdefer fdev.close();
        const sc_path = try sidecarPathAlloc(allocator, path);
        errdefer allocator.free(sc_path);
        const zones = try buildInitialZones(allocator, v.nr_zones, v.opts);
        errdefer allocator.free(zones);

        const self = allocator.create(EmulatedZonedDevice) catch return blockdev.Error.OutOfMemory;
        self.* = .{
            .allocator = allocator,
            .backing = .{ .file = fdev },
            .sidecar_path = sc_path,
            .info = .{
                .model = v.opts.model,
                .zone_size = v.opts.zone_size,
                .num_zones = v.nr_zones,
                .max_open_zones = v.opts.max_open_zones,
                .max_active_zones = v.opts.max_active_zones,
                .emulated = true,
            },
            .sector_size = v.opts.sector_size,
            .read_only = false,
            .zones = zones,
        };
        self.persistSidecarLocked(true) catch |err| {
            self.backing.close(allocator);
            allocator.free(self.zones);
            allocator.free(sc_path);
            allocator.destroy(self);
            return err;
        };
        return self;
    }

    const SidecarEntryJson = struct {
        start: u64,
        length: u64,
        capacity: u64,
        wp: u64,
        type: []const u8,
        cond: []const u8,
    };
    const SidecarFileJson = struct {
        version: u32,
        model: []const u8,
        sector_size: usize = default_zoned_sector_size,
        zone_size: u64,
        num_zones: u32,
        max_open_zones: u32 = 0,
        max_active_zones: u32 = 0,
        zones: []SidecarEntryJson,
    };

    pub fn openFile(allocator: std.mem.Allocator, path: []const u8, read_only: bool) blockdev.Error!*EmulatedZonedDevice {
        const sc_path = try sidecarPathAlloc(allocator, path);
        errdefer allocator.free(sc_path);
        const raw = try readWholeFile(allocator, sc_path);
        defer allocator.free(raw);

        const parsed = std.json.parseFromSlice(SidecarFileJson, allocator, raw, .{ .ignore_unknown_fields = true }) catch return blockdev.Error.IoFailed;
        defer parsed.deinit();
        const sf = parsed.value;
        if (sf.version != 1) return blockdev.Error.IoFailed;
        const model = ZonedModel.parse(sf.model) orelse return blockdev.Error.IoFailed;
        if (model == .none) return blockdev.Error.IoFailed;
        if (sf.zone_size == 0 or (sf.zone_size & (sf.zone_size - 1)) != 0) return blockdev.Error.IoFailed;
        if (sf.num_zones == 0 or sf.zones.len != sf.num_zones) return blockdev.Error.IoFailed;
        const ss = if (sf.sector_size >= 512) sf.sector_size else default_zoned_sector_size;

        const zones = allocator.alloc(ZoneInfo, sf.num_zones) catch return blockdev.Error.OutOfMemory;
        errdefer allocator.free(zones);
        for (sf.zones, 0..) |ze, i| {
            const zt = ZoneType.parse(ze.type) orelse return blockdev.Error.IoFailed;
            const zc = ZoneCondition.parse(ze.cond) orelse return blockdev.Error.IoFailed;
            if (ze.start != @as(u64, i) * sf.zone_size or ze.length != sf.zone_size or ze.capacity > ze.length) {
                return blockdev.Error.IoFailed;
            }
            zones[i] = .{
                .start = ze.start,
                .length = ze.length,
                .capacity = ze.capacity,
                .write_pointer = ze.wp,
                .zone_type = zt,
                .condition = zc,
            };
        }

        var fdev = try blockdev.FileDevice.open(allocator, path, read_only);
        errdefer fdev.close();
        const expected_size = sf.zone_size * @as(u64, sf.num_zones);
        if (fdev.device().size() != expected_size) return blockdev.Error.IoFailed;

        const self = allocator.create(EmulatedZonedDevice) catch return blockdev.Error.OutOfMemory;
        self.* = .{
            .allocator = allocator,
            .backing = .{ .file = fdev },
            .sidecar_path = sc_path,
            .info = .{
                .model = model,
                .zone_size = sf.zone_size,
                .num_zones = sf.num_zones,
                .max_open_zones = sf.max_open_zones,
                .max_active_zones = sf.max_active_zones,
                .emulated = true,
            },
            .sector_size = ss,
            .read_only = read_only,
            .zones = zones,
        };
        return self;
    }

    fn persistSidecarLocked(self: *EmulatedZonedDevice, sync_file: bool) blockdev.Error!void {
        const sc_path = self.sidecar_path orelse return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        buf.print(
            self.allocator,
            "{{\"version\":1,\"model\":\"{s}\",\"sector_size\":{d},\"zone_size\":{d},\"num_zones\":{d},\"max_open_zones\":{d},\"max_active_zones\":{d},\"zones\":[",
            .{
                self.info.model.name(),
                self.sector_size,
                self.info.zone_size,
                self.info.num_zones,
                self.info.max_open_zones,
                self.info.max_active_zones,
            },
        ) catch return blockdev.Error.OutOfMemory;
        for (self.zones, 0..) |z, i| {
            if (i > 0) buf.append(self.allocator, ',') catch return blockdev.Error.OutOfMemory;
            buf.print(
                self.allocator,
                "{{\"start\":{d},\"length\":{d},\"capacity\":{d},\"wp\":{d},\"type\":\"{s}\",\"cond\":\"{s}\"}}",
                .{ z.start, z.length, z.capacity, z.write_pointer, z.zone_type.name(), z.condition.name() },
            ) catch return blockdev.Error.OutOfMemory;
        }
        buf.appendSlice(self.allocator, "]}") catch return blockdev.Error.OutOfMemory;
        try writeWholeFileAtomic(self.allocator, sc_path, buf.items, sync_file);
        self.dirty_meta = !sync_file;
    }

    fn countOpenActiveLocked(self: *const EmulatedZonedDevice) struct { open: u32, active: u32 } {
        var open_cnt: u32 = 0;
        var active_cnt: u32 = 0;
        for (self.zones) |z| {
            if (z.zone_type == .conventional) continue;
            if (z.condition.isOpen()) open_cnt += 1;
            if (z.condition.isActive()) active_cnt += 1;
        }
        return .{ .open = open_cnt, .active = active_cnt };
    }

    fn zoneIndexLocked(self: *const EmulatedZonedDevice, zone_start: u64) blockdev.Error!usize {
        if (zone_start % self.info.zone_size != 0) return blockdev.Error.ZoneUnalignedWrite;
        const idx = zone_start / self.info.zone_size;
        if (idx >= self.zones.len) return blockdev.Error.OutOfBounds;
        return @intCast(idx);
    }

    fn checkQuotasForOpenLocked(self: *const EmulatedZonedDevice, z: ZoneInfo) blockdev.Error!void {
        const cnt = self.countOpenActiveLocked();
        if (z.condition == .empty) {
            if (self.info.max_active_zones > 0 and cnt.active >= self.info.max_active_zones) return blockdev.Error.ZoneResourceLimit;
            if (self.info.max_open_zones > 0 and cnt.open >= self.info.max_open_zones) return blockdev.Error.ZoneResourceLimit;
        } else if (z.condition == .closed) {
            if (self.info.max_open_zones > 0 and cnt.open >= self.info.max_open_zones) return blockdev.Error.ZoneResourceLimit;
        }
    }

    pub fn device(self: *EmulatedZonedDevice) blockdev.Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn destroy(self: *EmulatedZonedDevice) void {
        self.close();
        const alloc = self.allocator;
        alloc.free(self.zones);
        if (self.sidecar_path) |p| alloc.free(p);
        alloc.destroy(self);
    }

    pub fn close(self: *EmulatedZonedDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return;
        if (!self.read_only and self.dirty_meta) {
            self.persistSidecarLocked(true) catch {};
        }
        self.backing.close(self.allocator);
        self.closed = true;
    }

    const zoned_vtable: ZonedVTable = .{
        .zonedInfo = zonedInfoImpl,
        .reportZones = reportZonesImpl,
        .resetZone = resetZoneImpl,
        .openZone = openZoneImpl,
        .closeZone = closeZoneImpl,
        .finishZone = finishZoneImpl,
        .zoneAppend = zoneAppendImpl,
    };

    const vtable: blockdev.Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
        .zoned = &zoned_vtable,
    };

    fn zonedInfoImpl(ctx: *anyopaque) ZonedInfo {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        return self.info;
    }

    fn reportZonesImpl(ctx: *anyopaque, allocator: std.mem.Allocator, start_byte: u64, max_zones: u32) blockdev.Error![]ZoneInfo {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const first = start_byte / self.info.zone_size;
        if (first >= self.zones.len) return allocator.alloc(ZoneInfo, 0) catch return blockdev.Error.OutOfMemory;
        const rem: usize = self.zones.len - @as(usize, @intCast(first));
        const cnt: usize = if (max_zones > 0 and max_zones < rem) @intCast(max_zones) else rem;
        const out = allocator.alloc(ZoneInfo, cnt) catch return blockdev.Error.OutOfMemory;
        @memcpy(out, self.zones[@intCast(first) .. @as(usize, @intCast(first)) + cnt]);
        return out;
    }

    fn resetZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const idx = try self.zoneIndexLocked(zone_start);
        const z = &self.zones[idx];
        if (z.zone_type == .conventional) return;
        if (z.condition == .read_only or z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
        if (z.write_pointer > z.start) {
            const written = z.write_pointer - z.start;
            const bdev = self.backing.device();
            bdev.discard(z.start, written) catch {};
            const chunk_sz: usize = @intCast(@min(written, 256 * 1024));
            const zeros = self.allocator.alloc(u8, chunk_sz) catch return blockdev.Error.OutOfMemory;
            defer self.allocator.free(zeros);
            @memset(zeros, 0);
            var off: u64 = 0;
            while (off < written) {
                const step: usize = @intCast(@min(@as(u64, zeros.len), written - off));
                _ = try bdev.writeAt(zeros[0..step], z.start + off);
                off += step;
            }
        }
        z.write_pointer = z.start;
        z.condition = .empty;
        try self.persistSidecarLocked(false);
    }

    fn openZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const idx = try self.zoneIndexLocked(zone_start);
        const z = &self.zones[idx];
        if (z.zone_type == .conventional) return;
        if (z.condition == .full or z.condition == .read_only or z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
        if (z.condition == .explicit_open) return;
        if (z.condition != .implicit_open) try self.checkQuotasForOpenLocked(z.*);
        z.condition = .explicit_open;
        try self.persistSidecarLocked(false);
    }

    fn closeZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const idx = try self.zoneIndexLocked(zone_start);
        const z = &self.zones[idx];
        if (z.zone_type == .conventional) return;
        if (z.condition == .read_only or z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
        if (z.condition.isOpen()) {
            z.condition = if (z.write_pointer == z.start) .empty else .closed;
            try self.persistSidecarLocked(false);
        }
    }

    fn finishZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const idx = try self.zoneIndexLocked(zone_start);
        const z = &self.zones[idx];
        if (z.zone_type == .conventional) return;
        if (z.condition == .read_only or z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
        if (z.condition == .full) return;
        z.write_pointer = z.start + z.capacity;
        z.condition = .full;
        try self.persistSidecarLocked(false);
    }

    fn zoneAppendImpl(ctx: *anyopaque, zone_start: u64, data: []const u8) blockdev.Error!u64 {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (data.len == 0) return blockdev.Error.ZoneUnalignedWrite;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const idx = try self.zoneIndexLocked(zone_start);
        const z = &self.zones[idx];
        if (z.zone_type == .conventional) return blockdev.Error.ZoneUnalignedWrite;
        if (data.len % self.sector_size != 0) return blockdev.Error.ZoneUnalignedWrite;
        if (z.condition == .full or z.condition == .read_only or z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
        const wp = z.write_pointer;
        if (wp + data.len > z.start + z.capacity) return blockdev.Error.ZoneBoundaryViolation;
        try self.checkQuotasForOpenLocked(z.*);
        _ = try self.backing.device().writeAt(data, wp);
        z.write_pointer += data.len;
        if (z.write_pointer >= z.start + z.capacity) {
            z.write_pointer = z.start + z.capacity;
            z.condition = .full;
        } else if (z.condition == .empty or z.condition == .closed) {
            z.condition = .implicit_open;
        }
        try self.persistSidecarLocked(false);
        return wp;
    }

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) blockdev.Error!usize {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (buf.len == 0) return 0;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const bdev = self.backing.device();
        const total_sz = bdev.size();
        if (off > total_sz or buf.len > total_sz - off) return blockdev.Error.OutOfBounds;

        var done: usize = 0;
        while (done < buf.len) {
            const cur = off + done;
            const zno: usize = @intCast(cur / self.info.zone_size);
            const z = self.zones[zno];
            if (z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
            const zone_end = z.start + z.length;
            const step: usize = @intCast(@min(@as(u64, buf.len - done), zone_end - cur));
            const dst = buf[done .. done + step];
            if (z.zone_type == .conventional) {
                _ = try bdev.readAt(dst, cur);
            } else if (cur >= z.write_pointer) {
                @memset(dst, 0);
            } else if (cur + step <= z.write_pointer) {
                _ = try bdev.readAt(dst, cur);
            } else {
                const valid: usize = @intCast(z.write_pointer - cur);
                _ = try bdev.readAt(dst[0..valid], cur);
                @memset(dst[valid..], 0);
            }
            done += step;
        }
        return done;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) blockdev.Error!usize {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (data.len == 0) return 0;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const bdev = self.backing.device();
        const total_sz = bdev.size();
        if (off > total_sz or data.len > total_sz - off) return blockdev.Error.OutOfBounds;

        const zno: usize = @intCast(off / self.info.zone_size);
        const z = &self.zones[zno];
        if (z.zone_type == .conventional) {
            const end_zno: usize = @intCast((off + data.len - 1) / self.info.zone_size);
            for (zno..end_zno + 1) |zi| {
                if (self.zones[zi].zone_type != .conventional) return blockdev.Error.ZoneBoundaryViolation;
                if (self.zones[zi].condition == .read_only or self.zones[zi].condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
            }
            return bdev.writeAt(data, off);
        }

        const ss: u64 = self.sector_size;
        if (off % ss != 0 or data.len % ss != 0) return blockdev.Error.ZoneUnalignedWrite;
        if (off + data.len > z.start + z.length) return blockdev.Error.ZoneBoundaryViolation;
        if (z.condition == .full or z.condition == .read_only or z.condition == .offline) return blockdev.Error.ZoneReadOnlyOrOffline;
        if (off != z.write_pointer) return blockdev.Error.ZoneUnalignedWrite;
        if (off + data.len > z.start + z.capacity) return blockdev.Error.ZoneBoundaryViolation;
        try self.checkQuotasForOpenLocked(z.*);

        const n = try bdev.writeAt(data, off);
        z.write_pointer += data.len;
        if (z.write_pointer >= z.start + z.capacity) {
            z.write_pointer = z.start + z.capacity;
            z.condition = .full;
        } else if (z.condition == .empty or z.condition == .closed) {
            z.condition = .implicit_open;
        }
        try self.persistSidecarLocked(false);
        return n;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) blockdev.Error!void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (len == 0) return;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        const bdev = self.backing.device();
        if (off > bdev.size() or len > bdev.size() - off) return blockdev.Error.OutOfBounds;
        var done: u64 = 0;
        while (done < len) {
            const cur = off + done;
            const z = self.zones[@intCast(cur / self.info.zone_size)];
            const step = @min(len - done, z.start + z.length - cur);
            if (z.zone_type == .conventional) {
                try bdev.discard(cur, step);
            }
            done += step;
        }
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        return self.info.zone_size * @as(u64, self.info.num_zones);
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(ctx: *anyopaque) blockdev.Error!void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.closed) return blockdev.Error.IoFailed;
        try self.backing.device().sync();
        if (self.dirty_meta or self.sidecar_path != null) {
            try self.persistSidecarLocked(true);
        }
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *EmulatedZonedDevice = @ptrCast(@alignCast(ctx));
        self.close();
    }
};

// =========================================================================
// T10 SCSI SPC-5 / SBC-4 / ZBC-2 Protocol Codec (Platform-Independent)
// =========================================================================

pub const scsi = struct {
    pub const op_inquiry: u8 = 0x12;
    pub const op_read16: u8 = 0x88;
    pub const op_write16: u8 = 0x8A;
    pub const op_sync_cache16: u8 = 0x91;
    pub const op_zbc_out: u8 = 0x94;
    pub const op_zbc_in: u8 = 0x95;
    pub const op_service_action_in: u8 = 0x9E;

    pub const sa_read_capacity16: u8 = 0x10;
    pub const sa_report_zones: u8 = 0x00;
    pub const sa_close_zone: u8 = 0x01;
    pub const sa_finish_zone: u8 = 0x02;
    pub const sa_open_zone: u8 = 0x03;
    pub const sa_reset_wp: u8 = 0x04;

    pub const vpd_block_device_chars: u8 = 0xB1;
    pub const vpd_zoned_block_device_chars: u8 = 0xB6;

    pub const pdt_direct_access: u8 = 0x00;
    pub const pdt_host_managed: u8 = 0x14;

    pub const status_good: u8 = 0x00;
    pub const status_check_condition: u8 = 0x02;

    pub const report_zones_header_size: usize = 64;
    pub const report_zones_desc_size: usize = 64;

    pub const ScsiAddress = struct {
        port_buf: [32]u8 = @splat(0),
        port_len: usize = 0,
        path_id: u8 = 0,
        target_id: u8 = 0,
        lun: u8 = 0,

        pub fn portPath(self: *const ScsiAddress) []const u8 {
            return self.port_buf[0..self.port_len];
        }
    };

    pub fn isScsiAddressPath(path: []const u8) bool {
        if (!std.mem.startsWith(u8, path, "\\\\.\\")) return false;
        const rest = path[4..];
        return rest.len >= 5 and std.ascii.eqlIgnoreCase(rest[0..4], "scsi");
    }

    pub fn parseScsiAddressPath(path: []const u8) blockdev.Error!?ScsiAddress {
        if (!isScsiAddressPath(path)) return null;
        const rest = path[4..];
        var it = std.mem.splitScalar(u8, rest, ':');
        const port_part = it.next() orelse return blockdev.Error.InvalidPath;
        const p_str = it.next() orelse return blockdev.Error.InvalidPath;
        const t_str = it.next() orelse return blockdev.Error.InvalidPath;
        const l_str = it.next() orelse return blockdev.Error.InvalidPath;
        if (it.next() != null) return blockdev.Error.InvalidPath;
        if (port_part.len < 5) return blockdev.Error.InvalidPath;
        _ = std.fmt.parseUnsigned(u16, port_part[4..], 10) catch return blockdev.Error.InvalidPath;
        const pid = std.fmt.parseUnsigned(u8, p_str, 10) catch return blockdev.Error.InvalidPath;
        const tid = std.fmt.parseUnsigned(u8, t_str, 10) catch return blockdev.Error.InvalidPath;
        const lun = std.fmt.parseUnsigned(u8, l_str, 10) catch return blockdev.Error.InvalidPath;
        var out: ScsiAddress = .{ .path_id = pid, .target_id = tid, .lun = lun };
        const full = std.fmt.bufPrint(&out.port_buf, "\\\\.\\{s}:", .{port_part}) catch return blockdev.Error.InvalidPath;
        out.port_len = full.len;
        return out;
    }

    pub fn buildInquiryCdb(alloc_len: u16) [6]u8 {
        var cdb: [6]u8 = @splat(0);
        cdb[0] = op_inquiry;
        std.mem.writeInt(u16, cdb[3..5], alloc_len, .big);
        return cdb;
    }

    pub fn buildInquiryVpdCdb(page_code: u8, alloc_len: u16) [6]u8 {
        var cdb: [6]u8 = @splat(0);
        cdb[0] = op_inquiry;
        cdb[1] = 0x01;
        cdb[2] = page_code;
        std.mem.writeInt(u16, cdb[3..5], alloc_len, .big);
        return cdb;
    }

    pub fn buildReadCapacity16Cdb(alloc_len: u32) [16]u8 {
        var cdb: [16]u8 = @splat(0);
        cdb[0] = op_service_action_in;
        cdb[1] = sa_read_capacity16;
        std.mem.writeInt(u32, cdb[10..14], alloc_len, .big);
        return cdb;
    }

    pub fn buildReportZonesCdb(start_lba: u64, alloc_len: u32, reporting_options: u8, partial: bool) [16]u8 {
        var cdb: [16]u8 = @splat(0);
        cdb[0] = op_zbc_in;
        cdb[1] = sa_report_zones;
        std.mem.writeInt(u64, cdb[2..10], start_lba, .big);
        std.mem.writeInt(u32, cdb[10..14], alloc_len, .big);
        cdb[14] = (reporting_options & 0x3F) | (if (partial) @as(u8, 0x80) else 0);
        return cdb;
    }

    pub fn buildZbcOutCdb(service_action: u8, zone_start_lba: u64, all: bool) [16]u8 {
        var cdb: [16]u8 = @splat(0);
        cdb[0] = op_zbc_out;
        cdb[1] = service_action & 0x1F;
        std.mem.writeInt(u64, cdb[2..10], zone_start_lba, .big);
        if (all) cdb[14] = 0x01;
        return cdb;
    }

    pub fn buildOpenZoneCdb(zone_start_lba: u64, all: bool) [16]u8 {
        return buildZbcOutCdb(sa_open_zone, zone_start_lba, all);
    }
    pub fn buildCloseZoneCdb(zone_start_lba: u64, all: bool) [16]u8 {
        return buildZbcOutCdb(sa_close_zone, zone_start_lba, all);
    }
    pub fn buildFinishZoneCdb(zone_start_lba: u64, all: bool) [16]u8 {
        return buildZbcOutCdb(sa_finish_zone, zone_start_lba, all);
    }
    pub fn buildResetWritePointerCdb(zone_start_lba: u64, all: bool) [16]u8 {
        return buildZbcOutCdb(sa_reset_wp, zone_start_lba, all);
    }

    pub fn buildRead16Cdb(lba: u64, num_blocks: u32) [16]u8 {
        var cdb: [16]u8 = @splat(0);
        cdb[0] = op_read16;
        std.mem.writeInt(u64, cdb[2..10], lba, .big);
        std.mem.writeInt(u32, cdb[10..14], num_blocks, .big);
        return cdb;
    }

    pub fn buildWrite16Cdb(lba: u64, num_blocks: u32, fua: bool) [16]u8 {
        var cdb: [16]u8 = @splat(0);
        cdb[0] = op_write16;
        if (fua) cdb[1] = 0x08;
        std.mem.writeInt(u64, cdb[2..10], lba, .big);
        std.mem.writeInt(u32, cdb[10..14], num_blocks, .big);
        return cdb;
    }

    pub fn buildSyncCache16Cdb() [16]u8 {
        var cdb: [16]u8 = @splat(0);
        cdb[0] = op_sync_cache16;
        return cdb;
    }

    pub const InquiryData = struct {
        pdt: u8,
        vendor: [8]u8,
        product: [16]u8,
        revision: [4]u8,
    };

    pub fn parseInquiry(buf: []const u8) blockdev.Error!InquiryData {
        if (buf.len < 36) return blockdev.Error.IoFailed;
        var res: InquiryData = .{
            .pdt = buf[0] & 0x1F,
            .vendor = undefined,
            .product = undefined,
            .revision = undefined,
        };
        @memcpy(&res.vendor, buf[8..16]);
        @memcpy(&res.product, buf[16..32]);
        @memcpy(&res.revision, buf[32..36]);
        return res;
    }

    pub fn parseVpdB1(buf: []const u8) blockdev.Error!u8 {
        if (buf.len < 12 or buf[1] != vpd_block_device_chars) return blockdev.Error.IoFailed;
        return (buf[8] >> 4) & 0x03;
    }

    pub const VpdB6 = struct {
        urswrz: bool,
        optimal_open_swp: u32,
        optimal_non_seq_swp: u32,
        max_open_swr: u32,
    };

    pub fn parseVpdB6(buf: []const u8) blockdev.Error!VpdB6 {
        if (buf.len < 20 or buf[1] != vpd_zoned_block_device_chars) return blockdev.Error.IoFailed;
        return .{
            .urswrz = (buf[4] & 0x01) != 0,
            .optimal_open_swp = std.mem.readInt(u32, buf[8..12], .big),
            .optimal_non_seq_swp = std.mem.readInt(u32, buf[12..16], .big),
            .max_open_swr = std.mem.readInt(u32, buf[16..20], .big),
        };
    }

    pub const ReadCapacity16 = struct {
        last_lba: u64,
        logical_block_length: u32,
        rc_basis: u8,

        pub fn totalBytes(self: ReadCapacity16) u64 {
            return (self.last_lba + 1) * @as(u64, self.logical_block_length);
        }
    };

    pub fn parseReadCapacity16(buf: []const u8) blockdev.Error!ReadCapacity16 {
        if (buf.len < 16) return blockdev.Error.IoFailed;
        const lbl = std.mem.readInt(u32, buf[8..12], .big);
        if (lbl < 512 or (lbl & (lbl - 1)) != 0) return blockdev.Error.IoFailed;
        return .{
            .last_lba = std.mem.readInt(u64, buf[0..8], .big),
            .logical_block_length = lbl,
            .rc_basis = (buf[12] >> 4) & 0x03,
        };
    }

    pub const ReportZonesResult = struct {
        zone_list_length: u32,
        same: u8,
        maximum_lba: u64,
        zones: []ZoneInfo,
    };

    pub fn parseReportZones(allocator: std.mem.Allocator, buf: []const u8, logical_block_bytes: u32) blockdev.Error!ReportZonesResult {
        if (buf.len < report_zones_header_size or logical_block_bytes == 0) return blockdev.Error.IoFailed;
        const list_len = std.mem.readInt(u32, buf[0..4], .big);
        const same = buf[4] & 0x0F;
        const max_lba = std.mem.readInt(u64, buf[8..16], .big);
        const avail = @min(buf.len - report_zones_header_size, @as(usize, list_len));
        const nr = avail / report_zones_desc_size;
        const zones = allocator.alloc(ZoneInfo, nr) catch return blockdev.Error.OutOfMemory;
        const blk: u64 = logical_block_bytes;
        for (0..nr) |i| {
            const d = buf[report_zones_header_size + i * report_zones_desc_size ..][0..report_zones_desc_size];
            const zt: ZoneType = switch (d[0] & 0x0F) {
                0x01 => .conventional,
                0x02 => .seq_write_required,
                0x03 => .seq_write_preferred,
                else => .seq_write_required,
            };
            const zc: ZoneCondition = switch ((d[1] >> 4) & 0x0F) {
                0x00 => .not_write_pointer,
                0x01 => .empty,
                0x02 => .implicit_open,
                0x03 => .explicit_open,
                0x04 => .closed,
                0x0D => .read_only,
                0x0E => .full,
                0x0F => .offline,
                else => .offline,
            };
            const len_lba = std.mem.readInt(u64, d[8..16], .big);
            const start_lba = std.mem.readInt(u64, d[16..24], .big);
            const wp_lba = std.mem.readInt(u64, d[24..32], .big);
            const start = start_lba * blk;
            const length = len_lba * blk;
            const wp = if (zt == .conventional or zc == .full) start + length else wp_lba * blk;
            zones[i] = .{
                .start = start,
                .length = length,
                .capacity = length,
                .write_pointer = wp,
                .zone_type = zt,
                .condition = zc,
            };
        }
        return .{ .zone_list_length = list_len, .same = same, .maximum_lba = max_lba, .zones = zones };
    }

    pub const Sense = struct {
        response_code: u8,
        sense_key: u8,
        asc: u8,
        ascq: u8,
    };

    pub fn parseSense(buf: []const u8) ?Sense {
        if (buf.len < 4) return null;
        const code = buf[0] & 0x7F;
        if (code == 0x70 or code == 0x71) {
            if (buf.len < 14) return null;
            return .{ .response_code = code, .sense_key = buf[2] & 0x0F, .asc = buf[12], .ascq = buf[13] };
        }
        if (code == 0x72 or code == 0x73) {
            return .{ .response_code = code, .sense_key = buf[1] & 0x0F, .asc = buf[2], .ascq = buf[3] };
        }
        return null;
    }

    pub fn mapSenseError(scsi_status: u8, sense_buf: []const u8) blockdev.Error!void {
        if (scsi_status == status_good) return;
        const s = parseSense(sense_buf) orelse return blockdev.Error.IoFailed;
        if (s.sense_key == 0x05) {
            if (s.asc == 0x21 and s.ascq == 0x04) return blockdev.Error.ZoneUnalignedWrite;
            if (s.asc == 0x21 and s.ascq == 0x05) return blockdev.Error.ZoneBoundaryViolation;
            if (s.asc == 0x21 and s.ascq == 0x06) return blockdev.Error.ZoneReadOnlyOrOffline;
            if (s.asc == 0x55 and s.ascq == 0x0E) return blockdev.Error.ZoneResourceLimit;
        }
        if (s.sense_key == 0x07 and s.asc == 0x27) return blockdev.Error.ZoneReadOnlyOrOffline;
        return blockdev.Error.IoFailed;
    }
};

// =========================================================================
// Windows Native SCSI ZBC Passthrough (IOCTL_SCSI_PASS_THROUGH_DIRECT)
// =========================================================================

pub const ScsiPassThroughDirect = extern struct {
    length: u16 = @sizeOf(ScsiPassThroughDirect),
    scsi_status: u8 = 0,
    path_id: u8 = 0,
    target_id: u8 = 0,
    lun: u8 = 0,
    cdb_length: u8 = 0,
    sense_info_length: u8 = 0,
    data_in: u8 = 0,
    _pad0: [3]u8 = @splat(0),
    data_transfer_length: u32 = 0,
    time_out_value: u32 = 30,
    _pad1: u32 = 0,
    data_buffer: usize = 0,
    sense_info_offset: u32 = 0,
    cdb: [16]u8 = @splat(0),
    _pad2: u32 = 0,
};

pub const ScsiPassThroughDirectWithBuf = extern struct {
    sptd: ScsiPassThroughDirect = .{},
    sense: [64]u8 = @splat(0),
};

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(ScsiPassThroughDirect) == 56);
        std.debug.assert(@offsetOf(ScsiPassThroughDirect, "data_buffer") == 24);
        std.debug.assert(@offsetOf(ScsiPassThroughDirect, "sense_info_offset") == 32);
        std.debug.assert(@offsetOf(ScsiPassThroughDirect, "cdb") == 36);
        std.debug.assert(@offsetOf(ScsiPassThroughDirectWithBuf, "sense") == 56);
    }
}

pub const WindowsZbcDevice = struct {
    const IOCTL_SCSI_PASS_THROUGH_DIRECT: u32 = 0x0004D014;
    const SCSI_IOCTL_DATA_OUT: u8 = 0;
    const SCSI_IOCTL_DATA_IN: u8 = 1;
    const SCSI_IOCTL_DATA_UNSPECIFIED: u8 = 2;
    const MAX_TRANSFER: usize = 512 * 1024;
    const HANDLE = if (builtin.os.tag == .windows) std.os.windows.HANDLE else *anyopaque;
    const INVALID_HANDLE: HANDLE = @ptrFromInt(std.math.maxInt(usize));

    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    handle: HANDLE = INVALID_HANDLE,
    addr: scsi.ScsiAddress = .{},
    has_addr: bool = false,
    dev_size: u64 = 0,
    sector_size: usize = 4096,
    read_only: bool = true,
    info: ZonedInfo = .{},

    extern "kernel32" fn DeviceIoControl(
        hDevice: HANDLE,
        dwIoControlCode: u32,
        lpInBuffer: ?*const anyopaque,
        nInBufferSize: u32,
        lpOutBuffer: ?*anyopaque,
        nOutBufferSize: u32,
        lpBytesReturned: ?*u32,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) i32;

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) blockdev.Error!*WindowsZbcDevice {
        if (comptime builtin.os.tag != .windows) return blockdev.Error.OpenFailed;
        const parsed_addr = try scsi.parseScsiAddressPath(path);
        const open_path = if (parsed_addr) |*a| a.portPath() else path;

        const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, open_path) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(w);
        const h = WinFs.CreateFileW(
            w.ptr,
            WinFs.GENERIC_READ | WinFs.GENERIC_WRITE,
            WinFs.FILE_SHARE_READ | WinFs.FILE_SHARE_WRITE,
            null,
            WinFs.OPEN_EXISTING,
            0,
            null,
        );
        if (h == WinFs.INVALID_HANDLE_VALUE) return blockdev.Error.OpenFailed;

        const self = allocator.create(WindowsZbcDevice) catch {
            _ = WinFs.CloseHandle(h);
            return blockdev.Error.OutOfMemory;
        };
        self.* = .{
            .allocator = allocator,
            .handle = h,
            .addr = parsed_addr orelse .{},
            .has_addr = parsed_addr != null,
            .read_only = read_only,
        };
        self.probeGeometry() catch |err| {
            self.destroy();
            return err;
        };
        return self;
    }

    fn execScsiLocked(self: *WindowsZbcDevice, cdb: []const u8, data_in: u8, data_buf: []u8) blockdev.Error!void {
        if (comptime builtin.os.tag != .windows) return blockdev.Error.IoFailed;
        if (self.handle == INVALID_HANDLE) return blockdev.Error.IoFailed;
        var req: ScsiPassThroughDirectWithBuf = .{};
        req.sptd.length = @sizeOf(ScsiPassThroughDirect);
        if (self.has_addr) {
            req.sptd.path_id = self.addr.path_id;
            req.sptd.target_id = self.addr.target_id;
            req.sptd.lun = self.addr.lun;
        }
        req.sptd.cdb_length = @intCast(cdb.len);
        req.sptd.sense_info_length = req.sense.len;
        req.sptd.data_in = data_in;
        req.sptd.data_transfer_length = @intCast(data_buf.len);
        req.sptd.time_out_value = 30;
        req.sptd.sense_info_offset = @offsetOf(ScsiPassThroughDirectWithBuf, "sense");
        if (data_buf.len > 0) req.sptd.data_buffer = @intFromPtr(data_buf.ptr);
        @memcpy(req.sptd.cdb[0..cdb.len], cdb);

        var returned: u32 = 0;
        const req_sz: u32 = @sizeOf(ScsiPassThroughDirectWithBuf);
        if (DeviceIoControl(self.handle, IOCTL_SCSI_PASS_THROUGH_DIRECT, &req, req_sz, &req, req_sz, &returned, null) == 0) {
            return blockdev.Error.IoFailed;
        }
        return scsi.mapSenseError(req.sptd.scsi_status, &req.sense);
    }

    fn probeGeometry(self: *WindowsZbcDevice) blockdev.Error!void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();

        var inq_buf: [96]u8 = @splat(0);
        const inq_cdb = scsi.buildInquiryCdb(inq_buf.len);
        try self.execScsiLocked(&inq_cdb, SCSI_IOCTL_DATA_IN, &inq_buf);
        const inq = try scsi.parseInquiry(&inq_buf);

        var model: ZonedModel = .none;
        if (inq.pdt == scsi.pdt_host_managed) {
            model = .host_managed;
        } else if (inq.pdt == scsi.pdt_direct_access) {
            var b1_buf: [64]u8 = @splat(0);
            const b1_cdb = scsi.buildInquiryVpdCdb(scsi.vpd_block_device_chars, b1_buf.len);
            if (self.execScsiLocked(&b1_cdb, SCSI_IOCTL_DATA_IN, &b1_buf)) |_| {
                if ((scsi.parseVpdB1(&b1_buf) catch 0) == 0x01) model = .host_aware;
            } else |_| {}
        }
        if (model == .none) return blockdev.Error.NotZoned;

        var max_open: u32 = 0;
        var b6_buf: [64]u8 = @splat(0);
        const b6_cdb = scsi.buildInquiryVpdCdb(scsi.vpd_zoned_block_device_chars, b6_buf.len);
        if (self.execScsiLocked(&b6_cdb, SCSI_IOCTL_DATA_IN, &b6_buf)) |_| {
            if (scsi.parseVpdB6(&b6_buf)) |b6| {
                if (b6.max_open_swr != 0xFFFFFFFF) max_open = b6.max_open_swr;
            } else |_| {}
        } else |_| {}

        var rc_buf: [32]u8 = @splat(0);
        const rc_cdb = scsi.buildReadCapacity16Cdb(rc_buf.len);
        try self.execScsiLocked(&rc_cdb, SCSI_IOCTL_DATA_IN, &rc_buf);
        const rc = try scsi.parseReadCapacity16(&rc_buf);
        self.sector_size = rc.logical_block_length;
        self.dev_size = rc.totalBytes();

        const rz_len = scsi.report_zones_header_size + scsi.report_zones_desc_size * 64;
        const rz_buf = self.allocator.alloc(u8, rz_len) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(rz_buf);
        @memset(rz_buf, 0);
        const rz_cdb = scsi.buildReportZonesCdb(0, @intCast(rz_len), 0, true);
        try self.execScsiLocked(&rz_cdb, SCSI_IOCTL_DATA_IN, rz_buf);
        const rz = try scsi.parseReportZones(self.allocator, rz_buf, rc.logical_block_length);
        defer self.allocator.free(rz.zones);
        if (rz.zones.len == 0) return blockdev.Error.IoFailed;

        const zone_size = rz.zones[0].length;
        if (zone_size == 0 or (zone_size & (zone_size - 1)) != 0) return blockdev.Error.IoFailed;
        const nr_zones: u32 = @intCast((self.dev_size + zone_size - 1) / zone_size);
        self.info = .{
            .model = model,
            .zone_size = zone_size,
            .num_zones = nr_zones,
            .max_open_zones = max_open,
            .max_active_zones = 0,
            .emulated = false,
        };
    }

    pub fn device(self: *WindowsZbcDevice) blockdev.Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *WindowsZbcDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (comptime builtin.os.tag == .windows) {
            if (self.handle != INVALID_HANDLE) {
                _ = WinFs.CloseHandle(self.handle);
                self.handle = INVALID_HANDLE;
            }
        }
    }

    pub fn destroy(self: *WindowsZbcDevice) void {
        self.close();
        self.allocator.destroy(self);
    }

    const zoned_vtable: ZonedVTable = .{
        .zonedInfo = zonedInfoImpl,
        .reportZones = reportZonesImpl,
        .resetZone = resetZoneImpl,
        .openZone = openZoneImpl,
        .closeZone = closeZoneImpl,
        .finishZone = finishZoneImpl,
        .zoneAppend = zoneAppendImpl,
    };

    const vtable: blockdev.Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
        .zoned = &zoned_vtable,
    };

    fn zonedInfoImpl(ctx: *anyopaque) ZonedInfo {
        const self: *WindowsZbcDevice = @ptrCast(@alignCast(ctx));
        return self.info;
    }

    fn reportZonesImpl(ctx: *anyopaque, allocator: std.mem.Allocator, start_byte: u64, max_zones: u32) blockdev.Error![]ZoneInfo {
        const self: *WindowsZbcDevice = @ptrCast(@alignCast(ctx));
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const target: u32 = if (max_zones == 0 or max_zones > self.info.num_zones) self.info.num_zones else max_zones;
        var out: std.ArrayList(ZoneInfo) = .empty;
        errdefer out.deinit(allocator);
        var cur_lba = start_byte / @as(u64, self.sector_size);
        const max_lba = self.dev_size / @as(u64, self.sector_size);
        const batch: u32 = 256;
        const buf = self.allocator.alloc(u8, scsi.report_zones_header_size + scsi.report_zones_desc_size * batch) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(buf);

        while (out.items.len < target and cur_lba < max_lba) {
            const want: u32 = @min(target - @as(u32, @intCast(out.items.len)), batch);
            const alloc_len: u32 = @intCast(scsi.report_zones_header_size + scsi.report_zones_desc_size * want);
            const cdb = scsi.buildReportZonesCdb(cur_lba, alloc_len, 0, true);
            try self.execScsiLocked(&cdb, SCSI_IOCTL_DATA_IN, buf[0..alloc_len]);
            const res = try scsi.parseReportZones(self.allocator, buf[0..alloc_len], @intCast(self.sector_size));
            defer self.allocator.free(res.zones);
            if (res.zones.len == 0) break;
            for (res.zones) |z| {
                if (out.items.len >= target) break;
                out.append(allocator, z) catch return blockdev.Error.OutOfMemory;
            }
            const last = res.zones[res.zones.len - 1];
            cur_lba = (last.start + last.length) / @as(u64, self.sector_size);
        }
        return out.toOwnedSlice(allocator) catch return blockdev.Error.OutOfMemory;
    }

    fn execZoneMgmt(self: *WindowsZbcDevice, sa: u8, zone_start: u64) blockdev.Error!void {
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (zone_start % self.info.zone_size != 0) return blockdev.Error.ZoneUnalignedWrite;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const cdb = scsi.buildZbcOutCdb(sa, zone_start / @as(u64, self.sector_size), false);
        var empty_buf: [0]u8 = .{};
        return self.execScsiLocked(&cdb, SCSI_IOCTL_DATA_UNSPECIFIED, &empty_buf);
    }

    fn resetZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).execZoneMgmt(scsi.sa_reset_wp, zone_start);
    }
    fn openZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).execZoneMgmt(scsi.sa_open_zone, zone_start);
    }
    fn closeZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).execZoneMgmt(scsi.sa_close_zone, zone_start);
    }
    fn finishZoneImpl(ctx: *anyopaque, zone_start: u64) blockdev.Error!void {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).execZoneMgmt(scsi.sa_finish_zone, zone_start);
    }

    fn zoneAppendImpl(ctx: *anyopaque, zone_start: u64, data: []const u8) blockdev.Error!u64 {
        const self: *WindowsZbcDevice = @ptrCast(@alignCast(ctx));
        const zones = try reportZonesImpl(ctx, self.allocator, zone_start, 1);
        defer self.allocator.free(zones);
        if (zones.len == 0 or zones[0].start != zone_start) return blockdev.Error.OutOfBounds;
        const wp = zones[0].write_pointer;
        _ = try writeAtImpl(ctx, data, wp);
        return wp;
    }

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) blockdev.Error!usize {
        const self: *WindowsZbcDevice = @ptrCast(@alignCast(ctx));
        if (buf.len == 0) return 0;
        if (off > self.dev_size or buf.len > self.dev_size - off) return blockdev.Error.OutOfBounds;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const ss: u64 = self.sector_size;
        const aligned_off = (off / ss) * ss;
        const end = off + buf.len;
        const aligned_end = ((end + ss - 1) / ss) * ss;
        const total = aligned_end - aligned_off;
        const bounce = self.allocator.alloc(u8, @intCast(@min(total, MAX_TRANSFER))) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(bounce);

        var done: u64 = 0;
        while (done < total) {
            const step: usize = @intCast(@min(total - done, bounce.len));
            const lba = (aligned_off + done) / ss;
            const blks: u32 = @intCast(step / self.sector_size);
            const cdb = scsi.buildRead16Cdb(lba, blks);
            try self.execScsiLocked(&cdb, SCSI_IOCTL_DATA_IN, bounce[0..step]);
            const cs = aligned_off + done;
            const ce = cs + step;
            const ovs = @max(cs, off);
            const ove = @min(ce, end);
            if (ove > ovs) {
                @memcpy(buf[@intCast(ovs - off) .. @intCast(ove - off)], bounce[@intCast(ovs - cs) .. @intCast(ove - cs)]);
            }
            done += step;
        }
        return buf.len;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) blockdev.Error!usize {
        const self: *WindowsZbcDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (data.len == 0) return 0;
        if (off > self.dev_size or data.len > self.dev_size - off) return blockdev.Error.OutOfBounds;
        const ss: u64 = self.sector_size;
        if (off % ss != 0 or data.len % ss != 0) return blockdev.Error.ZoneUnalignedWrite;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const bounce = self.allocator.alloc(u8, @min(data.len, MAX_TRANSFER)) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(bounce);

        var done: usize = 0;
        while (done < data.len) {
            const step = @min(data.len - done, bounce.len);
            @memcpy(bounce[0..step], data[done .. done + step]);
            const lba = (off + done) / ss;
            const blks: u32 = @intCast(step / self.sector_size);
            const cdb = scsi.buildWrite16Cdb(lba, blks, false);
            try self.execScsiLocked(&cdb, SCSI_IOCTL_DATA_OUT, bounce[0..step]);
            done += step;
        }
        return data.len;
    }

    fn discardImpl(_: *anyopaque, _: u64, _: u64) blockdev.Error!void {}
    fn sizeImpl(ctx: *anyopaque) u64 {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).dev_size;
    }
    fn sectorSizeImpl(ctx: *anyopaque) usize {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).sector_size;
    }
    fn readOnlyImpl(ctx: *anyopaque) bool {
        return @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).read_only;
    }
    fn syncImpl(ctx: *anyopaque) blockdev.Error!void {
        const self: *WindowsZbcDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const cdb = scsi.buildSyncCache16Cdb();
        var empty_buf: [0]u8 = .{};
        return self.execScsiLocked(&cdb, SCSI_IOCTL_DATA_UNSPECIFIED, &empty_buf);
    }
    fn closeImpl(ctx: *anyopaque) void {
        @as(*WindowsZbcDevice, @ptrCast(@alignCast(ctx))).close();
    }
};

// =========================================================================
// Layer 1 Unit Tests (EmulatedZonedDevice strict semantics + SCSI ZBC Codec)
// =========================================================================

test "EmulatedZonedDevice strict hardware semantics" {
    const allocator = std.testing.allocator;
    const zone_size: u64 = 64 * 1024;
    const sector_size: usize = 4096;
    const emu = try EmulatedZonedDevice.createMemory(allocator, zone_size * 6, .{
        .model = .host_managed,
        .zone_size = zone_size,
        .sector_size = sector_size,
        .conv_zones = 1,
        .max_open_zones = 2,
        .max_active_zones = 3,
    });
    defer emu.destroy();
    const dev = emu.device();

    var buf4k: [4096]u8 = @splat(0xAB);
    _ = try dev.writeAt(&buf4k, 16 * 1024);
    _ = try dev.writeAt(&buf4k, 0);

    var buf8k: [8192]u8 = @splat(0);
    try std.testing.expectError(blockdev.Error.ZoneBoundaryViolation, dev.writeAt(&buf8k, zone_size - sector_size));

    const z1 = zone_size;
    try std.testing.expectError(blockdev.Error.ZoneUnalignedWrite, dev.writeAt(&buf4k, z1 + 512));
    var buf512: [512]u8 = @splat(0);
    try std.testing.expectError(blockdev.Error.ZoneUnalignedWrite, dev.writeAt(&buf512, z1));
    try std.testing.expectError(blockdev.Error.ZoneUnalignedWrite, dev.writeAt(&buf4k, z1 + sector_size));

    var p1: [4096]u8 = @splat(0x11);
    _ = try dev.writeAt(&p1, z1);
    try std.testing.expectError(blockdev.Error.ZoneUnalignedWrite, dev.writeAt(&p1, z1));

    // URSWRZ zero-fill past WP
    var rd: [8192]u8 = @splat(0xFF);
    _ = try dev.readAt(&rd, z1);
    try std.testing.expectEqualSlices(u8, &p1, rd[0..4096]);
    var zeros: [4096]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &zeros, rd[4096..8192]);

    // ZoneAppend
    var p2: [4096]u8 = @splat(0x22);
    const app_off = try dev.zoneAppend(z1, &p2);
    try std.testing.expectEqual(z1 + sector_size, app_off);

    // MaxOpenZones=2 and MaxActiveZones=3
    const z2 = 2 * zone_size;
    const z3 = 3 * zone_size;
    const z4 = 4 * zone_size;
    _ = try dev.writeAt(&p1, z2);
    try std.testing.expectError(blockdev.Error.ZoneResourceLimit, dev.writeAt(&p1, z3));
    try dev.closeZone(z2);
    _ = try dev.writeAt(&p1, z3);
    try dev.closeZone(z3);
    try std.testing.expectError(blockdev.Error.ZoneResourceLimit, dev.openZone(z4));
    try dev.finishZone(z3);
    try std.testing.expectError(blockdev.Error.ZoneReadOnlyOrOffline, dev.writeAt(&p1, z3));
    _ = try dev.writeAt(&p1, z4);

    // ResetZone clears WP & zeroes data
    try dev.resetZone(z1);
    const zrep = try dev.reportZones(allocator, z1, 1);
    defer allocator.free(zrep);
    try std.testing.expectEqual(ZoneCondition.empty, zrep[0].condition);
    try std.testing.expectEqual(z1, zrep[0].write_pointer);
}

test "SCSI ZBC codec CDB, response parsing, and Sense error mapping" {
    const allocator = std.testing.allocator;
    const addr = (try scsi.parseScsiAddressPath("\\\\.\\Scsi2:0:1:3")).?;
    try std.testing.expectEqualStrings("\\\\.\\Scsi2:", addr.portPath());
    try std.testing.expectEqual(@as(u8, 0), addr.path_id);
    try std.testing.expectEqual(@as(u8, 1), addr.target_id);
    try std.testing.expectEqual(@as(u8, 3), addr.lun);
    try std.testing.expect((try scsi.parseScsiAddressPath("\\\\.\\PhysicalDrive0")) == null);
    try std.testing.expectError(blockdev.Error.InvalidPath, scsi.parseScsiAddressPath("\\\\.\\Scsi2:bad"));

    const inq_cdb = scsi.buildInquiryCdb(96);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x00, 0x00, 0x00, 96, 0x00 }, &inq_cdb);
    const b1_cdb = scsi.buildInquiryVpdCdb(0xB1, 64);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x01, 0xB1, 0x00, 64, 0x00 }, &b1_cdb);
    const rz_cdb = scsi.buildReportZonesCdb(0x80000, 4096, 0x01, true);
    try std.testing.expectEqual(@as(u8, 0x95), rz_cdb[0]);
    try std.testing.expectEqual(@as(u64, 0x80000), std.mem.readInt(u64, rz_cdb[2..10], .big));
    try std.testing.expectEqual(@as(u8, 0x81), rz_cdb[14]);
    try std.testing.expectEqual(@as(u8, 0x01), scsi.buildCloseZoneCdb(0x1000, false)[1]);
    try std.testing.expectEqual(@as(u8, 0x02), scsi.buildFinishZoneCdb(0x1000, false)[1]);
    try std.testing.expectEqual(@as(u8, 0x03), scsi.buildOpenZoneCdb(0x1000, false)[1]);
    try std.testing.expectEqual(@as(u8, 0x04), scsi.buildResetWritePointerCdb(0x1000, true)[1]);
    try std.testing.expectEqual(@as(u8, 0x01), scsi.buildResetWritePointerCdb(0x1000, true)[14]);

    var rc_resp: [32]u8 = @splat(0);
    std.mem.writeInt(u64, rc_resp[0..8], 65535, .big);
    std.mem.writeInt(u32, rc_resp[8..12], 4096, .big);
    const rc = try scsi.parseReadCapacity16(&rc_resp);
    try std.testing.expectEqual(@as(u64, 256 * 1024 * 1024), rc.totalBytes());

    var rz_resp: [64 + 128]u8 = @splat(0);
    std.mem.writeInt(u32, rz_resp[0..4], 128, .big);
    rz_resp[64] = 0x01;
    std.mem.writeInt(u64, rz_resp[64 + 8 .. 64 + 16], 4096, .big);
    rz_resp[128] = 0x02;
    rz_resp[129] = 0x20;
    std.mem.writeInt(u64, rz_resp[128 + 8 .. 128 + 16], 4096, .big);
    std.mem.writeInt(u64, rz_resp[128 + 16 .. 128 + 24], 4096, .big);
    std.mem.writeInt(u64, rz_resp[128 + 24 .. 128 + 32], 4100, .big);
    const rz = try scsi.parseReportZones(allocator, &rz_resp, 4096);
    defer allocator.free(rz.zones);
    try std.testing.expectEqual(@as(usize, 2), rz.zones.len);
    try std.testing.expectEqual(ZoneType.conventional, rz.zones[0].zone_type);
    try std.testing.expectEqual(ZoneCondition.implicit_open, rz.zones[1].condition);
    try std.testing.expectEqual(@as(u64, 16 * 1024 * 1024 + 16 * 1024), rz.zones[1].write_pointer);

    var fixed_unaligned: [18]u8 = @splat(0);
    fixed_unaligned[0] = 0x70;
    fixed_unaligned[2] = 0x05;
    fixed_unaligned[12] = 0x21;
    fixed_unaligned[13] = 0x04;
    try std.testing.expectError(blockdev.Error.ZoneUnalignedWrite, scsi.mapSenseError(scsi.status_check_condition, &fixed_unaligned));
    try std.testing.expectError(blockdev.Error.ZoneResourceLimit, scsi.mapSenseError(scsi.status_check_condition, &[_]u8{ 0x72, 0x05, 0x55, 0x0E }));
    try std.testing.expectError(blockdev.Error.ZoneBoundaryViolation, scsi.mapSenseError(scsi.status_check_condition, &[_]u8{ 0x72, 0x05, 0x21, 0x05 }));
    try std.testing.expectError(blockdev.Error.ZoneReadOnlyOrOffline, scsi.mapSenseError(scsi.status_check_condition, &[_]u8{ 0x72, 0x07, 0x27, 0x00 }));
}
