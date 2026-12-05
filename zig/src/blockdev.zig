const std = @import("std");
const builtin = @import("builtin");

pub const default_sector_size: usize = 512;

pub const Error = error{
    ReadOnly,
    OutOfBounds,
    IoFailed,
    OpenFailed,
    InvalidPath,
    OutOfMemory,
};

/// Lightweight reader-writer lock using native Win32 SRWLOCK on Windows.
pub const RwLock = struct {
    const WinSrwLock = extern struct {
        ptr: ?*anyopaque = null,
    };

    lock: WinSrwLock = .{},

    extern "kernel32" fn AcquireSRWLockShared(lock: *WinSrwLock) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockShared(lock: *WinSrwLock) callconv(.winapi) void;
    extern "kernel32" fn AcquireSRWLockExclusive(lock: *WinSrwLock) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(lock: *WinSrwLock) callconv(.winapi) void;

    pub fn lockShared(self: *RwLock) void {
        if (comptime builtin.os.tag == .windows) {
            AcquireSRWLockShared(&self.lock);
        }
    }

    pub fn unlockShared(self: *RwLock) void {
        if (comptime builtin.os.tag == .windows) {
            ReleaseSRWLockShared(&self.lock);
        }
    }

    pub fn lockExclusive(self: *RwLock) void {
        if (comptime builtin.os.tag == .windows) {
            AcquireSRWLockExclusive(&self.lock);
        }
    }

    pub fn unlockExclusive(self: *RwLock) void {
        if (comptime builtin.os.tag == .windows) {
            ReleaseSRWLockExclusive(&self.lock);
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
        size: *const fn (ctx: *anyopaque) u64,
        sectorSize: *const fn (ctx: *anyopaque) usize,
        readOnly: *const fn (ctx: *anyopaque) bool,
        sync: *const fn (ctx: *anyopaque) Error!void,
        close: *const fn (ctx: *anyopaque) void,
    };

    pub fn readAt(self: Device, buf: []u8, off: u64) Error!usize {
        return self.vtable.readAt(self.ptr, buf, off);
    }

    pub fn writeAt(self: Device, data: []const u8, off: u64) Error!usize {
        return self.vtable.writeAt(self.ptr, data, off);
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
};

pub fn isRawDevicePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "\\\\.\\") or std.mem.startsWith(u8, path, "\\\\?\\");
}

// Win32 kernel32 declarations for direct file & raw disk I/O (zero external C dependencies).
const HANDLE = std.os.windows.HANDLE;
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
    lpOverlapped: ?*anyopaque,
) callconv(.winapi) BOOL;

extern "kernel32" fn WriteFile(
    hFile: HANDLE,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: DWORD,
    lpNumberOfBytesWritten: ?*DWORD,
    lpOverlapped: ?*anyopaque,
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

/// Owned handle wrapping either a FileDevice or WindowsRawDevice.
pub const OpenedDevice = union(enum) {
    file: FileDevice,
    raw: WindowsRawDevice,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!OpenedDevice {
        if (isRawDevicePath(path)) {
            return .{ .raw = try WindowsRawDevice.open(allocator, path, read_only) };
        }
        return .{ .file = try FileDevice.open(allocator, path, read_only) };
    }

    pub fn device(self: *OpenedDevice) Device {
        return switch (self.*) {
            .file => |*f| f.device(),
            .raw => |*r| r.device(),
        };
    }

    pub fn close(self: *OpenedDevice) void {
        switch (self.*) {
            .file => |*f| f.close(),
            .raw => |*r| r.close(),
        }
    }
};

/// Regular disk image file backed by Win32 HANDLE (thread-safe via SRWLOCK).
pub const FileDevice = struct {
    lock: RwLock = .{},
    handle: HANDLE,
    file_size: u64,
    sector_size: usize = default_sector_size,
    read_only: bool,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) Error!FileDevice {
        const wpath = try utf8ToWideZ(allocator, path);
        defer allocator.free(wpath);

        var access: DWORD = GENERIC_READ;
        if (!read_only) access |= GENERIC_WRITE;
        const share: DWORD = FILE_SHARE_READ | FILE_SHARE_WRITE;

        const h = CreateFileW(wpath.ptr, access, share, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        if (h == INVALID_HANDLE_VALUE) {
            return Error.OpenFailed;
        }

        var sz: i64 = 0;
        if (GetFileSizeEx(h, &sz) == 0 or sz < 0) {
            _ = CloseHandle(h);
            return Error.IoFailed;
        }

        return .{
            .handle = h,
            .file_size = @intCast(sz),
            .sector_size = default_sector_size,
            .read_only = read_only,
        };
    }

    pub fn device(self: *FileDevice) Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *FileDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.handle != INVALID_HANDLE_VALUE) {
            _ = CloseHandle(self.handle);
            self.handle = INVALID_HANDLE_VALUE;
        }
    }

    const vtable: Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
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
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        try seekAndReadExact(self.handle, buf, off);
        return buf.len;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) Error!usize {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return Error.ReadOnly;
        if (data.len == 0) return 0;
        if (off > self.file_size or data.len > self.file_size - off) return Error.OutOfBounds;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        try seekAndWriteExact(self.handle, data, off);
        return data.len;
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
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (FlushFileBuffers(self.handle) == 0) return Error.IoFailed;
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *FileDevice = @ptrCast(@alignCast(ctx));
        self.close();
    }
};

/// Sector-aligned I/O wrapper for Windows raw disks and volumes (\\.\PhysicalDriveN, \\.\X:).
pub const WindowsRawDevice = struct {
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
        const share: DWORD = FILE_SHARE_READ | FILE_SHARE_WRITE;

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
