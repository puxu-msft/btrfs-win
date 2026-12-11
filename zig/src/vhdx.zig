const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("blockdev.zig");
const simd_bytes = @import("btrfs/simd_bytes.zig");
const btrfs_metrics = @import("btrfs/metrics.zig");

pub const VhdxError = error{
    AlreadyExists,
    InvalidSize,
    InvalidVhdx,
    UnsupportedVersion,
    UnsupportedRequiredItem,
    CorruptLog,
    ParentLinkageMismatch,
    ParentChainTooDeep,
    ParentNotFound,
    VirtDiskLoadFailed,
    VirtDiskCallFailed,
    ReadOnly,
    IoFailed,
    OpenFailed,
    InvalidPath,
    OutOfMemory,
};

pub const VhdxOpenOptions = struct {
    /// Enable [MS-VHDX] metadata log journaling on BAT / Sector Bitmap writes (default: false for max throughput).
    enable_log_journal: bool = false,
};

pub const CompactOptions = struct {
    enable_log_journal: bool = true,
};

pub const CompactReport = struct {
    blocks_moved: usize = 0,
    bytes_before: u64 = 0,
    bytes_after: u64 = 0,
    bytes_reclaimed: u64 = 0,
};

pub const ResizeOptions = struct {
    enable_log_journal: bool = false,
};

pub const ResizeReport = struct {
    old_virtual_size: u64 = 0,
    new_virtual_size: u64 = 0,
    bat_relocated: bool = false,
};

const HANDLE = if (builtin.os.tag == .windows) std.os.windows.HANDLE else *anyopaque;
const HMODULE = *opaque {};
const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
const DWORD = u32;
const BOOL = i32;
const GENERIC_READ: DWORD = 0x80000000;
const GENERIC_WRITE: DWORD = 0x40000000;
const FILE_SHARE_READ: DWORD = 0x00000001;
const FILE_SHARE_WRITE: DWORD = 0x00000002;
const OPEN_EXISTING: DWORD = 3;
const FILE_ATTRIBUTE_NORMAL: DWORD = 0x00000080;
const FILE_BEGIN: DWORD = 0;

const FSCTL_SET_SPARSE: DWORD = 0x000900c4;
const FSCTL_SET_ZERO_DATA: DWORD = 0x000980c8;
const FILE_ATTRIBUTE_SPARSE_FILE: DWORD = 0x00000200;

const FileZeroDataInformation = extern struct {
    file_offset: i64,
    beyond_final_zero: i64,
};

const FileSetSparseBuffer = extern struct {
    set_sparse: u8,
};

const ByHandleFileInformation = extern struct {
    file_attributes: DWORD = 0,
    creation_time_lo: DWORD = 0,
    creation_time_hi: DWORD = 0,
    last_access_time_lo: DWORD = 0,
    last_access_time_hi: DWORD = 0,
    last_write_time_lo: DWORD = 0,
    last_write_time_hi: DWORD = 0,
    volume_serial_number: DWORD = 0,
    file_size_high: DWORD = 0,
    file_size_low: DWORD = 0,
    number_of_links: DWORD = 0,
    file_index_high: DWORD = 0,
    file_index_low: DWORD = 0,
};

const OpenVirtualDiskParamsV2 = extern struct {
    version: u32 = 2,
    get_info_only: i32 = 0,
    read_only: i32 = 1,
    resiliency_guid: [16]u8 = @splat(0),
};

const virtual_storage_type_device_vhdx: u32 = 3;
const create_virtual_disk_version_2: u32 = 2;
const create_virtual_disk_flag_none: u32 = 0x00000000;
const create_virtual_disk_flag_full_physical_alloc: u32 = 0x00000001;

// VIRTUAL_STORAGE_TYPE_VENDOR_MICROSOFT = {EC984AEC-A0F9-47e9-901F-71415A66345B}
const vendor_microsoft_guid = [16]u8{
    0xec, 0x4a, 0x98, 0xec, 0xf9, 0xa0, 0xe9, 0x47,
    0x90, 0x1f, 0x71, 0x41, 0x5a, 0x66, 0x34, 0x5b,
};

// Region Table GUIDs ([MS-VHDX] §2.3.2)
const guid_region_bat = [16]u8{
    0x66, 0x77, 0xc2, 0x2d, 0x23, 0xf6, 0x00, 0x42,
    0x9d, 0x64, 0x11, 0x5e, 0x9b, 0xfd, 0x4a, 0x08,
};
const guid_region_metadata = [16]u8{
    0x06, 0xa2, 0x7c, 0x8b, 0x90, 0x47, 0x9a, 0x4b,
    0xb8, 0xfe, 0x57, 0x5f, 0x05, 0x0f, 0x88, 0x6e,
};

// Known Metadata Item GUIDs ([MS-VHDX] §2.6.2)
const guid_meta_file_parameters = [16]u8{
    0x37, 0x67, 0xa1, 0xca, 0x36, 0xfa, 0x43, 0x4d,
    0xb3, 0xb6, 0x33, 0xf0, 0xaa, 0x44, 0xe7, 0x6b,
};
const guid_meta_virtual_disk_size = [16]u8{
    0x24, 0x42, 0xa5, 0x2f, 0x1b, 0xcd, 0x76, 0x48,
    0xb2, 0x11, 0x5d, 0xbe, 0xd8, 0x3b, 0xf4, 0xb8,
};
const guid_meta_page83_data = [16]u8{
    0xab, 0x12, 0xca, 0xbe, 0xe6, 0xb2, 0x23, 0x45,
    0x93, 0xef, 0xc3, 0x09, 0xe0, 0x00, 0xc7, 0x46,
};
const guid_meta_logical_sector_size = [16]u8{
    0x1d, 0xbf, 0x41, 0x81, 0x6f, 0xa9, 0x09, 0x47,
    0xba, 0x47, 0xf2, 0x33, 0xa8, 0xfa, 0xab, 0x5f,
};
const guid_meta_physical_sector_size = [16]u8{
    0xc7, 0x48, 0xa3, 0xcd, 0x5d, 0x44, 0x71, 0x44,
    0x9c, 0xc9, 0xe9, 0x88, 0x52, 0x51, 0xc5, 0x56,
};
const guid_meta_parent_locator = [16]u8{
    0x2d, 0x5f, 0xd3, 0xa8, 0x0b, 0xb3, 0x4d, 0x45,
    0xab, 0xf7, 0xd3, 0xd8, 0x48, 0x34, 0xab, 0x0c,
};

// VHDX Parent Locator Type GUID = {B04AEFB7-D19E-4A81-B789-25B8E9445913}
const guid_parent_locator_vhdx = [16]u8{
    0xb7, 0xef, 0x4a, 0xb0, 0x9e, 0xd1, 0x81, 0x4a,
    0xb7, 0x89, 0x25, 0xb8, 0xe9, 0x44, 0x59, 0x13,
};

const vhdx_file_sig = "vhdxfile";
const vhdx_header_sig = "head";
const vhdx_region_sig = "regi";
const vhdx_meta_sig = "metadata";
const vhdx_log_entry_sig = "loge";
const vhdx_log_desc_sig = "desc";
const vhdx_log_zero_sig = "zero";
const vhdx_log_data_sig = "data";

const bat_state_not_present: u64 = 0;
const bat_state_undefined: u64 = 1;
const bat_state_zero: u64 = 2;
const bat_state_unmapped: u64 = 3;
const bat_state_fully_present: u64 = 6;
const bat_state_partially_present: u64 = 7;

const sb_block_not_present: u64 = 0;
const sb_block_present: u64 = 6;

const vhdx_mib: u64 = 1024 * 1024;
const log_sector_size: usize = 4096;
const max_parent_depth: usize = 32;
const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

const VirtualStorageType = extern struct {
    device_id: u32,
    vendor_id: [16]u8,
};

const OVERLAPPED = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    h_event: ?HANDLE = null,
};

const CreateVirtualDiskFn = *const fn (
    virtual_storage_type: *VirtualStorageType,
    path: [*:0]const u16,
    virtual_disk_access_mask: u32,
    security_descriptor: ?*anyopaque,
    flags: u32,
    provider_specific_flags: u32,
    parameters: *anyopaque,
    overlapped: ?*anyopaque,
    handle: *HANDLE,
) callconv(.winapi) u32;

const OpenVirtualDiskFn = *const fn (
    virtual_storage_type: *VirtualStorageType,
    path: [*:0]const u16,
    virtual_disk_access_mask: u32,
    flags: u32,
    parameters: *OpenVirtualDiskParamsV2,
    handle: *HANDLE,
) callconv(.winapi) u32;

extern "kernel32" fn GetFileInformationByHandle(
    hFile: HANDLE,
    lpFileInformation: *ByHandleFileInformation,
) callconv(.winapi) BOOL;

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetFullPathNameW(
    lpFileName: [*:0]const u16,
    nBufferLength: DWORD,
    lpBuffer: ?[*]u16,
    lpFilePart: ?*?[*:0]u16,
) callconv(.winapi) DWORD;
extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) DWORD;
extern "kernel32" fn DeleteFileW(lpFileName: [*:0]const u16) callconv(.winapi) BOOL;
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
extern "kernel32" fn SetEndOfFile(hFile: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetFileSizeEx(hFile: HANDLE, lpFileSize: *i64) callconv(.winapi) BOOL;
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
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

var g_virtdisk_lock: blockdev.RwLock = .{};
var g_virtdisk_loaded: bool = false;
var g_create_vd_fn: ?CreateVirtualDiskFn = null;
var g_open_vd_fn: ?OpenVirtualDiskFn = null;
var g_vhdx_guid_seq: std.atomic.Value(u64) = .init(1);

fn generateGuidV4() [16]u8 {
    var qpc: i64 = 0;
    _ = QueryPerformanceCounter(&qpc);
    const tick = GetTickCount64();
    const pid = GetCurrentProcessId();
    const seq = g_vhdx_guid_seq.fetchAdd(1, .monotonic);
    const salt: usize = @intFromPtr(&qpc);

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("btrfs-win-zig-vhdx-guid");
    h.update(std.mem.asBytes(&qpc));
    h.update(std.mem.asBytes(&tick));
    h.update(std.mem.asBytes(&pid));
    h.update(std.mem.asBytes(&seq));
    h.update(std.mem.asBytes(&salt));
    var digest: [32]u8 = undefined;
    h.final(&digest);

    var out: [16]u8 = undefined;
    @memcpy(&out, digest[0..16]);
    out[7] = (out[7] & 0x0f) | 0x40;
    out[8] = (out[8] & 0x3f) | 0x80;
    return out;
}

fn loadVirtDiskProcs() void {
    if (comptime builtin.os.tag != .windows) return;
    g_virtdisk_lock.lockExclusive();
    defer g_virtdisk_lock.unlockExclusive();
    if (!g_virtdisk_loaded) {
        g_virtdisk_loaded = true;
        const dll_name = std.unicode.utf8ToUtf16LeStringLiteral("virtdisk.dll");
        if (LoadLibraryW(dll_name)) |mod| {
            if (GetProcAddress(mod, "CreateVirtualDisk")) |ptr| {
                g_create_vd_fn = @ptrCast(@alignCast(ptr));
            }
            if (GetProcAddress(mod, "OpenVirtualDisk")) |ptr| {
                g_open_vd_fn = @ptrCast(@alignCast(ptr));
            }
        }
    }
}

fn loadCreateVirtualDisk() VhdxError!CreateVirtualDiskFn {
    if (comptime builtin.os.tag != .windows) return VhdxError.VirtDiskLoadFailed;
    loadVirtDiskProcs();
    return g_create_vd_fn orelse VhdxError.VirtDiskLoadFailed;
}

/// Probes that Windows `virtdisk.dll!OpenVirtualDisk` (unprivileged) accepts the VHDX without error
/// (verifies Windows/Hyper-V compatibility, including absence of ERROR_VHD_SPARSE_HEADER_UNSUPPORTED).
pub fn verifyVirtDiskCanOpen(allocator: std.mem.Allocator, path: []const u8) VhdxError!void {
    if (comptime builtin.os.tag != .windows) return VhdxError.VirtDiskLoadFailed;
    loadVirtDiskProcs();
    const open_fn = g_open_vd_fn orelse return VhdxError.VirtDiskLoadFailed;
    const abs_w = try resolveFullPathWideZ(allocator, path);
    defer allocator.free(abs_w);

    var vst: VirtualStorageType = .{
        .device_id = virtual_storage_type_device_vhdx,
        .vendor_id = vendor_microsoft_guid,
    };
    var params: OpenVirtualDiskParamsV2 = .{ .version = 2, .get_info_only = 1, .read_only = 1 };
    var handle: HANDLE = INVALID_HANDLE_VALUE;
    const rc = open_fn(&vst, abs_w.ptr, 0, 0, &params, &handle);
    if (rc != 0) return VhdxError.VirtDiskCallFailed;
    if (handle != INVALID_HANDLE_VALUE) _ = CloseHandle(handle);
}

fn utf8ToWideZ(allocator: std.mem.Allocator, s: []const u8) VhdxError![:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, s) catch |err| switch (err) {
        error.OutOfMemory => return VhdxError.OutOfMemory,
        else => return VhdxError.InvalidPath,
    };
}

fn resolveFullPathWideZ(allocator: std.mem.Allocator, path: []const u8) VhdxError![:0]u16 {
    const in_w = try utf8ToWideZ(allocator, path);
    defer allocator.free(in_w);

    const needed = GetFullPathNameW(in_w.ptr, 0, null, null);
    if (needed <= 1) return VhdxError.InvalidPath;

    const buf = allocator.allocSentinel(u16, needed - 1, 0) catch return VhdxError.OutOfMemory;
    errdefer allocator.free(buf);
    const written = GetFullPathNameW(in_w.ptr, needed, buf.ptr, null);
    if (written == 0 or written >= needed) return VhdxError.InvalidPath;
    if (written == buf.len) return buf;
    const exact = allocator.allocSentinel(u16, written, 0) catch return VhdxError.OutOfMemory;
    @memcpy(exact, buf[0..written]);
    allocator.free(buf);
    return exact;
}

fn resolveFullPathUtf8(allocator: std.mem.Allocator, path: []const u8) VhdxError![]u8 {
    const w = try resolveFullPathWideZ(allocator, path);
    defer allocator.free(w);
    return std.unicode.wtf16LeToWtf8Alloc(allocator, w) catch return VhdxError.OutOfMemory;
}

fn readExactAt(handle: HANDLE, buf: []u8, off: u64) bool {
    var total: usize = 0;
    while (total < buf.len) {
        const cur_off = off + total;
        const chunk: DWORD = @intCast(@min(buf.len - total, 0x40000000));
        var ov: OVERLAPPED = .{
            .offset = @truncate(cur_off),
            .offset_high = @truncate(cur_off >> 32),
        };
        var done: DWORD = 0;
        if (ReadFile(handle, buf[total..].ptr, chunk, &done, &ov) == 0 or done == 0) return false;
        total += done;
    }
    return true;
}

fn writeExactAt(handle: HANDLE, data: []const u8, off: u64) bool {
    var total: usize = 0;
    while (total < data.len) {
        const cur_off = off + total;
        const chunk: DWORD = @intCast(@min(data.len - total, 0x40000000));
        var ov: OVERLAPPED = .{
            .offset = @truncate(cur_off),
            .offset_high = @truncate(cur_off >> 32),
        };
        var done: DWORD = 0;
        if (WriteFile(handle, data[total..].ptr, chunk, &done, &ov) == 0 or done == 0) return false;
        total += done;
    }
    return true;
}

/// Reports whether `path` has a `.vhdx` or `.avhdx` extension (case-insensitive).
pub fn isVhdxPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".vhdx") or std.ascii.eqlIgnoreCase(ext, ".avhdx");
}

/// Probes whether the existing file at `path` starts with the 8-byte `"vhdxfile"` signature.
pub fn hasVhdxSignature(allocator: std.mem.Allocator, path: []const u8) bool {
    if (comptime builtin.os.tag != .windows) return false;
    const wpath = utf8ToWideZ(allocator, path) catch return false;
    defer allocator.free(wpath);
    const h = CreateFileW(
        wpath.ptr,
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        null,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (h == INVALID_HANDLE_VALUE) return false;
    defer _ = CloseHandle(h);
    var sig: [8]u8 = undefined;
    if (!readExactAt(h, &sig, 0)) return false;
    return std.mem.eql(u8, &sig, vhdx_file_sig);
}

/// Creates a Windows-native VHDX 1.0 virtual disk file via `virtdisk.dll!CreateVirtualDisk`
/// (does not require Administrator privileges).
pub fn create(allocator: std.mem.Allocator, path: []const u8, size_bytes_in: u64, fixed: bool, overwrite: bool) VhdxError!void {
    if (comptime builtin.os.tag != .windows) return VhdxError.VirtDiskLoadFailed;
    if (size_bytes_in < 4 * vhdx_mib) return VhdxError.InvalidSize;
    const size_bytes = ((size_bytes_in + vhdx_mib - 1) / vhdx_mib) * vhdx_mib;

    const create_fn = try loadCreateVirtualDisk();
    const abs_w = try resolveFullPathWideZ(allocator, path);
    defer allocator.free(abs_w);

    const invalid_attrs: DWORD = 0xFFFFFFFF;
    if (GetFileAttributesW(abs_w.ptr) != invalid_attrs) {
        if (!overwrite) return VhdxError.AlreadyExists;
        if (DeleteFileW(abs_w.ptr) == 0) return VhdxError.IoFailed;
    }

    var vst: VirtualStorageType = .{
        .device_id = virtual_storage_type_device_vhdx,
        .vendor_id = vendor_microsoft_guid,
    };

    const block_size: u32 = if (size_bytes >= 1024 * vhdx_mib)
        @intCast(32 * vhdx_mib)
    else
        @intCast(2 * vhdx_mib);

    // CREATE_VIRTUAL_DISK_PARAMETERS (Version 2) x64 exact 128-byte layout, 8-byte aligned.
    var params: [128]u8 align(8) = @splat(0);
    std.mem.writeInt(u32, params[0..4], create_virtual_disk_version_2, .little);
    std.mem.writeInt(u64, params[24..32], size_bytes, .little);
    std.mem.writeInt(u32, params[32..36], block_size, .little);
    std.mem.writeInt(u32, params[36..40], 512, .little);
    std.mem.writeInt(u32, params[40..44], 4096, .little);

    const flags: u32 = if (fixed) create_virtual_disk_flag_full_physical_alloc else create_virtual_disk_flag_none;
    var handle: HANDLE = INVALID_HANDLE_VALUE;
    const rc = create_fn(
        &vst,
        abs_w.ptr,
        0, // VIRTUAL_DISK_ACCESS_NONE required for Version 2
        null,
        flags,
        0,
        @ptrCast(&params),
        null,
        &handle,
    );
    if (rc != 0) return VhdxError.VirtDiskCallFailed;
    if (handle != INVALID_HANDLE_VALUE) {
        _ = CloseHandle(handle);
    }
}

/// Creates a Windows-native differencing VHDX/AVHDX child referencing `parent_path`
/// via `virtdisk.dll!CreateVirtualDisk` (does not require Administrator privileges).
pub fn createDifferencing(
    allocator: std.mem.Allocator,
    parent_path: []const u8,
    child_path: []const u8,
    overwrite: bool,
) VhdxError!void {
    if (comptime builtin.os.tag != .windows) return VhdxError.VirtDiskLoadFailed;
    const create_fn = try loadCreateVirtualDisk();
    const parent_w = try resolveFullPathWideZ(allocator, parent_path);
    defer allocator.free(parent_w);
    const child_w = try resolveFullPathWideZ(allocator, child_path);
    defer allocator.free(child_w);

    const invalid_attrs: DWORD = 0xFFFFFFFF;
    if (GetFileAttributesW(parent_w.ptr) == invalid_attrs) return VhdxError.ParentNotFound;
    if (GetFileAttributesW(child_w.ptr) != invalid_attrs) {
        if (!overwrite) return VhdxError.AlreadyExists;
        if (DeleteFileW(child_w.ptr) == 0) return VhdxError.IoFailed;
    }

    var vst: VirtualStorageType = .{
        .device_id = virtual_storage_type_device_vhdx,
        .vendor_id = vendor_microsoft_guid,
    };

    // CREATE_VIRTUAL_DISK_PARAMETERS (Version 2) x64 layout:
    //   0..4: Version (2)
    //   48..56: ParentPath (PCWSTR)
    //   68..88: ParentVirtualStorageType (DeviceId=3 + VendorId=Microsoft)
    var params: [128]u8 align(8) = @splat(0);
    std.mem.writeInt(u32, params[0..4], create_virtual_disk_version_2, .little);
    std.mem.writeInt(usize, params[48..56], @intFromPtr(parent_w.ptr), .little);
    std.mem.writeInt(u32, params[68..72], virtual_storage_type_device_vhdx, .little);
    @memcpy(params[72..88], &vendor_microsoft_guid);

    var handle: HANDLE = INVALID_HANDLE_VALUE;
    const rc = create_fn(
        &vst,
        child_w.ptr,
        0,
        null,
        create_virtual_disk_flag_none,
        0,
        @ptrCast(&params),
        null,
        &handle,
    );
    if (rc != 0) return VhdxError.VirtDiskCallFailed;
    if (handle != INVALID_HANDLE_VALUE) {
        _ = CloseHandle(handle);
    }
}

// --- [MS-VHDX] Header / GUID / Parent Locator / Log Replay Helpers ---

const VhdxHeader = struct {
    seq: u64 = 0,
    file_write_guid: [16]u8 = @splat(0),
    data_write_guid: [16]u8 = @splat(0),
    log_guid: [16]u8 = @splat(0),
    log_version: u16 = 0,
    version: u16 = 1,
    log_length: u32 = 0,
    log_offset: u64 = 0,

    fn parse(raw: *const [4096]u8) ?VhdxHeader {
        if (!std.mem.eql(u8, raw[0..4], vhdx_header_sig)) return null;
        var tmp = raw.*;
        const stored_crc = std.mem.readInt(u32, tmp[4..8], .little);
        std.mem.writeInt(u32, tmp[4..8], 0, .little);
        if (Crc32c.hash(&tmp) != stored_crc) return null;

        const ver = std.mem.readInt(u16, raw[0x42..0x44], .little);

        var hdr: VhdxHeader = .{
            .seq = std.mem.readInt(u64, raw[0x08..0x10], .little),
            .log_version = std.mem.readInt(u16, raw[0x40..0x42], .little),
            .version = ver,
            .log_length = std.mem.readInt(u32, raw[0x44..0x48], .little),
            .log_offset = std.mem.readInt(u64, raw[0x48..0x50], .little),
        };
        @memcpy(&hdr.file_write_guid, raw[0x10..0x20]);
        @memcpy(&hdr.data_write_guid, raw[0x20..0x30]);
        @memcpy(&hdr.log_guid, raw[0x30..0x40]);
        return hdr;
    }

    fn marshal(self: VhdxHeader, out: *[4096]u8) void {
        @memset(out, 0);
        @memcpy(out[0..4], vhdx_header_sig);
        std.mem.writeInt(u64, out[0x08..0x10], self.seq, .little);
        @memcpy(out[0x10..0x20], &self.file_write_guid);
        @memcpy(out[0x20..0x30], &self.data_write_guid);
        @memcpy(out[0x30..0x40], &self.log_guid);
        std.mem.writeInt(u16, out[0x40..0x42], self.log_version, .little);
        std.mem.writeInt(u16, out[0x42..0x44], self.version, .little);
        std.mem.writeInt(u32, out[0x44..0x48], self.log_length, .little);
        std.mem.writeInt(u64, out[0x48..0x50], self.log_offset, .little);
        const crc = Crc32c.hash(out);
        std.mem.writeInt(u32, out[4..8], crc, .little);
    }
};

fn writeDualHeaders(handle: HANDLE, hdr: *VhdxHeader) bool {
    var buf: [4096]u8 = undefined;
    hdr.seq += 1;
    hdr.marshal(&buf);
    if (!writeExactAt(handle, &buf, 0x10000)) return false;
    hdr.seq += 1;
    hdr.marshal(&buf);
    if (!writeExactAt(handle, &buf, 0x20000)) return false;
    return true;
}

fn parseGuidString(s_in: []const u8) ?[16]u8 {
    var s = std.mem.trim(u8, s_in, " \t\r\n");
    if (s.len == 38 and s[0] == '{' and s[37] == '}') {
        s = s[1..37];
    }
    if (s.len != 36) return null;
    if (s[8] != '-' or s[13] != '-' or s[18] != '-' or s[23] != '-') return null;

    const p0 = std.fmt.parseInt(u32, s[0..8], 16) catch return null;
    const p1 = std.fmt.parseInt(u16, s[9..13], 16) catch return null;
    const p2 = std.fmt.parseInt(u16, s[14..18], 16) catch return null;

    var out: [16]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], p0, .little);
    std.mem.writeInt(u16, out[4..6], p1, .little);
    std.mem.writeInt(u16, out[6..8], p2, .little);
    out[8] = std.fmt.parseInt(u8, s[19..21], 16) catch return null;
    out[9] = std.fmt.parseInt(u8, s[21..23], 16) catch return null;
    for (0..6) |i| {
        const off = 24 + i * 2;
        out[10 + i] = std.fmt.parseInt(u8, s[off .. off + 2], 16) catch return null;
    }
    return out;
}

