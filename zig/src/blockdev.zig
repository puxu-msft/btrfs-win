const std = @import("std");
const builtin = @import("builtin");
const vhdx = @import("vhdx.zig");
const partition = @import("partition.zig");
pub const zoned_dev = @import("zoned_dev.zig");

pub const default_sector_size: usize = 512;

pub const Error = error{
    ReadOnly,
    OutOfBounds,
    IoFailed,
    OpenFailed,
    InvalidPath,
    PartitionNotFound,
    MultipleBtrfsPartitions,
    InvalidPartitionTable,
    ZoneUnalignedWrite,
    ZoneBoundaryViolation,
    ZoneReadOnlyOrOffline,
    ZoneResourceLimit,
    NotZoned,
    OutOfMemory,
};

/// Lightweight reader-writer lock (native Win32 SRWLOCK on Windows, atomic spin RwLock on non-Windows).
pub const RwLock = if (builtin.os.tag == .windows) struct {
    const WinSrwLock = extern struct {
        ptr: ?*anyopaque = null,
    };

    lock: WinSrwLock = .{},

    extern "kernel32" fn AcquireSRWLockShared(lock: *WinSrwLock) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockShared(lock: *WinSrwLock) callconv(.winapi) void;
    extern "kernel32" fn AcquireSRWLockExclusive(lock: *WinSrwLock) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(lock: *WinSrwLock) callconv(.winapi) void;

    pub fn lockShared(self: *RwLock) void {
        AcquireSRWLockShared(&self.lock);
    }

    pub fn unlockShared(self: *RwLock) void {
        ReleaseSRWLockShared(&self.lock);
    }

    pub fn lockExclusive(self: *RwLock) void {
        AcquireSRWLockExclusive(&self.lock);
    }

    pub fn unlockExclusive(self: *RwLock) void {
        ReleaseSRWLockExclusive(&self.lock);
    }
} else struct {
    const writer_bit: u32 = 1 << 31;
    state: std.atomic.Value(u32) = .init(0),

    pub fn lockShared(self: *@This()) void {
        while (true) {
            const cur = self.state.load(.acquire);
            if ((cur & writer_bit) == 0) {
                if (self.state.cmpxchgWeak(cur, cur + 1, .acquire, .monotonic) == null) return;
            }
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockShared(self: *@This()) void {
        _ = self.state.fetchSub(1, .release);
    }

    pub fn lockExclusive(self: *@This()) void {
        while (self.state.cmpxchgWeak(0, writer_bit, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockExclusive(self: *@This()) void {
        self.state.store(0, .release);
    }
};

/// Zero-allocation cross-platform condition variable paired with `RwLock` (exclusive mode).
/// Uses native Win32 CONDITION_VARIABLE on Windows and futex wait/wake on Linux.
pub const CondVar = if (builtin.os.tag == .windows) struct {
    const WinCondVar = extern struct {
        ptr: ?*anyopaque = null,
    };
    cv: WinCondVar = .{},

    extern "kernel32" fn SleepConditionVariableSRW(
        cond_var: *WinCondVar,
        srw_lock: *anyopaque,
        dwMilliseconds: u32,
        flags: u32,
    ) callconv(.winapi) i32;
    extern "kernel32" fn WakeConditionVariable(cond_var: *WinCondVar) callconv(.winapi) void;
    extern "kernel32" fn WakeAllConditionVariable(cond_var: *WinCondVar) callconv(.winapi) void;

    pub fn wait(self: *CondVar, lock: *RwLock) void {
        _ = SleepConditionVariableSRW(&self.cv, &lock.lock, 0xFFFFFFFF, 0);
    }

    pub fn timedWaitMs(self: *CondVar, lock: *RwLock, timeout_ms: u32) bool {
        return SleepConditionVariableSRW(&self.cv, &lock.lock, timeout_ms, 0) != 0;
    }

    pub fn signal(self: *CondVar) void {
        WakeConditionVariable(&self.cv);
    }

    pub fn broadcast(self: *CondVar) void {
        WakeAllConditionVariable(&self.cv);
    }
} else struct {
    seq: std.atomic.Value(u32) = .init(0),

    pub fn wait(self: *CondVar, lock: *RwLock) void {
        const s = self.seq.load(.acquire);
        lock.unlockExclusive();
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.futex_3arg(&self.seq.raw, .{ .cmd = .WAIT, .private = true }, s);
        } else {
            while (self.seq.load(.acquire) == s) std.atomic.spinLoopHint();
        }
        lock.lockExclusive();
    }

    pub fn timedWaitMs(self: *CondVar, lock: *RwLock, timeout_ms: u32) bool {
        const s = self.seq.load(.acquire);
        lock.unlockExclusive();
        if (comptime builtin.os.tag == .linux) {
            const ts: std.os.linux.timespec = .{
                .sec = @intCast(timeout_ms / 1000),
                .nsec = @intCast((timeout_ms % 1000) * 1_000_000),
            };
            _ = std.os.linux.futex_4arg(&self.seq.raw, .{ .cmd = .WAIT, .private = true }, s, &ts);
        } else {
            var i: usize = 0;
            while (self.seq.load(.acquire) == s and i < 1000) : (i += 1) std.atomic.spinLoopHint();
        }
        lock.lockExclusive();
        return self.seq.load(.acquire) != s;
    }

    pub fn signal(self: *CondVar) void {
        _ = self.seq.fetchAdd(1, .release);
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.futex_3arg(&self.seq.raw, .{ .cmd = .WAKE, .private = true }, 1);
        }
    }

    pub fn broadcast(self: *CondVar) void {
        _ = self.seq.fetchAdd(1, .release);
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.futex_3arg(&self.seq.raw, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
        }
    }
};

/// Abstract block device interface (vtable-backed so FileDevice, WindowsRawDevice, and MemoryDevice are interchangeable).
pub const Device = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        readAt: *const fn (ctx: *anyopaque, buf: []u8, off: u64) Error!usize,
        writeAt: *const fn (ctx: *anyopaque, data: []const u8, off: u64) Error!usize,
        discard: *const fn (ctx: *anyopaque, off: u64, len: u64) Error!void,
        size: *const fn (ctx: *anyopaque) u64,
        sectorSize: *const fn (ctx: *anyopaque) usize,
        readOnly: *const fn (ctx: *anyopaque) bool,
        sync: *const fn (ctx: *anyopaque) Error!void,
        close: *const fn (ctx: *anyopaque) void,
        zoned: ?*const zoned_dev.ZonedVTable = null,
    };

    pub fn readAt(self: Device, buf: []u8, off: u64) Error!usize {
        return self.vtable.readAt(self.ptr, buf, off);
    }

    pub fn writeAt(self: Device, data: []const u8, off: u64) Error!usize {
        return self.vtable.writeAt(self.ptr, data, off);
    }

    pub fn discard(self: Device, off: u64, len: u64) Error!void {
        return self.vtable.discard(self.ptr, off, len);
    }

    pub fn size(self: Device) u64 {
        return self.vtable.size(self.ptr);
    }

    pub fn sectorSize(self: Device) usize {
        return self.vtable.sectorSize(self.ptr);
    }

    pub fn readOnly(self: Device) bool {
        return self.vtable.readOnly(self.ptr);
    }

    pub fn sync(self: Device) Error!void {
        return self.vtable.sync(self.ptr);
    }

    pub fn close(self: Device) void {
        self.vtable.close(self.ptr);
    }

    pub fn isZoned(self: Device) bool {
        if (self.vtable.zoned) |zv| {
            return zv.zonedInfo(self.ptr).model != .none;
        }
        return false;
    }

    pub fn zonedInfo(self: Device) ?zoned_dev.ZonedInfo {
        if (self.vtable.zoned) |zv| {
            const zi = zv.zonedInfo(self.ptr);
            if (zi.model != .none) return zi;
        }
        return null;
    }

    pub fn reportZones(self: Device, allocator: std.mem.Allocator, start_byte: u64, max_zones: u32) Error![]zoned_dev.ZoneInfo {
        const zv = self.vtable.zoned orelse return Error.NotZoned;
        return zv.reportZones(self.ptr, allocator, start_byte, max_zones);
    }

    pub fn resetZone(self: Device, zone_start: u64) Error!void {
        const zv = self.vtable.zoned orelse return Error.NotZoned;
        return zv.resetZone(self.ptr, zone_start);
    }

    pub fn openZone(self: Device, zone_start: u64) Error!void {
        const zv = self.vtable.zoned orelse return Error.NotZoned;
        return zv.openZone(self.ptr, zone_start);
    }

    pub fn closeZone(self: Device, zone_start: u64) Error!void {
        const zv = self.vtable.zoned orelse return Error.NotZoned;
        return zv.closeZone(self.ptr, zone_start);
    }

    pub fn finishZone(self: Device, zone_start: u64) Error!void {
        const zv = self.vtable.zoned orelse return Error.NotZoned;
        return zv.finishZone(self.ptr, zone_start);
    }

    pub fn zoneAppend(self: Device, zone_start: u64, data: []const u8) Error!u64 {
        const zv = self.vtable.zoned orelse return Error.NotZoned;
        return zv.zoneAppend(self.ptr, zone_start, data);
    }
};

pub fn isRawDevicePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "\\\\.\\") or std.mem.startsWith(u8, path, "\\\\?\\");
}

// Win32 kernel32 declarations for direct file & raw disk I/O (zero external C dependencies).
const HANDLE = if (builtin.os.tag == .windows) std.os.windows.HANDLE else *anyopaque;
const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
const DWORD = u32;
const BOOL = i32;
const GENERIC_READ: DWORD = 0x80000000;
const GENERIC_WRITE: DWORD = 0x40000000;
const FILE_SHARE_READ: DWORD = 0x00000001;
const FILE_SHARE_WRITE: DWORD = 0x00000002;
const OPEN_EXISTING: DWORD = 3;
const FILE_ATTRIBUTE_NORMAL: DWORD = 0x00000080;
const FILE_FLAG_NO_BUFFERING: DWORD = 0x20000000;
const FILE_FLAG_WRITE_THROUGH: DWORD = 0x80000000;
const FILE_BEGIN: DWORD = 0;

const IOCTL_DISK_GET_DRIVE_GEOMETRY_EX: DWORD = 0x000700a0;
const IOCTL_DISK_GET_LENGTH_INFO: DWORD = 0x0007405c;
const FSCTL_SET_SPARSE: DWORD = 0x000900c4;
const FSCTL_SET_ZERO_DATA: DWORD = 0x000980c8;
const IOCTL_STORAGE_MANAGE_DATA_SET_ATTRIBUTES: DWORD = 0x002d5140;

const FileZeroDataInformation = extern struct {
    file_offset: i64,
    beyond_final_zero: i64,
};

const DeviceManageDataSetAttributes = extern struct {
    size: u32 = @sizeOf(DeviceManageDataSetAttributes),
    action: u32 = 1, // DeviceDsmAction_Trim
    flags: u32 = 0,
    parameter_block_offset: u32 = 0,
    parameter_block_length: u32 = 0,
    data_set_ranges_offset: u32 = @sizeOf(DeviceManageDataSetAttributes),
    data_set_ranges_length: u32 = @sizeOf(DeviceDataSetRange),
};

const DeviceDataSetRange = extern struct {
    starting_offset: i64,
    length_in_bytes: u64,
};

const TrimRequest = extern struct {
    hdr: DeviceManageDataSetAttributes = .{},
    range: DeviceDataSetRange,
};

const OVERLAPPED = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    h_event: ?HANDLE = null,
};

comptime {
    if (@sizeOf(usize) == 8) {
        std.debug.assert(@sizeOf(OVERLAPPED) == 32);
        std.debug.assert(@offsetOf(OVERLAPPED, "offset") == 16);
        std.debug.assert(@offsetOf(OVERLAPPED, "offset_high") == 20);
        std.debug.assert(@offsetOf(OVERLAPPED, "h_event") == 24);
    }
}

extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: DWORD,
    dwShareMode: DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: DWORD,
    dwFlagsAndAttributes: DWORD,
    hTemplateFile: ?HANDLE,
) callconv(.winapi) HANDLE;