const ParentLocatorInfo = struct {
    has_linkage: bool = false,
    parent_linkage: [16]u8 = @splat(0),
    relative_path: ?[]u8 = null,
    volume_path: ?[]u8 = null,
    absolute_win32_path: ?[]u8 = null,

    fn deinit(self: *ParentLocatorInfo, allocator: std.mem.Allocator) void {
        if (self.relative_path) |p| allocator.free(p);
        if (self.volume_path) |p| allocator.free(p);
        if (self.absolute_win32_path) |p| allocator.free(p);
        self.* = .{};
    }
};

fn decodeUtf16LeBytesToUtf8(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len % 2 != 0) return error.InvalidVhdx;
    const n = raw.len / 2;
    const u16s = try allocator.alloc(u16, n);
    defer allocator.free(u16s);
    for (0..n) |i| {
        u16s[i] = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
    }
    var trimmed = u16s;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == 0) {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    return std.unicode.wtf16LeToWtf8Alloc(allocator, trimmed);
}

fn parseParentLocator(allocator: std.mem.Allocator, raw: []const u8) !ParentLocatorInfo {
    if (raw.len < 20) return error.InvalidVhdx;
    if (!std.mem.eql(u8, raw[0..16], &guid_parent_locator_vhdx)) return error.UnsupportedRequiredItem;
    const kv_count = std.mem.readInt(u16, raw[18..20], .little);

    var info: ParentLocatorInfo = .{};
    errdefer info.deinit(allocator);

    var i: usize = 0;
    while (i < kv_count and 20 + (i + 1) * 12 <= raw.len) : (i += 1) {
        const base = 20 + i * 12;
        const k_off: usize = std.mem.readInt(u32, raw[base..][0..4], .little);
        const v_off: usize = std.mem.readInt(u32, raw[base + 4 ..][0..4], .little);
        const k_len: usize = std.mem.readInt(u16, raw[base + 8 ..][0..2], .little);
        const v_len: usize = std.mem.readInt(u16, raw[base + 10 ..][0..2], .little);
        if (k_off + k_len > raw.len or v_off + v_len > raw.len) continue;

        const key_utf8 = try decodeUtf16LeBytesToUtf8(allocator, raw[k_off .. k_off + k_len]);
        defer allocator.free(key_utf8);
        const val_utf8 = try decodeUtf16LeBytesToUtf8(allocator, raw[v_off .. v_off + v_len]);
        errdefer allocator.free(val_utf8);

        if (std.ascii.eqlIgnoreCase(key_utf8, "parent_linkage")) {
            defer allocator.free(val_utf8);
            info.parent_linkage = parseGuidString(val_utf8) orelse return error.InvalidVhdx;
            info.has_linkage = true;
        } else if (std.ascii.eqlIgnoreCase(key_utf8, "relative_path")) {
            if (info.relative_path) |old| allocator.free(old);
            info.relative_path = val_utf8;
        } else if (std.ascii.eqlIgnoreCase(key_utf8, "volume_path")) {
            if (info.volume_path) |old| allocator.free(old);
            info.volume_path = val_utf8;
        } else if (std.ascii.eqlIgnoreCase(key_utf8, "absolute_win32_path")) {
            if (info.absolute_win32_path) |old| allocator.free(old);
            info.absolute_win32_path = val_utf8;
        } else {
            allocator.free(val_utf8);
        }
    }
    return info;
}

// --- [MS-VHDX] §4.3 Log Validation & Replay ---

const ParsedLogEntry = struct {
    start_off: u32,
    entry_length: u32,
    tail: u32,
    seq: u64,
    desc_count: u32,
    flushed_file_offset: u64,
    last_file_offset: u64,
};

const JournalSector = struct {
    file_off: u64,
    data: [log_sector_size]u8,
};

fn readCircular(log_buf: []const u8, start: usize, dst: []u8) void {
    const n = log_buf.len;
    const first = @min(dst.len, n - start);
    @memcpy(dst[0..first], log_buf[start .. start + first]);
    if (first < dst.len) {
        @memcpy(dst[first..], log_buf[0 .. dst.len - first]);
    }
}

/// Validates a candidate Log Entry at `start_off` inside circular `log_buf` against `expected_log_guid`.
fn validateLogEntryAt(
    allocator: std.mem.Allocator,
    log_buf: []const u8,
    start_off: usize,
    expected_log_guid: [16]u8,
) !?ParsedLogEntry {
    if (start_off >= log_buf.len or start_off % log_sector_size != 0) return null;
    var hdr_sec: [log_sector_size]u8 = undefined;
    readCircular(log_buf, start_off, &hdr_sec);

    if (!std.mem.eql(u8, hdr_sec[0..4], vhdx_log_entry_sig)) return null;
    const stored_crc = std.mem.readInt(u32, hdr_sec[4..8], .little);
    const entry_len = std.mem.readInt(u32, hdr_sec[8..12], .little);
    const tail = std.mem.readInt(u32, hdr_sec[12..16], .little);
    const seq = std.mem.readInt(u64, hdr_sec[16..24], .little);
    const desc_count = std.mem.readInt(u32, hdr_sec[24..28], .little);

    if (seq == 0) return null;
    if (entry_len < log_sector_size or entry_len > log_buf.len or entry_len % log_sector_size != 0) return null;
    if (tail >= log_buf.len or tail % log_sector_size != 0) return null;
    if (!std.mem.eql(u8, hdr_sec[32..48], &expected_log_guid)) return null;

    const flushed_off = std.mem.readInt(u64, hdr_sec[48..56], .little);
    const last_off = std.mem.readInt(u64, hdr_sec[56..64], .little);

    const entry_raw = try allocator.alloc(u8, entry_len);
    defer allocator.free(entry_raw);
    readCircular(log_buf, start_off, entry_raw);

    std.mem.writeInt(u32, entry_raw[4..8], 0, .little);
    if (Crc32c.hash(entry_raw) != stored_crc) return null;

    const desc_bytes: u64 = 64 + @as(u64, desc_count) * 32;
    const desc_sectors: u64 = (desc_bytes + log_sector_size - 1) / log_sector_size;
    if (desc_sectors * log_sector_size > entry_len) return null;

    var data_desc_count: u64 = 0;
    for (0..desc_count) |i| {
        const d_off = 64 + i * 32;
        const sig = entry_raw[d_off .. d_off + 4];
        const d_seq = std.mem.readInt(u64, entry_raw[d_off + 24 ..][0..8], .little);
        if (d_seq != seq) return null;
        if (std.mem.eql(u8, sig, vhdx_log_desc_sig)) {
            const file_off = std.mem.readInt(u64, entry_raw[d_off + 16 ..][0..8], .little);
            if (file_off % log_sector_size != 0) return null;
            data_desc_count += 1;
        } else if (std.mem.eql(u8, sig, vhdx_log_zero_sig)) {
            const zero_len = std.mem.readInt(u64, entry_raw[d_off + 8 ..][0..8], .little);
            const file_off = std.mem.readInt(u64, entry_raw[d_off + 16 ..][0..8], .little);
            if (zero_len % log_sector_size != 0 or file_off % log_sector_size != 0) return null;
        } else {
            return null;
        }
    }

    if ((desc_sectors + data_desc_count) * log_sector_size != entry_len) return null;

    const seq_hi: u32 = @truncate(seq >> 32);
    const seq_lo: u32 = @truncate(seq);
    var ds_idx: u64 = 0;
    while (ds_idx < data_desc_count) : (ds_idx += 1) {
        const s_off: usize = @intCast((desc_sectors + ds_idx) * log_sector_size);
        const sec = entry_raw[s_off .. s_off + log_sector_size];
        if (!std.mem.eql(u8, sec[0..4], vhdx_log_data_sig)) return null;
        if (std.mem.readInt(u32, sec[4..8], .little) != seq_hi) return null;
        if (std.mem.readInt(u32, sec[4092..4096], .little) != seq_lo) return null;
    }

    return .{
        .start_off = @intCast(start_off),
        .entry_length = entry_len,
        .tail = tail,
        .seq = seq,
        .desc_count = desc_count,
        .flushed_file_offset = flushed_off,
        .last_file_offset = last_off,
    };
}

const ReplayResult = struct {
    entries_replayed: usize = 0,
    max_file_size: u64 = 0,
};

fn divCeilU64(a: u64, b: u64) u64 {
    if (a == 0) return 0;
    return ((a - 1) / b) + 1;
}

const FileRange = struct {
    start: u64,
    end: u64,

    fn lt(_: void, a: FileRange, b: FileRange) bool {
        if (a.start != b.start) return a.start < b.start;
        return a.end < b.end;
    }
};

fn rangesOverlapChecked(a_off: u64, a_len: u64, b_off: u64, b_len: u64) bool {
    if (a_len == 0 or b_len == 0) return false;
    const a_end = std.math.add(u64, a_off, a_len) catch return true;
    const b_end = std.math.add(u64, b_off, b_len) catch return true;
    return a_off < b_end and b_off < a_end;
}

/// Finds and replays the active VHDX log sequence ([MS-VHDX] §4.3).
/// When `overlay_out != null` (RO mode), populates memory overlay without modifying the underlying file.
/// When `overlay_out == null` (RW mode), replays to disk, syncs, clears LogGuid in dual Headers, and syncs.
fn replayVhdxLog(
    allocator: std.mem.Allocator,
    handle: HANDLE,
    hdr: *VhdxHeader,
    actual_file_size: u64,
    overlay_out: ?*std.AutoHashMapUnmanaged(u64, [log_sector_size]u8),
) !ReplayResult {
    if (std.mem.allEqual(u8, &hdr.log_guid, 0)) {
        return .{ .entries_replayed = 0, .max_file_size = actual_file_size };
    }
    const log_end = std.math.add(u64, hdr.log_offset, hdr.log_length) catch return VhdxError.CorruptLog;
    if (hdr.log_version != 0 or hdr.log_length < vhdx_mib or
        hdr.log_length % vhdx_mib != 0 or hdr.log_offset < vhdx_mib or
        hdr.log_offset % vhdx_mib != 0 or log_end > actual_file_size)
    {
        return VhdxError.CorruptLog;
    }

    const log_buf = try allocator.alloc(u8, hdr.log_length);
    defer allocator.free(log_buf);
    if (!readExactAt(handle, log_buf, hdr.log_offset)) return VhdxError.IoFailed;

    const num_sectors = log_buf.len / log_sector_size;
    var valid_by_sec = try allocator.alloc(?ParsedLogEntry, num_sectors);
    defer allocator.free(valid_by_sec);
    @memset(valid_by_sec, null);

    var any_valid = false;
    for (0..num_sectors) |si| {
        if (try validateLogEntryAt(allocator, log_buf, si * log_sector_size, hdr.log_guid)) |pe| {
            valid_by_sec[si] = pe;
            any_valid = true;
        }
    }

    // ZIG-VHDX-REPLAY: Per [MS-VHDX] §4.3.2, a non-zero LogGuid with NO valid log sequence MUST be rejected
    // identically in both RO and RW modes (never silently accepted or cleared!).
    if (!any_valid) return VhdxError.CorruptLog;

    var best_chain: std.ArrayList(ParsedLogEntry) = .empty;
    defer best_chain.deinit(allocator);
    var best_head_seq: u64 = 0;

    var cur_chain: std.ArrayList(ParsedLogEntry) = .empty;
    defer cur_chain.deinit(allocator);

    for (0..num_sectors) |si| {
        const start_e = valid_by_sec[si] orelse continue;
        cur_chain.clearRetainingCapacity();

        var cur = start_e;
        var consumed: u64 = 0;
        while (true) {
            try cur_chain.append(allocator, cur);
            consumed += cur.entry_length;

            if (cur.tail == start_e.start_off and cur.seq > best_head_seq) {
                best_head_seq = cur.seq;
                best_chain.clearRetainingCapacity();
                try best_chain.appendSlice(allocator, cur_chain.items);
            }

            if (consumed >= log_buf.len) break;
            const next_off = (@as(usize, cur.start_off) + @as(usize, cur.entry_length)) % log_buf.len;
            const next_e = valid_by_sec[next_off / log_sector_size] orelse break;
            if (next_e.seq != cur.seq + 1) break;
            if (consumed + next_e.entry_length > log_buf.len) break;
            cur = next_e;
        }
    }

    if (best_chain.items.len == 0) return VhdxError.CorruptLog;

    // ZIG-VHDX-REPLAY: Per [MS-VHDX] §4.3, FlushedFileOffset represents data that MUST already be
    // persisted in the file. If actual_file_size < FlushedFileOffset, the file was truncated and CANNOT
    // be safely recovered by zero-extending! Only LastFileOffset >= FlushedFileOffset may extend the file.
    const max_vhdx_file_size: u64 = 64 * 1024 * 1024 * 1024 * 1024 + 1024 * vhdx_mib;
    var target_file_size = actual_file_size;
    for (best_chain.items) |e| {
        if (e.flushed_file_offset < vhdx_mib or (e.flushed_file_offset % vhdx_mib) != 0) return VhdxError.CorruptLog;
        if (e.last_file_offset < e.flushed_file_offset or (e.last_file_offset % vhdx_mib) != 0) return VhdxError.CorruptLog;
        if (e.flushed_file_offset > actual_file_size) return VhdxError.CorruptLog;
        if (e.last_file_offset > max_vhdx_file_size) return VhdxError.CorruptLog;
        if (e.last_file_offset > target_file_size) target_file_size = e.last_file_offset;
    }

    // Pre-validate EVERY descriptor target range across the entire active sequence BEFORE making ANY
    // file extension or on-disk modification, ensuring identical RO and RW validity decisions.
    var total_zero_sectors: u64 = 0;
    for (best_chain.items) |e| {
        const entry_raw = try allocator.alloc(u8, e.entry_length);
        defer allocator.free(entry_raw);
        readCircular(log_buf, e.start_off, entry_raw);

        for (0..e.desc_count) |i| {
            const d_off = 64 + i * 32;
            const sig = entry_raw[d_off .. d_off + 4];
            if (std.mem.eql(u8, sig, vhdx_log_desc_sig)) {
                const file_off = std.mem.readInt(u64, entry_raw[d_off + 16 ..][0..8], .little);
                const end_off = std.math.add(u64, file_off, log_sector_size) catch return VhdxError.CorruptLog;
                if (file_off < vhdx_mib or end_off > target_file_size) return VhdxError.CorruptLog;
                if (rangesOverlapChecked(file_off, log_sector_size, hdr.log_offset, hdr.log_length)) {
                    return VhdxError.CorruptLog;
                }
            } else if (std.mem.eql(u8, sig, vhdx_log_zero_sig)) {
                const zero_len = std.mem.readInt(u64, entry_raw[d_off + 8 ..][0..8], .little);
                const file_off = std.mem.readInt(u64, entry_raw[d_off + 16 ..][0..8], .little);
                const end_off = std.math.add(u64, file_off, zero_len) catch return VhdxError.CorruptLog;
                if (file_off < vhdx_mib or end_off > target_file_size) return VhdxError.CorruptLog;
                if (rangesOverlapChecked(file_off, zero_len, hdr.log_offset, hdr.log_length)) {
                    return VhdxError.CorruptLog;
                }
                const z_secs = zero_len / log_sector_size;
                total_zero_sectors = std.math.add(u64, total_zero_sectors, z_secs) catch return VhdxError.CorruptLog;
                if (overlay_out != null and total_zero_sectors > 65536) return VhdxError.CorruptLog;
            } else {
                return VhdxError.CorruptLog;
            }
        }
    }

    if (overlay_out == null and target_file_size > actual_file_size) {
        if (SetFilePointerEx(handle, @intCast(target_file_size), null, FILE_BEGIN) == 0 or
            SetEndOfFile(handle) == 0)
        {
            return VhdxError.IoFailed;
        }
    }

    const zero_sec: [log_sector_size]u8 = @splat(0);
    for (best_chain.items) |e| {
        const entry_raw = try allocator.alloc(u8, e.entry_length);
        defer allocator.free(entry_raw);
        readCircular(log_buf, e.start_off, entry_raw);

        const desc_bytes: u64 = 64 + @as(u64, e.desc_count) * 32;
        const desc_sectors: usize = @intCast(divCeilU64(desc_bytes, log_sector_size));
        var data_sec_idx: usize = 0;

        for (0..e.desc_count) |i| {
            const d_off = 64 + i * 32;
            const sig = entry_raw[d_off .. d_off + 4];
            if (std.mem.eql(u8, sig, vhdx_log_desc_sig)) {
                const file_off = std.mem.readInt(u64, entry_raw[d_off + 16 ..][0..8], .little);
                const s_off = (desc_sectors + data_sec_idx) * log_sector_size;
                data_sec_idx += 1;

                var sector: [log_sector_size]u8 = undefined;
                @memcpy(sector[0..8], entry_raw[d_off + 8 ..][0..8]);
                @memcpy(sector[8..4092], entry_raw[s_off + 8 .. s_off + 4092]);
                @memcpy(sector[4092..4096], entry_raw[d_off + 4 ..][0..4]);

                if (overlay_out) |ov| {
                    try ov.put(allocator, file_off, sector);
                } else {
                    if (!writeExactAt(handle, &sector, file_off)) return VhdxError.IoFailed;
                }
            } else if (std.mem.eql(u8, sig, vhdx_log_zero_sig)) {
                const zero_len = std.mem.readInt(u64, entry_raw[d_off + 8 ..][0..8], .little);
                const file_off = std.mem.readInt(u64, entry_raw[d_off + 16 ..][0..8], .little);
                var z_off: u64 = 0;
                while (z_off < zero_len) : (z_off += log_sector_size) {
                    if (overlay_out) |ov| {
                        try ov.put(allocator, file_off + z_off, zero_sec);
                    } else {
                        if (!writeExactAt(handle, &zero_sec, file_off + z_off)) return VhdxError.IoFailed;
                    }
                }
            }
        }
    }

    if (overlay_out == null) {
        if (FlushFileBuffers(handle) == 0) return VhdxError.IoFailed;
        hdr.log_guid = @splat(0);
        if (!writeDualHeaders(handle, hdr)) return VhdxError.IoFailed;
        if (FlushFileBuffers(handle) == 0) return VhdxError.IoFailed;
    }

    return .{
        .entries_replayed = best_chain.items.len,
        .max_file_size = target_file_size,
    };
}