extern "kernel32" fn ReadFile(
    hFile: HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: DWORD,
    lpNumberOfBytesRead: ?*DWORD,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;

extern "kernel32" fn WriteFile(
    hFile: HANDLE,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: DWORD,
    lpNumberOfBytesWritten: ?*DWORD,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) BOOL;

extern "kernel32" fn SetFilePointerEx(
    hFile: HANDLE,
    liDistanceToMove: i64,
    lpNewFilePointer: ?*i64,
    dwMoveMethod: DWORD,
) callconv(.winapi) BOOL;

extern "kernel32" fn GetFileSizeEx(
    hFile: HANDLE,
    lpFileSize: *i64,
) callconv(.winapi) BOOL;

extern "kernel32" fn GetFullPathNameW(
    lpFileName: [*:0]const u16,
    nBufferLength: DWORD,
    lpBuffer: ?[*]u16,
    lpFilePart: ?*?[*]u16,
) callconv(.winapi) DWORD;

pub fn canonicalizePathAlloc(allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    if (path.len == 0) return Error.InvalidPath;
    if (comptime builtin.os.tag == .windows) {
        const wpath = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return Error.InvalidPath;
        defer allocator.free(wpath);
        const needed = GetFullPathNameW(wpath.ptr, 0, null, null);
        if (needed == 0) return allocator.dupe(u8, path) catch return Error.OutOfMemory;
        const wbuf = allocator.alloc(u16, needed + 1) catch return Error.OutOfMemory;
        defer allocator.free(wbuf);
        const written = GetFullPathNameW(wpath.ptr, @intCast(wbuf.len), wbuf.ptr, null);
        if (written == 0 or written >= wbuf.len) return allocator.dupe(u8, path) catch return Error.OutOfMemory;
        return std.unicode.utf16LeToUtf8Alloc(allocator, wbuf[0..written]) catch return Error.OutOfMemory;
    } else {
        return std.fs.path.resolve(allocator, &.{path}) catch return Error.OutOfMemory;
    }
}

extern "kernel32" fn FlushFileBuffers(hFile: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;

extern "kernel32" fn DeviceIoControl(
    hDevice: HANDLE,
    dwIoControlCode: DWORD,
    lpInBuffer: ?*const anyopaque,
    nInBufferSize: DWORD,
    lpOutBuffer: ?*anyopaque,
    nOutBufferSize: DWORD,
    lpBytesReturned: ?*DWORD,
    lpOverlapped: ?*anyopaque,
) callconv(.winapi) BOOL;

/// Single-syscall positional read using synchronous HANDLE + stack OVERLAPPED offset.
/// Preserves host NTFS Cache Manager read-ahead and avoids ERROR_IO_PENDING + event overhead.
fn readPositionalExact(handle: HANDLE, buf: []u8, off: u64) Error!void {
    var total: usize = 0;
    while (total < buf.len) {
        const cur_off = off + total;
        const chunk: DWORD = @intCast(@min(buf.len - total, 0x40000000));
        var ov: OVERLAPPED = .{
            .offset = @truncate(cur_off),
            .offset_high = @truncate(cur_off >> 32),
        };
        var done: DWORD = 0;
        if (ReadFile(handle, buf[total..].ptr, chunk, &done, &ov) == 0) {
            return Error.IoFailed;
        }
        if (done == 0) return Error.IoFailed;
        total += done;
    }
}

/// Single-syscall positional write using synchronous HANDLE + stack OVERLAPPED offset.
fn writePositionalExact(handle: HANDLE, data: []const u8, off: u64) Error!void {
    var total: usize = 0;
    while (total < data.len) {
        const cur_off = off + total;
        const chunk: DWORD = @intCast(@min(data.len - total, 0x40000000));
        var ov: OVERLAPPED = .{
            .offset = @truncate(cur_off),
            .offset_high = @truncate(cur_off >> 32),
        };
        var done: DWORD = 0;
        if (WriteFile(handle, data[total..].ptr, chunk, &done, &ov) == 0) {
            return Error.IoFailed;
        }
        if (done == 0) return Error.IoFailed;
        total += done;
    }
}

fn utf8ToWideZ(allocator: std.mem.Allocator, s: []const u8) Error![:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, s) catch |err| switch (err) {
        error.OutOfMemory => return Error.OutOfMemory,
        else => return Error.InvalidPath,
    };
}

fn seekAndReadExact(handle: HANDLE, buf: []u8, off: u64) Error!void {
    if (SetFilePointerEx(handle, @intCast(off), null, FILE_BEGIN) == 0) {
        return Error.IoFailed;
    }
    var total: usize = 0;
    while (total < buf.len) {
        const chunk: DWORD = @intCast(@min(buf.len - total, 0x40000000));
        var done: DWORD = 0;
        if (ReadFile(handle, buf[total..].ptr, chunk, &done, null) == 0) {
            return Error.IoFailed;
        }
        if (done == 0) return Error.IoFailed;
        total += done;
    }
}

fn seekAndWriteExact(handle: HANDLE, data: []const u8, off: u64) Error!void {
    if (SetFilePointerEx(handle, @intCast(off), null, FILE_BEGIN) == 0) {
        return Error.IoFailed;
    }
    var total: usize = 0;
    while (total < data.len) {
        const chunk: DWORD = @intCast(@min(data.len - total, 0x40000000));
        var done: DWORD = 0;
        if (WriteFile(handle, data[total..].ptr, chunk, &done, null) == 0) {
            return Error.IoFailed;
        }
        if (done == 0) return Error.IoFailed;
        total += done;
    }
}

/// Owned handle wrapping a FileDevice, WindowsRawDevice, VhdxDevice, EmulatedZonedDevice, or WindowsZbcDevice.
pub const OpenedDevice = union(enum) {
    file: FileDevice,
    raw: WindowsRawDevice,
    vhdx: vhdx.VhdxDevice,
    zoned_emu: *zoned_dev.EmulatedZonedDevice,
    zoned_zbc: *zoned_dev.WindowsZbcDevice,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!OpenedDevice {
        return openWithVhdxOptions(allocator, path, read_only, .{});
    }

    pub fn openWithVhdxOptions(
        allocator: std.mem.Allocator,
        path: []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
    ) Error!OpenedDevice {
        if (zoned_dev.stripEmuPrefix(path)) |clean_path| {
            return .{ .zoned_emu = try zoned_dev.EmulatedZonedDevice.openFile(allocator, clean_path, read_only) };
        }
        if (zoned_dev.scsi.isScsiAddressPath(path)) {
            return .{ .zoned_zbc = try zoned_dev.WindowsZbcDevice.open(allocator, path, read_only) };
        }
        if (isRawDevicePath(path)) {
            return .{ .raw = try WindowsRawDevice.open(allocator, path, read_only) };
        }
        if (vhdx.isVhdxPath(path) or vhdx.hasVhdxSignature(allocator, path)) {
            return .{ .vhdx = try vhdx.VhdxDevice.openWithOptions(allocator, path, read_only, vhdx_opts) };
        }
        if (zoned_dev.hasSidecar(allocator, path)) {
            return .{ .zoned_emu = try zoned_dev.EmulatedZonedDevice.openFile(allocator, path, read_only) };
        }
        return .{ .file = try FileDevice.open(allocator, path, read_only) };
    }

    /// Opens a virtual HM-SMR image or probes a Windows SCSI ZBC / raw device as a zoned block device.
    pub fn openZoned(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!OpenedDevice {
        if (zoned_dev.stripEmuPrefix(path)) |clean_path| {
            return .{ .zoned_emu = try zoned_dev.EmulatedZonedDevice.openFile(allocator, clean_path, read_only) };
        }
        if (zoned_dev.scsi.isScsiAddressPath(path) or isRawDevicePath(path)) {
            return .{ .zoned_zbc = try zoned_dev.WindowsZbcDevice.open(allocator, path, read_only) };
        }
        if (zoned_dev.hasSidecar(allocator, path)) {
            return .{ .zoned_emu = try zoned_dev.EmulatedZonedDevice.openFile(allocator, path, read_only) };
        }
        return Error.NotZoned;
    }

    pub fn device(self: *OpenedDevice) Device {
        return switch (self.*) {
            .file => |*f| f.device(),
            .raw => |*r| r.device(),
            .vhdx => |*v| v.device(),
            .zoned_emu => |z| z.device(),
            .zoned_zbc => |z| z.device(),
        };
    }

    pub fn close(self: *OpenedDevice) void {
        switch (self.*) {
            .file => |*f| f.close(),
            .raw => |*r| r.close(),
            .vhdx => |*v| v.close(),
            .zoned_emu => |z| z.destroy(),
            .zoned_zbc => |z| z.destroy(),
        }
    }
};

/// Splits a comma-separated device specification (`d1.img,d2.img,...`) into trimmed non-empty paths.
pub fn splitDevicePaths(allocator: std.mem.Allocator, spec: []const u8) Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) {
            list.append(allocator, trimmed) catch return Error.OutOfMemory;
        }
    }
    if (list.items.len == 0) return Error.InvalidPath;
    return list.toOwnedSlice(allocator) catch return Error.OutOfMemory;
}

/// Manages a set of opened block devices (supports single-device paths or comma-separated multi-device specs,
/// plus optional transparent MBR/GPT partition slicing via `part_num`).
pub const OpenedDeviceSet = struct {
    allocator: std.mem.Allocator,
    holders: []OpenedDevice,
    slices: []?partition.PartitionSliceDevice,
    devs: []Device,
    owned_paths: [][]u8,
    path_views: [][]const u8,
    open_duration_ns: u64 = 0,

    pub fn openSpec(allocator: std.mem.Allocator, spec: []const u8, read_only: bool) Error!OpenedDeviceSet {
        return openSpecWithOptions(allocator, spec, read_only, .{}, 0);
    }

    pub fn openSpecWithVhdxOptions(
        allocator: std.mem.Allocator,
        spec: []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
    ) Error!OpenedDeviceSet {
        return openSpecWithOptions(allocator, spec, read_only, vhdx_opts, 0);
    }

    pub fn openSpecWithOptions(
        allocator: std.mem.Allocator,
        spec: []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
        part_num: u32,
    ) Error!OpenedDeviceSet {
        const split_paths = try splitDevicePaths(allocator, spec);
        defer allocator.free(split_paths);
        return openPathsWithOptions(allocator, split_paths, read_only, vhdx_opts, part_num);
    }

    pub fn openPaths(allocator: std.mem.Allocator, paths_in: []const []const u8, read_only: bool) Error!OpenedDeviceSet {
        return openPathsWithOptions(allocator, paths_in, read_only, .{}, 0);
    }

    pub fn openPathsWithVhdxOptions(
        allocator: std.mem.Allocator,
        paths_in: []const []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
    ) Error!OpenedDeviceSet {
        return openPathsWithOptions(allocator, paths_in, read_only, vhdx_opts, 0);
    }

    pub fn openPathsWithOptions(
        allocator: std.mem.Allocator,
        paths_in: []const []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
        part_num: u32,
    ) Error!OpenedDeviceSet {
        if (paths_in.len == 0) return Error.InvalidPath;
        const holders = allocator.alloc(OpenedDevice, paths_in.len) catch return Error.OutOfMemory;
        errdefer allocator.free(holders);

        const slices = allocator.alloc(?partition.PartitionSliceDevice, paths_in.len) catch return Error.OutOfMemory;
        errdefer allocator.free(slices);
        @memset(slices, null);

        const open_t0 = @import("btrfs/metrics.zig").monotonicNs();
        var opened: usize = 0;
        errdefer {
            for (0..opened) |i| holders[i].close();
        }
        for (paths_in, 0..) |p, i| {
            holders[i] = try OpenedDevice.openWithVhdxOptions(allocator, p, read_only, vhdx_opts);
            opened += 1;
        }
        const open_ns = @import("btrfs/metrics.zig").elapsedNs(open_t0);

        const devs = allocator.alloc(Device, paths_in.len) catch return Error.OutOfMemory;
        errdefer allocator.free(devs);

        const owned_paths = allocator.alloc([]u8, paths_in.len) catch return Error.OutOfMemory;
        var owned_count: usize = 0;
        errdefer {
            for (0..owned_count) |i| allocator.free(owned_paths[i]);
            allocator.free(owned_paths);
        }
        const path_views = allocator.alloc([]const u8, paths_in.len) catch return Error.OutOfMemory;
        errdefer allocator.free(path_views);

        for (paths_in, 0..) |p, i| {
            const cp = canonicalizePathAlloc(allocator, p) catch (allocator.dupe(u8, p) catch return Error.OutOfMemory);
            owned_paths[i] = cp;
            path_views[i] = cp;
            owned_count += 1;
        }

        for (holders, 0..) |*h, i| {
            const raw_dev = h.device();
            if (part_num == 0 and raw_dev.isZoned()) {
                devs[i] = raw_dev;
                continue;
            }
            const sel = partition.selectPartition(allocator, raw_dev, part_num) catch |err| switch (err) {
                partition.PartitionError.PartitionNotFound => return Error.PartitionNotFound,
                partition.PartitionError.MultipleBtrfsPartitions => return Error.MultipleBtrfsPartitions,
                partition.PartitionError.InvalidPartitionTable => return Error.InvalidPartitionTable,
                partition.PartitionError.OutOfMemory => return Error.OutOfMemory,
            };
            if (sel.sliced) {
                slices[i] = try partition.PartitionSliceDevice.init(raw_dev, sel.offset_bytes, sel.length_bytes);
                devs[i] = slices[i].?.device();
            } else {
                devs[i] = raw_dev;
            }
        }
        return .{
            .allocator = allocator,
            .holders = holders,
            .slices = slices,
            .devs = devs,
            .owned_paths = owned_paths,
            .path_views = path_views,
            .open_duration_ns = open_ns,
        };
    }

    pub fn aggregateVhdxMetrics(self: *const OpenedDeviceSet) @import("btrfs/metrics.zig").VhdxAggregateMetrics {
        var agg: @import("btrfs/metrics.zig").VhdxAggregateMetrics = .{};
        for (self.holders) |*h| {
            switch (h.*) {
                .vhdx => |vd| agg.add(&vd.metrics, vd.enable_log_journal),
                else => {},
            }
        }
        return agg;
    }

    /// Appends any additional sibling `.img` files in `scan_dir` that share the same Btrfs FSID
    /// (magic `_BHRfS_M` at 0x10040 and matching 16-byte FSID at 0x10020) not already opened.
    pub fn openSpecWithScanDir(allocator: std.mem.Allocator, io: std.Io, spec: []const u8, scan_dir: []const u8, read_only: bool) Error!OpenedDeviceSet {
        return openSpecWithScanDirAndOptions(allocator, io, spec, scan_dir, read_only, .{}, 0);
    }

    pub fn openSpecWithScanDirAndVhdxOptions(
        allocator: std.mem.Allocator,
        io: std.Io,
        spec: []const u8,
        scan_dir: []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
    ) Error!OpenedDeviceSet {
        return openSpecWithScanDirAndOptions(allocator, io, spec, scan_dir, read_only, vhdx_opts, 0);
    }

    pub fn openSpecWithScanDirAndOptions(
        allocator: std.mem.Allocator,
        io: std.Io,
        spec: []const u8,
        scan_dir: []const u8,
        read_only: bool,
        vhdx_opts: vhdx.VhdxOpenOptions,
        part_num: u32,
    ) Error!OpenedDeviceSet {
        if (scan_dir.len == 0) return openSpecWithOptions(allocator, spec, read_only, vhdx_opts, part_num);
        const base_paths = try splitDevicePaths(allocator, spec);
        defer allocator.free(base_paths);

        var all_paths: std.ArrayList([]u8) = .empty;
        defer {
            for (all_paths.items) |p| allocator.free(p);
            all_paths.deinit(allocator);
        }
        for (base_paths) |p| {
            all_paths.append(allocator, allocator.dupe(u8, p) catch return Error.OutOfMemory) catch return Error.OutOfMemory;
        }

        // Probe first device's FSID at 0x10000 (honoring partition slicing if applicable)
        var target_fsid: [16]u8 = undefined;
        var have_fsid = false;
        {
            var first = try OpenedDevice.open(allocator, base_paths[0], true);
            defer first.close();
            const raw_d = first.device();
            const sel = partition.selectPartition(allocator, raw_d, part_num) catch partition.SelectedSlice{};
            const sb_base = if (sel.sliced) sel.offset_bytes else 0;
            var sb_hdr: [0x48]u8 = undefined;
            if (raw_d.readAt(&sb_hdr, sb_base + 0x10000)) |_| {
                if (std.mem.eql(u8, sb_hdr[0x40..0x48], "_BHRfS_M")) {
                    @memcpy(&target_fsid, sb_hdr[0x20..0x30]);
                    have_fsid = true;
                }
            } else |_| {}
        }

        if (have_fsid) {
            var dir = (if (std.fs.path.isAbsolute(scan_dir))
                std.Io.Dir.openDirAbsolute(io, scan_dir, .{ .iterate = true })
            else
                std.Io.Dir.cwd().openDir(io, scan_dir, .{ .iterate = true })) catch null;
            if (dir) |*d| {
                defer d.close(io);
                var it = d.iterate();
                while (it.next(io) catch null) |entry| {
                    if (entry.kind != .file) continue;
                    const full = std.fs.path.join(allocator, &.{ scan_dir, entry.name }) catch continue;
                    const canon_full = canonicalizePathAlloc(allocator, full) catch null;
                    defer if (canon_full) |cf| allocator.free(cf);
                    var dup = false;
                    for (all_paths.items) |existing| {
                        if (std.ascii.eqlIgnoreCase(existing, full)) {
                            dup = true;
                            break;
                        }
                        if (canon_full) |cf| {
                            const canon_ex = canonicalizePathAlloc(allocator, existing) catch null;
                            defer if (canon_ex) |ce| allocator.free(ce);
                            if (canon_ex) |ce| {
                                if (std.ascii.eqlIgnoreCase(ce, cf)) {
                                    dup = true;
                                    break;
                                }
                            }
                        }
                    }
                    if (dup) {
                        allocator.free(full);
                        continue;
                    }
                    var probe = OpenedDevice.open(allocator, full, true) catch {
                        allocator.free(full);
                        continue;
                    };
                    var sb_hdr: [0x48]u8 = undefined;
                    const matched = if (probe.device().readAt(&sb_hdr, 0x10000)) |_|
                        std.mem.eql(u8, sb_hdr[0x40..0x48], "_BHRfS_M") and std.mem.eql(u8, sb_hdr[0x20..0x30], &target_fsid)
                    else |_|
                        false;
                    probe.close();
                    if (matched) {
                        all_paths.append(allocator, full) catch allocator.free(full);
                    } else {
                        allocator.free(full);
                    }
                }
            }
        }

        const slices = allocator.alloc([]const u8, all_paths.items.len) catch return Error.OutOfMemory;
        defer allocator.free(slices);
        for (all_paths.items, 0..) |p, i| slices[i] = p;
        return openPathsWithOptions(allocator, slices, read_only, vhdx_opts, part_num);
    }

    pub fn devices(self: *const OpenedDeviceSet) []const Device {
        return self.devs;
    }

    pub fn paths(self: *const OpenedDeviceSet) []const []const u8 {
        return self.path_views;
    }

    pub fn close(self: *OpenedDeviceSet) void {
        self.allocator.free(self.path_views);
        for (self.owned_paths) |p| self.allocator.free(p);
        self.allocator.free(self.owned_paths);
        self.allocator.free(self.devs);
        self.allocator.free(self.slices);
        for (self.holders) |*h| h.close();
        self.allocator.free(self.holders);
    }
};