/// Builds a single [MS-VHDX] Log Entry containing `sectors` (each `{file_off, data}`) for journaling or testing.
pub fn buildLogEntry(
    allocator: std.mem.Allocator,
    log_guid: [16]u8,
    seq: u64,
    tail: u32,
    flushed_off: u64,
    last_off: u64,
    sectors: []const JournalSector,
) ![]u8 {
    const desc_count: u32 = @intCast(sectors.len);
    const desc_bytes: usize = 64 + sectors.len * 32;
    const desc_sectors: usize = (desc_bytes + log_sector_size - 1) / log_sector_size;
    const entry_len: usize = (desc_sectors + sectors.len) * log_sector_size;

    const raw = try allocator.alloc(u8, entry_len);
    @memset(raw, 0);

    @memcpy(raw[0..4], vhdx_log_entry_sig);
    std.mem.writeInt(u32, raw[8..12], @intCast(entry_len), .little);
    std.mem.writeInt(u32, raw[12..16], tail, .little);
    std.mem.writeInt(u64, raw[16..24], seq, .little);
    std.mem.writeInt(u32, raw[24..28], desc_count, .little);
    @memcpy(raw[32..48], &log_guid);
    std.mem.writeInt(u64, raw[48..56], flushed_off, .little);
    std.mem.writeInt(u64, raw[56..64], last_off, .little);

    const seq_hi: u32 = @truncate(seq >> 32);
    const seq_lo: u32 = @truncate(seq);

    for (sectors, 0..) |s, i| {
        const d_off = 64 + i * 32;
        @memcpy(raw[d_off .. d_off + 4], vhdx_log_desc_sig);
        @memcpy(raw[d_off + 4 ..][0..4], s.data[4092..4096]);
        @memcpy(raw[d_off + 8 ..][0..8], s.data[0..8]);
        std.mem.writeInt(u64, raw[d_off + 16 ..][0..8], s.file_off, .little);
        std.mem.writeInt(u64, raw[d_off + 24 ..][0..8], seq, .little);

        const s_off = (desc_sectors + i) * log_sector_size;
        @memcpy(raw[s_off .. s_off + 4], vhdx_log_data_sig);
        std.mem.writeInt(u32, raw[s_off + 4 ..][0..4], seq_hi, .little);
        @memcpy(raw[s_off + 8 .. s_off + 4092], s.data[8..4092]);
        std.mem.writeInt(u32, raw[s_off + 4092 ..][0..4], seq_lo, .little);
    }

    const crc = Crc32c.hash(raw);
    std.mem.writeInt(u32, raw[4..8], crc, .little);
    return raw;
}

/// Full [MS-VHDX] 1.0 unprivileged block device supporting fixed, dynamic, and differencing (`.avhdx`) disks,
/// strict header/region/metadata validation, first-write GUID rotation, dirty log replay (RW replay + RO overlay),
/// Sector Bitmap partial blocks, sparse discard hole-punching, compaction, and opt-in metadata log journaling.
pub const VhdxDevice = if (builtin.os.tag == .windows) WindowsVhdxDevice else struct {
    metrics: btrfs_metrics.VhdxMetrics = .{},
    enable_log_journal: bool = false,
    pub fn open(_: std.mem.Allocator, _: []const u8, _: bool) blockdev.Error!@This() {
        return blockdev.Error.OpenFailed;
    }
    pub fn openWithOptions(_: std.mem.Allocator, _: []const u8, _: bool, _: VhdxOpenOptions) blockdev.Error!@This() {
        return blockdev.Error.OpenFailed;
    }
    pub fn device(self: *@This()) blockdev.Device {
        return .{ .ptr = self, .vtable = &stub_vtable };
    }
    pub fn close(_: *@This()) void {}
    const stub_vtable: blockdev.Device.VTable = .{
        .readAt = struct {
            fn f(_: *anyopaque, _: []u8, _: u64) blockdev.Error!usize {
                return blockdev.Error.IoFailed;
            }
        }.f,
        .writeAt = struct {
            fn f(_: *anyopaque, _: []const u8, _: u64) blockdev.Error!usize {
                return blockdev.Error.ReadOnly;
            }
        }.f,
        .discard = struct {
            fn f(_: *anyopaque, _: u64, _: u64) blockdev.Error!void {
                return blockdev.Error.ReadOnly;
            }
        }.f,
        .size = struct {
            fn f(_: *anyopaque) u64 {
                return 0;
            }
        }.f,
        .sectorSize = struct {
            fn f(_: *anyopaque) usize {
                return 512;
            }
        }.f,
        .readOnly = struct {
            fn f(_: *anyopaque) bool {
                return true;
            }
        }.f,
        .sync = struct {
            fn f(_: *anyopaque) blockdev.Error!void {}
        }.f,
        .close = struct {
            fn f(_: *anyopaque) void {}
        }.f,
    };
};