/// Regular disk image file backed by a 16-handle synchronous read pool on Windows,
/// or direct pread/pwrite syscalls on Linux.
pub const FileDevice = if (builtin.os.tag == .windows) WindowsFileDevice else PosixFileDevice;

const PosixFileDevice = struct {
    fd: i32 = -1,
    file_size: u64 = 0,
    sector_size: usize = default_sector_size,
    read_only: bool = true,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!PosixFileDevice {
        if (comptime builtin.os.tag != .linux) return Error.OpenFailed;
        const z = allocator.allocSentinel(u8, path.len, 0) catch return Error.OutOfMemory;
        defer allocator.free(z);
        @memcpy(z, path);
        const rc = std.os.linux.openat(
            std.os.linux.AT.FDCWD,
            z.ptr,
            .{ .ACCMODE = if (read_only) .RDONLY else .RDWR },
            0,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return Error.OpenFailed;
        const fd: i32 = @intCast(rc);
        if (!read_only) {
            // ZIG-DEVICE-LEASE: acquire OS-level non-blocking exclusive write lease on the underlying inode.
            const lock_ex: i32 = 2; // LOCK_EX
            const lock_nb: i32 = 4; // LOCK_NB
            const lock_rc = std.os.linux.flock(fd, lock_ex | lock_nb);
            if (std.os.linux.errno(lock_rc) != .SUCCESS) {
                _ = std.os.linux.close(fd);
                return Error.OpenFailed;
            }
        }
        const end_rc = std.os.linux.lseek(fd, 0, std.os.linux.SEEK.END);
        if (std.os.linux.errno(end_rc) != .SUCCESS) {
            _ = std.os.linux.close(fd);
            return Error.IoFailed;
        }
        return .{
            .fd = fd,
            .file_size = @intCast(end_rc),
            .sector_size = default_sector_size,
            .read_only = read_only,
        };
    }

    pub fn device(self: *PosixFileDevice) Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *PosixFileDevice) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.fd >= 0) {
                _ = std.os.linux.close(self.fd);
                self.fd = -1;
            }
        }
    }

    const vtable: Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
    };

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) Error!usize {
        if (comptime builtin.os.tag != .linux) return Error.IoFailed;
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        if (buf.len == 0) return 0;
        if (off > self.file_size or buf.len > self.file_size - off) return Error.OutOfBounds;
        var total: usize = 0;
        while (total < buf.len) {
            const rc = std.os.linux.pread(self.fd, buf[total..].ptr, buf.len - total, @intCast(off + total));
            if (std.os.linux.errno(rc) != .SUCCESS or rc == 0) return Error.IoFailed;
            total += rc;
        }
        return total;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) Error!usize {
        if (comptime builtin.os.tag != .linux) return Error.IoFailed;
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (data.len == 0) return 0;
        if (off > self.file_size or data.len > self.file_size - off) return Error.OutOfBounds;
        var total: usize = 0;
        while (total < data.len) {
            const rc = std.os.linux.pwrite(self.fd, data[total..].ptr, data.len - total, @intCast(off + total));
            if (std.os.linux.errno(rc) != .SUCCESS or rc == 0) return Error.IoFailed;
            total += rc;
        }
        return total;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) Error!void {
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (len == 0) return;
        if (off > self.file_size or len > self.file_size - off) return Error.OutOfBounds;
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        return self.file_size;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(ctx: *anyopaque) Error!void {
        if (comptime builtin.os.tag != .linux) return;
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return;
        if (std.os.linux.errno(std.os.linux.fsync(self.fd)) != .SUCCESS) return Error.IoFailed;
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *PosixFileDevice = @ptrCast(@alignCast(ctx));
        self.close();
    }
};

const WindowsFileDevice = struct {
    const read_pool_size: usize = 16;
    const pool_mask: u32 = (@as(u32, 1) << read_pool_size) - 1;

    write_lock: RwLock = .{},
    write_handle: HANDLE,
    read_handles: [read_pool_size]HANDLE = @splat(INVALID_HANDLE_VALUE),
    read_in_use: std.atomic.Value(u32) = .init(0),
    file_size: u64,
    sector_size: usize = default_sector_size,
    read_only: bool,
    sparse_attempted: bool = false,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!FileDevice {
        const wpath = try utf8ToWideZ(allocator, path);
        defer allocator.free(wpath);

        var access: DWORD = GENERIC_READ;
        if (!read_only) access |= GENERIC_WRITE;
        // ZIG-DEVICE-LEASE: RW open denies FILE_SHARE_WRITE so Windows enforces an OS-level
        // single-writer lease by underlying file identity (blocking path aliases & other processes).
        const main_share: DWORD = if (read_only) (FILE_SHARE_READ | FILE_SHARE_WRITE) else FILE_SHARE_READ;
        const read_pool_share: DWORD = FILE_SHARE_READ | FILE_SHARE_WRITE;

        const main_h = CreateFileW(
            wpath.ptr,
            access,
            main_share,
            null,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (main_h == INVALID_HANDLE_VALUE) {
            return Error.OpenFailed;
        }

        var sz: i64 = 0;
        if (GetFileSizeEx(main_h, &sz) == 0 or sz < 0) {
            _ = CloseHandle(main_h);
            return Error.IoFailed;
        }

        var dev: FileDevice = .{
            .write_handle = main_h,
            .file_size = @intCast(sz),
            .sector_size = default_sector_size,
            .read_only = read_only,
        };

        for (0..read_pool_size) |i| {
            const rh = CreateFileW(
                wpath.ptr,
                GENERIC_READ,
                read_pool_share,
                null,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                null,
            );
            if (rh == INVALID_HANDLE_VALUE) {
                for (0..i) |j| _ = CloseHandle(dev.read_handles[j]);
                _ = CloseHandle(main_h);
                return Error.OpenFailed;
            }
            dev.read_handles[i] = rh;
        }

        return dev;
    }

    pub fn device(self: *FileDevice) Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *FileDevice) void {
        self.write_lock.lockExclusive();
        defer self.write_lock.unlockExclusive();
        for (&self.read_handles) |*rh| {
            if (rh.* != INVALID_HANDLE_VALUE) {
                _ = CloseHandle(rh.*);
                rh.* = INVALID_HANDLE_VALUE;
            }
        }
        if (self.write_handle != INVALID_HANDLE_VALUE) {
            _ = CloseHandle(self.write_handle);
            self.write_handle = INVALID_HANDLE_VALUE;
        }
    }

    const vtable: Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
    };

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) Error!usize {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        if (buf.len == 0) return 0;
        if (off > self.file_size or buf.len > self.file_size - off) return Error.OutOfBounds;

        // Lock-free atomic slot claim: always prefers slot 0 for single-threaded sequential read-ahead locality!
        var claimed: ?u5 = null;
        while (true) {
            const mask = self.read_in_use.load(.acquire);
            const free_mask = (~mask) & pool_mask;
            if (free_mask == 0) break;
            const idx: u5 = @intCast(@ctz(free_mask));
            const bit: u32 = @as(u32, 1) << idx;
            if (self.read_in_use.cmpxchgWeak(mask, mask | bit, .acq_rel, .acquire) == null) {
                claimed = idx;
                break;
            }
        }

        if (claimed) |idx| {
            defer _ = self.read_in_use.fetchAnd(~(@as(u32, 1) << idx), .release);
            try readPositionalExact(self.read_handles[idx], buf, off);
            return buf.len;
        }

        // >16 concurrent readers fallback: serialize on dedicated write_handle (also opened with GENERIC_READ).
        self.write_lock.lockExclusive();
        defer self.write_lock.unlockExclusive();
        try readPositionalExact(self.write_handle, buf, off);
        return buf.len;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) Error!usize {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (data.len == 0) return 0;
        if (off > self.file_size or data.len > self.file_size - off) return Error.OutOfBounds;
        self.write_lock.lockExclusive();
        defer self.write_lock.unlockExclusive();
        try writePositionalExact(self.write_handle, data, off);
        return data.len;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) Error!void {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (len == 0) return;
        if (off > self.file_size or len > self.file_size - off) return Error.OutOfBounds;
        self.write_lock.lockExclusive();
        defer self.write_lock.unlockExclusive();

        if (!self.sparse_attempted) {
            self.sparse_attempted = true;
            var br: DWORD = 0;
            _ = DeviceIoControl(self.write_handle, FSCTL_SET_SPARSE, null, 0, null, 0, &br, null);
        }
        var zinfo: FileZeroDataInformation = .{
            .file_offset = @intCast(off),
            .beyond_final_zero = @intCast(off + len),
        };
        var returned: DWORD = 0;
        // Best-effort sparse punch-hole; gracefully no-ops if host FS does not support sparse files.
        _ = DeviceIoControl(self.write_handle, FSCTL_SET_ZERO_DATA, &zinfo, @sizeOf(FileZeroDataInformation), null, 0, &returned, null);
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        return self.file_size;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(ctx: *anyopaque) Error!void {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return;
        self.write_lock.lockExclusive();
        defer self.write_lock.unlockExclusive();
        if (FlushFileBuffers(self.write_handle) == 0) return Error.IoFailed;
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        self.close();
    }
};