const WindowsVhdxDevice = struct {
    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    handle: HANDLE,
    read_only: bool,
    virtual_size: u64,
    block_size: u64,
    sector_size: usize,
    chunk_ratio: u64,
    bat_file_off: u64,
    bat_len: u32,
    meta_file_off: u64,
    meta_len: u32,
    vds_item_off: u32 = 0,
    bat_entries: []u64,
    extra_regions: []FileRange = &.{},
    file_end_off: u64,
    leave_alloc: bool,
    has_parent: bool,

    // Active header state for first-write GUID rotation & log journaling
    header: VhdxHeader,
    write_guid_rotated: bool = false,
    replayed_log_entries: usize = 0,

    // RO dirty-log in-memory sector overlay (empty for clean/RW files -> zero hot-path overhead!)
    log_overlay: std.AutoHashMapUnmanaged(u64, [log_sector_size]u8) = .empty,

    // Differencing parent chain (null for fixed/dynamic disks -> zero hot-path overhead!)
    parent: ?*VhdxDevice = null,

    // Opt-in metadata log journaling state (default disabled)
    enable_log_journal: bool = false,
    journal_active: bool = false,
    journal_home_dirty: bool = false,
    sticky_err: ?blockdev.Error = null,
    journal_guid: [16]u8 = @splat(0),
    journal_seq: u64 = 0,
    journal_head: u32 = 0,

    // Delayed batched BAT publication (standalone dynamic VHDX): flushed on sync/discard/close
    pending_bat_indices: std.ArrayList(usize) = .empty,

    // Zero-allocation atomic metrics (64B cacheline separated)
    metrics: btrfs_metrics.VhdxMetrics = .{},

    // Test-only fault-injection hooks (compiled away in non-test builds)
    inject_home_write_fail: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    inject_checkpoint_flush_fail: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},

    pub fn open(allocator: std.mem.Allocator, path: []const u8, read_only: bool) blockdev.Error!VhdxDevice {
        return openWithOptions(allocator, path, read_only, .{});
    }

    pub fn openWithOptions(
        allocator: std.mem.Allocator,
        path: []const u8,
        read_only: bool,
        opts: VhdxOpenOptions,
    ) blockdev.Error!VhdxDevice {
        return openInternal(allocator, path, read_only, opts, 0);
    }

    fn openInternal(
        allocator: std.mem.Allocator,
        path: []const u8,
        read_only: bool,
        opts: VhdxOpenOptions,
        depth: usize,
    ) blockdev.Error!VhdxDevice {
        if (depth > max_parent_depth) return blockdev.Error.IoFailed;

        const wpath = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return blockdev.Error.OutOfMemory,
            else => return blockdev.Error.InvalidPath,
        };
        defer allocator.free(wpath);

        var access: DWORD = GENERIC_READ;
        if (!read_only) access |= GENERIC_WRITE;
        // ZIG-DEVICE-LEASE:
        // - RW opens deny FILE_SHARE_WRITE to enforce an OS-level single-writer lease across processes & path aliases.
        // - Differencing parent opens (depth > 0) also deny FILE_SHARE_WRITE so no concurrent writer can mutate the parent chain!
        const share: DWORD = if (!read_only or depth > 0) FILE_SHARE_READ else (FILE_SHARE_READ | FILE_SHARE_WRITE);

        const h = CreateFileW(wpath.ptr, access, share, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        if (h == INVALID_HANDLE_VALUE) return blockdev.Error.OpenFailed;
        errdefer _ = CloseHandle(h);

        var file_sz_i64: i64 = 0;
        if (GetFileSizeEx(h, &file_sz_i64) == 0 or file_sz_i64 < @as(i64, @intCast(vhdx_mib))) {
            return blockdev.Error.IoFailed;
        }
        var actual_file_size: u64 = @intCast(file_sz_i64);

        // 1. Validate file signature.
        var sig: [8]u8 = undefined;
        if (!readExactAt(h, &sig, 0) or !std.mem.eql(u8, &sig, vhdx_file_sig)) {
            return blockdev.Error.IoFailed;
        }

        // 2. ZIG-VHDX-HEADER-TIE: Parse both VHDX Headers; per [MS-VHDX] §2.2, a current header exists ONLY
        //    if exactly one header is valid OR both are valid with strictly unequal SequenceNumbers!
        var hdr1: ?VhdxHeader = null;
        var hdr2: ?VhdxHeader = null;
        var hdr_buf: [4096]u8 = undefined;
        if (readExactAt(h, &hdr_buf, 0x10000)) hdr1 = VhdxHeader.parse(&hdr_buf);
        if (readExactAt(h, &hdr_buf, 0x20000)) hdr2 = VhdxHeader.parse(&hdr_buf);

        var hdr: VhdxHeader = blk: {
            if (hdr1 != null and hdr2 != null) {
                if (hdr1.?.seq == hdr2.?.seq) return blockdev.Error.IoFailed;
                break :blk if (hdr1.?.seq > hdr2.?.seq) hdr1.? else hdr2.?;
            } else if (hdr1) |h1| {
                break :blk h1;
            } else if (hdr2) |h2| {
                break :blk h2;
            } else {
                return blockdev.Error.IoFailed;
            }
        };
        if (hdr.version != 1) return blockdev.Error.IoFailed;

        // 3. Replay dirty log if LogGuid != 0 (RW: replay + sync + clear LogGuid; RO: in-memory overlay).
        var log_overlay: std.AutoHashMapUnmanaged(u64, [log_sector_size]u8) = .empty;
        errdefer log_overlay.deinit(allocator);

        const replay_res = replayVhdxLog(
            allocator,
            h,
            &hdr,
            actual_file_size,
            if (read_only) &log_overlay else null,
        ) catch return blockdev.Error.IoFailed;
        actual_file_size = replay_res.max_file_size;

        const readMeta = struct {
            fn call(handle: HANDLE, ov: *const std.AutoHashMapUnmanaged(u64, [log_sector_size]u8), buf: []u8, off: u64) bool {
                if (ov.count() == 0) return readExactAt(handle, buf, off);
                return readWithOverlay(handle, ov, buf, off);
            }
        }.call;

        // 4. Parse Region Tables (0x30000 and 0x40000), checking IsRequired on unknown GUIDs and recording ALL
        //    unknown optional regions so overlap validation & compact() preserve them untouched!
        const reg_buf = allocator.alloc(u8, 65536) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(reg_buf);

        var bat_off: u64 = 0;
        var bat_len: u32 = 0;
        var meta_off: u64 = 0;
        var meta_len: u32 = 0;
        var reg_found = false;
        var extra_regions_list: std.ArrayList(FileRange) = .empty;
        defer extra_regions_list.deinit(allocator);

        for ([_]u64{ 0x30000, 0x40000 }) |off| {
            if (!readMeta(h, &log_overlay, reg_buf, off)) continue;
            if (!std.mem.eql(u8, reg_buf[0..4], vhdx_region_sig)) continue;
            const stored_crc = std.mem.readInt(u32, reg_buf[4..8], .little);
            std.mem.writeInt(u32, reg_buf[4..8], 0, .little);
            if (Crc32c.hash(reg_buf) != stored_crc) continue;

            const entry_count = std.mem.readInt(u32, reg_buf[8..12], .little);
            if (entry_count > 2047) return blockdev.Error.IoFailed;

            extra_regions_list.clearRetainingCapacity();
            bat_off = 0;
            bat_len = 0;
            meta_off = 0;
            meta_len = 0;

            var i: u32 = 0;
            while (i < entry_count) : (i += 1) {
                const base: usize = 16 + @as(usize, i) * 32;
                if (base + 32 > reg_buf.len) return blockdev.Error.IoFailed;
                const g = reg_buf[base .. base + 16];
                const r_off = std.mem.readInt(u64, reg_buf[base + 16 ..][0..8], .little);
                const r_len = std.mem.readInt(u32, reg_buf[base + 24 ..][0..4], .little);
                const r_req = std.mem.readInt(u32, reg_buf[base + 28 ..][0..4], .little);
                const r_len_u64: u64 = r_len;
                const r_end = std.math.add(u64, r_off, r_len_u64) catch return blockdev.Error.IoFailed;
                if (r_off < vhdx_mib or (r_off % vhdx_mib) != 0 or r_len_u64 == 0 or (r_len_u64 % vhdx_mib) != 0 or r_end > actual_file_size) {
                    return blockdev.Error.IoFailed;
                }
                if (std.mem.eql(u8, g, &guid_region_bat)) {
                    if (bat_off != 0) return blockdev.Error.IoFailed;
                    bat_off = r_off;
                    bat_len = r_len;
                } else if (std.mem.eql(u8, g, &guid_region_metadata)) {
                    if (meta_off != 0) return blockdev.Error.IoFailed;
                    meta_off = r_off;
                    meta_len = r_len;
                } else {
                    if ((r_req & 1) != 0) return blockdev.Error.IoFailed;
                    extra_regions_list.append(allocator, .{ .start = r_off, .end = r_end }) catch return blockdev.Error.OutOfMemory;
                }
            }
            reg_found = true;
            break;
        }
        if (!reg_found or bat_off == 0 or meta_off == 0) return blockdev.Error.IoFailed;

        // ZIG-VHDX-RANGES: Build a unified checked interval list covering Header/Region, Log, ALL regions
        // (including unknown optional regions), and later ALL active BAT payload & sector bitmap spans.
        var used_ranges: std.ArrayList(FileRange) = .empty;
        defer used_ranges.deinit(allocator);

        const bat_len_u64: u64 = bat_len;
        const meta_len_u64: u64 = meta_len;
        const log_len_u64: u64 = hdr.log_length;
        if (meta_len_u64 < 65536) return blockdev.Error.IoFailed;

        used_ranges.append(allocator, .{ .start = 0, .end = vhdx_mib }) catch return blockdev.Error.OutOfMemory;
        used_ranges.append(allocator, .{ .start = bat_off, .end = bat_off + bat_len_u64 }) catch return blockdev.Error.OutOfMemory;
        used_ranges.append(allocator, .{ .start = meta_off, .end = meta_off + meta_len_u64 }) catch return blockdev.Error.OutOfMemory;
        if (log_len_u64 > 0) {
            const log_end = std.math.add(u64, hdr.log_offset, log_len_u64) catch return blockdev.Error.IoFailed;
            if (hdr.log_offset < vhdx_mib or (hdr.log_offset % vhdx_mib) != 0 or (log_len_u64 % vhdx_mib) != 0 or log_end > actual_file_size) {
                return blockdev.Error.IoFailed;
            }
            used_ranges.append(allocator, .{ .start = hdr.log_offset, .end = log_end }) catch return blockdev.Error.OutOfMemory;
        }
        for (extra_regions_list.items) |er| {
            used_ranges.append(allocator, er) catch return blockdev.Error.OutOfMemory;
        }
        // Validate non-overlap among header/log/regions before trusting metadata region contents.
        std.mem.sort(FileRange, used_ranges.items, {}, FileRange.lt);
        if (used_ranges.items.len > 1) {
            for (1..used_ranges.items.len) |ri| {
                if (used_ranges.items[ri - 1].end > used_ranges.items[ri].start) {
                    return blockdev.Error.IoFailed;
                }
            }
        }

        // 5. Parse Metadata Table, strictly checking IsRequired (bit 2 = 0x04), entry bounds, and non-overlap.
        if (meta_len_u64 > 16 * vhdx_mib) return blockdev.Error.IoFailed;
        const eff_meta_len: usize = @intCast(meta_len_u64);
        const meta_buf = allocator.alloc(u8, eff_meta_len) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(meta_buf);
        if (!readMeta(h, &log_overlay, meta_buf, meta_off)) return blockdev.Error.IoFailed;
        if (!std.mem.eql(u8, meta_buf[0..8], vhdx_meta_sig)) return blockdev.Error.IoFailed;

        const meta_count = std.mem.readInt(u16, meta_buf[10..12], .little);
        if (meta_count > 2047) return blockdev.Error.IoFailed;

        var meta_ranges: std.ArrayList(FileRange) = .empty;
        defer meta_ranges.deinit(allocator);

        var has_file_params = false;
        var has_virtual_size = false;
        var has_logical_ss = false;
        var has_physical_ss = false;
        var block_size: u64 = 0;
        var virtual_size: u64 = 0;
        var vds_item_off: u32 = 0;
        var logical_sector_size: u32 = 0;
        var physical_sector_size: u32 = 0;
        var leave_alloc = false;
        var has_parent = false;
        var parent_loc_slice: ?[]const u8 = null;

        var mi: usize = 0;
        while (mi < meta_count) : (mi += 1) {
            const base = 32 + mi * 32;
            if (base + 32 > 65536 or base + 32 > meta_buf.len) return blockdev.Error.IoFailed;
            const g = meta_buf[base .. base + 16];
            const item_off: u64 = std.mem.readInt(u32, meta_buf[base + 16 ..][0..4], .little);
            const item_len: u64 = std.mem.readInt(u32, meta_buf[base + 20 ..][0..4], .little);
            const item_flags: u32 = std.mem.readInt(u32, meta_buf[base + 24 ..][0..4], .little);
            const is_required = (item_flags & 0x04) != 0;

            // Per [MS-VHDX] §2.6.2, metadata entries must not overlap the 64 KiB header or each other.
            if (item_len == 0) {
                if (item_off != 0) return blockdev.Error.IoFailed;
            } else {
                const item_end = std.math.add(u64, item_off, item_len) catch return blockdev.Error.IoFailed;
                if (item_off < 65536 or item_end > meta_buf.len) return blockdev.Error.IoFailed;
                meta_ranges.append(allocator, .{ .start = item_off, .end = item_end }) catch return blockdev.Error.OutOfMemory;
            }

            const known = std.mem.eql(u8, g, &guid_meta_file_parameters) or
                std.mem.eql(u8, g, &guid_meta_virtual_disk_size) or
                std.mem.eql(u8, g, &guid_meta_page83_data) or
                std.mem.eql(u8, g, &guid_meta_logical_sector_size) or
                std.mem.eql(u8, g, &guid_meta_physical_sector_size) or
                std.mem.eql(u8, g, &guid_meta_parent_locator);

            if (!known) {
                if (is_required) return blockdev.Error.IoFailed;
                continue;
            }
            const val = meta_buf[@intCast(item_off) .. @intCast(item_off + item_len)];
            if (std.mem.eql(u8, g, &guid_meta_file_parameters)) {
                if (val.len < 8) return blockdev.Error.IoFailed;
                block_size = std.mem.readInt(u32, val[0..4], .little);
                const flags_val = std.mem.readInt(u32, val[4..8], .little);
                leave_alloc = (flags_val & 1) != 0;
                has_parent = (flags_val & 2) != 0;
                has_file_params = true;
            } else if (std.mem.eql(u8, g, &guid_meta_virtual_disk_size)) {
                if (val.len < 8) return blockdev.Error.IoFailed;
                virtual_size = std.mem.readInt(u64, val[0..8], .little);
                vds_item_off = @intCast(item_off);
                has_virtual_size = true;
            } else if (std.mem.eql(u8, g, &guid_meta_logical_sector_size)) {
                if (val.len < 4) return blockdev.Error.IoFailed;
                logical_sector_size = std.mem.readInt(u32, val[0..4], .little);
                has_logical_ss = true;
            } else if (std.mem.eql(u8, g, &guid_meta_physical_sector_size)) {
                if (val.len < 4) return blockdev.Error.IoFailed;
                physical_sector_size = std.mem.readInt(u32, val[0..4], .little);
                has_physical_ss = true;
            } else if (std.mem.eql(u8, g, &guid_meta_parent_locator)) {
                parent_loc_slice = val;
            }
        }
        std.mem.sort(FileRange, meta_ranges.items, {}, FileRange.lt);
        if (meta_ranges.items.len > 1) {
            for (1..meta_ranges.items.len) |ri| {
                if (meta_ranges.items[ri - 1].end > meta_ranges.items[ri].start) {
                    return blockdev.Error.IoFailed;
                }
            }
        }

        // ZIG-VHDX-GEOMETRY: Strictly validate required [MS-VHDX] §2.6 geometry fields & protocol bounds
        // BEFORE any division, chunk_ratio, or BAT allocation!
        if (!has_file_params or !has_virtual_size or !has_logical_ss or !has_physical_ss) {
            return blockdev.Error.IoFailed;
        }
        if (logical_sector_size != 512 and logical_sector_size != 4096) return blockdev.Error.IoFailed;
        if (physical_sector_size != 512 and physical_sector_size != 4096) return blockdev.Error.IoFailed;
        if (physical_sector_size < logical_sector_size) return blockdev.Error.IoFailed;
        if (block_size < vhdx_mib or block_size > 256 * vhdx_mib or (block_size & (block_size - 1)) != 0) {
            return blockdev.Error.IoFailed;
        }
        const max_virtual_size: u64 = 64 * 1024 * 1024 * 1024 * 1024; // 64 TiB [MS-VHDX] spec limit
        if (virtual_size == 0 or virtual_size > max_virtual_size or (virtual_size % logical_sector_size) != 0) {
            return blockdev.Error.IoFailed;
        }

        // 6. Differencing VHDX: resolve Parent Locator in [MS-VHDX] spec order
        //    (relative_path -> volume_path -> absolute_win32_path), verifying DataWriteGuid & geometry
        //    on EACH candidate before accepting it (ZIG-VHDX-PARENT-LOOKUP)!
        var parent_dev: ?*VhdxDevice = null;
        errdefer if (parent_dev) |pd| {
            pd.close();
            allocator.destroy(pd);
        };

        if (has_parent) {
            const loc_raw = parent_loc_slice orelse return blockdev.Error.IoFailed;
            var loc = parseParentLocator(allocator, loc_raw) catch return blockdev.Error.IoFailed;
            defer loc.deinit(allocator);
            if (!loc.has_linkage) return blockdev.Error.IoFailed;

            const child_abs = resolveFullPathUtf8(allocator, path) catch return blockdev.Error.InvalidPath;
            defer allocator.free(child_abs);
            const child_dir = std.fs.path.dirname(child_abs) orelse ".";

            var rel_joined: ?[]u8 = null;
            defer if (rel_joined) |rj| allocator.free(rj);
            if (loc.relative_path) |rel| {
                rel_joined = std.fs.path.join(allocator, &.{ child_dir, rel }) catch return blockdev.Error.OutOfMemory;
            }

            const candidates = [_]?[]const u8{
                rel_joined,
                loc.volume_path,
                loc.absolute_win32_path,
            };

            var opened_parent: ?VhdxDevice = null;
            var saw_mismatch = false;
            for (candidates) |cand_opt| {
                const cand = cand_opt orelse continue;
                var pd = openInternal(allocator, cand, true, .{}, depth + 1) catch continue;
                const linkage_ok = std.mem.eql(u8, &loc.parent_linkage, &pd.header.data_write_guid);
                const geom_ok = (pd.virtual_size == virtual_size and pd.sector_size == @as(usize, @intCast(logical_sector_size)));
                if (linkage_ok and geom_ok) {
                    opened_parent = pd;
                    break;
                }
                saw_mismatch = true;
                pd.close();
            }

            var pd_val = opened_parent orelse return if (saw_mismatch) blockdev.Error.IoFailed else blockdev.Error.OpenFailed;
            errdefer pd_val.close();

            const pd_ptr = allocator.create(VhdxDevice) catch return blockdev.Error.OutOfMemory;
            pd_ptr.* = pd_val;
            parent_dev = pd_ptr;
        }

        // 7. Load Block Allocation Table (BAT) with overflow-safe geometry arithmetic & global range overlap validation.
        const chunk_ratio: u64 = ((@as(u64, 1) << 23) * @as(u64, logical_sector_size)) / block_size;
        if (chunk_ratio == 0) return blockdev.Error.IoFailed;
        const total_payload_blocks: u64 = divCeilU64(virtual_size, block_size);
        const total_bat_entries: u64 = if (total_payload_blocks == 0)
            0
        else if (has_parent) blk: {
            const num_chunks = divCeilU64(total_payload_blocks, chunk_ratio);
            break :blk std.math.mul(u64, num_chunks, chunk_ratio + 1) catch return blockdev.Error.IoFailed;
        } else blk: {
            const sb_slots = (total_payload_blocks - 1) / chunk_ratio;
            break :blk std.math.add(u64, total_payload_blocks, sb_slots) catch return blockdev.Error.IoFailed;
        };

        const required_bat_bytes = std.math.mul(u64, total_bat_entries, 8) catch return blockdev.Error.IoFailed;
        if (required_bat_bytes > bat_len_u64 or required_bat_bytes > 256 * vhdx_mib) return blockdev.Error.IoFailed;

        const bat_raw = allocator.alloc(u8, @intCast(required_bat_bytes)) catch return blockdev.Error.OutOfMemory;
        defer allocator.free(bat_raw);
        if (!readMeta(h, &log_overlay, bat_raw, bat_off)) return blockdev.Error.IoFailed;

        const bat_entries = allocator.alloc(u64, @intCast(total_bat_entries)) catch return blockdev.Error.OutOfMemory;
        errdefer allocator.free(bat_entries);
        var min_safe_end: u64 = actual_file_size;
        for (used_ranges.items) |ur| {
            if (ur.end > min_safe_end) min_safe_end = ur.end;
        }

        const chunk_stride: usize = @intCast(chunk_ratio + 1);
        for (0..bat_entries.len) |idx| {
            const entry = std.mem.readInt(u64, bat_raw[idx * 8 ..][0..8], .little);
            bat_entries[idx] = entry;
            if (((entry >> 3) & 0x1FFFF) != 0) return blockdev.Error.IoFailed;
            const is_sb_slot = ((idx + 1) % chunk_stride) == 0;
            const state = entry & 0x7;
            const has_phys = if (is_sb_slot)
                (state == sb_block_present)
            else
                (state == bat_state_fully_present or state == bat_state_partially_present);
            if (has_phys) {
                const phys_off = (entry >> 20) << 20;
                const span_len: u64 = if (is_sb_slot) vhdx_mib else block_size;
                const phys_end = std.math.add(u64, phys_off, span_len) catch return blockdev.Error.IoFailed;
                if (phys_off < vhdx_mib or phys_end > actual_file_size) {
                    return blockdev.Error.IoFailed;
                }
                used_ranges.append(allocator, .{ .start = phys_off, .end = phys_end }) catch return blockdev.Error.OutOfMemory;
                if (phys_end > min_safe_end) min_safe_end = phys_end;
            }
        }

        // ZIG-VHDX-RANGES: Global interval sweep rejects ANY overlap/aliasing between payload blocks,
        // sector bitmaps, BAT, Metadata, Log, Header, and unknown optional regions!
        std.mem.sort(FileRange, used_ranges.items, {}, FileRange.lt);
        if (used_ranges.items.len > 1) {
            for (1..used_ranges.items.len) |ri| {
                if (used_ranges.items[ri - 1].end > used_ranges.items[ri].start) {
                    return blockdev.Error.IoFailed;
                }
            }
        }

        const extra_regions = extra_regions_list.toOwnedSlice(allocator) catch return blockdev.Error.OutOfMemory;
        errdefer allocator.free(extra_regions);

        const file_end_off = divCeilU64(min_safe_end, vhdx_mib) * vhdx_mib;
        const want_journal = opts.enable_log_journal and !read_only;
        if (want_journal) {
            // Strictly reject opening when log journaling was explicitly requested but the VHDX log region
            // is missing, undersized, unsupported version, or out of bounds — NEVER silently fall back to unjournaled writes!
            const log_end = std.math.add(u64, hdr.log_offset, @as(u64, hdr.log_length)) catch return blockdev.Error.IoFailed;
            if (hdr.log_version != 0 or hdr.log_length < vhdx_mib or hdr.log_offset < vhdx_mib or log_end > actual_file_size) {
                return blockdev.Error.IoFailed;
            }
        }

        return .{
            .allocator = allocator,
            .handle = h,
            .read_only = read_only,
            .virtual_size = virtual_size,
            .block_size = block_size,
            .sector_size = @intCast(logical_sector_size),
            .chunk_ratio = chunk_ratio,
            .bat_file_off = bat_off,
            .bat_len = bat_len,
            .meta_file_off = meta_off,
            .meta_len = meta_len,
            .vds_item_off = vds_item_off,
            .bat_entries = bat_entries,
            .extra_regions = extra_regions,
            .file_end_off = file_end_off,
            .leave_alloc = leave_alloc,
            .has_parent = has_parent,
            .header = hdr,
            .replayed_log_entries = replay_res.entries_replayed,
            .log_overlay = log_overlay,
            .parent = parent_dev,
            .enable_log_journal = want_journal,
        };
    }

    pub fn device(self: *VhdxDevice) blockdev.Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// ZIG-VHDX-CHECKPOINT: Fallible checkpoint that clears LogGuid ONLY when every journaled
    /// metadata sector has been applied to its home location AND durably flushed!
    pub fn checkpoint(self: *VhdxDevice) blockdev.Error!void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        return self.checkpointLocked();
    }

    fn checkpointLocked(self: *VhdxDevice) blockdev.Error!void {
        if (self.read_only or self.handle == INVALID_HANDLE_VALUE) return;
        if (self.sticky_err) |e| return e;
        if (!self.journal_active) return;
        if (self.journal_home_dirty) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        if (comptime builtin.is_test) {
            if (self.inject_checkpoint_flush_fail) {
                self.sticky_err = blockdev.Error.IoFailed;
                return blockdev.Error.IoFailed;
            }
        }
        if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        var clean_hdr = self.header;
        clean_hdr.log_guid = @splat(0);
        if (!writeDualHeaders(self.handle, &clean_hdr)) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        self.header = clean_hdr;
        self.journal_active = false;
    }

    pub fn close(self: *VhdxDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (!self.read_only and self.handle != INVALID_HANDLE_VALUE and self.pending_bat_indices.items.len > 0 and self.sticky_err == null) {
            self.flushPendingBatLocked() catch {};
        }
        // Only clear LogGuid during destructor cleanup if NO home write is pending and NO sticky error occurred;
        // otherwise preserve the dirty header on disk so the next open can safely replay the log!
        if (!self.read_only and self.handle != INVALID_HANDLE_VALUE and self.journal_active and !self.journal_home_dirty and self.sticky_err == null) {
            self.checkpointLocked() catch {};
        }
        self.pending_bat_indices.deinit(self.allocator);
        if (self.parent) |pd| {
            pd.close();
            self.allocator.destroy(pd);
            self.parent = null;
        }
        self.log_overlay.deinit(self.allocator);
        if (self.handle != INVALID_HANDLE_VALUE) {
            _ = CloseHandle(self.handle);
            self.handle = INVALID_HANDLE_VALUE;
        }
        if (self.bat_entries.len > 0) {
            self.allocator.free(self.bat_entries);
            self.bat_entries = &.{};
        }
        if (self.extra_regions.len > 0) {
            self.allocator.free(self.extra_regions);
            self.extra_regions = &.{};
        }
    }

    inline fn payloadBatIndex(self: *const VhdxDevice, blk_idx: u64) usize {
        return @intCast(blk_idx + (blk_idx / self.chunk_ratio));
    }

    inline fn sbBatIndex(self: *const VhdxDevice, chunk_idx: u64) usize {
        return @intCast((chunk_idx + 1) * (self.chunk_ratio + 1) - 1);
    }

    fn readWithOverlay(
        handle: HANDLE,
        overlay: *const std.AutoHashMapUnmanaged(u64, [log_sector_size]u8),
        buf: []u8,
        off: u64,
    ) bool {
        var done: usize = 0;
        while (done < buf.len) {
            const cur_off = off + done;
            const sec_off = (cur_off / log_sector_size) * log_sector_size;
            const in_sec: usize = @intCast(cur_off - sec_off);
            const n = @min(buf.len - done, log_sector_size - in_sec);
            if (overlay.getPtr(sec_off)) |sec| {
                @memcpy(buf[done .. done + n], sec[in_sec .. in_sec + n]);
            } else {
                if (!readExactAt(handle, buf[done .. done + n], cur_off)) return false;
            }
            done += n;
        }
        return true;
    }

    inline fn readRaw(self: *const VhdxDevice, buf: []u8, off: u64) bool {
        if (self.log_overlay.count() == 0) return readExactAt(self.handle, buf, off);
        return readWithOverlay(self.handle, &self.log_overlay, buf, off);
    }

    /// Rotates FileWriteGuid & DataWriteGuid in dual VHDX Headers before the very first write (zero hot-path cost!).
    fn ensureWriteGuidRotatedLocked(self: *VhdxDevice) blockdev.Error!void {
        if (self.write_guid_rotated) return;
        self.header.file_write_guid = generateGuidV4();
        self.header.data_write_guid = generateGuidV4();
        if (!writeDualHeaders(self.handle, &self.header)) return blockdev.Error.IoFailed;
        self.write_guid_rotated = true;
    }

    /// Writes modified 4 KiB metadata sector(s) through the [MS-VHDX] circular log when `enable_log_journal` is enabled.
    fn writeJournaledMetadataSectorsLocked(self: *VhdxDevice, sectors: []const JournalSector) blockdev.Error!void {
        if (!self.enable_log_journal) {
            for (sectors) |s| {
                if (!writeExactAt(self.handle, &s.data, s.file_off)) return blockdev.Error.IoFailed;
            }
            return;
        }
        // Fail closed if journaling is enabled yet the log region is unusable (NEVER silently downgrade!).
        if (self.header.log_version != 0 or self.header.log_length < vhdx_mib or self.header.log_offset < vhdx_mib) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }

        const activating_journal = !self.journal_active;
        const active_guid = if (activating_journal) generateGuidV4() else self.journal_guid;
        const active_seq: u64 = if (activating_journal) 1 else self.journal_seq;
        const active_head: u32 = if (activating_journal) 0 else self.journal_head;

        const tail = active_head;
        const entry_raw = buildLogEntry(
            self.allocator,
            active_guid,
            active_seq,
            tail,
            self.file_end_off,
            self.file_end_off,
            sectors,
        ) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(entry_raw);

        // 1. Write & flush the valid log entry to the circular log region BEFORE publishing a dirty LogGuid header!
        const log_len: usize = self.header.log_length;
        if (entry_raw.len > log_len) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        const head: usize = active_head;
        const first = @min(entry_raw.len, log_len - head);
        if (!writeExactAt(self.handle, entry_raw[0..first], self.header.log_offset + head)) {
            return blockdev.Error.IoFailed;
        }
        if (first < entry_raw.len) {
            if (!writeExactAt(self.handle, entry_raw[first..], self.header.log_offset)) {
                return blockdev.Error.IoFailed;
            }
        }
        if (FlushFileBuffers(self.handle) == 0) return blockdev.Error.IoFailed;

        // 2. If the log was inactive, now publish the non-zero LogGuid in dual Headers & flush.
        if (activating_journal) {
            self.journal_guid = active_guid;
            self.header.log_guid = active_guid;
            self.header.log_version = 0;
            if (!writeDualHeaders(self.handle, &self.header)) return blockdev.Error.IoFailed;
            if (FlushFileBuffers(self.handle) == 0) return blockdev.Error.IoFailed;
            self.journal_active = true;
        }

        self.journal_head = @intCast((head + entry_raw.len) % log_len);
        self.journal_seq = active_seq + 1;

        // 3. ZIG-VHDX-CHECKPOINT: Mark home metadata dirty BEFORE writing home sectors so any failure
        //    leaves LogGuid intact on disk (preventing close() from discarding the only recovery copy!).
        self.journal_home_dirty = true;
        if (comptime builtin.is_test) {
            if (self.inject_home_write_fail) {
                self.sticky_err = blockdev.Error.IoFailed;
                return blockdev.Error.IoFailed;
            }
        }
        for (sectors) |s| {
            if (!writeExactAt(self.handle, &s.data, s.file_off)) {
                self.sticky_err = blockdev.Error.IoFailed;
                return blockdev.Error.IoFailed;
            }
        }
        if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        self.journal_home_dirty = false;
    }

    fn commitBatEntryLocked(self: *VhdxDevice, bat_idx: usize, new_entry: u64) blockdev.Error!void {
        if (!self.enable_log_journal) {
            var eb: [8]u8 = undefined;
            std.mem.writeInt(u64, &eb, new_entry, .little);
            if (!writeExactAt(self.handle, &eb, self.bat_file_off + @as(u64, bat_idx) * 8)) {
                return blockdev.Error.IoFailed;
            }
            self.bat_entries[bat_idx] = new_entry;
            return;
        }

        const entry_file_off = self.bat_file_off + @as(u64, bat_idx) * 8;
        const sec_off = (entry_file_off / log_sector_size) * log_sector_size;
        const in_sec: usize = @intCast(entry_file_off - sec_off);
        var sec: [log_sector_size]u8 = undefined;
        if (!readExactAt(self.handle, &sec, sec_off)) return blockdev.Error.IoFailed;
        std.mem.writeInt(u64, sec[in_sec..][0..8], new_entry, .little);

        try self.writeJournaledMetadataSectorsLocked(&.{.{ .file_off = sec_off, .data = sec }});
        self.bat_entries[bat_idx] = new_entry;
    }

    fn ensureSbAllocatedLocked(self: *VhdxDevice, chunk_idx: u64) blockdev.Error!u64 {
        const sb_idx = self.sbBatIndex(chunk_idx);
        const sb_entry = self.bat_entries[sb_idx];
        if ((sb_entry & 0x7) == sb_block_present) {
            return (sb_entry >> 20) << 20;
        }
        const phys_sb_off = self.file_end_off;
        const new_end = phys_sb_off + vhdx_mib;
        if (SetFilePointerEx(self.handle, @intCast(new_end), null, FILE_BEGIN) == 0 or
            SetEndOfFile(self.handle) == 0)
        {
            return blockdev.Error.IoFailed;
        }
        // Crash-ordering invariant: flush extended zeroed 1 MiB sector-bitmap EOF BEFORE publishing its BAT entry!
        if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        self.file_end_off = new_end;
        const new_sb_entry: u64 = ((phys_sb_off / vhdx_mib) << 20) | sb_block_present;
        try self.commitBatEntryLocked(sb_idx, new_sb_entry);
        if (!self.enable_log_journal) {
            if (FlushFileBuffers(self.handle) == 0) {
                self.sticky_err = blockdev.Error.IoFailed;
                return blockdev.Error.IoFailed;
            }
        }
        return phys_sb_off;
    }

    fn readAtThreadSafe(self: *VhdxDevice, buf: []u8, off: u64) blockdev.Error!usize {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        return self.readAtLocked(buf, off);
    }

    fn readPartialBlockLocked(self: *const VhdxDevice, blk_idx: u64, in_blk: u64, phys_blk_off: u64, dst: []u8) blockdev.Error!void {
        const chunk_idx = blk_idx / self.chunk_ratio;
        const blk_in_chunk = blk_idx % self.chunk_ratio;
        const sb_entry = self.bat_entries[self.sbBatIndex(chunk_idx)];
        if ((sb_entry & 0x7) != sb_block_present) {
            if (self.parent) |p| {
                _ = try p.readAtThreadSafe(dst, blk_idx * self.block_size + in_blk);
                return;
            }
            @memset(dst, 0);
            return;
        }
        const phys_sb_off = (sb_entry >> 20) << 20;
        const ss: u64 = self.sector_size;
        const sectors_per_blk = self.block_size / ss;
        const blk_bm_bytes: usize = @intCast((sectors_per_blk + 7) / 8);
        const blk_bm_off = phys_sb_off + (blk_in_chunk * sectors_per_blk) / 8;

        const bm = self.allocator.alloc(u8, blk_bm_bytes) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(bm);
        if (!self.readRaw(bm, blk_bm_off)) return blockdev.Error.IoFailed;

        var done: usize = 0;
        while (done < dst.len) {
            const cur_in_blk = in_blk + done;
            const sec_idx = cur_in_blk / ss;
            const bit_present = ((bm[@intCast(sec_idx / 8)] >> @intCast(sec_idx & 7)) & 1) != 0;

            var run_end_in_blk = @min(in_blk + dst.len, (sec_idx + 1) * ss);
            var next_sec = sec_idx + 1;
            while (run_end_in_blk < in_blk + dst.len) : (next_sec += 1) {
                const next_present = ((bm[@intCast(next_sec / 8)] >> @intCast(next_sec & 7)) & 1) != 0;
                if (next_present != bit_present) break;
                run_end_in_blk = @min(in_blk + dst.len, (next_sec + 1) * ss);
            }
            const run_len: usize = @intCast(run_end_in_blk - cur_in_blk);
            if (bit_present) {
                if (!self.readRaw(dst[done .. done + run_len], phys_blk_off + cur_in_blk)) {
                    return blockdev.Error.IoFailed;
                }
            } else if (self.parent) |p| {
                _ = try p.readAtThreadSafe(dst[done .. done + run_len], blk_idx * self.block_size + cur_in_blk);
            } else {
                @memset(dst[done .. done + run_len], 0);
            }
            done += run_len;
        }
    }

    fn readAtLocked(self: *const VhdxDevice, buf: []u8, off: u64) blockdev.Error!usize {
        if (buf.len == 0) return 0;
        if (off > self.virtual_size or buf.len > self.virtual_size - off) return blockdev.Error.OutOfBounds;

        var done: usize = 0;
        while (done < buf.len) {
            const cur_off = off + done;
            const blk_idx = cur_off / self.block_size;
            const in_blk = cur_off % self.block_size;
            const n: usize = @intCast(@min(@as(u64, buf.len - done), self.block_size - in_blk));

            const entry = self.bat_entries[self.payloadBatIndex(blk_idx)];
            const state = entry & 0x7;
            switch (state) {
                bat_state_fully_present => {
                    const phys_blk_off = (entry >> 20) << 20;
                    if (!self.readRaw(buf[done .. done + n], phys_blk_off + in_blk)) {
                        return blockdev.Error.IoFailed;
                    }
                },
                bat_state_zero, bat_state_unmapped, bat_state_undefined => {
                    // Per [MS-VHDX] §2.5.1, ZERO/UNMAPPED/UNDEFINED must read as zeros and NEVER fall back to parent!
                    @memset(buf[done .. done + n], 0);
                },
                bat_state_not_present => {
                    if (self.parent) |p| {
                        _ = try p.readAtThreadSafe(buf[done .. done + n], cur_off);
                    } else {
                        @memset(buf[done .. done + n], 0);
                    }
                },
                bat_state_partially_present => {
                    const phys_blk_off = (entry >> 20) << 20;
                    try self.readPartialBlockLocked(blk_idx, in_blk, phys_blk_off, buf[done .. done + n]);
                },
                else => return blockdev.Error.IoFailed,
            }
            done += n;
        }
        return done;
    }

    fn writeDifferencingBlockLocked(self: *VhdxDevice, blk_idx: u64, in_blk: u64, slice: []const u8) blockdev.Error!void {
        const bat_idx = self.payloadBatIndex(blk_idx);
        const entry = self.bat_entries[bat_idx];
        const state = entry & 0x7;

        if (state == bat_state_fully_present) {
            const phys_blk_off = (entry >> 20) << 20;
            if (!writeExactAt(self.handle, slice, phys_blk_off + in_blk)) return blockdev.Error.IoFailed;
            return;
        }

        if (state == bat_state_zero or state == bat_state_unmapped or state == bat_state_undefined) {
            if (simd_bytes.allZero(slice)) return;
            const phys_blk_off = self.file_end_off;
            const new_end = phys_blk_off + self.block_size;
            if (SetFilePointerEx(self.handle, @intCast(new_end), null, FILE_BEGIN) == 0 or
                SetEndOfFile(self.handle) == 0)
            {
                return blockdev.Error.IoFailed;
            }
            self.file_end_off = new_end;
            if (!writeExactAt(self.handle, slice, phys_blk_off + in_blk)) return blockdev.Error.IoFailed;
            // Strict ordering: flush child EOF + payload BEFORE publishing BAT entry!
            if (FlushFileBuffers(self.handle) == 0) {
                self.sticky_err = blockdev.Error.IoFailed;
                return blockdev.Error.IoFailed;
            }
            const new_entry: u64 = ((phys_blk_off / vhdx_mib) << 20) | bat_state_fully_present;
            try self.commitBatEntryLocked(bat_idx, new_entry);
            return;
        }

        const chunk_idx = blk_idx / self.chunk_ratio;
        const blk_in_chunk = blk_idx % self.chunk_ratio;
        const phys_sb_off = try self.ensureSbAllocatedLocked(chunk_idx);

        var phys_blk_off: u64 = 0;
        var newly_allocated = false;
        if (state == bat_state_partially_present) {
            phys_blk_off = (entry >> 20) << 20;
        } else {
            phys_blk_off = self.file_end_off;
            const new_end = phys_blk_off + self.block_size;
            if (SetFilePointerEx(self.handle, @intCast(new_end), null, FILE_BEGIN) == 0 or
                SetEndOfFile(self.handle) == 0)
            {
                return blockdev.Error.IoFailed;
            }
            self.file_end_off = new_end;
            newly_allocated = true;
        }

        const ss: u64 = self.sector_size;
        const sectors_per_blk = self.block_size / ss;
        const blk_bm_bytes: usize = @intCast((sectors_per_blk + 7) / 8);
        const blk_bm_off = phys_sb_off + (blk_in_chunk * sectors_per_blk) / 8;

        const bm = self.allocator.alloc(u8, blk_bm_bytes) catch return blockdev.Error.OutOfMemory;
        defer self.allocator.free(bm);
        if (newly_allocated) {
            @memset(bm, 0);
        } else {
            if (!readExactAt(self.handle, bm, blk_bm_off)) return blockdev.Error.IoFailed;
        }

        const first_sec = in_blk / ss;
        const last_sec = (in_blk + slice.len - 1) / ss;

        if (in_blk % ss != 0) {
            const bit = ((bm[@intCast(first_sec / 8)] >> @intCast(first_sec & 7)) & 1) != 0;
            if (!bit) {
                const sec_buf = self.allocator.alloc(u8, self.sector_size) catch return blockdev.Error.OutOfMemory;
                defer self.allocator.free(sec_buf);
                if (self.parent) |p| {
                    _ = try p.readAtThreadSafe(sec_buf, blk_idx * self.block_size + first_sec * ss);
                } else {
                    @memset(sec_buf, 0);
                }
                if (!writeExactAt(self.handle, sec_buf, phys_blk_off + first_sec * ss)) return blockdev.Error.IoFailed;
            }
        }
        if ((in_blk + slice.len) % ss != 0 and (last_sec != first_sec or in_blk % ss == 0)) {
            const bit = ((bm[@intCast(last_sec / 8)] >> @intCast(last_sec & 7)) & 1) != 0;
            if (!bit) {
                const sec_buf = self.allocator.alloc(u8, self.sector_size) catch return blockdev.Error.OutOfMemory;
                defer self.allocator.free(sec_buf);
                if (self.parent) |p| {
                    _ = try p.readAtThreadSafe(sec_buf, blk_idx * self.block_size + last_sec * ss);
                } else {
                    @memset(sec_buf, 0);
                }
                if (!writeExactAt(self.handle, sec_buf, phys_blk_off + last_sec * ss)) return blockdev.Error.IoFailed;
            }
        }

        if (!writeExactAt(self.handle, slice, phys_blk_off + in_blk)) return blockdev.Error.IoFailed;

        // Strict crash-ordering invariant for differencing VHDX:
        // Flush child EOF extension, RMW boundary sectors, and payload BEFORE updating Sector Bitmap or BAT!
        if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }

        var s = first_sec;
        while (s <= last_sec) : (s += 1) {
            bm[@intCast(s / 8)] |= @as(u8, 1) << @intCast(s & 7);
        }

        const all_present = std.mem.allEqual(u8, bm, 0xFF);
        const new_state: u64 = if (all_present) bat_state_fully_present else bat_state_partially_present;
        const new_entry: u64 = ((phys_blk_off / vhdx_mib) << 20) | new_state;

        if (!self.enable_log_journal) {
            if (!writeExactAt(self.handle, bm, blk_bm_off)) return blockdev.Error.IoFailed;
            if (new_entry != entry) {
                // Flush Sector Bitmap BEFORE publishing BAT transition so crash never exposes an unwritten bitmap!
                if (FlushFileBuffers(self.handle) == 0) {
                    self.sticky_err = blockdev.Error.IoFailed;
                    return blockdev.Error.IoFailed;
                }
                try self.commitBatEntryLocked(bat_idx, new_entry);
            }
            return;
        }

        // Journaled differencing path: bundle affected Sector Bitmap 4 KiB sector(s) + BAT 4 KiB sector atomically.
        var j_secs: std.ArrayList(JournalSector) = .empty;
        defer j_secs.deinit(self.allocator);

        const bm_sec_start = (blk_bm_off / log_sector_size) * log_sector_size;
        const bm_sec_end = ((blk_bm_off + bm.len + log_sector_size - 1) / log_sector_size) * log_sector_size;
        var cur_sec = bm_sec_start;
        while (cur_sec < bm_sec_end) : (cur_sec += log_sector_size) {
            var sec_data: [log_sector_size]u8 = undefined;
            if (!readExactAt(self.handle, &sec_data, cur_sec)) return blockdev.Error.IoFailed;
            const ov_s = @max(cur_sec, blk_bm_off);
            const ov_e = @min(cur_sec + log_sector_size, blk_bm_off + bm.len);
            const dst_off: usize = @intCast(ov_s - cur_sec);
            const src_off: usize = @intCast(ov_s - blk_bm_off);
            const cnt: usize = @intCast(ov_e - ov_s);
            @memcpy(sec_data[dst_off .. dst_off + cnt], bm[src_off .. src_off + cnt]);
            j_secs.append(self.allocator, .{ .file_off = cur_sec, .data = sec_data }) catch return blockdev.Error.OutOfMemory;
        }

        if (new_entry != entry) {
            const entry_off = self.bat_file_off + @as(u64, bat_idx) * 8;
            const bat_sec_off = (entry_off / log_sector_size) * log_sector_size;
            const in_sec: usize = @intCast(entry_off - bat_sec_off);
            var bat_sec: [log_sector_size]u8 = undefined;
            if (!readExactAt(self.handle, &bat_sec, bat_sec_off)) return blockdev.Error.IoFailed;
            std.mem.writeInt(u64, bat_sec[in_sec..][0..8], new_entry, .little);
            j_secs.append(self.allocator, .{ .file_off = bat_sec_off, .data = bat_sec }) catch return blockdev.Error.OutOfMemory;
        }

        try self.writeJournaledMetadataSectorsLocked(j_secs.items);
        self.bat_entries[bat_idx] = new_entry;
    }

    /// Punches a zero hole ONLY if the underlying file already has FILE_ATTRIBUTE_SPARSE_FILE.
    /// Never promotes a non-sparse .vhdx to sparse because Windows vhdmp.sys / Hyper-V rejects
    /// sparse VHDX files with 0xC03A001A (ERROR_VHD_SPARSE_HEADER_UNSUPPORTED).
    fn punchHoleIfAlreadySparseLocked(self: *VhdxDevice, phys_off: u64, len: u64) void {
        if (phys_off == 0 or len == 0) return;
        var info: ByHandleFileInformation = .{};
        if (GetFileInformationByHandle(self.handle, &info) == 0) return;
        if ((info.file_attributes & FILE_ATTRIBUTE_SPARSE_FILE) == 0) return;
        var zinfo: FileZeroDataInformation = .{
            .file_offset = @intCast(phys_off),
            .beyond_final_zero = @intCast(phys_off + len),
        };
        var returned: DWORD = 0;
        _ = DeviceIoControl(self.handle, FSCTL_SET_ZERO_DATA, &zinfo, @sizeOf(FileZeroDataInformation), null, 0, &returned, null);
    }

    const vtable: blockdev.Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
    };

    /// Publishes all newly allocated dynamic VHDX payload blocks in a single crash-safe sequence:
    ///   1. FlushFileBuffers (payload durability barrier)
    ///   2. Sort & deduplicate pending BAT indices, coalescing contiguous runs (or grouped 4 KiB journal sectors)
    ///   3. FlushFileBuffers (BAT durability barrier)
    fn flushPendingBatLocked(self: *VhdxDevice) blockdev.Error!void {
        if (self.pending_bat_indices.items.len == 0) return;

        // 1. Barrier: guarantee all newly written payload data is durable BEFORE BAT references it.
        const af_t0 = btrfs_metrics.monotonicNs();
        if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        _ = self.metrics.alloc_flush_ns.fetchAdd(btrfs_metrics.elapsedNs(af_t0), .monotonic);

        // 2. Sort and deduplicate pending BAT indices.
        const indices = self.pending_bat_indices.items;
        if (indices.len > 1) {
            std.mem.sort(usize, indices, {}, std.sort.asc(usize));
        }
        var uniq_len: usize = 0;
        for (indices) |bi| {
            if (uniq_len == 0 or indices[uniq_len - 1] != bi) {
                indices[uniq_len] = bi;
                uniq_len += 1;
            }
        }
        const uniq = indices[0..uniq_len];

        const bf_t0 = btrfs_metrics.monotonicNs();
        if (!self.enable_log_journal) {
            // Coalesce contiguous BAT entries (up to 4096 entries = 32 KiB per WriteFile).
            var run_buf: [4096 * 8]u8 = undefined;
            var i: usize = 0;
            while (i < uniq.len) {
                const start_bi = uniq[i];
                var run_cnt: usize = 1;
                while (i + run_cnt < uniq.len and run_cnt < 4096 and uniq[i + run_cnt] == start_bi + run_cnt) {
                    run_cnt += 1;
                }
                for (0..run_cnt) |k| {
                    std.mem.writeInt(u64, run_buf[k * 8 ..][0..8], self.bat_entries[start_bi + k], .little);
                }
                const run_off = self.bat_file_off + @as(u64, start_bi) * 8;
                if (!writeExactAt(self.handle, run_buf[0 .. run_cnt * 8], run_off)) {
                    self.sticky_err = blockdev.Error.IoFailed;
                    return blockdev.Error.IoFailed;
                }
                i += run_cnt;
            }
            if (FlushFileBuffers(self.handle) == 0) {
                self.sticky_err = blockdev.Error.IoFailed;
                return blockdev.Error.IoFailed;
            }
        } else {
            // Group modified BAT entries by 4 KiB sector and commit via [MS-VHDX] metadata journal.
            var j_secs: std.ArrayList(JournalSector) = .empty;
            defer j_secs.deinit(self.allocator);

            var i: usize = 0;
            while (i < uniq.len) {
                const first_off = self.bat_file_off + @as(u64, uniq[i]) * 8;
                const sec_off = (first_off / log_sector_size) * log_sector_size;
                var sec_buf: [log_sector_size]u8 = undefined;
                if (!readExactAt(self.handle, &sec_buf, sec_off)) return blockdev.Error.IoFailed;

                while (i < uniq.len) {
                    const e_off = self.bat_file_off + @as(u64, uniq[i]) * 8;
                    if ((e_off / log_sector_size) * log_sector_size != sec_off) break;
                    const in_sec: usize = @intCast(e_off - sec_off);
                    std.mem.writeInt(u64, sec_buf[in_sec..][0..8], self.bat_entries[uniq[i]], .little);
                    i += 1;
                }
                j_secs.append(self.allocator, .{ .file_off = sec_off, .data = sec_buf }) catch return blockdev.Error.OutOfMemory;
            }
            try self.writeJournaledMetadataSectorsLocked(j_secs.items);
        }
        _ = self.metrics.bat_flush_ns.fetchAdd(btrfs_metrics.elapsedNs(bf_t0), .monotonic);
        _ = self.metrics.bat_entries_published.fetchAdd(uniq.len, .monotonic);
        _ = self.metrics.bat_batch_flushes.fetchAdd(1, .monotonic);
        self.pending_bat_indices.clearRetainingCapacity();
    }

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) blockdev.Error!usize {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        // Shared RwLock allows concurrent multi-thread reads via explicit OVERLAPPED offsets!
        const lt0 = btrfs_metrics.monotonicNs();
        self.lock.lockShared();
        const ldt = btrfs_metrics.elapsedNs(lt0);
        if (ldt > 0) _ = self.metrics.rwlock_wait_ns.fetchAdd(ldt, .monotonic);
        defer self.lock.unlockShared();

        _ = self.metrics.read_calls.fetchAdd(1, .monotonic);
        _ = self.metrics.read_bytes.fetchAdd(buf.len, .monotonic);
        return self.readAtLocked(buf, off);
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) blockdev.Error!usize {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (data.len == 0) return 0;
        if (off > self.virtual_size or data.len > self.virtual_size - off) return blockdev.Error.OutOfBounds;

        _ = self.metrics.write_calls.fetchAdd(1, .monotonic);
        _ = self.metrics.write_bytes.fetchAdd(data.len, .monotonic);

        // Concurrent lock-shared fast path: when GUID is already rotated and ALL spanned blocks are
        // already `bat_state_fully_present`, multiple threads write distinct payload blocks in parallel!
        if (!self.has_parent) {
            const st0 = btrfs_metrics.monotonicNs();
            self.lock.lockShared();
            const sdt = btrfs_metrics.elapsedNs(st0);
            if (sdt > 0) _ = self.metrics.rwlock_wait_ns.fetchAdd(sdt, .monotonic);

            if (self.sticky_err) |e| {
                self.lock.unlockShared();
                return e;
            }
            if (self.write_guid_rotated) {
                var all_present = true;
                var scan: usize = 0;
                while (scan < data.len) {
                    const cur = off + scan;
                    const blk_idx = cur / self.block_size;
                    const in_blk = cur % self.block_size;
                    const n: usize = @intCast(@min(@as(u64, data.len - scan), self.block_size - in_blk));
                    const entry = self.bat_entries[self.payloadBatIndex(blk_idx)];
                    if ((entry & 0x7) != bat_state_fully_present) {
                        all_present = false;
                        break;
                    }
                    scan += n;
                }
                if (all_present) {
                    defer self.lock.unlockShared();
                    var done: usize = 0;
                    while (done < data.len) {
                        const cur = off + done;
                        const blk_idx = cur / self.block_size;
                        const in_blk = cur % self.block_size;
                        const n: usize = @intCast(@min(@as(u64, data.len - done), self.block_size - in_blk));
                        const entry = self.bat_entries[self.payloadBatIndex(blk_idx)];
                        const phys_blk_off = (entry >> 20) << 20;
                        if (!writeExactAt(self.handle, data[done .. done + n], phys_blk_off + in_blk)) {
                            return blockdev.Error.IoFailed;
                        }
                        done += n;
                    }
                    return done;
                }
            }
            self.lock.unlockShared();
        }

        const lt0 = btrfs_metrics.monotonicNs();
        self.lock.lockExclusive();
        const ldt = btrfs_metrics.elapsedNs(lt0);
        if (ldt > 0) _ = self.metrics.rwlock_wait_ns.fetchAdd(ldt, .monotonic);
        defer self.lock.unlockExclusive();
        if (self.sticky_err) |e| return e;

        if (!self.write_guid_rotated) {
            try self.ensureWriteGuidRotatedLocked();
        }

        var done: usize = 0;
        while (done < data.len) {
            const cur_off = off + done;
            const blk_idx = cur_off / self.block_size;
            const in_blk = cur_off % self.block_size;
            const n: usize = @intCast(@min(@as(u64, data.len - done), self.block_size - in_blk));
            const slice = data[done .. done + n];

            if (self.has_parent) {
                try self.writeDifferencingBlockLocked(blk_idx, in_blk, slice);
                done += n;
                continue;
            }

            const bat_idx = self.payloadBatIndex(blk_idx);
            const entry = self.bat_entries[bat_idx];
            const state = entry & 0x7;

            if (state != bat_state_fully_present) {
                if (simd_bytes.allZero(slice)) {
                    done += n;
                    continue;
                }
                if (!self.enable_log_journal) {
                    // Reserve BAT queue slot BEFORE extending file or mutating in-memory BAT so OOM can never
                    // leave an in-memory BAT entry that will not be flushed to disk on sync().
                    self.pending_bat_indices.ensureUnusedCapacity(self.allocator, 1) catch return blockdev.Error.OutOfMemory;
                }
                // Standalone dynamic VHDX: extend file & write payload now, deferring BAT publication
                // until sync/discard/close so all blocks allocated in a tx share ONE payload flush ->
                // ONE batched BAT write -> ONE BAT flush (crash-safe: on-disk BAT stays NotPresent until sync).
                const phys_blk_off = self.file_end_off;
                const new_end = phys_blk_off + self.block_size;
                const sl_t0 = btrfs_metrics.monotonicNs();
                if (SetFilePointerEx(self.handle, @intCast(new_end), null, FILE_BEGIN) == 0 or
                    SetEndOfFile(self.handle) == 0)
                {
                    return blockdev.Error.IoFailed;
                }
                _ = self.metrics.set_length_ns.fetchAdd(btrfs_metrics.elapsedNs(sl_t0), .monotonic);
                self.file_end_off = new_end;
                if (!writeExactAt(self.handle, slice, phys_blk_off + in_blk)) {
                    return blockdev.Error.IoFailed;
                }
                const new_entry: u64 = ((phys_blk_off / vhdx_mib) << 20) | bat_state_fully_present;
                if (self.enable_log_journal) {
                    const af_t0 = btrfs_metrics.monotonicNs();
                    if (FlushFileBuffers(self.handle) == 0) {
                        self.sticky_err = blockdev.Error.IoFailed;
                        return blockdev.Error.IoFailed;
                    }
                    _ = self.metrics.alloc_flush_ns.fetchAdd(btrfs_metrics.elapsedNs(af_t0), .monotonic);
                    const bf_t0 = btrfs_metrics.monotonicNs();
                    try self.commitBatEntryLocked(bat_idx, new_entry);
                    _ = self.metrics.bat_flush_ns.fetchAdd(btrfs_metrics.elapsedNs(bf_t0), .monotonic);
                    _ = self.metrics.bat_entries_published.fetchAdd(1, .monotonic);
                    _ = self.metrics.bat_batch_flushes.fetchAdd(1, .monotonic);
                } else {
                    self.bat_entries[bat_idx] = new_entry;
                    self.pending_bat_indices.appendAssumeCapacity(bat_idx);
                }
                _ = self.metrics.blocks_allocated.fetchAdd(1, .monotonic);
            } else {
                const phys_blk_off = (entry >> 20) << 20;
                if (!writeExactAt(self.handle, slice, phys_blk_off + in_blk)) {
                    return blockdev.Error.IoFailed;
                }
            }
            done += n;
        }
        return done;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) blockdev.Error!void {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (len == 0) return;
        if (off > self.virtual_size or len > self.virtual_size - off) return blockdev.Error.OutOfBounds;

        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (self.sticky_err) |e| return e;
        if (self.pending_bat_indices.items.len > 0) {
            try self.flushPendingBatLocked();
        }
        if (self.leave_alloc) return;

        if (!self.write_guid_rotated) {
            try self.ensureWriteGuidRotatedLocked();
        }

        const end = off + len;
        var pos = divCeilU64(off, self.block_size) * self.block_size;
        while (pos <= end and self.block_size <= end - pos) : (pos += self.block_size) {
            const blk_idx = pos / self.block_size;
            const bat_idx = self.payloadBatIndex(blk_idx);
            const entry = self.bat_entries[bat_idx];
            const state = entry & 0x7;
            if (state == bat_state_fully_present or state == bat_state_partially_present) {
                const phys_blk_off = (entry >> 20) << 20;
                try self.commitBatEntryLocked(bat_idx, bat_state_zero);
                self.punchHoleIfAlreadySparseLocked(phys_blk_off, self.block_size);
            }
        }
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        return self.virtual_size;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(ctx: *anyopaque) blockdev.Error!void {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return;
        const lt0 = btrfs_metrics.monotonicNs();
        self.lock.lockExclusive();
        const ldt = btrfs_metrics.elapsedNs(lt0);
        if (ldt > 0) _ = self.metrics.rwlock_wait_ns.fetchAdd(ldt, .monotonic);
        defer self.lock.unlockExclusive();
        if (self.sticky_err) |e| return e;

        const st0 = btrfs_metrics.monotonicNs();
        if (self.pending_bat_indices.items.len > 0) {
            try self.flushPendingBatLocked();
        } else if (FlushFileBuffers(self.handle) == 0) {
            self.sticky_err = blockdev.Error.IoFailed;
            return blockdev.Error.IoFailed;
        }
        const sdt = btrfs_metrics.elapsedNs(st0);
        _ = self.metrics.sync_calls.fetchAdd(1, .monotonic);
        _ = self.metrics.sync_ns.fetchAdd(sdt, .monotonic);
        self.metrics.sync_latency.recordNs(sdt);
    }

    fn closeImpl(ctx: *anyopaque) void {
        const self: *VhdxDevice = @ptrCast(@alignCast(ctx));
        self.close();
    }
};