/// Sector-aligned I/O wrapper for Windows raw disks and volumes (\\.\PhysicalDriveN, \\.\X:).
pub const WindowsRawDevice = if (builtin.os.tag == .windows) WindowsRawDeviceImpl else struct {
    pub fn open(_: std.mem.Allocator, _: []const u8, _: bool) Error!@This() {
        return Error.OpenFailed;
    }
    pub fn device(self: *@This()) Device {
        return .{ .ptr = self, .vtable = &stub_vtable };
    }
    pub fn close(_: *@This()) void {}
    const stub_vtable: Device.VTable = .{
        .readAt = struct {
            fn f(_: *anyopaque, _: []u8, _: u64) Error!usize {
                return Error.IoFailed;
            }
        }.f,
        .writeAt = struct {
            fn f(_: *anyopaque, _: []const u8, _: u64) Error!usize {
                return Error.ReadOnly;
            }
        }.f,
        .discard = struct {
            fn f(_: *anyopaque, _: u64, _: u64) Error!void {
                return Error.ReadOnly;
            }
        }.f,
        .size = struct {
            fn f(_: *anyopaque) u64 {
                return 0;
            }
        }.f,
        .sectorSize = struct {
            fn f(_: *anyopaque) usize {
                return default_sector_size;
            }
        }.f,
        .readOnly = struct {
            fn f(_: *anyopaque) bool {
                return true;
            }
        }.f,
        .sync = struct {
            fn f(_: *anyopaque) Error!void {}
        }.f,
        .close = struct {
            fn f(_: *anyopaque) void {}
        }.f,
    };
};