/// Compacts a dynamic or differencing VHDX file in-place:
///   1. Reclaims all-zero present blocks (converting to NOT_PRESENT / ZERO).
///   2. Relocates tail blocks into lower-offset free holes, flushing payload copies BEFORE updating BAT
///      through the [MS-VHDX] log (ZIG-VHDX-COMPACT-ORDER).
///   3. Preserves all unknown optional regions (ZIG-VHDX-RANGES).
///   4. Checkpoints the log before truncating the physical file and clearing FILE_ATTRIBUTE_SPARSE_FILE.
/// Computes the exact maximum number of 4 KiB metadata sector updates that fit in a single
/// valid [MS-VHDX] circular log entry without overflowing `log_length`.
fn maxLogUpdatesForRegion(log_length: u32) usize {
    if (log_length < 2 * log_sector_size) return 0;
    const total_sectors: usize = log_length / log_sector_size;
    var n: usize = total_sectors - 1;
    while (n > 0) : (n -= 1) {
        const desc_bytes: usize = 64 + n * 32;
        const desc_sectors: usize = (desc_bytes + log_sector_size - 1) / log_sector_size;
        if ((desc_sectors + n) * log_sector_size <= log_length) return n;
    }
    return 0;
}

pub fn compact(allocator: std.mem.Allocator, path: []const u8) VhdxError!CompactReport {
    return compactWithOptions(allocator, path, .{});
}