const WindowsRawDeviceImpl = struct {
    allocator: std.mem.Allocator,
    lock: RwLock = .{},
    handle: HANDLE,
    disk_size: u64,
    sector_size: usize,
    read_only: bool,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!WindowsRawDevice {
        const wpath = try utf8ToWideZ(allocator, path);
        defer allocator.free(wpath);

        var access: DWORD = GENERIC_READ;
        var flags: DWORD = FILE_FLAG_NO_BUFFERING;
        if (!read_only) {
            access |= GENERIC_WRITE;
            flags |= FILE_FLAG_WRITE_THROUGH;
        }
        // ZIG-DEVICE-LEASE: RW raw open denies FILE_SHARE_WRITE to prevent concurrent writers.
        const share: DWORD = if (read_only) (FILE_SHARE_READ | FILE_SHARE_WRITE) else FILE_SHARE_READ;

        const h = CreateFileW(wpath.ptr, access, share, null, OPEN_EXISTING, flags, null);
        if (h == INVALID_HANDLE_VALUE) {
            return Error.OpenFailed;
        }

        const sz = queryDiskLength(h) catch |err| {
            _ = CloseHandle(h);
            return err;
        };
        const ss = querySectorSize(h);

        return .{
            .allocator = allocator,
            .handle = h,
            .disk_size = sz,
            .sector_size = ss,
            .read_only = read_only,
        };
    }

    fn queryDiskLength(h: HANDLE) Error!u64 {
        var buf: [8]u8 = @splat(0);
        var returned: DWORD = 0;
        if (DeviceIoControl(h, IOCTL_DISK_GET_LENGTH_INFO, null, 0, &buf, buf.len, &returned, null) == 0 or returned < 8) {
            return Error.IoFailed;
        }
        return std.mem.readInt(u64, &buf, .little);
    }

    fn querySectorSize(h: HANDLE) usize {
        var buf: [64]u8 = @splat(0);
        var returned: DWORD = 0;
        if (DeviceIoControl(h, IOCTL_DISK_GET_DRIVE_GEOMETRY_EX, null, 0, &buf, buf.len, &returned, null) == 0 or returned < 24) {
            return default_sector_size;
        }
        const bps = std.mem.readInt(u32, buf[20..24], .little);
        if (bps < 512 or (bps & (bps - 1)) != 0) return default_sector_size;
        return bps;
    }

    pub fn device(self: *WindowsRawDevice) Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *WindowsRawDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.handle != INVALID_HANDLE_VALUE) {
            _ = CloseHandle(self.handle);
            self.handle = INVALID_HANDLE_VALUE;
        }
    }

    fn allocAlignedBounce(self: *WindowsRawDevice, len: usize) Error!struct { raw: []u8, aligned: []u8 } {
        const align_sz = self.sector_size;
        const raw = self.allocator.alloc(u8, len + align_sz) catch return Error.OutOfMemory;
        const addr = @intFromPtr(raw.ptr);
        const rem = addr % align_sz;
        const skip = if (rem == 0) 0 else align_sz - rem;
        return .{ .raw = raw, .aligned = raw[skip .. skip + len] };
    }

    const vtable: Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
    };

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) Error!usize {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        if (buf.len == 0) return 0;
        if (off > self.disk_size or buf.len > self.disk_size - off) return Error.OutOfBounds;

        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();

        const ss: u64 = self.sector_size;
        const aligned_off = (off / ss) * ss;
        const end = off + buf.len;
        const aligned_end = ((end + ss - 1) / ss) * ss;
        const aligned_len: usize = @intCast(aligned_end - aligned_off);

        const bounce = try self.allocAlignedBounce(aligned_len);
        defer self.allocator.free(bounce.raw);

        try seekAndReadExact(self.handle, bounce.aligned, aligned_off);
        const lead: usize = @intCast(off - aligned_off);
        @memcpy(buf, bounce.aligned[lead .. lead + buf.len]);
        return buf.len;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) Error!usize {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (data.len == 0) return 0;
        if (off > self.disk_size or data.len > self.disk_size - off) return Error.OutOfBounds;

        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();

        const ss: u64 = self.sector_size;
        const aligned_off = (off / ss) * ss;
        const end = off + data.len;
        const aligned_end = ((end + ss - 1) / ss) * ss;
        const aligned_len: usize = @intCast(aligned_end - aligned_off);

        const bounce = try self.allocAlignedBounce(aligned_len);
        defer self.allocator.free(bounce.raw);

        if (aligned_off != off or aligned_end != end) {
            try seekAndReadExact(self.handle, bounce.aligned, aligned_off);
        }
        const lead: usize = @intCast(off - aligned_off);
        @memcpy(bounce.aligned[lead .. lead + data.len], data);
        try seekAndWriteExact(self.handle, bounce.aligned, aligned_off);
        return data.len;
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        return self.disk_size;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(ctx: *anyopaque) Error!void {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (FlushFileBuffers(self.handle) == 0) return Error.IoFailed;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) Error!void {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (len == 0) return;
        if (off > self.disk_size or len > self.disk_size - off) return Error.OutOfBounds;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();

        var req: TrimRequest = .{
            .range = .{
                .starting_offset = @intCast(off),
                .length_in_bytes = len,
            },
        };
        var returned: DWORD = 0;
        // Best-effort DSM TRIM; unsupported raw devices gracefully no-op.
        _ = DeviceIoControl(self.handle, IOCTL_STORAGE_MANAGE_DATA_SET_ATTRIBUTES, &req, @sizeOf(TrimRequest), null, 0, &returned, null);
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *WindowsRawDevice = @ptrCast(@alignCast(ctx));
        self.close();
    }
};

/// In-memory block device for unit testing and corruption simulation.
pub const MemoryDevice = struct {
    lock: RwLock = .{},
    data: []u8,
    sector_size: usize = default_sector_size,
    read_only: bool = false,

    pub fn init(buf: []u8, sector_size: usize, read_only: bool) MemoryDevice {
        return .{
            .data = buf,
            .sector_size = if (sector_size == 0) default_sector_size else sector_size,
            .read_only = read_only,
        };
    }

    pub fn device(self: *MemoryDevice) Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
    };

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) Error!usize {
        const self: *MemoryDevice = @ptrCast(@alignCast(ctx));
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (off > self.data.len or buf.len > self.data.len - @as(usize, @intCast(off))) return Error.OutOfBounds;
        const start: usize = @intCast(off);
        @memcpy(buf, self.data[start .. start + buf.len]);
        return buf.len;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) Error!usize {
        const self: *MemoryDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (off > self.data.len or data.len > self.data.len - @as(usize, @intCast(off))) return Error.OutOfBounds;
        const start: usize = @intCast(off);
        @memcpy(self.data[start .. start + data.len], data);
        return data.len;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) Error!void {
        const self: *MemoryDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (len == 0) return;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (off > self.data.len or len > self.data.len - @as(usize, @intCast(off))) return Error.OutOfBounds;
        const start: usize = @intCast(off);
        const count: usize = @intCast(len);
        @memset(self.data[start .. start + count], 0);
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *MemoryDevice = @ptrCast(@alignCast(ctx));
        return self.data.len;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *MemoryDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *MemoryDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(_: *anyopaque) Error!void {}
    fn closeImpl(_: *anyopaque) void {}
};

test "MemoryDevice read/write/bounds/readonly" {
    var backing: [4096]u8 = @splat(0);
    var mem_dev = MemoryDevice.init(&backing, 512, false);
    const d = mem_dev.device();

    const written = try d.writeAt("hello btrfs", 100);
    try std.testing.expectEqual(@as(usize, 11), written);

    var out: [11]u8 = undefined;
    const n = try d.readAt(&out, 100);
    try std.testing.expectEqual(@as(usize, 11), n);
    try std.testing.expectEqualStrings("hello btrfs", &out);

    try std.testing.expectError(Error.OutOfBounds, d.readAt(&out, 4090));

    var ro_dev = MemoryDevice.init(&backing, 512, true);
    try std.testing.expectError(Error.ReadOnly, ro_dev.device().writeAt("x", 0));
}

test "FileDevice lock-free OVERLAPPED concurrent reads" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "../tmp/zig-opt");
    const path = "../tmp/zig-opt/overlapped_test.bin";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const total_size: usize = 256 * 1024;
    const data = try alloc.alloc(u8, total_size);
    defer alloc.free(data);
    for (data, 0..) |*b, i| b.* = @truncate((i *% 251) +% 7);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });

    var fd = try FileDevice.open(alloc, path, true);
    defer fd.close();
    const dev = fd.device();

    const Worker = struct {
        fn run(d: Device, expected: []const u8, seed: usize, failed: *std.atomic.Value(bool)) void {
            var buf: [4096]u8 = undefined;
            var i: usize = 0;
            while (i < 200) : (i += 1) {
                const off: usize = ((seed * 4096) +% (i * 131)) % (expected.len - buf.len);
                const n = d.readAt(&buf, off) catch {
                    failed.store(true, .release);
                    return;
                };
                if (n != buf.len or !std.mem.eql(u8, &buf, expected[off .. off + buf.len])) {
                    failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, idx| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ dev, data, idx, &failed });
    }
    for (&threads) |*t| t.join();
    try std.testing.expect(!failed.load(.acquire));
}