/// Resizes a standalone dynamic [MS-VHDX] 1.0 container to `new_size` bytes.
/// Growth updates Metadata VirtualDiskSize and expands (or relocates when crossing BAT region capacity)
/// the BAT table per [MS-VHDX] 1.0 with GUID rotation and optional circular-log journaling.
/// Shrinking fails closed if any allocated payload block overlaps `[new_size, old_size)`.
pub fn resize(allocator: std.mem.Allocator, path: []const u8, new_size: u64, opts: ResizeOptions) VhdxError!ResizeReport {
    if (comptime builtin.os.tag != .windows) return VhdxError.VirtDiskLoadFailed;
    const min_size: u64 = 4 * vhdx_mib;
    const max_size: u64 = 64 * 1024 * 1024 * 1024 * 1024; // 64 TiB [MS-VHDX] spec limit

    var dev = VhdxDevice.openWithOptions(allocator, path, false, .{ .enable_log_journal = opts.enable_log_journal }) catch |err| switch (err) {
        blockdev.Error.OpenFailed => return VhdxError.OpenFailed,
        blockdev.Error.OutOfMemory => return VhdxError.OutOfMemory,
        blockdev.Error.InvalidPath => return VhdxError.InvalidPath,
        else => return VhdxError.IoFailed,
    };
    defer dev.close();

    if (dev.has_parent or dev.leave_alloc) return VhdxError.InvalidVhdx;
    if (dev.vds_item_off == 0 or dev.meta_file_off < vhdx_mib) return VhdxError.InvalidVhdx;
    if (new_size < min_size or new_size > max_size) return VhdxError.InvalidSize;
    const sec_sz: u64 = dev.sector_size;
    if ((new_size % sec_sz) != 0) return VhdxError.InvalidSize;

    const old_size = dev.virtual_size;
    if (new_size == old_size) {
        return .{
            .old_virtual_size = old_size,
            .new_virtual_size = new_size,
            .bat_relocated = false,
        };
    }

    dev.lock.lockExclusive();
    defer dev.lock.unlockExclusive();

    if (dev.pending_bat_indices.items.len > 0) {
        dev.flushPendingBatLocked() catch return VhdxError.IoFailed;
    }

    const old_payload_blocks = (old_size + dev.block_size - 1) / dev.block_size;
    const new_payload_blocks = (new_size + dev.block_size - 1) / dev.block_size;
    const old_bat_entries = if (old_payload_blocks > 0) old_payload_blocks + (old_payload_blocks - 1) / dev.chunk_ratio else 0;
    const new_bat_entries = if (new_payload_blocks > 0) new_payload_blocks + (new_payload_blocks - 1) / dev.chunk_ratio else 0;

    // Fail-closed shrink verification: refuse if any allocated block overlaps [new_size, old_size).
    if (new_size < old_size) {
        var blk_idx: u64 = new_payload_blocks;
        while (blk_idx < old_payload_blocks) : (blk_idx += 1) {
            const bat_idx: usize = @intCast(dev.payloadBatIndex(blk_idx));
            if (bat_idx >= dev.bat_entries.len) continue;
            const state = dev.bat_entries[bat_idx] & 0x7;
            if (state == bat_state_fully_present or state == bat_state_partially_present) {
                return VhdxError.InvalidSize;
            }
        }
        const rem = new_size % dev.block_size;
        if (rem != 0 and new_payload_blocks > 0) {
            const last_blk = new_payload_blocks - 1;
            const bat_idx: usize = @intCast(dev.payloadBatIndex(last_blk));
            if (bat_idx < dev.bat_entries.len) {
                const entry = dev.bat_entries[bat_idx];
                const state = entry & 0x7;
                if (state == bat_state_fully_present or state == bat_state_partially_present) {
                    const phys_off: u64 = (entry >> 20) << 20;
                    const tail_len: usize = @intCast(dev.block_size - rem);
                    const tail_buf = allocator.alloc(u8, tail_len) catch return VhdxError.OutOfMemory;
                    defer allocator.free(tail_buf);
                    if (!readExactAt(dev.handle, tail_buf, phys_off + rem)) return VhdxError.IoFailed;
                    if (!std.mem.allEqual(u8, tail_buf, 0)) return VhdxError.InvalidSize;
                }
            }
        }
    }

    // Rotate FileWriteGuid & DataWriteGuid before mutating container metadata.
    dev.ensureWriteGuidRotatedLocked() catch return VhdxError.IoFailed;

    // Build updated 4 KiB metadata sector for VirtualDiskSize.
    const vds_file_off: u64 = dev.meta_file_off + dev.vds_item_off;
    const vds_sec_off: u64 = (vds_file_off / log_sector_size) * log_sector_size;
    const in_vds_sec: usize = @intCast(vds_file_off - vds_sec_off);
    if (in_vds_sec + 8 > log_sector_size) return VhdxError.InvalidVhdx;
    var vds_sec: [log_sector_size]u8 = undefined;
    if (!readExactAt(dev.handle, &vds_sec, vds_sec_off)) return VhdxError.IoFailed;
    std.mem.writeInt(u64, vds_sec[in_vds_sec..][0..8], new_size, .little);

    const needed_bat_bytes = new_bat_entries * 8;
    var bat_relocated = false;

    if (needed_bat_bytes <= dev.bat_len) {
        // Case 1: Existing BAT region fits all new BAT entries.
        var sec_map: std.AutoHashMapUnmanaged(u64, [log_sector_size]u8) = .empty;
        defer sec_map.deinit(allocator);
        var sec_order: std.ArrayList(u64) = .empty;
        defer sec_order.deinit(allocator);

        const start_e = @min(old_bat_entries, new_bat_entries);
        const end_e = @max(old_bat_entries, new_bat_entries);
        var idx = start_e;
        while (idx < end_e) : (idx += 1) {
            const e_off = dev.bat_file_off + idx * 8;
            const s_off = (e_off / log_sector_size) * log_sector_size;
            const in_s: usize = @intCast(e_off - s_off);
            const gop = sec_map.getOrPut(allocator, s_off) catch return VhdxError.OutOfMemory;
            if (!gop.found_existing) {
                if (!readExactAt(dev.handle, gop.value_ptr, s_off)) return VhdxError.IoFailed;
                sec_order.append(allocator, s_off) catch return VhdxError.OutOfMemory;
            }
            std.mem.writeInt(u64, gop.value_ptr.*[in_s..][0..8], 0, .little);
        }

        var updates: std.ArrayList(JournalSector) = .empty;
        defer updates.deinit(allocator);
        for (sec_order.items) |s_off| {
            updates.append(allocator, .{ .file_off = s_off, .data = sec_map.get(s_off).? }) catch return VhdxError.OutOfMemory;
        }

        if (dev.enable_log_journal) {
            updates.append(allocator, .{ .file_off = vds_sec_off, .data = vds_sec }) catch return VhdxError.OutOfMemory;
            // Exact [MS-VHDX] log capacity bound and per-chunk checkpoint so circular wrap-around
            // can never overwrite an active uncheckpointed entry header!
            const max_per_entry = maxLogUpdatesForRegion(dev.header.log_length);
            if (max_per_entry < 1) return VhdxError.InvalidVhdx;
            var pos: usize = 0;
            while (pos < updates.items.len) {
                const end = @min(updates.items.len, pos + max_per_entry);
                dev.writeJournaledMetadataSectorsLocked(updates.items[pos..end]) catch return VhdxError.IoFailed;
                dev.checkpointLocked() catch return VhdxError.IoFailed;
                pos = end;
            }
        } else {
            if (updates.items.len > 0) {
                for (updates.items) |u| {
                    if (!writeExactAt(dev.handle, &u.data, u.file_off)) return VhdxError.IoFailed;
                }
                if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
            }
            if (!writeExactAt(dev.handle, &vds_sec, vds_sec_off)) return VhdxError.IoFailed;
            if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
        }
    } else {
        // Case 2: Relocate BAT to a new 1 MiB-aligned region at file_end_off and update both Region Tables + VirtualDiskSize.
        const new_bat_len_u64 = ((needed_bat_bytes + vhdx_mib - 1) / vhdx_mib) * vhdx_mib;
        if (new_bat_len_u64 > std.math.maxInt(u32)) return VhdxError.InvalidSize;
        const new_bat_len: u32 = @intCast(new_bat_len_u64);

        var new_bat_off = dev.file_end_off;
        const rem_off = new_bat_off % vhdx_mib;
        if (rem_off != 0) new_bat_off += vhdx_mib - rem_off;
        const new_file_end = new_bat_off + new_bat_len_u64;

        if (SetFilePointerEx(dev.handle, @intCast(new_file_end), null, FILE_BEGIN) == 0 or
            SetEndOfFile(dev.handle) == 0)
        {
            return VhdxError.IoFailed;
        }

        const old_bat_bytes: usize = @intCast(old_bat_entries * 8);
        if (old_bat_bytes > 0) {
            const old_raw = allocator.alloc(u8, old_bat_bytes) catch return VhdxError.OutOfMemory;
            defer allocator.free(old_raw);
            if (!readExactAt(dev.handle, old_raw, dev.bat_file_off)) return VhdxError.IoFailed;
            if (!writeExactAt(dev.handle, old_raw, new_bat_off)) return VhdxError.IoFailed;
        }
        const zchunk = allocator.alloc(u8, 128 * 1024) catch return VhdxError.OutOfMemory;
        defer allocator.free(zchunk);
        @memset(zchunk, 0);
        var zpos: u64 = old_bat_bytes;
        while (zpos < new_bat_len_u64) {
            const n: usize = @intCast(@min(@as(u64, zchunk.len), new_bat_len_u64 - zpos));
            if (!writeExactAt(dev.handle, zchunk[0..n], new_bat_off + zpos)) return VhdxError.IoFailed;
            zpos += n;
        }
        if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
        dev.file_end_off = new_file_end;

        // Read active Region Table (64 KiB), patch BAT offset & length, recompute CRC32C.
        const reg_buf = allocator.alloc(u8, 65536) catch return VhdxError.OutOfMemory;
        defer allocator.free(reg_buf);
        var got_reg = false;
        for ([_]u64{ 0x30000, 0x40000 }) |roff| {
            if (!readExactAt(dev.handle, reg_buf, roff)) continue;
            if (!std.mem.eql(u8, reg_buf[0..4], vhdx_region_sig)) continue;
            const scrc = std.mem.readInt(u32, reg_buf[4..8], .little);
            std.mem.writeInt(u32, reg_buf[4..8], 0, .little);
            if (Crc32c.hash(reg_buf) == scrc) {
                got_reg = true;
                break;
            }
        }
        if (!got_reg) return VhdxError.InvalidVhdx;

        const entry_count = std.mem.readInt(u32, reg_buf[8..12], .little);
        var patched = false;
        var ri: u32 = 0;
        while (ri < entry_count) : (ri += 1) {
            const base: usize = 16 + @as(usize, ri) * 32;
            if (base + 32 > reg_buf.len) break;
            if (std.mem.eql(u8, reg_buf[base .. base + 16], &guid_region_bat)) {
                std.mem.writeInt(u64, reg_buf[base + 16 ..][0..8], new_bat_off, .little);
                std.mem.writeInt(u32, reg_buf[base + 24 ..][0..4], new_bat_len, .little);
                patched = true;
                break;
            }
        }
        if (!patched) return VhdxError.InvalidVhdx;
        std.mem.writeInt(u32, reg_buf[4..8], 0, .little);
        std.mem.writeInt(u32, reg_buf[4..8], Crc32c.hash(reg_buf), .little);

        var updates: std.ArrayList(JournalSector) = .empty;
        defer updates.deinit(allocator);
        for ([_]u64{ 0x30000, 0x40000 }) |roff| {
            var s: usize = 0;
            while (s < reg_buf.len) : (s += log_sector_size) {
                var sec: [log_sector_size]u8 = undefined;
                @memcpy(&sec, reg_buf[s .. s + log_sector_size]);
                updates.append(allocator, .{ .file_off = roff + s, .data = sec }) catch return VhdxError.OutOfMemory;
            }
        }
        updates.append(allocator, .{ .file_off = vds_sec_off, .data = vds_sec }) catch return VhdxError.OutOfMemory;

        if (dev.enable_log_journal) {
            const max_per_entry = maxLogUpdatesForRegion(dev.header.log_length);
            if (max_per_entry < 1) return VhdxError.InvalidVhdx;
            var pos: usize = 0;
            while (pos < updates.items.len) {
                const end = @min(updates.items.len, pos + max_per_entry);
                dev.writeJournaledMetadataSectorsLocked(updates.items[pos..end]) catch return VhdxError.IoFailed;
                dev.checkpointLocked() catch return VhdxError.IoFailed;
                pos = end;
            }
        } else {
            // Strict 3-barrier non-journaled ordering:
            // Region Table 1 (0x30000) + Flush -> Region Table 2 (0x40000) + Flush -> VirtualDiskSize + Flush.
            for ([_]u64{ 0x30000, 0x40000 }) |roff| {
                if (!writeExactAt(dev.handle, reg_buf, roff)) return VhdxError.IoFailed;
                if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
            }
            if (!writeExactAt(dev.handle, &vds_sec, vds_sec_off)) return VhdxError.IoFailed;
            if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
        }
        bat_relocated = true;
    }

    return .{
        .old_virtual_size = old_size,
        .new_virtual_size = new_size,
        .bat_relocated = bat_relocated,
    };
}

pub fn compactWithOptions(allocator: std.mem.Allocator, path: []const u8, opts: CompactOptions) VhdxError!CompactReport {
    if (comptime builtin.os.tag != .windows) return VhdxError.VirtDiskLoadFailed;
    // By default enable MS-VHDX metadata log journaling during compaction so every BAT relocation is crash-recoverable
    // (fails closed if log region is unusable unless caller explicitly opts out via `enable_log_journal = false`).
    var dev = VhdxDevice.openWithOptions(allocator, path, false, .{ .enable_log_journal = opts.enable_log_journal }) catch |err| switch (err) {
        blockdev.Error.OpenFailed => return VhdxError.OpenFailed,
        blockdev.Error.OutOfMemory => return VhdxError.OutOfMemory,
        blockdev.Error.InvalidPath => return VhdxError.InvalidPath,
        else => return VhdxError.IoFailed,
    };
    defer dev.close();

    var sz_i64: i64 = 0;
    if (GetFileSizeEx(dev.handle, &sz_i64) == 0 or sz_i64 < 0) return VhdxError.IoFailed;
    const bytes_before: u64 = @intCast(sz_i64);

    if (dev.leave_alloc) {
        return .{
            .blocks_moved = 0,
            .bytes_before = bytes_before,
            .bytes_after = bytes_before,
            .bytes_reclaimed = 0,
        };
    }

    const MovableBlock = struct {
        bat_idx: usize,
        phys_off: u64,
        length: u64,
        state: u64,
    };

    var fixed_ranges: std.ArrayList(FileRange) = .empty;
    defer fixed_ranges.deinit(allocator);
    fixed_ranges.append(allocator, .{ .start = 0, .end = vhdx_mib }) catch return VhdxError.OutOfMemory;
    if (dev.header.log_length > 0 and dev.header.log_offset > 0) {
        fixed_ranges.append(allocator, .{
            .start = dev.header.log_offset,
            .end = divCeilU64(dev.header.log_offset + dev.header.log_length, vhdx_mib) * vhdx_mib,
        }) catch return VhdxError.OutOfMemory;
    }
    fixed_ranges.append(allocator, .{
        .start = dev.bat_file_off,
        .end = divCeilU64(dev.bat_file_off + dev.bat_len, vhdx_mib) * vhdx_mib,
    }) catch return VhdxError.OutOfMemory;
    fixed_ranges.append(allocator, .{
        .start = dev.meta_file_off,
        .end = divCeilU64(dev.meta_file_off + dev.meta_len, vhdx_mib) * vhdx_mib,
    }) catch return VhdxError.OutOfMemory;
    // ZIG-VHDX-RANGES: Preserve all unknown optional regions as immovable fixed ranges!
    for (dev.extra_regions) |er| {
        fixed_ranges.append(allocator, er) catch return VhdxError.OutOfMemory;
    }

    var min_data_off: u64 = vhdx_mib;
    for (fixed_ranges.items) |fr| {
        if (fr.end > min_data_off) min_data_off = fr.end;
    }

    const copy_buf = allocator.alloc(u8, @intCast(vhdx_mib)) catch return VhdxError.OutOfMemory;
    defer allocator.free(copy_buf);

    var movables: std.ArrayList(MovableBlock) = .empty;
    defer movables.deinit(allocator);
    var mutated = false;

    const total_payload_blocks: u64 = divCeilU64(dev.virtual_size, dev.block_size);
    const num_chunks: u64 = if (total_payload_blocks == 0) 0 else divCeilU64(total_payload_blocks, dev.chunk_ratio);

    var blk_idx: u64 = 0;
    while (blk_idx < total_payload_blocks) : (blk_idx += 1) {
        const bat_idx = dev.payloadBatIndex(blk_idx);
        if (bat_idx >= dev.bat_entries.len) break;
        const entry = dev.bat_entries[bat_idx];
        const state = entry & 0x7;
        const phys_off = (entry >> 20) << 20;

        if (state == bat_state_fully_present) {
            if (phys_off == 0) continue;
            var is_all_zero = true;
            var off_in: u64 = 0;
            while (off_in < dev.block_size) {
                const step: usize = @intCast(@min(vhdx_mib, dev.block_size - off_in));
                if (!readExactAt(dev.handle, copy_buf[0..step], phys_off + off_in)) return VhdxError.IoFailed;
                if (!simd_bytes.allZero(copy_buf[0..step])) {
                    is_all_zero = false;
                    break;
                }
                off_in += step;
            }
            if (is_all_zero) {
                dev.ensureWriteGuidRotatedLocked() catch return VhdxError.IoFailed;
                const reclaimed_state: u64 = if (dev.has_parent) bat_state_zero else bat_state_not_present;
                dev.commitBatEntryLocked(bat_idx, reclaimed_state) catch return VhdxError.IoFailed;
                if (!dev.enable_log_journal and FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
                mutated = true;
                continue;
            }
            movables.append(allocator, .{
                .bat_idx = bat_idx,
                .phys_off = phys_off,
                .length = dev.block_size,
                .state = state,
            }) catch return VhdxError.OutOfMemory;
        } else if (state == bat_state_partially_present) {
            if (phys_off == 0) continue;
            movables.append(allocator, .{
                .bat_idx = bat_idx,
                .phys_off = phys_off,
                .length = dev.block_size,
                .state = state,
            }) catch return VhdxError.OutOfMemory;
        }
    }

    if (dev.has_parent) {
        var c_idx: u64 = 0;
        while (c_idx < num_chunks) : (c_idx += 1) {
            const sb_idx = dev.sbBatIndex(c_idx);
            if (sb_idx >= dev.bat_entries.len) break;
            const entry = dev.bat_entries[sb_idx];
            if ((entry & 0x7) == sb_block_present) {
                const phys_off = (entry >> 20) << 20;
                if (phys_off != 0) {
                    movables.append(allocator, .{
                        .bat_idx = sb_idx,
                        .phys_off = phys_off,
                        .length = vhdx_mib,
                        .state = sb_block_present,
                    }) catch return VhdxError.OutOfMemory;
                }
            }
        }
    }

    var blocks_moved: usize = 0;
    var occupied: std.ArrayList(FileRange) = .empty;
    defer occupied.deinit(allocator);

    while (movables.items.len > 0) {
        var high_i: usize = 0;
        for (movables.items, 0..) |mb, i| {
            if (mb.phys_off > movables.items[high_i].phys_off) high_i = i;
        }
        const highest = movables.items[high_i];

        occupied.clearRetainingCapacity();
        occupied.appendSlice(allocator, fixed_ranges.items) catch return VhdxError.OutOfMemory;
        for (movables.items) |mb| {
            occupied.append(allocator, .{ .start = mb.phys_off, .end = mb.phys_off + mb.length }) catch return VhdxError.OutOfMemory;
        }
        std.mem.sort(FileRange, occupied.items, {}, FileRange.lt);

        var hole_off: ?u64 = null;
        var cursor: u64 = vhdx_mib;
        for (occupied.items) |r| {
            if (r.start > cursor) {
                const gap = r.start - cursor;
                // Strictly require destination range [cursor, cursor + highest.length) to stay completely below & disjoint from highest.phys_off.
                if (gap >= highest.length and cursor <= highest.phys_off and highest.length <= highest.phys_off - cursor) {
                    hole_off = cursor;
                    break;
                }
            }
            if (r.end > cursor) cursor = divCeilU64(r.end, vhdx_mib) * vhdx_mib;
            if (cursor >= highest.phys_off) break;
        }

        const dst_off = hole_off orelse break;
        std.debug.assert(dst_off + highest.length <= highest.phys_off);

        dev.ensureWriteGuidRotatedLocked() catch return VhdxError.IoFailed;

        // 1. Copy full block payload to the disjoint destination offset.
        var copied: u64 = 0;
        while (copied < highest.length) {
            const step: usize = @intCast(@min(vhdx_mib, highest.length - copied));
            if (!readExactAt(dev.handle, copy_buf[0..step], highest.phys_off + copied)) return VhdxError.IoFailed;
            if (!writeExactAt(dev.handle, copy_buf[0..step], dst_off + copied)) return VhdxError.IoFailed;
            copied += step;
        }
        // 2. ZIG-VHDX-COMPACT-ORDER: Durably flush the copied payload BEFORE publishing the new BAT pointer!
        if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;

        // 3. Publish the updated BAT entry (journaled + flushed when log region is present).
        const new_entry: u64 = ((dst_off / vhdx_mib) << 20) | highest.state;
        dev.commitBatEntryLocked(highest.bat_idx, new_entry) catch return VhdxError.IoFailed;
        if (!dev.enable_log_journal and FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;

        movables.items[high_i].phys_off = dst_off;
        blocks_moved += 1;
        mutated = true;
    }

    // 4. Checkpoint the journal cleanly BEFORE truncating old space at the tail of the file!
    dev.checkpoint() catch return VhdxError.IoFailed;

    var new_end: u64 = min_data_off;
    for (movables.items) |mb| {
        const end = mb.phys_off + mb.length;
        if (end > new_end) new_end = end;
    }
    new_end = divCeilU64(new_end, vhdx_mib) * vhdx_mib;

    if (mutated or new_end < bytes_before) {
        if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
    }
    var bytes_after = bytes_before;
    if (new_end < bytes_before) {
        if (SetFilePointerEx(dev.handle, @intCast(new_end), null, FILE_BEGIN) == 0 or
            SetEndOfFile(dev.handle) == 0)
        {
            return VhdxError.IoFailed;
        }
        if (FlushFileBuffers(dev.handle) == 0) return VhdxError.IoFailed;
        dev.file_end_off = new_end;
        bytes_after = new_end;
    }

    // Clear FILE_ATTRIBUTE_SPARSE_FILE (SetSparse=0) and verify it was cleared so Windows Mount-DiskImage / vhdmp.sys / Hyper-V
    // always opens the compacted .vhdx without ERROR_VHD_SPARSE_HEADER_UNSUPPORTED (0xC03A001A).
    var pre_info: ByHandleFileInformation = .{};
    if (GetFileInformationByHandle(dev.handle, &pre_info) != 0 and (pre_info.file_attributes & FILE_ATTRIBUTE_SPARSE_FILE) != 0) {
        var sparse_clear: FileSetSparseBuffer = .{ .set_sparse = 0 };
        var br: DWORD = 0;
        if (DeviceIoControl(dev.handle, FSCTL_SET_SPARSE, &sparse_clear, @sizeOf(FileSetSparseBuffer), null, 0, &br, null) == 0) {
            return VhdxError.IoFailed;
        }
        var post_info: ByHandleFileInformation = .{};
        if (GetFileInformationByHandle(dev.handle, &post_info) == 0 or (post_info.file_attributes & FILE_ATTRIBUTE_SPARSE_FILE) != 0) {
            return VhdxError.IoFailed;
        }
    }

    return .{
        .blocks_moved = blocks_moved,
        .bytes_before = bytes_before,
        .bytes_after = bytes_after,
        .bytes_reclaimed = if (bytes_before > bytes_after) bytes_before - bytes_after else 0,
    };
}

// --- Comprehensive [MS-VHDX] Unit & Integration Tests ---

fn readRawHeaderPair(allocator: std.mem.Allocator, path: []const u8) !struct { h1: VhdxHeader, h2: VhdxHeader } {
    const wpath = try utf8ToWideZ(allocator, path);
    defer allocator.free(wpath);
    const h = CreateFileW(wpath.ptr, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    if (h == INVALID_HANDLE_VALUE) return error.OpenFailed;
    defer _ = CloseHandle(h);
    var b1: [4096]u8 = undefined;
    var b2: [4096]u8 = undefined;
    if (!readExactAt(h, &b1, 0x10000) or !readExactAt(h, &b2, 0x20000)) return error.IoFailed;
    return .{
        .h1 = VhdxHeader.parse(&b1) orelse return error.InvalidVhdx,
        .h2 = VhdxHeader.parse(&b2) orelse return error.InvalidVhdx,
    };
}

test "VHDX 1.0 create and unprivileged blockdev roundtrip (dynamic and fixed) + first-write GUID rotation" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    for ([_]bool{ false, true }) |fixed| {
        const path = if (fixed) "..\\tmp\\zig-mkfs\\unit_fixed.vhdx" else "..\\tmp\\zig-mkfs\\unit_dynamic.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

        const disk_size: u64 = 64 * 1024 * 1024;
        try create(allocator, path, disk_size, fixed, true);
        try std.testing.expect(hasVhdxSignature(allocator, path));

        const before_hdrs = try readRawHeaderPair(allocator, path);

        const payload = try allocator.alloc(u8, 16384);
        defer allocator.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate((i *% 17) +% 3);
        const cross_off: u64 = 2 * 1024 * 1024 - 4096;

        // RW open with ZERO writes must NOT rotate FileWriteGuid/DataWriteGuid!
        {
            var dev = try VhdxDevice.open(allocator, path, false);
            defer dev.close();
            var z: [8192]u8 = @splat(0xAA);
            _ = try dev.device().readAt(&z, 65536);
            try std.testing.expect(std.mem.allEqual(u8, &z, 0));
        }
        const after_ro_only = try readRawHeaderPair(allocator, path);
        try std.testing.expectEqual(before_hdrs.h2.data_write_guid, after_ro_only.h2.data_write_guid);

        // Actual write MUST rotate FileWriteGuid & DataWriteGuid on both headers and advance SequenceNumber!
        {
            var dev = try VhdxDevice.open(allocator, path, false);
            defer dev.close();
            const d = dev.device();
            try std.testing.expectEqual(disk_size, d.size());
            _ = try d.writeAt(payload, cross_off);
            try d.sync();
        }

        const after_write = try readRawHeaderPair(allocator, path);
        try std.testing.expect(!std.mem.eql(u8, &before_hdrs.h2.file_write_guid, &after_write.h2.file_write_guid));
        try std.testing.expect(!std.mem.eql(u8, &before_hdrs.h2.data_write_guid, &after_write.h2.data_write_guid));
        try std.testing.expectEqual(after_write.h1.file_write_guid, after_write.h2.file_write_guid);
        try std.testing.expectEqual(after_write.h1.data_write_guid, after_write.h2.data_write_guid);
        try std.testing.expect(after_write.h2.seq > before_hdrs.h2.seq);

        {
            var opened = try blockdev.OpenedDevice.open(allocator, path, true);
            defer opened.close();
            try std.testing.expectEqual(disk_size, opened.device().size());
            const got = try allocator.alloc(u8, payload.len);
            defer allocator.free(got);
            _ = try opened.device().readAt(got, cross_off);
            try std.testing.expectEqualSlices(u8, payload, got);
        }
    }
}

test "MS-VHDX strict validation: rejects Header Version != 1 and unknown IsRequired Region/Metadata items" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const base_path = "..\\tmp\\zig-mkfs\\strict_check.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, base_path) catch {};

    // Case 1: Header Version == 2 on both headers -> MUST reject!
    try create(allocator, base_path, 32 * vhdx_mib, false, true);
    {
        const wpath = try utf8ToWideZ(allocator, base_path);
        defer allocator.free(wpath);
        const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        defer _ = CloseHandle(h);
        for ([_]u64{ 0x10000, 0x20000 }) |off| {
            var buf: [4096]u8 = undefined;
            try std.testing.expect(readExactAt(h, &buf, off));
            std.mem.writeInt(u16, buf[0x42..0x44], 2, .little);
            std.mem.writeInt(u32, buf[4..8], 0, .little);
            std.mem.writeInt(u32, buf[4..8], Crc32c.hash(&buf), .little);
            try std.testing.expect(writeExactAt(h, &buf, off));
        }
    }
    try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, base_path, true));

    // Case 2: Unknown Region Table entry with IsRequired=1 -> MUST reject!
    try create(allocator, base_path, 32 * vhdx_mib, false, true);
    {
        const wpath = try utf8ToWideZ(allocator, base_path);
        defer allocator.free(wpath);
        const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        defer _ = CloseHandle(h);
        const rbuf = try allocator.alloc(u8, 65536);
        defer allocator.free(rbuf);
        for ([_]u64{ 0x30000, 0x40000 }) |off| {
            try std.testing.expect(readExactAt(h, rbuf, off));
            const cnt = std.mem.readInt(u32, rbuf[8..12], .little);
            const base: usize = 16 + @as(usize, cnt) * 32;
            @memset(rbuf[base .. base + 32], 0);
            @memset(rbuf[base .. base + 16], 0xAB);
            std.mem.writeInt(u32, rbuf[base + 28 ..][0..4], 1, .little);
            std.mem.writeInt(u32, rbuf[8..12], cnt + 1, .little);
            std.mem.writeInt(u32, rbuf[4..8], 0, .little);
            std.mem.writeInt(u32, rbuf[4..8], Crc32c.hash(rbuf), .little);
            try std.testing.expect(writeExactAt(h, rbuf, off));
        }
    }
    try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, base_path, true));

    // Case 3: Unknown Metadata Table entry with IsRequired (bit 2 = 0x04) -> MUST reject!
    try create(allocator, base_path, 32 * vhdx_mib, false, true);
    var meta_off: u64 = 0;
    {
        var d = try VhdxDevice.open(allocator, base_path, true);
        meta_off = d.meta_file_off;
        d.close();
    }
    {
        const wpath = try utf8ToWideZ(allocator, base_path);
        defer allocator.free(wpath);
        const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        defer _ = CloseHandle(h);
        const mbuf = try allocator.alloc(u8, 65536);
        defer allocator.free(mbuf);
        try std.testing.expect(readExactAt(h, mbuf, meta_off));
        const cnt = std.mem.readInt(u16, mbuf[10..12], .little);
        const base: usize = 32 + @as(usize, cnt) * 32;
        @memset(mbuf[base .. base + 32], 0);
        @memset(mbuf[base .. base + 16], 0xCD);
        std.mem.writeInt(u32, mbuf[base + 24 ..][0..4], 0x04, .little);
        std.mem.writeInt(u16, mbuf[10..12], cnt + 1, .little);
        try std.testing.expect(writeExactAt(h, mbuf, meta_off));
    }
    try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, base_path, true));
}

test "MS-VHDX §4.3 dirty log replay: RO overlay leaves file untouched, RW replays and clears LogGuid" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const path = "..\\tmp\\zig-mkfs\\dirty_log_replay.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try create(allocator, path, 32 * vhdx_mib, false, true);

    var initial_sec: [4096]u8 = @splat(0x11);
    var updated_sec: [4096]u8 = undefined;
    for (&updated_sec, 0..) |*b, i| b.* = @truncate((i *% 29) +% 7);

    var phys_blk0: u64 = 0;
    var hdr_snap: VhdxHeader = .{};
    {
        var d = try VhdxDevice.open(allocator, path, false);
        defer d.close();
        _ = try d.device().writeAt(&initial_sec, 0);
        try d.device().sync();
        phys_blk0 = (d.bat_entries[0] >> 20) << 20;
        hdr_snap = d.header;
    }

    const dirty_guid = generateGuidV4();
    const entry_raw = try buildLogEntry(
        allocator,
        dirty_guid,
        1,
        0,
        phys_blk0 + 2 * vhdx_mib,
        phys_blk0 + 2 * vhdx_mib,
        &.{.{ .file_off = phys_blk0, .data = updated_sec }},
    );
    defer allocator.free(entry_raw);

    {
        const wpath = try utf8ToWideZ(allocator, path);
        defer allocator.free(wpath);
        const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        defer _ = CloseHandle(h);
        try std.testing.expect(writeExactAt(h, entry_raw, hdr_snap.log_offset));
        hdr_snap.log_guid = dirty_guid;
        hdr_snap.log_version = 0;
        try std.testing.expect(writeDualHeaders(h, &hdr_snap));
        try std.testing.expect(FlushFileBuffers(h) != 0);
    }

    // 1. RO open MUST replay into memory overlay (seeing `updated_sec`) WITHOUT modifying disk LogGuid!
    {
        var ro = try VhdxDevice.open(allocator, path, true);
        defer ro.close();
        try std.testing.expectEqual(@as(usize, 1), ro.replayed_log_entries);
        var got: [4096]u8 = undefined;
        _ = try ro.device().readAt(&got, 0);
        try std.testing.expectEqualSlices(u8, &updated_sec, &got);
    }
    const hdrs_after_ro = try readRawHeaderPair(allocator, path);
    try std.testing.expectEqual(dirty_guid, hdrs_after_ro.h2.log_guid);

    // 2. RW open MUST replay to disk, clear LogGuid, and persist `updated_sec`!
    {
        var rw = try VhdxDevice.open(allocator, path, false);
        defer rw.close();
        try std.testing.expectEqual(@as(usize, 1), rw.replayed_log_entries);
        try std.testing.expect(std.mem.allEqual(u8, &rw.header.log_guid, 0));
        var got: [4096]u8 = undefined;
        _ = try rw.device().readAt(&got, 0);
        try std.testing.expectEqualSlices(u8, &updated_sec, &got);
    }
    const hdrs_after_rw = try readRawHeaderPair(allocator, path);
    try std.testing.expect(std.mem.allEqual(u8, &hdrs_after_rw.h2.log_guid, 0));

    // 3. Subsequent clean RO open sees `updated_sec` with zero log overlay!
    {
        var ro2 = try VhdxDevice.open(allocator, path, true);
        defer ro2.close();
        try std.testing.expectEqual(@as(usize, 0), ro2.replayed_log_entries);
        try std.testing.expectEqual(@as(usize, 0), ro2.log_overlay.count());
        var got: [4096]u8 = undefined;
        _ = try ro2.device().readAt(&got, 0);
        try std.testing.expectEqualSlices(u8, &updated_sec, &got);
    }
}

test "MS-VHDX differencing disk (.avhdx), Sector Bitmap, Btrfs parent-child isolation, and ParentLinkage guard" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const btrfs = @import("btrfs/btrfs.zig");

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const parent_path = "..\\tmp\\zig-mkfs\\diff_parent.vhdx";
    const child_path = "..\\tmp\\zig-mkfs\\diff_child.avhdx";
    defer std.Io.Dir.cwd().deleteFile(io, child_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, parent_path) catch {};

    _ = try btrfs.mkfs.prepareAndFormatPaths(allocator, &.{parent_path}, 64 * vhdx_mib, true, false, true, btrfs.mkfs.defaultMkfsOptions());
    {
        var dset = try blockdev.OpenedDeviceSet.openPaths(allocator, &.{parent_path}, false);
        defer dset.close();
        const fs = try btrfs.FS.openMulti(allocator, dset.devices(), .{});
        defer fs.close();
        try fs.writeFile("/base.txt", "parent-immutable-content\n", 0o644);
        _ = try fs.verify();
    }

    const parent_bytes_before = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, allocator, .limited(128 * 1024 * 1024));
    defer allocator.free(parent_bytes_before);
    var parent_sha_before: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(parent_bytes_before, &parent_sha_before, .{});

    try createDifferencing(allocator, parent_path, child_path, true);
    try std.testing.expect(isVhdxPath(child_path));
    {
        var dset = try blockdev.OpenedDeviceSet.openPaths(allocator, &.{child_path}, false);
        defer dset.close();
        const fs = try btrfs.FS.openMulti(allocator, dset.devices(), .{});
        defer fs.close();

        const got_base = try fs.readFile(allocator, "/base.txt");
        defer allocator.free(got_base);
        try std.testing.expectEqualStrings("parent-immutable-content\n", got_base);

        try fs.writeFile("/child_only.txt", "written-in-avhdx-child\n", 0o644);
        try fs.writeFile("/base.txt", "overwritten-in-child\n", 0o644);
        _ = try fs.verify();
    }

    {
        var dset = try blockdev.OpenedDeviceSet.openPaths(allocator, &.{child_path}, true);
        defer dset.close();
        const fs = try btrfs.FS.openMulti(allocator, dset.devices(), .{});
        defer fs.close();
        const g1 = try fs.readFile(allocator, "/base.txt");
        defer allocator.free(g1);
        try std.testing.expectEqualStrings("overwritten-in-child\n", g1);
        const g2 = try fs.readFile(allocator, "/child_only.txt");
        defer allocator.free(g2);
        try std.testing.expectEqualStrings("written-in-avhdx-child\n", g2);
        _ = try fs.verify();
    }

    const parent_bytes_after = try std.Io.Dir.cwd().readFileAlloc(io, parent_path, allocator, .limited(128 * 1024 * 1024));
    defer allocator.free(parent_bytes_after);
    var parent_sha_after: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(parent_bytes_after, &parent_sha_after, .{});
    try std.testing.expectEqual(parent_sha_before, parent_sha_after);

    // Mutate parent -> parent's DataWriteGuid rotates -> child open MUST fail ParentLinkage check!
    {
        var pdev = try VhdxDevice.open(allocator, parent_path, false);
        defer pdev.close();
        var one_sec: [512]u8 = @splat(0x5A);
        _ = try pdev.device().writeAt(&one_sec, 60 * vhdx_mib);
        try pdev.device().sync();
    }
    try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, child_path, true));
}

test "MS-VHDX sparse discard hole-punch + vhdx compact physical shrinkage" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const path = "..\\tmp\\zig-mkfs\\compact_shrink.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try create(allocator, path, 64 * vhdx_mib, false, true);

    var blk0_data: [4096]u8 = @splat(0xAA);
    var blk1_data: [4096]u8 = @splat(0xBB);
    var blk2_data: [4096]u8 = @splat(0xCC);
    var blk3_data: [4096]u8 = @splat(0xDD);

    {
        var d = try VhdxDevice.open(allocator, path, false);
        defer d.close();
        const dev = d.device();
        _ = try dev.writeAt(&blk0_data, 0 * 2 * vhdx_mib);
        _ = try dev.writeAt(&blk1_data, 1 * 2 * vhdx_mib);
        _ = try dev.writeAt(&blk2_data, 2 * 2 * vhdx_mib);
        _ = try dev.writeAt(&blk3_data, 3 * 2 * vhdx_mib);
        try dev.discard(0 * 2 * vhdx_mib, 2 * vhdx_mib);
        try dev.discard(2 * 2 * vhdx_mib, 2 * vhdx_mib);
        try dev.sync();
    }

    // Even immediately after discard (before compact), Windows virtdisk.dll MUST still open the VHDX cleanly!
    try verifyVirtDiskCanOpen(allocator, path);

    const rep = try compact(allocator, path);
    try std.testing.expect(rep.blocks_moved >= 1);
    try std.testing.expect(rep.bytes_reclaimed >= 4 * vhdx_mib);
    try std.testing.expect(rep.bytes_after < rep.bytes_before);

    // Verify Windows virtdisk.dll!OpenVirtualDisk accepts the discarded + compacted VHDX (no sparse header error)!
    try verifyVirtDiskCanOpen(allocator, path);

    {
        var d = try VhdxDevice.open(allocator, path, true);
        defer d.close();
        const dev = d.device();
        var got: [4096]u8 = undefined;
        _ = try dev.readAt(&got, 0 * 2 * vhdx_mib);
        try std.testing.expect(std.mem.allEqual(u8, &got, 0));
        _ = try dev.readAt(&got, 1 * 2 * vhdx_mib);
        try std.testing.expectEqualSlices(u8, &blk1_data, &got);
        _ = try dev.readAt(&got, 2 * 2 * vhdx_mib);
        try std.testing.expect(std.mem.allEqual(u8, &got, 0));
        _ = try dev.readAt(&got, 3 * 2 * vhdx_mib);
        try std.testing.expectEqualSlices(u8, &blk3_data, &got);
    }
}

test "MS-VHDX opt-in -vhdx-log journaling: crash replay recovery & clean close" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-mkfs");
    const path = "..\\tmp\\zig-mkfs\\journal_crash.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try create(allocator, path, 64 * vhdx_mib, false, true);

    var sample: [4096]u8 = undefined;
    for (&sample, 0..) |*b, i| b.* = @truncate((i *% 37) +% 11);

    // 1. Write 2 blocks with opt-in journaling enabled; before close(), simulate a power-loss crash
    //    where the circular log has committed BAT[1] but BAT[1] on disk was lost (zeroed), and LogGuid stays active!
    var bat_file_off: u64 = 0;
    var active_log_guid: [16]u8 = @splat(0);
    {
        var d = try VhdxDevice.openWithOptions(allocator, path, false, .{ .enable_log_journal = true });
        _ = try d.device().writeAt(&sample, 0);
        _ = try d.device().writeAt(&sample, 2 * vhdx_mib);
        try std.testing.expect(d.journal_active);
        try std.testing.expect(d.journal_seq >= 3);
        bat_file_off = d.bat_file_off;
        active_log_guid = d.journal_guid;

        // Simulate abrupt power-loss: zero out BAT[1] on disk WITHOUT clearing LogGuid in Headers!
        var zero8: [8]u8 = @splat(0);
        try std.testing.expect(writeExactAt(d.handle, &zero8, bat_file_off + 8));
        try std.testing.expect(FlushFileBuffers(d.handle) != 0);
        // Mark journal_active = false so close() does NOT clear LogGuid (simulates crash before clean unmount).
        d.journal_active = false;
        d.close();
    }

    const crash_hdrs = try readRawHeaderPair(allocator, path);
    try std.testing.expectEqual(active_log_guid, crash_hdrs.h2.log_guid);

    // 2. Reopen RW -> automatic [MS-VHDX] §4.3 log replay MUST recover BAT[1] and both blocks intact!
    {
        var d = try VhdxDevice.open(allocator, path, false);
        defer d.close();
        try std.testing.expect(d.replayed_log_entries >= 1);
        try std.testing.expect(std.mem.allEqual(u8, &d.header.log_guid, 0));
        var got0: [4096]u8 = undefined;
        var got1: [4096]u8 = undefined;
        _ = try d.device().readAt(&got0, 0);
        _ = try d.device().readAt(&got1, 2 * vhdx_mib);
        try std.testing.expectEqualSlices(u8, &sample, &got0);
        try std.testing.expectEqualSlices(u8, &sample, &got1);
    }

    // 3. Clean open/write/close with enable_log_journal=true clears LogGuid cleanly!
    {
        var d = try VhdxDevice.openWithOptions(allocator, path, false, .{ .enable_log_journal = true });
        defer d.close();
        _ = try d.device().writeAt(&sample, 4 * vhdx_mib);
    }
    const clean_hdrs = try readRawHeaderPair(allocator, path);
    try std.testing.expect(std.mem.allEqual(u8, &clean_hdrs.h2.log_guid, 0));
    try verifyVirtDiskCanOpen(allocator, path);
}

test "MS-VHDX Phase 9 hardening: higher-seq version!=1 header rejected & differencing BAT_STATE_UNMAPPED returns zeros" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p9");
    const parent_path = "..\\tmp\\zig-p9\\vhdx_h_parent.vhdx";
    const child_path = "..\\tmp\\zig-p9\\vhdx_h_child.avhdx";
    const ver_path = "..\\tmp\\zig-p9\\vhdx_h_ver2.vhdx";
    defer std.Io.Dir.cwd().deleteFile(io, parent_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, child_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, ver_path) catch {};

    // 1. Header 1 = seq 10, version 1; Header 2 = seq 99, version 2 (valid CRC) -> MUST reject, NOT fall back to Header 1!
    try create(allocator, ver_path, 32 * vhdx_mib, false, true);
    {
        const wpath = try utf8ToWideZ(allocator, ver_path);
        defer allocator.free(wpath);
        const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
        try std.testing.expect(h != INVALID_HANDLE_VALUE);
        defer _ = CloseHandle(h);
        var buf: [4096]u8 = undefined;
        try std.testing.expect(readExactAt(h, &buf, 0x20000));
        var hdr = VhdxHeader.parse(&buf).?;
        hdr.seq += 100;
        hdr.version = 2;
        hdr.marshal(&buf);
        try std.testing.expect(writeExactAt(h, &buf, 0x20000));
    }
    try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, ver_path, true));

    // 2. Differencing disk: parent has non-zero data at block 0, child sets BAT[0] = BAT_STATE_UNMAPPED (3) -> child MUST read zeros!
    try create(allocator, parent_path, 32 * vhdx_mib, false, true);
    {
        var p = try VhdxDevice.open(allocator, parent_path, false);
        defer p.close();
        var pat: [4096]u8 = @splat(0x7E);
        _ = try p.device().writeAt(&pat, 0);
        try p.device().sync();
    }
    try createDifferencing(allocator, parent_path, child_path, true);
    {
        var ch = try VhdxDevice.open(allocator, child_path, false);
        defer ch.close();
        try ch.commitBatEntryLocked(0, bat_state_unmapped);
        try ch.device().sync();
    }
    {
        var ch = try VhdxDevice.open(allocator, child_path, true);
        defer ch.close();
        var out: [4096]u8 = @splat(0xFF);
        _ = try ch.device().readAt(&out, 0);
        try std.testing.expect(std.mem.allEqual(u8, &out, 0));
    }
}

test "MS-VHDX & BlockDev review regressions: lease, header tie, geometry, BAT aliasing, optional region compact, replay, checkpoint, concurrent read, parent lookup" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p9");

    // 1. ZIG-DEVICE-LEASE: Second RW open on same raw file (including path alias) or VHDX or differencing parent MUST fail!
    {
        const raw_p = "..\\tmp\\zig-p9\\lease_raw.img";
        const raw_alias = "..\\tmp\\.\\zig-p9\\lease_raw.img";
        defer std.Io.Dir.cwd().deleteFile(io, raw_p) catch {};
        {
            var f = try std.Io.Dir.cwd().createFile(io, raw_p, .{ .truncate = true });
            defer f.close(io);
            const zeros: [4096]u8 = @splat(0);
            try f.writePositionalAll(io, &zeros, 0);
        }
        var d1 = try blockdev.FileDevice.open(allocator, raw_p, false);
        defer d1.close();
        try std.testing.expectError(blockdev.Error.OpenFailed, blockdev.FileDevice.open(allocator, raw_p, false));
        try std.testing.expectError(blockdev.Error.OpenFailed, blockdev.FileDevice.open(allocator, raw_alias, false));
        // RO open still allowed while RW holder exists.
        var r1 = try blockdev.FileDevice.open(allocator, raw_p, true);
        r1.close();
    }
    {
        const v_par = "..\\tmp\\zig-p9\\lease_par.vhdx";
        const v_chi = "..\\tmp\\zig-p9\\lease_chi.avhdx";
        defer std.Io.Dir.cwd().deleteFile(io, v_par) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, v_chi) catch {};
        try create(allocator, v_par, 32 * vhdx_mib, false, true);
        try createDifferencing(allocator, v_par, v_chi, true);

        // Opening child acquires RO-no-write lease on parent -> concurrent RW open on parent MUST fail!
        var ch = try VhdxDevice.open(allocator, v_chi, false);
        defer ch.close();
        try std.testing.expectError(blockdev.Error.OpenFailed, VhdxDevice.open(allocator, v_chi, false));
        try std.testing.expectError(blockdev.Error.OpenFailed, VhdxDevice.open(allocator, v_par, false));
        // compact() on already RW-open VHDX must also fail lease acquisition!
        try std.testing.expectError(VhdxError.OpenFailed, compact(allocator, v_chi));
    }

    // 2. ZIG-VHDX-HEADER-TIE: Two valid headers with identical SequenceNumber MUST be rejected!
    {
        const tie_p = "..\\tmp\\zig-p9\\header_tie.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, tie_p) catch {};
        try create(allocator, tie_p, 32 * vhdx_mib, false, true);
        {
            const wpath = try utf8ToWideZ(allocator, tie_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            var b1: [4096]u8 = undefined;
            var b2: [4096]u8 = undefined;
            try std.testing.expect(readExactAt(h, &b1, 0x10000));
            try std.testing.expect(readExactAt(h, &b2, 0x20000));
            var h1 = VhdxHeader.parse(&b1).?;
            var h2 = VhdxHeader.parse(&b2).?;
            h1.seq = 77;
            h2.seq = 77;
            h1.marshal(&b1);
            h2.marshal(&b2);
            try std.testing.expect(writeExactAt(h, &b1, 0x10000));
            try std.testing.expect(writeExactAt(h, &b2, 0x20000));
        }
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, tie_p, true));
    }

    // 3. ZIG-VHDX-REPLAY:
    //    (a) Non-zero LogGuid with ZERO valid log entries MUST fail identically in RO and RW (never clear LogGuid!).
    //    (b) Active log chain with FlushedFileOffset > actual_file_size (truncated file) MUST fail in RO and RW!
    {
        const rep_p = "..\\tmp\\zig-p9\\replay_invalid.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, rep_p) catch {};
        try create(allocator, rep_p, 32 * vhdx_mib, false, true);
        const fake_guid = generateGuidV4();
        var log_off: u64 = 0;
        var file_sz: u64 = 0;
        {
            const wpath = try utf8ToWideZ(allocator, rep_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            var sz_i64: i64 = 0;
            try std.testing.expect(GetFileSizeEx(h, &sz_i64) != 0);
            file_sz = @intCast(sz_i64);
            var b2: [4096]u8 = undefined;
            try std.testing.expect(readExactAt(h, &b2, 0x20000));
            var h2 = VhdxHeader.parse(&b2).?;
            h2.log_guid = fake_guid;
            log_off = h2.log_offset;
            try std.testing.expect(writeDualHeaders(h, &h2));
        }
        // (a) No valid log entries -> BOTH RO and RW must fail and LogGuid must stay untouched!
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, rep_p, true));
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, rep_p, false));
        const after_empty = try readRawHeaderPair(allocator, rep_p);
        try std.testing.expectEqual(fake_guid, after_empty.h2.log_guid);

        // (b) Write valid log entry whose FlushedFileOffset > actual_file_size -> MUST reject in both RO & RW!
        {
            const wpath = try utf8ToWideZ(allocator, rep_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            const entry = try buildLogEntry(allocator, fake_guid, 1, 0, file_sz + 2 * vhdx_mib, file_sz + 2 * vhdx_mib, &.{});
            defer allocator.free(entry);
            try std.testing.expect(writeExactAt(h, entry, log_off));
        }
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, rep_p, true));
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, rep_p, false));
    }

    // 4. ZIG-VHDX-RANGES + ZIG-VHDX-GEOMETRY:
    //    (a) Two BAT entries aliasing the same physical block offset MUST be rejected!
    //    (b) Unknown optional Region at EOF MUST be preserved untouched by compact()!
    //    (c) Invalid block_size (non-power-of-two) MUST be rejected!
    {
        const alias_p = "..\\tmp\\zig-p9\\bat_alias.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, alias_p) catch {};
        try create(allocator, alias_p, 32 * vhdx_mib, false, true);
        var bat_off: u64 = 0;
        var meta_off: u64 = 0;
        var blk0_entry: u64 = 0;
        {
            var d = try VhdxDevice.open(allocator, alias_p, false);
            defer d.close();
            var pat: [4096]u8 = @splat(0x42);
            _ = try d.device().writeAt(&pat, 0);
            try d.device().sync();
            bat_off = d.bat_file_off;
            meta_off = d.meta_file_off;
            blk0_entry = d.bat_entries[0];
        }
        // Alias BAT[1] to BAT[0]'s physical offset -> MUST fail open!
        {
            const wpath = try utf8ToWideZ(allocator, alias_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            var eb: [8]u8 = undefined;
            std.mem.writeInt(u64, &eb, blk0_entry, .little);
            try std.testing.expect(writeExactAt(h, &eb, bat_off + 8));
        }
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, alias_p, true));

        // Restore BAT[1] = 0 and corrupt FileParameters.block_size to non-power-of-2 (3 MiB) -> MUST fail open!
        {
            const wpath = try utf8ToWideZ(allocator, alias_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            const z8: [8]u8 = @splat(0);
            try std.testing.expect(writeExactAt(h, &z8, bat_off + 8));
            const mbuf = try allocator.alloc(u8, 128 * 1024);
            defer allocator.free(mbuf);
            try std.testing.expect(readExactAt(h, mbuf, meta_off));
            const mcnt = std.mem.readInt(u16, mbuf[10..12], .little);
            for (0..mcnt) |mi| {
                const b = 32 + mi * 32;
                if (std.mem.eql(u8, mbuf[b .. b + 16], &guid_meta_file_parameters)) {
                    const ioff = std.mem.readInt(u32, mbuf[b + 16 ..][0..4], .little);
                    std.mem.writeInt(u32, mbuf[ioff..][0..4], @intCast(3 * vhdx_mib), .little);
                    try std.testing.expect(writeExactAt(h, mbuf[ioff .. ioff + 4], meta_off + ioff));
                    break;
                }
            }
        }
        try std.testing.expectError(blockdev.Error.IoFailed, VhdxDevice.open(allocator, alias_p, true));
    }

    // 4b. Unknown optional Region at tail MUST NOT be overwritten or truncated by compact()!
    {
        const opt_p = "..\\tmp\\zig-p9\\opt_region.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, opt_p) catch {};
        try create(allocator, opt_p, 32 * vhdx_mib, false, true);
        var opt_off: u64 = 0;
        const opt_magic = "OPTREGION_SENTINEL_1234";
        {
            const wpath = try utf8ToWideZ(allocator, opt_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            var sz_i64: i64 = 0;
            try std.testing.expect(GetFileSizeEx(h, &sz_i64) != 0);
            opt_off = divCeilU64(@intCast(sz_i64), vhdx_mib) * vhdx_mib;
            const new_sz = opt_off + vhdx_mib;
            try std.testing.expect(SetFilePointerEx(h, @intCast(new_sz), null, FILE_BEGIN) != 0);
            try std.testing.expect(SetEndOfFile(h) != 0);
            try std.testing.expect(writeExactAt(h, opt_magic, opt_off));

            // Add optional (IsRequired = 0) unknown region entry to both Region Tables.
            const rbuf = try allocator.alloc(u8, 65536);
            defer allocator.free(rbuf);
            for ([_]u64{ 0x30000, 0x40000 }) |rt_off| {
                try std.testing.expect(readExactAt(h, rbuf, rt_off));
                const cnt = std.mem.readInt(u32, rbuf[8..12], .little);
                const base = 16 + @as(usize, cnt) * 32;
                const opt_guid: [16]u8 = .{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01 };
                @memcpy(rbuf[base .. base + 16], &opt_guid);
                std.mem.writeInt(u64, rbuf[base + 16 ..][0..8], opt_off, .little);
                std.mem.writeInt(u32, rbuf[base + 24 ..][0..4], @intCast(vhdx_mib), .little);
                std.mem.writeInt(u32, rbuf[base + 28 ..][0..4], 0, .little); // optional!
                std.mem.writeInt(u32, rbuf[8..12], cnt + 1, .little);
                std.mem.writeInt(u32, rbuf[4..8], 0, .little);
                const crc = Crc32c.hash(rbuf);
                std.mem.writeInt(u32, rbuf[4..8], crc, .little);
                try std.testing.expect(writeExactAt(h, rbuf, rt_off));
            }
        }
        const rep = try compact(allocator, opt_p);
        try std.testing.expect(rep.bytes_after >= opt_off + vhdx_mib);
        {
            const wpath = try utf8ToWideZ(allocator, opt_p);
            defer allocator.free(wpath);
            const h = CreateFileW(wpath.ptr, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
            try std.testing.expect(h != INVALID_HANDLE_VALUE);
            defer _ = CloseHandle(h);
            var check_buf: [opt_magic.len]u8 = undefined;
            try std.testing.expect(readExactAt(h, &check_buf, opt_off));
            try std.testing.expectEqualStrings(opt_magic, &check_buf);
        }
    }

    // 5. ZIG-VHDX-CHECKPOINT: Home write failure & checkpoint flush failure MUST preserve dirty LogGuid on disk!
    {
        const ck_p = "..\\tmp\\zig-p9\\checkpoint_fail.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, ck_p) catch {};
        try create(allocator, ck_p, 32 * vhdx_mib, false, true);
        var pat: [4096]u8 = @splat(0x5C);
        var saved_guid: [16]u8 = @splat(0);
        {
            var d = try VhdxDevice.openWithOptions(allocator, ck_p, false, .{ .enable_log_journal = true });
            defer d.close();
            d.inject_home_write_fail = true;
            try std.testing.expectError(blockdev.Error.IoFailed, d.device().writeAt(&pat, 0));
            // Subsequent writes & checkpoint MUST fail with sticky error, and close() MUST NOT clear LogGuid!
            try std.testing.expectError(blockdev.Error.IoFailed, d.checkpoint());
            saved_guid = d.journal_guid;
            try std.testing.expect(!std.mem.allEqual(u8, &saved_guid, 0));
        }
        const after_home_fail = try readRawHeaderPair(allocator, ck_p);
        try std.testing.expectEqual(saved_guid, after_home_fail.h2.log_guid);
        // Reopening RW replays the preserved journal and recovers the written block!
        {
            var d = try VhdxDevice.open(allocator, ck_p, false);
            defer d.close();
            try std.testing.expect(d.replayed_log_entries >= 1);
            var got: [4096]u8 = undefined;
            _ = try d.device().readAt(&got, 0);
            try std.testing.expectEqualSlices(u8, &pat, &got);
        }
        // Checkpoint flush failure also preserves LogGuid!
        {
            var d = try VhdxDevice.openWithOptions(allocator, ck_p, false, .{ .enable_log_journal = true });
            defer d.close();
            var pat2: [4096]u8 = @splat(0x6D);
            _ = try d.device().writeAt(&pat2, 2 * vhdx_mib);
            d.inject_checkpoint_flush_fail = true;
            try std.testing.expectError(blockdev.Error.IoFailed, d.checkpoint());
            saved_guid = d.journal_guid;
        }
        const after_ck_fail = try readRawHeaderPair(allocator, ck_p);
        try std.testing.expectEqual(saved_guid, after_ck_fail.h2.log_guid);
    }

    // 6. ZIG-VHDX-READ-POS: Concurrent non-overlapping reads on the same VhdxDevice MUST return exact data!
    {
        const conc_p = "..\\tmp\\zig-p9\\concurrent_read.vhdx";
        defer std.Io.Dir.cwd().deleteFile(io, conc_p) catch {};
        try create(allocator, conc_p, 32 * vhdx_mib, false, true);
        {
            var d = try VhdxDevice.open(allocator, conc_p, false);
            defer d.close();
            for (0..4) |bi| {
                var blk: [4096]u8 = undefined;
                @memset(&blk, @intCast(0x30 + bi));
                _ = try d.device().writeAt(&blk, @as(u64, bi) * 2 * vhdx_mib);
            }
            try d.device().sync();
        }
        var d = try VhdxDevice.open(allocator, conc_p, true);
        defer d.close();
        const Ctx = struct {
            dev: blockdev.Device,
            blk_idx: usize,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(c: *@This()) void {
                var buf: [4096]u8 = undefined;
                const expected: u8 = @intCast(0x30 + c.blk_idx);
                for (0..64) |_| {
                    _ = c.dev.readAt(&buf, @as(u64, c.blk_idx) * 2 * vhdx_mib) catch {
                        c.failed.store(true, .release);
                        return;
                    };
                    if (!std.mem.allEqual(u8, &buf, expected)) {
                        c.failed.store(true, .release);
                        return;
                    }
                }
            }
        };
        var ctxs: [4]Ctx = undefined;
        var threads: [4]std.Thread = undefined;
        for (0..4) |i| {
            ctxs[i] = .{ .dev = d.device(), .blk_idx = i };
            threads[i] = try std.Thread.spawn(.{}, Ctx.run, .{&ctxs[i]});
        }
        for (&threads) |*t| t.join();
        for (&ctxs) |*c| try std.testing.expect(!c.failed.load(.acquire));
    }

    // 7. ZIG-VHDX-PARENT-LOOKUP: Mismatched DataWriteGuid at relative_path MUST continue to absolute/volume candidate!
    {
        try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p9\\pl_a");
        try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-p9\\pl_b");
        const real_par = "..\\tmp\\zig-p9\\pl_a\\parent.vhdx";
        const child_orig = "..\\tmp\\zig-p9\\pl_a\\child.avhdx";
        const wrong_par = "..\\tmp\\zig-p9\\pl_b\\parent.vhdx";
        const child_moved = "..\\tmp\\zig-p9\\pl_b\\child.avhdx";
        defer std.Io.Dir.cwd().deleteFile(io, real_par) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, child_orig) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, wrong_par) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, child_moved) catch {};

        try create(allocator, real_par, 32 * vhdx_mib, false, true);
        var real_pat: [4096]u8 = @splat(0x91);
        {
            var p = try VhdxDevice.open(allocator, real_par, false);
            defer p.close();
            _ = try p.device().writeAt(&real_pat, 0);
            try p.device().sync();
        }
        // Create differencing child in pl_a (its relative_path is ".\parent.vhdx", while volume_path / absolute_win32_path point to pl_a\parent.vhdx!)
        try createDifferencing(allocator, real_par, child_orig, true);
        // Create a DIFFERENT valid VHDX with the same relative filename in pl_b (different DataWriteGuid!)
        try create(allocator, wrong_par, 32 * vhdx_mib, false, true);
        // Copy child_orig into pl_b\child.avhdx so relative_path resolves to wrong_par, while volume_path/absolute_win32_path resolve to real_par!
        try std.Io.Dir.cwd().copyFile(child_orig, std.Io.Dir.cwd(), child_moved, io, .{});

        var ch = try VhdxDevice.open(allocator, child_moved, true);
        defer ch.close();
        var got: [4096]u8 = undefined;
        _ = try ch.device().readAt(&got, 0);
        try std.testing.expectEqualSlices(u8, &real_pat, &got);
    }
}
