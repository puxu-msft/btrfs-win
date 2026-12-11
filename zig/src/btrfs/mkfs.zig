const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const vhdx = @import("../vhdx.zig");
const partition = @import("../partition.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");
const extent_ondisk = @import("extent_ondisk.zig");
const chunk = @import("chunk.zig");
const raid56 = @import("raid56.zig");
const btree = @import("btree.zig");
const alloc_mod = @import("allocator.zig");
const subvol = @import("subvol.zig");
const quota = @import("quota.zig");
const fs_mod = @import("fs.zig");

pub const MkfsError = error{
    InvalidArguments,
    InvalidFeature,
    InvalidByteSize,
    InvalidCsumType,
    InvalidProfile,
    InvalidSectorSize,
    InvalidNodeSize,
    LabelTooLong,
    MixedProfileMismatch,
    InsufficientDevices,
    DeviceTooSmall,
    AlreadyFormatted,
    MissingSize,
    ReadOnlyDevice,
    NoSpace,
    SysChunkArrayOverflow,
    IoFailed,
    OutOfMemory,
};

const Win32Mkfs = struct {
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

    const ByHandleFileInformation = extern struct {
        file_attributes: DWORD = 0,
        creation_time: [2]DWORD = .{ 0, 0 },
        last_access_time: [2]DWORD = .{ 0, 0 },
        last_write_time: [2]DWORD = .{ 0, 0 },
        volume_serial_number: DWORD = 0,
        file_size_high: DWORD = 0,
        file_size_low: DWORD = 0,
        number_of_links: DWORD = 0,
        file_index_high: DWORD = 0,
        file_index_low: DWORD = 0,
    };

    extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) DWORD;
    extern "kernel32" fn CreateDirectoryW(lpPathName: [*:0]const u16, lpSecurityAttributes: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn GetFileInformationByHandle(hFile: HANDLE, lpFileInformation: *ByHandleFileInformation) callconv(.winapi) BOOL;
    extern "kernel32" fn SetFilePointerEx(hFile: HANDLE, liDistanceToMove: i64, lpNewFilePointer: ?*i64, dwMoveMethod: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetEndOfFile(hFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
};

const FileIdentity = struct {
    vol_or_dev: u64,
    file_index_or_ino: u64,

    fn eql(a: FileIdentity, b: FileIdentity) bool {
        return a.vol_or_dev == b.vol_or_dev and a.file_index_or_ino == b.file_index_or_ino;
    }
};

fn queryPathIdentity(allocator: std.mem.Allocator, path: []const u8) ?FileIdentity {
    if (comptime builtin.os.tag == .windows) {
        const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return null;
        defer allocator.free(w);
        const h = Win32Mkfs.CreateFileW(
            w.ptr,
            0, // metadata-only query works even when leased
            Win32Mkfs.FILE_SHARE_READ | Win32Mkfs.FILE_SHARE_WRITE,
            null,
            Win32Mkfs.OPEN_EXISTING,
            Win32Mkfs.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (h == Win32Mkfs.INVALID_HANDLE_VALUE) return null;
        defer _ = Win32Mkfs.CloseHandle(h);
        var info: Win32Mkfs.ByHandleFileInformation = .{};
        if (Win32Mkfs.GetFileInformationByHandle(h, &info) == 0) return null;
        return .{
            .vol_or_dev = info.volume_serial_number,
            .file_index_or_ino = (@as(u64, info.file_index_high) << 32) | info.file_index_low,
        };
    } else if (comptime builtin.os.tag == .linux) {
        const z = allocator.allocSentinel(u8, path.len, 0) catch return null;
        defer allocator.free(z);
        @memcpy(z, path);
        var stx: std.os.linux.Statx = undefined;
        if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, z.ptr, 0, .{ .INO = true }, &stx)) != .SUCCESS) return null;
        return .{
            .vol_or_dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor,
            .file_index_or_ino = stx.ino,
        };
    } else {
        return null;
    }
}

fn generateRandomUuidV4() [16]u8 {
    return ondisk.randomUuidV4("mkfs");
}

pub const MkfsOptions = struct {
    label: []const u8 = "",
    csum_type: u16 = c.csum_type_crc32c,
    data_profile: ?u64 = null,
    metadata_profile: ?u64 = null,
    sector_size: u32 = 4096,
    node_size: u32 = 0, // 0 => auto (@max(16384, sector_size), or sector_size for mixed-bg)
    free_space_tree: bool = true,
    block_group_tree: bool = false,
    simple_quota: bool = false,
    mixed_bg: bool = false,
    raid_stripe_tree: bool = false,
    zoned: bool = false,
    no_holes: bool = true,
    skinny_metadata: bool = true,
};

pub const MkfsReport = struct {
    fsid: [16]u8 = @splat(0),
    label_buf: [256]u8 = @splat(0),
    label_len: usize = 0,
    num_devices: usize = 0,
    total_bytes: u64 = 0,
    bytes_used: u64 = 0,
    sector_size: u32 = 0,
    node_size: u32 = 0,
    csum_type: u16 = 0,
    compat_ro_flags: u64 = 0,
    incompat_flags: u64 = 0,
    data_chunk_type: u64 = 0,
    meta_chunk_type: u64 = 0,
    sys_chunk_type: u64 = 0,

    pub fn labelSlice(self: *const MkfsReport) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

pub fn defaultMkfsOptions() MkfsOptions {
    return .{};
}

pub fn parseCsumType(name: []const u8) MkfsError!u16 {
    const s = std.mem.trim(u8, name, " \t\r\n");
    if (s.len == 0 or std.ascii.eqlIgnoreCase(s, "crc32c") or std.ascii.eqlIgnoreCase(s, "crc32")) {
        return c.csum_type_crc32c;
    }
    if (std.ascii.eqlIgnoreCase(s, "xxhash") or std.ascii.eqlIgnoreCase(s, "xxhash64") or std.ascii.eqlIgnoreCase(s, "xxh64")) {
        return c.csum_type_xxhash;
    }
    if (std.ascii.eqlIgnoreCase(s, "sha256")) {
        return c.csum_type_sha256;
    }
    if (std.ascii.eqlIgnoreCase(s, "blake2") or std.ascii.eqlIgnoreCase(s, "blake2b") or std.ascii.eqlIgnoreCase(s, "blake2b-256")) {
        return c.csum_type_blake2;
    }
    return MkfsError.InvalidCsumType;
}

pub fn parseMkfsFeatures(spec: []const u8, opts: *MkfsOptions) MkfsError!void {
    const trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (trimmed.len == 0) return;

    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |raw_tok| {
        var tok = std.mem.trim(u8, raw_tok, " \t\r\n");
        if (tok.len == 0) continue;
        var enable = true;
        if (tok[0] == '^') {
            enable = false;
            tok = std.mem.trim(u8, tok[1..], " \t\r\n");
        }
        if (std.ascii.eqlIgnoreCase(tok, "free-space-tree") or std.ascii.eqlIgnoreCase(tok, "fst")) {
            opts.free_space_tree = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "block-group-tree") or std.ascii.eqlIgnoreCase(tok, "bgt")) {
            opts.block_group_tree = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "squota") or std.ascii.eqlIgnoreCase(tok, "simple-quota")) {
            opts.simple_quota = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "mixed-bg") or std.ascii.eqlIgnoreCase(tok, "mixed")) {
            opts.mixed_bg = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "raid-stripe-tree") or std.ascii.eqlIgnoreCase(tok, "rst")) {
            opts.raid_stripe_tree = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "zoned")) {
            opts.zoned = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "no-holes")) {
            opts.no_holes = enable;
        } else if (std.ascii.eqlIgnoreCase(tok, "skinny-metadata")) {
            opts.skinny_metadata = enable;
        } else {
            return MkfsError.InvalidFeature;
        }
    }
}

pub fn parseByteSize(s: []const u8) MkfsError!u64 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len == 0) return MkfsError.InvalidByteSize;

    const Suffix = struct { suf: []const u8, factor: u64 };
    const suffixes = [_]Suffix{
        .{ .suf = "TiB", .factor = @as(u64, 1) << 40 },
        .{ .suf = "TB", .factor = @as(u64, 1) << 40 },
        .{ .suf = "T", .factor = @as(u64, 1) << 40 },
        .{ .suf = "GiB", .factor = @as(u64, 1) << 30 },
        .{ .suf = "GB", .factor = @as(u64, 1) << 30 },
        .{ .suf = "G", .factor = @as(u64, 1) << 30 },
        .{ .suf = "MiB", .factor = @as(u64, 1) << 20 },
        .{ .suf = "MB", .factor = @as(u64, 1) << 20 },
        .{ .suf = "M", .factor = @as(u64, 1) << 20 },
        .{ .suf = "KiB", .factor = @as(u64, 1) << 10 },
        .{ .suf = "KB", .factor = @as(u64, 1) << 10 },
        .{ .suf = "K", .factor = @as(u64, 1) << 10 },
        .{ .suf = "B", .factor = 1 },
    };

    var mult: u64 = 1;
    var num_slice = trimmed;
    for (suffixes) |sf| {
        if (trimmed.len > sf.suf.len and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - sf.suf.len ..], sf.suf)) {
            mult = sf.factor;
            num_slice = std.mem.trim(u8, trimmed[0 .. trimmed.len - sf.suf.len], " \t\r\n");
            break;
        }
    }
    const val = std.fmt.parseInt(u64, num_slice, 10) catch return MkfsError.InvalidByteSize;
    return std.math.mul(u64, val, mult) catch return MkfsError.InvalidByteSize;
}

fn minDevicesForProfile(profile: u64) usize {
    return chunk.ChunkMap.minDevicesForProfile(profile);
}

pub fn prepareAndFormatZonedEmuPaths(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    size_bytes: u64,
    emu_opts_in: blockdev.zoned_dev.EmulatedZonedOptions,
    force: bool,
    opts_in: MkfsOptions,
) !MkfsReport {
    if (paths.len == 0) return MkfsError.InvalidArguments;
    const zoned_ops = @import("zoned.zig");
    var emu_opts = emu_opts_in;
    if (emu_opts.zone_size == 0) emu_opts.zone_size = 16 * 1024 * 1024;
    try zoned_ops.validateZoneSize(emu_opts.zone_size);
    if (emu_opts.model == .none) emu_opts.model = .host_managed;
    if (emu_opts.sector_size == 0) emu_opts.sector_size = if (opts_in.sector_size > 0) opts_in.sector_size else 4096;

    var opts = opts_in;
    opts.zoned = true;
    if (opts.mixed_bg) return MkfsError.InvalidFeature;

    const target_sizes = try allocator.alloc(u64, paths.len);
    defer allocator.free(target_sizes);

    for (paths, 0..) |raw_p, i| {
        const p = blockdev.zoned_dev.stripEmuPrefix(raw_p) orelse raw_p;
        const exists = blockdev.zoned_dev.fileExists(allocator, p);
        if (exists and !force) {
            if (size_bytes > 0) return MkfsError.AlreadyFormatted;
            if (blockdev.OpenedDevice.open(allocator, p, true)) |*probe| {
                var pr = probe.*;
                defer pr.close();
                if (zoned_ops.readBestSuperblock(allocator, pr.device())) |_| {
                    return MkfsError.AlreadyFormatted;
                } else |_| {}
            } else |_| {}
        }
        var sz = size_bytes;
        if (sz == 0) {
            if (!exists) return MkfsError.MissingSize;
            var pr = try blockdev.OpenedDevice.open(allocator, p, true);
            sz = pr.device().size();
            pr.close();
        }
        if (sz < emu_opts.zone_size or sz % emu_opts.zone_size != 0) {
            sz = alloc_mod.alignUp(@max(sz, emu_opts.zone_size), emu_opts.zone_size);
        }
        target_sizes[i] = sz;
    }

    const emu_devs = try allocator.alloc(*blockdev.zoned_dev.EmulatedZonedDevice, paths.len);
    defer allocator.free(emu_devs);
    const devs = try allocator.alloc(blockdev.Device, paths.len);
    defer allocator.free(devs);

    var created: usize = 0;
    defer {
        for (0..created) |i| emu_devs[i].destroy();
    }
    for (paths, 0..) |raw_p, i| {
        const p = blockdev.zoned_dev.stripEmuPrefix(raw_p) orelse raw_p;
        emu_devs[i] = try blockdev.zoned_dev.EmulatedZonedDevice.createFile(allocator, p, target_sizes[i], emu_opts);
        devs[i] = emu_devs[i].device();
        created += 1;
    }
    return format(allocator, devs, opts);
}

fn hasValidSuperblock(dev: blockdev.Device) bool {
    var buf: [c.superblock_size]u8 = undefined;
    for (c.superblock_offsets) |off| {
        if (off + c.superblock_size > dev.size()) continue;
        _ = dev.readAt(&buf, off) catch continue;
        _ = ondisk.Superblock.parse(&buf, off) catch continue;
        return true;
    }
    return false;
}

/// ZIG-MKFS-PREFLIGHT: Checks for raw Btrfs superblocks, GPT/MBR partition tables (including any
/// Btrfs partition or corrupt GPT signature), AND fails closed if probe I/O errors prevent confirming
/// the device is unformatted.
fn hasExistingSignatureOrPartitions(allocator: std.mem.Allocator, dev: blockdev.Device) !bool {
    const dev_sz = dev.size();
    if (dev_sz == 0) return false;

    // 1. Raw Btrfs superblock check (fail closed on unexpected I/O error on readable span).
    var buf: [c.superblock_size]u8 = undefined;
    for (c.superblock_offsets) |off| {
        if (off + c.superblock_size > dev_sz) continue;
        _ = dev.readAt(&buf, off) catch return MkfsError.IoFailed;
        if (std.mem.eql(u8, buf[0x40..0x48], &c.superblock_magic)) return true;
        if (ondisk.Superblock.parse(&buf, off)) |_| return true else |_| {}
    }

    // 2. Partition table scan (GPT primary/backup, MBR 512B/4Kn, corrupt GPT, or Btrfs inside any partition).
    var scan = try partition.scanPartitions(allocator, dev);
    defer scan.deinit(allocator);
    if (scan.raw_btrfs or scan.corrupt_gpt or scan.table_kind != .none) return true;
    for (scan.partitions) |part| {
        if (part.is_btrfs) return true;
    }
    return false;
}

fn fileExistsWin(allocator: std.mem.Allocator, path: []const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        const w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch return false;
        defer allocator.free(w);
        return Win32Mkfs.GetFileAttributesW(w.ptr) != 0xFFFFFFFF;
    } else if (comptime builtin.os.tag == .linux) {
        const z = allocator.allocSentinel(u8, path.len, 0) catch return false;
        defer allocator.free(z);
        @memcpy(z, path);
        return std.os.linux.errno(std.os.linux.faccessat(std.os.linux.AT.FDCWD, z.ptr, 0, 0)) == .SUCCESS;
    } else {
        return false;
    }
}

fn ensureParentDirsWin(allocator: std.mem.Allocator, path: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse return;
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return;

    if (comptime builtin.os.tag == .windows) {
        const norm = try allocator.dupe(u8, dir);
        defer allocator.free(norm);
        for (norm) |*ch| {
            if (ch.* == '/') ch.* = '\\';
        }

        var i: usize = 0;
        if (norm.len >= 2 and norm[1] == ':') {
            i = 2;
            if (i < norm.len and norm[i] == '\\') i += 1;
        } else if (std.mem.startsWith(u8, norm, "\\\\")) {
            i = 2;
        }
        while (i < norm.len) {
            while (i < norm.len and norm[i] != '\\') : (i += 1) {}
            const prefix = norm[0..i];
            if (prefix.len > 0 and !fileExistsWin(allocator, prefix)) {
                const w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, prefix);
                defer allocator.free(w);
                _ = Win32Mkfs.CreateDirectoryW(w.ptr, null);
            }
            if (i < norm.len) i += 1;
        }
    } else if (comptime builtin.os.tag == .linux) {
        const norm = try allocator.dupe(u8, dir);
        defer allocator.free(norm);
        var i: usize = if (norm.len > 0 and norm[0] == '/') 1 else 0;
        while (i < norm.len) {
            while (i < norm.len and norm[i] != '/') : (i += 1) {}
            const prefix = norm[0..i];
            if (prefix.len > 0) {
                const z = try allocator.allocSentinel(u8, prefix.len, 0);
                defer allocator.free(z);
                @memcpy(z, prefix);
                _ = std.os.linux.mkdirat(std.os.linux.AT.FDCWD, z.ptr, 0o755);
            }
            if (i < norm.len) i += 1;
        }
    }
}

fn createOrResizeRawImageFile(allocator: std.mem.Allocator, path: []const u8, size_bytes: u64) !void {
    if (comptime builtin.os.tag == .windows) {
        const w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(w);
        const h = Win32Mkfs.CreateFileW(
            w.ptr,
            Win32Mkfs.GENERIC_READ | Win32Mkfs.GENERIC_WRITE,
            Win32Mkfs.FILE_SHARE_READ | Win32Mkfs.FILE_SHARE_WRITE,
            null,
            Win32Mkfs.CREATE_ALWAYS,
            Win32Mkfs.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (h == Win32Mkfs.INVALID_HANDLE_VALUE) return MkfsError.IoFailed;
        defer _ = Win32Mkfs.CloseHandle(h);
        if (Win32Mkfs.SetFilePointerEx(h, @intCast(size_bytes), null, Win32Mkfs.FILE_BEGIN) == 0 or
            Win32Mkfs.SetEndOfFile(h) == 0)
        {
            return MkfsError.IoFailed;
        }
    } else if (comptime builtin.os.tag == .linux) {
        const z = try allocator.allocSentinel(u8, path.len, 0);
        defer allocator.free(z);
        @memcpy(z, path);
        const rc = std.os.linux.openat(
            std.os.linux.AT.FDCWD,
            z.ptr,
            .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true },
            0o644,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) return MkfsError.IoFailed;
        const fd: i32 = @intCast(rc);
        defer _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(size_bytes))) != .SUCCESS) {
            return MkfsError.IoFailed;
        }
    } else {
        return MkfsError.IoFailed;
    }
}

/// Creates (if requested) and formats one or more image files, VHDX containers, or raw Windows disks
/// into a fresh Linux 6.x compatible Btrfs filesystem.
pub fn prepareAndFormatPaths(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    size_bytes_in: u64,
    use_vhdx: bool,
    vhdx_fixed: bool,
    force: bool,
    opts: MkfsOptions,
) !MkfsReport {
    return prepareAndFormatPathsWithOptions(allocator, paths, size_bytes_in, use_vhdx, vhdx_fixed, false, force, opts);
}

    const ResolvedProfileLayout = struct {
        opts: MkfsOptions,
        data_prof: u64,
        meta_prof: u64,
        sys_prof: u64,
    };

    fn validateMkfsOptions(num_devs: usize, opts_in: MkfsOptions) MkfsError!ResolvedProfileLayout {
        if (num_devs == 0) return MkfsError.InvalidArguments;
        var opts = opts_in;
        _ = csum.csumSize(opts.csum_type) catch return MkfsError.InvalidCsumType;
        if (opts.sector_size == 0) opts.sector_size = 4096;
        if (opts.sector_size != 4096 and opts.sector_size != 16384 and opts.sector_size != 65536) {
            return MkfsError.InvalidSectorSize;
        }
        if (opts.node_size == 0) opts.node_size = @max(@as(u32, 16384), opts.sector_size);
        if (opts.mixed_bg) opts.node_size = opts.sector_size;
        if (opts.node_size < opts.sector_size or opts.node_size > 65536 or (opts.node_size & (opts.node_size - 1)) != 0) {
            return MkfsError.InvalidNodeSize;
        }
        if (opts.label.len > 255) return MkfsError.LabelTooLong;

        var data_prof: u64 = if (opts.data_profile) |dp|
            (dp & c.block_group_profile_mask)
        else if (num_devs == 1 or opts.mixed_bg)
            0
        else
            c.block_group_raid0;

        var meta_prof: u64 = if (opts.metadata_profile) |mp|
            (mp & c.block_group_profile_mask)
        else if (opts.mixed_bg)
            data_prof
        else if (num_devs == 1)
            c.block_group_dup
        else
            c.block_group_raid1;

        if (opts.mixed_bg) {
            if (opts.data_profile != null and opts.metadata_profile != null and data_prof != meta_prof) {
                return MkfsError.MixedProfileMismatch;
            }
            if (opts.metadata_profile != null and opts.data_profile == null) {
                data_prof = meta_prof;
            } else {
                meta_prof = data_prof;
            }
        }

        if (num_devs < minDevicesForProfile(data_prof)) return MkfsError.InsufficientDevices;
        if (num_devs < minDevicesForProfile(meta_prof)) return MkfsError.InsufficientDevices;

        var sys_prof = meta_prof;
        if (sys_prof == c.block_group_raid0 or sys_prof == c.block_group_raid10) {
            sys_prof = if (num_devs >= 2) c.block_group_raid1 else 0;
        }
        if (opts.raid_stripe_tree and (raid56.isRaid56Profile(data_prof) or raid56.isRaid56Profile(meta_prof) or raid56.isRaid56Profile(sys_prof))) {
            return MkfsError.InvalidFeature;
        }
        return .{
            .opts = opts,
            .data_prof = data_prof,
            .meta_prof = meta_prof,
            .sys_prof = sys_prof,
        };
    }

pub fn prepareAndFormatPathsWithOptions(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    size_bytes_in: u64,
    use_vhdx: bool,
    vhdx_fixed: bool,
    vhdx_log: bool,
    force: bool,
    opts: MkfsOptions,
) !MkfsReport {
    if (paths.len == 0) return MkfsError.InvalidArguments;
    const one_mib: u64 = 1024 * 1024;
    const min_dev_bytes: u64 = 16 * one_mib;
    const size_bytes: u64 = if (size_bytes_in > 0)
        alloc_mod.alignUp(size_bytes_in, one_mib)
    else
        0;

    // Phase 1 (Preflight): validate ALL options, device count, duplicate paths, size bounds, and
    // Phase 1 (Preflight): validate options, deduplicate by path AND underlying file identity,
    // verify minimum sizes, and probe existing raw Btrfs + GPT/MBR partitions across EVERY device
    // BEFORE creating, truncating, or wiping anything! (ZIG-MKFS-PREFLIGHT)
    _ = try validateMkfsOptions(paths.len, opts);
    if (size_bytes > 0 and size_bytes < min_dev_bytes) return MkfsError.DeviceTooSmall;

    var seen_identities: std.ArrayList(FileIdentity) = .empty;
    defer seen_identities.deinit(allocator);

    for (paths, 0..) |p, idx| {
        if (p.len == 0) return MkfsError.InvalidArguments;
        for (paths[0..idx]) |prev| {
            const same = if (comptime builtin.os.tag == .windows)
                std.ascii.eqlIgnoreCase(prev, p)
            else
                std.mem.eql(u8, prev, p);
            if (same) return MkfsError.InvalidArguments;
        }
        if (queryPathIdentity(allocator, p)) |fid| {
            for (seen_identities.items) |prev_id| {
                if (prev_id.eql(fid)) return MkfsError.InvalidArguments;
            }
            try seen_identities.append(allocator, fid);
        }

        const is_raw = blockdev.isRawDevicePath(p);
        const is_vhdx = use_vhdx or vhdx_fixed or vhdx.isVhdxPath(p);
        if (is_raw) {
            var probe = try blockdev.OpenedDevice.open(allocator, p, false);
            defer probe.close();
            if (!force and try hasExistingSignatureOrPartitions(allocator, probe.device())) {
                return MkfsError.AlreadyFormatted;
            }
            if ((probe.device().size() / one_mib) * one_mib < min_dev_bytes) return MkfsError.DeviceTooSmall;
            continue;
        }

        const exists = fileExistsWin(allocator, p);
        if (!exists) {
            if (size_bytes == 0) return MkfsError.MissingSize;
            continue;
        }

        if (is_vhdx) {
            // Acquire write lease & probe existing VHDX without modifying it; fail closed if unreadable when !force!
            var probe = vhdx.VhdxDevice.open(allocator, p, false) catch {
                if (!force) return MkfsError.IoFailed;
                if (size_bytes == 0) return MkfsError.IoFailed;
                continue;
            };
            defer probe.close();
            if (!force and try hasExistingSignatureOrPartitions(allocator, probe.device())) {
                return MkfsError.AlreadyFormatted;
            }
            if (size_bytes == 0 and (probe.device().size() / one_mib) * one_mib < min_dev_bytes) {
                return MkfsError.DeviceTooSmall;
            }
        } else {
            // Open existing image with exclusive RW lease to verify no concurrent writer & no existing Btrfs/partitions!
            var probe = blockdev.OpenedDevice.open(allocator, p, false) catch {
                return MkfsError.IoFailed;
            };
            defer probe.close();
            if (!force and try hasExistingSignatureOrPartitions(allocator, probe.device())) {
                return MkfsError.AlreadyFormatted;
            }
            if (size_bytes == 0 and (probe.device().size() / one_mib) * one_mib < min_dev_bytes) {
                return MkfsError.DeviceTooSmall;
            }
        }
    }

    // Phase 2 (Commit): all preflight checks passed; now safely create/resize/open and format.
    const holders = try allocator.alloc(blockdev.OpenedDevice, paths.len);
    defer allocator.free(holders);
    var opened: usize = 0;
    defer {
        for (0..opened) |i| holders[i].close();
    }

    for (paths, 0..) |p, i| {
        const is_raw = blockdev.isRawDevicePath(p);
        const is_vhdx = use_vhdx or vhdx_fixed or vhdx.isVhdxPath(p);

        if (is_raw) {
            holders[i] = try blockdev.OpenedDevice.open(allocator, p, false);
            opened += 1;
            continue;
        }

        try ensureParentDirsWin(allocator, p);
        const exists = fileExistsWin(allocator, p);

        if (is_vhdx) {
            if (!exists or size_bytes > 0) {
                if (size_bytes == 0) return MkfsError.MissingSize;
                try vhdx.create(allocator, p, size_bytes, vhdx_fixed, force);
            }
            holders[i] = .{ .vhdx = try vhdx.VhdxDevice.openWithOptions(allocator, p, false, .{ .enable_log_journal = vhdx_log }) };
            opened += 1;
            continue;
        }

        // Regular raw image file (.img)
        if (!exists or size_bytes > 0) {
            if (size_bytes == 0) return MkfsError.MissingSize;
            try createOrResizeRawImageFile(allocator, p, size_bytes);
        }

        holders[i] = try blockdev.OpenedDevice.open(allocator, p, false);
        opened += 1;
    }

    const devs = try allocator.alloc(blockdev.Device, paths.len);
    defer allocator.free(devs);
    for (holders, 0..) |*h, i| devs[i] = h.device();

    return format(allocator, devs, opts);
}

fn clampMiB(v_in: u64, min_val: u64, max_val: u64) u64 {
    const one_mib: u64 = 1024 * 1024;
    const v = (v_in / one_mib) * one_mib;
    if (v < min_val) return min_val;
    if (v > max_val) return max_val;
    return v;
}

fn buildSysChunkArray(allocator: std.mem.Allocator, chunks: []const ondisk.ChunkItem) !struct { buf: [2048]u8, len: u32 } {
    var out: [2048]u8 = @splat(0);
    var pos: usize = 0;
    for (chunks) |ch| {
        if ((ch.chunk_type & c.block_group_system) == 0) continue;
        const cb = try extent_ondisk.marshalChunkItem(allocator, ch);
        if (pos + c.disk_key_size + cb.len > out.len) return MkfsError.SysChunkArrayOverflow;
        const key: ondisk.DiskKey = .{
            .objectid = c.first_chunk_tree_objectid,
            .key_type = c.chunk_item_key,
            .offset = ch.logical,
        };
        key.write(out[pos .. pos + c.disk_key_size]);
        pos += c.disk_key_size;
        @memcpy(out[pos .. pos + cb.len], cb);
        pos += cb.len;
    }
    return .{ .buf = out, .len = @intCast(pos) };
}

fn sortLeafItems(items: []btree.LeafItem) void {
    std.mem.sort(btree.LeafItem, items, {}, struct {
        fn lt(_: void, a: btree.LeafItem, b: btree.LeafItem) bool {
            return a.key.order(b.key) == .lt;
        }
    }.lt);
}

/// Formats one or more writable `blockdev.Device` instances into a fresh Btrfs filesystem
/// 100% compatible with Linux 6.x `btrfs.ko` and `btrfs check --readonly --check-data-csum`.
pub fn format(allocator: std.mem.Allocator, devs: []const blockdev.Device, opts_in: MkfsOptions) !MkfsReport {
    if (devs.len == 0) return MkfsError.InvalidArguments;
    for (devs) |d| {
        if (d.readOnly()) return MkfsError.ReadOnlyDevice;
    }

    var opts = opts_in;
    _ = csum.csumSize(opts.csum_type) catch return MkfsError.InvalidCsumType;
    if (opts.sector_size == 0) opts.sector_size = 4096;
    if (opts.sector_size != 4096 and opts.sector_size != 16384 and opts.sector_size != 65536) {
        return MkfsError.InvalidSectorSize;
    }
    if (opts.node_size == 0) opts.node_size = @max(@as(u32, 16384), opts.sector_size);
    if (opts.mixed_bg) opts.node_size = opts.sector_size;
    if (opts.node_size < opts.sector_size or opts.node_size > 65536 or (opts.node_size & (opts.node_size - 1)) != 0) {
        return MkfsError.InvalidNodeSize;
    }
    if (opts.label.len > 255) return MkfsError.LabelTooLong;

    const num_devs = devs.len;

    // Resolve default RAID profiles matching Linux mkfs.btrfs conventions.
    var data_prof: u64 = if (opts.data_profile) |dp|
        (dp & c.block_group_profile_mask)
    else if (num_devs == 1 or opts.mixed_bg)
        0
    else
        c.block_group_raid0;

    var meta_prof: u64 = if (opts.metadata_profile) |mp|
        (mp & c.block_group_profile_mask)
    else if (opts.mixed_bg)
        data_prof
    else if (num_devs == 1)
        c.block_group_dup
    else
        c.block_group_raid1;

    if (opts.mixed_bg) {
        if (opts.data_profile != null and opts.metadata_profile != null and data_prof != meta_prof) {
            return MkfsError.MixedProfileMismatch;
        }
        if (opts.metadata_profile != null and opts.data_profile == null) {
            data_prof = meta_prof;
        } else {
            meta_prof = data_prof;
        }
    }

    if (num_devs < minDevicesForProfile(data_prof)) return MkfsError.InsufficientDevices;
    if (num_devs < minDevicesForProfile(meta_prof)) return MkfsError.InsufficientDevices;

    var sys_prof = meta_prof;
    if (sys_prof == c.block_group_raid0 or sys_prof == c.block_group_raid10) {
        sys_prof = if (num_devs >= 2) c.block_group_raid1 else 0;
    }
    if (opts.raid_stripe_tree and (raid56.isRaid56Profile(data_prof) or raid56.isRaid56Profile(meta_prof) or raid56.isRaid56Profile(sys_prof))) {
        return MkfsError.InvalidFeature;
    }

    const zoned_ops = @import("zoned.zig");
    var zoned_mode = opts.zoned;
    var zone_size: u64 = 0;
    var zoned_cnt: usize = 0;
    for (devs) |d| {
        if (d.zonedInfo()) |zi| {
            if (zi.model == .host_managed) zoned_mode = true;
            zoned_cnt += 1;
        }
    }
    if (zoned_mode) {
        if (zoned_cnt != num_devs) return MkfsError.InvalidFeature;
        if (opts.mixed_bg) return MkfsError.InvalidFeature;
        for (devs) |d| {
            const zi = d.zonedInfo() orelse return MkfsError.InvalidFeature;
            zoned_ops.validateZoneSize(zi.zone_size) catch return MkfsError.InvalidFeature;
            if (zone_size == 0) {
                zone_size = zi.zone_size;
            } else if (zi.zone_size != zone_size) {
                return MkfsError.InvalidFeature;
            }
        }
        if (opts.data_profile == null and !opts.raid_stripe_tree) data_prof = 0;
        if (!zoned_ops.profileSupported(c.block_group_system | sys_prof, opts.raid_stripe_tree)) return MkfsError.InvalidProfile;
        if (!zoned_ops.profileSupported(c.block_group_metadata | meta_prof, opts.raid_stripe_tree)) return MkfsError.InvalidProfile;
        if (!zoned_ops.profileSupported(c.block_group_data | data_prof, opts.raid_stripe_tree)) return MkfsError.InvalidProfile;
    }

    const one_mib: u64 = 1024 * 1024;
    const min_dev_bytes: u64 = 16 * one_mib;

    var arena_impl = std.heap.ArenaAllocator.init(allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const dev_totals = try arena.alloc(u64, num_devs);
    var total_bytes: u64 = 0;
    for (devs, 0..) |d, i| {
        const sz = (d.size() / one_mib) * one_mib;
        if (sz < min_dev_bytes) return MkfsError.DeviceTooSmall;
        dev_totals[i] = sz;
        total_bytes += sz;
    }

    // Wipe any stale superblock copies on non-zoned devices; for zoned devices reset SWR zones before writing.
    const zero_sb: [c.superblock_size]u8 = @splat(0);
    if (!zoned_mode) {
        for (devs) |d| {
            for (c.superblock_offsets) |sb_off| {
                if (sb_off + c.superblock_size <= d.size()) {
                    _ = try d.writeAt(&zero_sb, sb_off);
                }
            }
        }
    }

    const fsid = generateRandomUuidV4();
    const chunk_tree_uuid = generateRandomUuidV4();
    const fs_subvol_uuid = generateRandomUuidV4();

    const DevSlot = struct {
        dev: blockdev.Device,
        dev_item: ondisk.DevItem,
        cursor: u64,
        free_zones: std.ArrayList(u64) = .empty,
    };
    const slots = try arena.alloc(DevSlot, num_devs);
    for (devs, 0..) |d, i| {
        const dev_uuid = generateRandomUuidV4();
        const devid: u64 = i + 1;
        slots[i] = .{
            .dev = d,
            .dev_item = .{
                .devid = devid,
                .total_bytes = dev_totals[i],
                .bytes_used = 0,
                .io_align = opts.sector_size,
                .io_width = opts.sector_size,
                .sector_size = opts.sector_size,
                .uuid = dev_uuid,
                .fsid = fsid,
            },
            .cursor = one_mib, // reserve [0, 1 MiB) on every device
        };
        if (zoned_mode) {
            const zi = d.zonedInfo().?;
            const all_z = try d.reportZones(arena, 0, zi.num_zones);
            for (all_z) |z| {
                if (z.length != zone_size or z.start % zone_size != 0) continue;
                if (zoned_ops.isReservedZone(z.start, zone_size)) continue;
                if (z.condition == .read_only or z.condition == .offline) continue;
                try slots[i].free_zones.append(arena, z.start);
            }
        }
    }

    const PoolCtx = struct {
        slots: []DevSlot,
        fn get(ctx: *anyopaque, devid: u64) ?blockdev.Device {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (devid == 0 or devid > self.slots.len) return null;
            return self.slots[@intCast(devid - 1)].dev;
        }
    };
    var pool_ctx: PoolCtx = .{ .slots = slots };
    const pool: chunk.DevicePool = .{
        .ctx = &pool_ctx,
        .getFn = PoolCtx.get,
        .read_only = false,
        .healed_counter = null,
    };

    var cm = chunk.ChunkMap.init(arena);
    var all_chunks: std.ArrayList(ondisk.ChunkItem) = .empty;
    const DevExtRec = struct { devid: u64, offset: u64, de: extent_ondisk.DevExtent };
    var all_dev_extents: std.ArrayList(DevExtRec) = .empty;
    var next_logical: u64 = if (zoned_mode) 2 * zone_size else one_mib;

    const ChunkAlloc = struct {
        arena: std.mem.Allocator,
        slots: []DevSlot,
        dev_totals: []const u64,
        cm: *chunk.ChunkMap,
        all_chunks: *std.ArrayList(ondisk.ChunkItem),
        all_dev_extents: *std.ArrayList(DevExtRec),
        next_logical: *u64,
        sector_size: u32,
        chunk_tree_uuid: [16]u8,
        zoned_mode: bool,
        zone_size: u64,

        fn allocInitial(self: *@This(), kind: u64, profile: u64, desired_stripe: u64) !ondisk.ChunkItem {
            const n = self.slots.len;
            const order = try self.arena.alloc(usize, n);
            for (0..n) |i| order[i] = i;

            if (self.zoned_mode) {
                const ZSort = struct {
                    slots: []DevSlot,
                    fn lt(ctx: @This(), a: usize, b: usize) bool {
                        if (ctx.slots[a].free_zones.items.len != ctx.slots[b].free_zones.items.len) {
                            return ctx.slots[a].free_zones.items.len > ctx.slots[b].free_zones.items.len;
                        }
                        return a < b;
                    }
                };
                std.mem.sort(usize, order, ZSort{ .slots = self.slots }, ZSort.lt);

                const popZone = struct {
                    fn f(sl: *DevSlot) MkfsError!u64 {
                        if (sl.free_zones.items.len == 0) return MkfsError.NoSpace;
                        return sl.free_zones.orderedRemove(0);
                    }
                }.f;

                var z_stripes: std.ArrayList(ondisk.Stripe) = .empty;
                var z_logical_len: u64 = self.zone_size;
                var z_sub: u16 = 1;
                switch (profile) {
                    0 => {
                        const off = try popZone(&self.slots[order[0]]);
                        z_logical_len = self.zone_size;
                        try z_stripes.append(self.arena, .{ .devid = self.slots[order[0]].dev_item.devid, .offset = off, .dev_uuid = self.slots[order[0]].dev_item.uuid });
                    },
                    c.block_group_dup => {
                        if (self.slots[order[0]].free_zones.items.len < 2) return MkfsError.NoSpace;
                        const o1 = try popZone(&self.slots[order[0]]);
                        const o2 = try popZone(&self.slots[order[0]]);
                        z_logical_len = self.zone_size;
                        try z_stripes.append(self.arena, .{ .devid = self.slots[order[0]].dev_item.devid, .offset = o1, .dev_uuid = self.slots[order[0]].dev_item.uuid });
                        try z_stripes.append(self.arena, .{ .devid = self.slots[order[0]].dev_item.devid, .offset = o2, .dev_uuid = self.slots[order[0]].dev_item.uuid });
                    },
                    c.block_group_raid0 => {
                        z_logical_len = self.zone_size * @as(u64, order.len);
                        for (order) |idx| {
                            const off = try popZone(&self.slots[idx]);
                            try z_stripes.append(self.arena, .{ .devid = self.slots[idx].dev_item.devid, .offset = off, .dev_uuid = self.slots[idx].dev_item.uuid });
                        }
                    },
                    c.block_group_raid1, c.block_group_raid1c3, c.block_group_raid1c4 => {
                        const need: usize = if (profile == c.block_group_raid1c3) 3 else if (profile == c.block_group_raid1c4) 4 else 2;
                        z_logical_len = self.zone_size;
                        for (order[0..need]) |idx| {
                            const off = try popZone(&self.slots[idx]);
                            try z_stripes.append(self.arena, .{ .devid = self.slots[idx].dev_item.devid, .offset = off, .dev_uuid = self.slots[idx].dev_item.uuid });
                        }
                    },
                    c.block_group_raid10 => {
                        const cnt = n - (n % 2);
                        z_sub = 2;
                        z_logical_len = self.zone_size * @as(u64, cnt / 2);
                        for (order[0..cnt]) |idx| {
                            const off = try popZone(&self.slots[idx]);
                            try z_stripes.append(self.arena, .{ .devid = self.slots[idx].dev_item.devid, .offset = off, .dev_uuid = self.slots[idx].dev_item.uuid });
                        }
                    },
                    else => return MkfsError.InvalidProfile,
                }

                const zc: ondisk.ChunkItem = .{
                    .logical = self.next_logical.*,
                    .length = z_logical_len,
                    .owner = c.extent_tree_objectid,
                    .stripe_len = 65536,
                    .chunk_type = kind | profile,
                    .io_align = 65536,
                    .io_width = 65536,
                    .sector_size = self.sector_size,
                    .num_stripes = @intCast(z_stripes.items.len),
                    .sub_stripes = z_sub,
                    .stripes = z_stripes.items,
                };
                self.next_logical.* = alloc_mod.alignUp(self.next_logical.* + z_logical_len, self.zone_size);
                try self.cm.addClone(zc);
                try self.all_chunks.append(self.arena, zc);
                for (z_stripes.items) |st| {
                    self.slots[@intCast(st.devid - 1)].dev_item.bytes_used += self.zone_size;
                    try self.all_dev_extents.append(self.arena, .{
                        .devid = st.devid,
                        .offset = st.offset,
                        .de = .{
                            .chunk_tree = c.chunk_tree_objectid,
                            .chunk_objectid = c.first_chunk_tree_objectid,
                            .chunk_offset = zc.logical,
                            .length = self.zone_size,
                            .chunk_tree_uuid = self.chunk_tree_uuid,
                        },
                    });
                }
                return zc;
            }

            const SortCtx = struct {
                slots: []DevSlot,
                totals: []const u64,
                fn lt(ctx: @This(), a: usize, b: usize) bool {
                    const rem_a = ctx.totals[a] - ctx.slots[a].cursor;
                    const rem_b = ctx.totals[b] - ctx.slots[b].cursor;
                    if (rem_a != rem_b) return rem_a > rem_b;
                    return a < b;
                }
            };
            std.mem.sort(usize, order, SortCtx{ .slots = self.slots, .totals = self.dev_totals }, SortCtx.lt);

            var stripes: std.ArrayList(ondisk.Stripe) = .empty;
            var stripe_size: u64 = 0;
            var logical_len: u64 = 0;
            var sub_stripes: u16 = 1;

            switch (profile) {
                0 => { // SINGLE
                    const idx = order[0];
                    const rem = self.dev_totals[idx] - self.slots[idx].cursor;
                    if (rem < one_mib) return MkfsError.NoSpace;
                    stripe_size = @min(desired_stripe, (rem / one_mib) * one_mib);
                    logical_len = stripe_size;
                    const off = self.slots[idx].cursor;
                    self.slots[idx].cursor += stripe_size;
                    try stripes.append(self.arena, .{
                        .devid = self.slots[idx].dev_item.devid,
                        .offset = off,
                        .dev_uuid = self.slots[idx].dev_item.uuid,
                    });
                },
                c.block_group_dup => {
                    const idx = order[0];
                    const rem = self.dev_totals[idx] - self.slots[idx].cursor;
                    const half = ((rem / 2) / one_mib) * one_mib;
                    if (half < one_mib) return MkfsError.NoSpace;
                    stripe_size = @min(desired_stripe, half);
                    logical_len = stripe_size;
                    const off1 = self.slots[idx].cursor;
                    const off2 = off1 + stripe_size;
                    self.slots[idx].cursor += 2 * stripe_size;
                    try stripes.append(self.arena, .{
                        .devid = self.slots[idx].dev_item.devid,
                        .offset = off1,
                        .dev_uuid = self.slots[idx].dev_item.uuid,
                    });
                    try stripes.append(self.arena, .{
                        .devid = self.slots[idx].dev_item.devid,
                        .offset = off2,
                        .dev_uuid = self.slots[idx].dev_item.uuid,
                    });
                },
                c.block_group_raid0 => {
                    stripe_size = desired_stripe;
                    for (order) |idx| {
                        const rem = ((self.dev_totals[idx] - self.slots[idx].cursor) / one_mib) * one_mib;
                        if (rem < one_mib) return MkfsError.NoSpace;
                        stripe_size = @min(stripe_size, rem);
                    }
                    logical_len = stripe_size * n;
                    for (order) |idx| {
                        const off = self.slots[idx].cursor;
                        self.slots[idx].cursor += stripe_size;
                        try stripes.append(self.arena, .{
                            .devid = self.slots[idx].dev_item.devid,
                            .offset = off,
                            .dev_uuid = self.slots[idx].dev_item.uuid,
                        });
                    }
                },
                c.block_group_raid1, c.block_group_raid1c3, c.block_group_raid1c4 => {
                    const need: usize = switch (profile) {
                        c.block_group_raid1 => 2,
                        c.block_group_raid1c3 => 3,
                        c.block_group_raid1c4 => 4,
                        else => unreachable,
                    };
                    const chosen = order[0..need];
                    stripe_size = desired_stripe;
                    for (chosen) |idx| {
                        const rem = ((self.dev_totals[idx] - self.slots[idx].cursor) / one_mib) * one_mib;
                        if (rem < one_mib) return MkfsError.NoSpace;
                        stripe_size = @min(stripe_size, rem);
                    }
                    logical_len = stripe_size;
                    for (chosen) |idx| {
                        const off = self.slots[idx].cursor;
                        self.slots[idx].cursor += stripe_size;
                        try stripes.append(self.arena, .{
                            .devid = self.slots[idx].dev_item.devid,
                            .offset = off,
                            .dev_uuid = self.slots[idx].dev_item.uuid,
                        });
                    }
                },
                c.block_group_raid10 => {
                    const cnt = n - (n % 2);
                    const chosen = order[0..cnt];
                    stripe_size = desired_stripe;
                    for (chosen) |idx| {
                        const rem = ((self.dev_totals[idx] - self.slots[idx].cursor) / one_mib) * one_mib;
                        if (rem < one_mib) return MkfsError.NoSpace;
                        stripe_size = @min(stripe_size, rem);
                    }
                    sub_stripes = 2;
                    logical_len = stripe_size * (cnt / 2);
                    for (chosen) |idx| {
                        const off = self.slots[idx].cursor;
                        self.slots[idx].cursor += stripe_size;
                        try stripes.append(self.arena, .{
                            .devid = self.slots[idx].dev_item.devid,
                            .offset = off,
                            .dev_uuid = self.slots[idx].dev_item.uuid,
                        });
                    }
                },
                c.block_group_raid5, c.block_group_raid6 => {
                    const nr_parity = raid56.parityCount(profile);
                    var cnt = n;
                    if (nr_parity == 2 and cnt - nr_parity > raid56.raid6_max_data) {
                        cnt = raid56.raid6_max_data + nr_parity;
                    }
                    const chosen = order[0..cnt];
                    stripe_size = desired_stripe;
                    for (chosen) |idx| {
                        const rem = ((self.dev_totals[idx] - self.slots[idx].cursor) / one_mib) * one_mib;
                        if (rem < one_mib) return MkfsError.NoSpace;
                        stripe_size = @min(stripe_size, rem);
                    }
                    sub_stripes = 1;
                    logical_len = stripe_size * (cnt - nr_parity);
                    for (chosen) |idx| {
                        const off = self.slots[idx].cursor;
                        self.slots[idx].cursor += stripe_size;
                        try stripes.append(self.arena, .{
                            .devid = self.slots[idx].dev_item.devid,
                            .offset = off,
                            .dev_uuid = self.slots[idx].dev_item.uuid,
                        });
                    }
                },
                else => return MkfsError.InvalidProfile,
            }

            const owned_stripes = try stripes.toOwnedSlice(self.arena);
            const ch: ondisk.ChunkItem = .{
                .logical = self.next_logical.*,
                .length = logical_len,
                .owner = c.extent_tree_objectid,
                .stripe_len = 65536,
                .chunk_type = kind | profile,
                .io_align = 65536,
                .io_width = 65536,
                .sector_size = self.sector_size,
                .num_stripes = @intCast(owned_stripes.len),
                .sub_stripes = sub_stripes,
                .stripes = owned_stripes,
            };
            self.next_logical.* = alloc_mod.alignUp(self.next_logical.* + logical_len, one_mib);
            try self.cm.addClone(ch);
            try self.all_chunks.append(self.arena, ch);

            for (owned_stripes) |s| {
                self.slots[@intCast(s.devid - 1)].dev_item.bytes_used += stripe_size;
                try self.all_dev_extents.append(self.arena, .{
                    .devid = s.devid,
                    .offset = s.offset,
                    .de = .{
                        .chunk_tree = c.chunk_tree_objectid,
                        .chunk_objectid = c.first_chunk_tree_objectid,
                        .chunk_offset = ch.logical,
                        .length = stripe_size,
                        .chunk_tree_uuid = self.chunk_tree_uuid,
                    },
                });
            }
            return ch;
        }
    };

    var chunk_alloc: ChunkAlloc = .{
        .arena = arena,
        .slots = slots,
        .dev_totals = dev_totals,
        .cm = &cm,
        .all_chunks = &all_chunks,
        .all_dev_extents = &all_dev_extents,
        .next_logical = &next_logical,
        .sector_size = opts.sector_size,
        .chunk_tree_uuid = chunk_tree_uuid,
        .zoned_mode = zoned_mode,
        .zone_size = zone_size,
    };

    var min_cap = dev_totals[0];
    for (dev_totals[1..]) |sz| min_cap = @min(min_cap, sz);
    const sys_desired: u64 = if (min_cap >= 128 * one_mib) 8 * one_mib else 4 * one_mib;
    const meta_desired = clampMiB(min_cap / 8, 4 * one_mib, 32 * one_mib);
    const data_desired = clampMiB(min_cap / 4, 8 * one_mib, 64 * one_mib);

    const sys_chunk = try chunk_alloc.allocInitial(c.block_group_system, sys_prof, sys_desired);
    var meta_chunk: ondisk.ChunkItem = undefined;
    var data_chunk: ondisk.ChunkItem = undefined;
    if (opts.mixed_bg) {
        const mixed_desired = clampMiB(min_cap / 3, 8 * one_mib, 32 * one_mib);
        meta_chunk = try chunk_alloc.allocInitial(c.block_group_data | c.block_group_metadata, data_prof, mixed_desired);
        data_chunk = meta_chunk;
    } else {
        meta_chunk = try chunk_alloc.allocInitial(c.block_group_metadata, meta_prof, meta_desired);
        data_chunk = try chunk_alloc.allocInitial(c.block_group_data, data_prof, data_desired);
    }

    // Track allocated tree blocks per block group for EXTENT_TREE, BLOCK_GROUP_ITEM, and FREE_SPACE_TREE.
    const init_gen: u64 = 6;
    const node_size: u64 = opts.node_size;
    const now = ondisk.Timespec.nowUtc();

    var bg_alloc: std.AutoHashMapUnmanaged(u64, std.ArrayList(alloc_mod.Interval)) = .empty;
    var bg_cursor: std.AutoHashMapUnmanaged(u64, u64) = .empty;
    for (all_chunks.items) |ch| {
        try bg_alloc.put(arena, ch.logical, .empty);
        try bg_cursor.put(arena, ch.logical, ch.logical);
    }

    const AllocTreeSpec = struct {
        owner: u64,
        bytenr: u64,
        node: *btree.TreeNode,
    };
    var all_tree_nodes: std.ArrayList(*AllocTreeSpec) = .empty;

    const LeafAlloc = struct {
        arena: std.mem.Allocator,
        cm: *const chunk.ChunkMap,
        bg_alloc: *std.AutoHashMapUnmanaged(u64, std.ArrayList(alloc_mod.Interval)),
        bg_cursor: *std.AutoHashMapUnmanaged(u64, u64),
        all_nodes: *std.ArrayList(*AllocTreeSpec),
        fsid: [16]u8,
        chunk_tree_uuid: [16]u8,
        node_size: u64,

        fn overlapsAnySb(self: *const @This(), logical: u64, length: u64) bool {
            {
                const mut_cm: *chunk.ChunkMap = @constCast(self.cm);
                mut_cm.lock.lockShared();
                defer mut_cm.lock.unlockShared();
                if (self.cm.findChunk(logical, length)) |ch| {
                    if (raid56.isRaid56Profile(ch.chunk_type)) {
                        return raid56.fullStripeOverlapsSuperblock(ch, logical, length);
                    }
                } else |_| {}
            }
            var pos: u64 = 0;
            while (pos < length) {
                const seg = self.cm.mapSegment(logical + pos, length - pos) catch return true;
                if (seg.length == 0) return true;
                for (seg.slice()) |copy| {
                    const p_start = copy.offset;
                    const p_end = copy.offset + seg.length;
                    for (c.superblock_offsets) |sb_off| {
                        if (p_start < sb_off + c.superblock_size and p_end > sb_off) return true;
                    }
                }
                pos += seg.length;
            }
            return false;
        }

        fn allocLeaf(self: *@This(), ch: ondisk.ChunkItem, owner: u64) !*AllocTreeSpec {
            var cur = alloc_mod.alignUp(self.bg_cursor.get(ch.logical).?, self.node_size);
            while (self.overlapsAnySb(cur, self.node_size)) {
                cur = alloc_mod.alignUp(cur + c.superblock_size, self.node_size);
            }
            try self.bg_cursor.put(self.arena, ch.logical, cur + self.node_size);
            const list_ptr = self.bg_alloc.getPtr(ch.logical).?;
            try alloc_mod.insertInterval(self.arena, list_ptr, .{ .start = cur, .end = cur + self.node_size });

            const node = try self.arena.create(btree.TreeNode);
            node.* = .{
                .header = .{
                    .fsid = self.fsid,
                    .bytenr = cur,
                    .flags = c.header_flag_written | c.header_backref_rev1,
                    .chunk_tree_uuid = self.chunk_tree_uuid,
                    .generation = init_gen,
                    .owner = owner,
                    .level = 0,
                },
            };
            const sp = try self.arena.create(AllocTreeSpec);
            sp.* = .{ .owner = owner, .bytenr = cur, .node = node };
            try self.all_nodes.append(self.arena, sp);
            return sp;
        }
    };

    var leaf_alloc: LeafAlloc = .{
        .arena = arena,
        .cm = &cm,
        .bg_alloc = &bg_alloc,
        .bg_cursor = &bg_cursor,
        .all_nodes = &all_tree_nodes,
        .fsid = fsid,
        .chunk_tree_uuid = chunk_tree_uuid,
        .node_size = node_size,
    };

    // Allocate all initial tree root leaves.
    const chunk_spec = try leaf_alloc.allocLeaf(sys_chunk, c.chunk_tree_objectid);
    const root_spec = try leaf_alloc.allocLeaf(meta_chunk, c.root_tree_objectid);
    const extent_spec = try leaf_alloc.allocLeaf(meta_chunk, c.extent_tree_objectid);
    const dev_spec = try leaf_alloc.allocLeaf(meta_chunk, c.dev_tree_objectid);
    const fs_spec = try leaf_alloc.allocLeaf(meta_chunk, c.fs_tree_objectid);
    const csum_spec = try leaf_alloc.allocLeaf(meta_chunk, c.csum_tree_objectid);
    const uuid_spec = try leaf_alloc.allocLeaf(meta_chunk, c.uuid_tree_objectid);
    const data_reloc_spec = try leaf_alloc.allocLeaf(meta_chunk, c.data_reloc_tree_objectid);

    const fst_spec: ?*AllocTreeSpec = if (opts.free_space_tree) try leaf_alloc.allocLeaf(meta_chunk, c.free_space_tree_objectid) else null;
    const bgt_spec: ?*AllocTreeSpec = if (opts.block_group_tree) try leaf_alloc.allocLeaf(meta_chunk, c.block_group_tree_objectid) else null;
    const quota_spec: ?*AllocTreeSpec = if (opts.simple_quota) try leaf_alloc.allocLeaf(meta_chunk, c.quota_tree_objectid) else null;
    const rst_spec: ?*AllocTreeSpec = if (opts.raid_stripe_tree) try leaf_alloc.allocLeaf(meta_chunk, c.raid_stripe_tree_objectid) else null;

    // 1. CHUNK_TREE (DEV_ITEMs + CHUNK_ITEMs).
    for (slots) |slot| {
        const di_buf = try arena.alloc(u8, c.dev_item_size);
        slot.dev_item.write(di_buf);
        try chunk_spec.node.items.append(arena, .{
            .key = .{ .objectid = c.dev_items_objectid, .key_type = c.dev_item_key, .offset = slot.dev_item.devid },
            .data = di_buf,
        });
    }
    for (all_chunks.items) |ch| {
        const cb = try extent_ondisk.marshalChunkItem(arena, ch);
        try chunk_spec.node.items.append(arena, .{
            .key = .{ .objectid = c.first_chunk_tree_objectid, .key_type = c.chunk_item_key, .offset = ch.logical },
            .data = cb,
        });
    }

    // 2. DEV_TREE (DEV_EXTENTs).
    for (all_dev_extents.items) |rec| {
        const deb = try arena.dupe(u8, &rec.de.toBytes());
        try dev_spec.node.items.append(arena, .{
            .key = .{ .objectid = rec.devid, .key_type = c.dev_extent_key, .offset = rec.offset },
            .data = deb,
        });
    }

    // 3. FS_TREE (root dir inode 256 + ".." INODE_REF).
    const fs_root_inode: ondisk.InodeItem = .{
        .generation = init_gen,
        .transid = 0,
        .size = 0,
        .nbytes = node_size,
        .nlink = 1,
        .mode = c.mode_dir | 0o755,
        .atime = now,
        .ctime = now,
        .mtime = now,
        .otime = now,
    };
    try fs_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.first_free_objectid, .key_type = c.inode_item_key, .offset = 0 },
        .data = try arena.dupe(u8, &fs_root_inode.toBytes()),
    });
    try fs_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.first_free_objectid, .key_type = c.inode_ref_key, .offset = c.first_free_objectid },
        .data = try ondisk.InodeRef.marshalAll(arena, &.{.{ .index = 0, .name = ".." }}),
    });

    // 4. DATA_RELOC_TREE (empty root dir 256).
    const reloc_inode: ondisk.InodeItem = .{
        .generation = init_gen,
        .nlink = 1,
        .mode = c.mode_dir | 0o755,
        .atime = now,
        .ctime = now,
        .mtime = now,
    };
    try data_reloc_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.first_free_objectid, .key_type = c.inode_item_key, .offset = 0 },
        .data = try arena.dupe(u8, &reloc_inode.toBytes()),
    });
    try data_reloc_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.first_free_objectid, .key_type = c.inode_ref_key, .offset = c.first_free_objectid },
        .data = try ondisk.InodeRef.marshalAll(arena, &.{.{ .index = 0, .name = ".." }}),
    });

    // 5. UUID_TREE (FS_TREE subvol UUID -> 5).
    const sv5_val = try arena.alloc(u8, 8);
    std.mem.writeInt(u64, sv5_val[0..8], c.fs_tree_objectid, .little);
    try uuid_spec.node.items.append(arena, .{
        .key = subvol.uuidToKey(fs_subvol_uuid),
        .data = sv5_val,
    });

    // 6. QUOTA_TREE (if SimpleQuota).
    if (quota_spec) |qs| {
        const st: quota.QgroupStatus = .{
            .version = 1,
            .generation = init_gen,
            .flags = c.qgroup_status_flag_on | c.qgroup_status_flag_simple_mode,
            .rescan = 0,
            .enable_gen = init_gen,
        };
        const info5: quota.QgroupInfo = .{
            .generation = init_gen,
            .referenced = node_size,
            .referenced_compressed = node_size,
            .exclusive = node_size,
            .exclusive_compressed = node_size,
        };
        const lim5: quota.QgroupLimit = .{};
        try qs.node.items.append(arena, .{
            .key = .{ .objectid = 0, .key_type = c.qgroup_status_key, .offset = 0 },
            .data = try arena.dupe(u8, &st.toBytes()),
        });
        try qs.node.items.append(arena, .{
            .key = .{ .objectid = 0, .key_type = c.qgroup_info_key, .offset = c.fs_tree_objectid },
            .data = try arena.dupe(u8, &info5.toBytes()),
        });
        try qs.node.items.append(arena, .{
            .key = .{ .objectid = 0, .key_type = c.qgroup_limit_key, .offset = c.fs_tree_objectid },
            .data = try arena.dupe(u8, &lim5.toBytes()),
        });
    }

    // 7. FREE_SPACE_TREE (if FreeSpaceTree).
    if (fst_spec) |fst| {
        for (all_chunks.items) |ch| {
            const bg_state: alloc_mod.BgState = .{
                .item = .{ .start = ch.logical, .length = ch.length },
                .allocated = bg_alloc.get(ch.logical).?,
            };
            const free_ivs = try alloc_mod.freeSpaceIntervals(arena, &bg_state);
            const fsi: extent_ondisk.FreeSpaceInfo = .{
                .extent_count = @intCast(free_ivs.len),
                .flags = 0,
            };
            try fst.node.items.append(arena, .{
                .key = .{ .objectid = ch.logical, .key_type = c.free_space_info_key, .offset = ch.length },
                .data = try arena.dupe(u8, &fsi.toBytes()),
            });
            for (free_ivs) |iv| {
                try fst.node.items.append(arena, .{
                    .key = .{ .objectid = iv.start, .key_type = c.free_space_extent_key, .offset = iv.end - iv.start },
                    .data = &.{},
                });
            }
        }
    }

    // 8. ROOT_TREE.
    const makeSysRootItem = struct {
        fn call(bytenr: u64, root_dirid: u64, uuid: [16]u8, with_times: bool, ns: u64, ts: ondisk.Timespec) ondisk.RootItem {
            var ri: ondisk.RootItem = .{
                .inode = .{
                    .generation = 1,
                    .size = 3,
                    .nbytes = ns,
                    .nlink = 1,
                    .mode = c.mode_dir | 0o755,
                },
                .generation = init_gen,
                .root_dirid = root_dirid,
                .bytenr = bytenr,
                .bytes_used = ns,
                .refs = 1,
                .level = 0,
                .is_v2 = true,
                .generation_v2 = init_gen,
                .uuid = uuid,
            };
            if (with_times) {
                ri.ctime = ts;
                ri.otime = ts;
            }
            return ri;
        }
    }.call;

    const zero_uuid: [16]u8 = @splat(0);
    const root_dir_inode: ondisk.InodeItem = .{
        .generation = init_gen,
        .size = 0,
        .nbytes = node_size,
        .nlink = 1,
        .mode = c.mode_dir | 0o755,
        .atime = now,
        .ctime = now,
        .mtime = now,
        .otime = now,
    };
    const default_di: ondisk.DirItem = .{
        .location = .{ .objectid = c.fs_tree_objectid, .key_type = c.root_item_key, .offset = std.math.maxInt(u64) },
        .transid = 0,
        .file_type = c.ft_dir,
        .name = "default",
    };

    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.extent_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
        .data = try makeSysRootItem(extent_spec.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.dev_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
        .data = try makeSysRootItem(dev_spec.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.fs_tree_objectid, .key_type = c.inode_ref_key, .offset = c.root_tree_dir_objectid },
        .data = try ondisk.InodeRef.marshalAll(arena, &.{.{ .index = 0, .name = "default" }}),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.fs_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
        .data = try makeSysRootItem(fs_spec.bytenr, c.first_free_objectid, fs_subvol_uuid, true, node_size, now).marshal(arena),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.root_tree_dir_objectid, .key_type = c.inode_item_key, .offset = 0 },
        .data = try arena.dupe(u8, &root_dir_inode.toBytes()),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.root_tree_dir_objectid, .key_type = c.inode_ref_key, .offset = c.root_tree_dir_objectid },
        .data = try ondisk.InodeRef.marshalAll(arena, &.{.{ .index = 0, .name = ".." }}),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.root_tree_dir_objectid, .key_type = c.dir_item_key, .offset = csum.nameHash("default") },
        .data = try ondisk.DirItem.marshalAll(arena, &.{default_di}),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.csum_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
        .data = try makeSysRootItem(csum_spec.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.uuid_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
        .data = try makeSysRootItem(uuid_spec.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
    });
    try root_spec.node.items.append(arena, .{
        .key = .{ .objectid = c.data_reloc_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
        .data = try makeSysRootItem(data_reloc_spec.bytenr, c.first_free_objectid, zero_uuid, false, node_size, now).marshal(arena),
    });
    if (quota_spec) |qs| {
        try root_spec.node.items.append(arena, .{
            .key = .{ .objectid = c.quota_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
            .data = try makeSysRootItem(qs.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
        });
    }
    if (fst_spec) |fst| {
        try root_spec.node.items.append(arena, .{
            .key = .{ .objectid = c.free_space_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
            .data = try makeSysRootItem(fst.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
        });
    }
    if (bgt_spec) |bgt| {
        try root_spec.node.items.append(arena, .{
            .key = .{ .objectid = c.block_group_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
            .data = try makeSysRootItem(bgt.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
        });
    }
    if (rst_spec) |rst| {
        try root_spec.node.items.append(arena, .{
            .key = .{ .objectid = c.raid_stripe_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
            .data = try makeSysRootItem(rst.bytenr, 0, zero_uuid, false, node_size, now).marshal(arena),
        });
    }

    // Sort all non-EXTENT trees first so non-skinny firstKey is exact.
    for (all_tree_nodes.items) |sp| {
        if (sp.owner == c.extent_tree_objectid) continue;
        sortLeafItems(sp.node.items.items);
    }

    // 9. BLOCK_GROUP_ITEMs (into BLOCK_GROUP_TREE or EXTENT_TREE).
    const bg_target = bgt_spec orelse extent_spec;
    for (all_chunks.items) |ch| {
        var used: u64 = 0;
        for (bg_alloc.get(ch.logical).?.items) |iv| used += iv.end - iv.start;
        const bgi: ondisk.BlockGroupItem = .{
            .start = ch.logical,
            .length = ch.length,
            .used = used,
            .chunk_objectid = c.first_chunk_tree_objectid,
            .flags = ch.chunk_type,
        };
        try bg_target.node.items.append(arena, .{
            .key = .{ .objectid = ch.logical, .key_type = c.block_group_item_key, .offset = ch.length },
            .data = try arena.dupe(u8, &bgi.toBytes()),
        });
    }
    if (bgt_spec) |bgt| sortLeafItems(bgt.node.items.items);

    // 10. EXTENT_TREE metadata items for EVERY tree block (including EXTENT_TREE itself).
    for (all_tree_nodes.items) |sp| {
        var ei: extent_ondisk.ExtentItem = .{
            .bytenr = sp.bytenr,
            .length = node_size,
            .is_skinny = opts.skinny_metadata,
            .refs = 1,
            .generation = init_gen,
            .flags = c.extent_flag_tree_block,
            .has_tree_block_info = !opts.skinny_metadata,
            .first_key = sp.node.firstKey(),
            .tree_level = 0,
        };
        try ei.inline_refs.append(arena, .{ .ref_type = c.tree_block_ref_key, .offset = sp.owner });
        const m = try ei.marshal(arena);
        try extent_spec.node.items.append(arena, .{ .key = m.key, .data = m.data });
    }
    sortLeafItems(extent_spec.node.items.items);

    // For non-skinny metadata, fix EXTENT_TREE's own firstKey after sorting.
    if (!opts.skinny_metadata) {
        const ext_fk = extent_spec.node.firstKey();
        for (extent_spec.node.items.items) |*item| {
            if (item.key.objectid == extent_spec.bytenr and item.key.key_type == c.extent_item_key) {
                var ei = try extent_ondisk.ExtentItem.parse(arena, item.key, item.data, node_size);
                ei.first_key = ext_fk;
                const m = try ei.marshal(arena);
                item.data = m.data;
                break;
            }
        }
    }

    // 11. Serialize and write every initial tree block to all physical replicas, then barrier sync.
    if (zoned_mode) {
        for (devs) |d| {
            const zi = d.zonedInfo().?;
            const all_z = try d.reportZones(arena, 0, zi.num_zones);
            for (all_z) |z| {
                if (z.zone_type.isSequential()) {
                    if (z.condition != .empty and z.condition != .read_only and z.condition != .offline) {
                        try d.resetZone(z.start);
                    }
                } else if (z.start == 0) {
                    _ = d.writeAt(&zero_sb, 0) catch {};
                    if (c.superblock_offset_0 + c.superblock_size <= z.capacity) {
                        _ = d.writeAt(&zero_sb, c.superblock_offset_0) catch {};
                    }
                }
            }
        }
        std.mem.sort(*AllocTreeSpec, all_tree_nodes.items, {}, struct {
            fn lt(_: void, a: *AllocTreeSpec, b: *AllocTreeSpec) bool {
                return a.bytenr < b.bytenr;
            }
        }.lt);
        for (all_tree_nodes.items) |sp| {
            const blk = try btree.marshalToBlockNode(allocator, sp.node, @intCast(opts.node_size), opts.csum_type);
            defer blk.release();
            var off: usize = 0;
            const raw = blk.rawBuf();
            while (off < raw.len) {
                const seg = try cm.mapSegment(sp.bytenr + off, raw.len - off);
                const slen: usize = @intCast(seg.length);
                const slice = raw[off .. off + slen];
                for (seg.slice()) |copy| {
                    const dev = pool.get(copy.devid) orelse return MkfsError.IoFailed;
                    try zoned_ops.writePhysical(arena, dev, copy.devid, copy.offset, slice, null, null);
                }
                off += slen;
            }
        }
    } else {
        // RAID5/6 tree blocks are written in Full-Stripe zero-initialized batches so stale disk garbage
        // in unused portions of initial 64 KiB stripes never breaks P/Q parity.
        var r56_blks: std.ArrayList(*btree.BlockNode) = .empty;
        defer {
            for (r56_blks.items) |b| b.release();
            r56_blks.deinit(allocator);
        }
        var r56_items: std.ArrayList(raid56.WriteItem) = .empty;
        defer r56_items.deinit(allocator);

        for (all_tree_nodes.items) |sp| {
            const blk = try btree.marshalToBlockNode(allocator, sp.node, @intCast(opts.node_size), opts.csum_type);
            const is_r56 = blk_r56: {
                cm.lock.lockShared();
                defer cm.lock.unlockShared();
                const ch = try cm.findChunk(sp.bytenr, blk.rawBuf().len);
                break :blk_r56 raid56.isRaid56Profile(ch.chunk_type);
            };
            if (is_r56) {
                errdefer blk.release();
                try r56_blks.append(allocator, blk);
                try r56_items.append(allocator, .{ .logical = sp.bytenr, .data = blk.rawBuf() });
            } else {
                defer blk.release();
                try cm.writeLogical(pool, sp.bytenr, blk.rawBuf());
            }
        }
        if (r56_items.items.len > 0) {
            try raid56.writeBatch(allocator, pool, &cm, r56_items.items, .{ .full_zero_init = true });
        }
    }
    for (devs) |d| try d.sync();

    // 12. Build and write Superblocks on every member device (each with its own DevItem), then sync.
    const bytes_used: u64 = @as(u64, all_tree_nodes.items.len) * node_size;
    var incompat: u64 = c.incompat_mixed_backref | c.incompat_extended_iref;
    var compat_ro: u64 = 0;
    if (opts.skinny_metadata) incompat |= c.incompat_skinny_metadata;
    if (opts.no_holes) incompat |= c.incompat_no_holes;
    if (opts.mixed_bg) incompat |= c.incompat_mixed_groups;
    if (opts.simple_quota) incompat |= c.incompat_simple_quota;
    if (opts.raid_stripe_tree) incompat |= c.incompat_raid_stripe_tree;
    if (zoned_mode) incompat |= c.incompat_zoned;
    if (data_prof == c.block_group_raid1c3 or data_prof == c.block_group_raid1c4 or
        meta_prof == c.block_group_raid1c3 or meta_prof == c.block_group_raid1c4 or
        sys_prof == c.block_group_raid1c3 or sys_prof == c.block_group_raid1c4)
    {
        incompat |= c.incompat_raid1c34;
    }
    if (raid56.isRaid56Profile(data_prof) or raid56.isRaid56Profile(meta_prof) or raid56.isRaid56Profile(sys_prof)) {
        incompat |= c.incompat_raid56;
    }
    if (opts.free_space_tree) compat_ro |= c.compat_ro_free_space_tree | c.compat_ro_free_space_tree_valid;
    if (opts.block_group_tree) compat_ro |= c.compat_ro_block_group_tree;

    const sys_arr = try buildSysChunkArray(arena, all_chunks.items);

    var base_sb: ondisk.Superblock = .{
        .fsid = fsid,
        .flags = c.header_flag_written,
        .magic = c.superblock_magic,
        .generation = init_gen,
        .root = root_spec.bytenr,
        .chunk_root = chunk_spec.bytenr,
        .total_bytes = total_bytes,
        .bytes_used = bytes_used,
        .root_dir_objectid = c.root_tree_dir_objectid,
        .num_devices = @intCast(num_devs),
        .sectorsize = opts.sector_size,
        .nodesize = opts.node_size,
        .unused_leafsize = opts.node_size,
        .stripesize = opts.sector_size,
        .sys_chunk_array_size = sys_arr.len,
        .chunk_root_generation = init_gen,
        .compat_ro_flags = compat_ro,
        .incompat_flags = incompat,
        .csum_type = opts.csum_type,
        .root_level = 0,
        .chunk_root_level = 0,
        .uuid_tree_generation = init_gen,
        .sys_chunk_array = sys_arr.buf,
    };
    @memcpy(base_sb.label[0..opts.label.len], opts.label);
    base_sb.super_roots[0] = .{
        .tree_root = root_spec.bytenr,
        .tree_root_gen = init_gen,
        .chunk_root = chunk_spec.bytenr,
        .chunk_root_gen = init_gen,
        .extent_root = extent_spec.bytenr,
        .extent_root_gen = init_gen,
        .fs_root = fs_spec.bytenr,
        .fs_root_gen = init_gen,
        .dev_root = dev_spec.bytenr,
        .dev_root_gen = init_gen,
        .csum_root = csum_spec.bytenr,
        .csum_root_gen = init_gen,
        .total_bytes = total_bytes,
        .bytes_used = bytes_used,
        .num_devices = @intCast(num_devs),
    };

    var raw_sb: [c.superblock_size]u8 = undefined;
    for (slots) |slot| {
        var dev_sb = base_sb;
        dev_sb.dev_item = slot.dev_item;
        if (zoned_mode) {
            try zoned_ops.writeSuperblock(arena, slot.dev, dev_sb, null, null);
            continue;
        }
        for (c.superblock_offsets) |sb_off| {
            if (sb_off + c.superblock_size > slot.dev.size()) continue;
            try dev_sb.marshal(sb_off, &raw_sb);
            _ = try slot.dev.writeAt(&raw_sb, sb_off);
        }
    }
    for (devs) |d| try d.sync();

    var report: MkfsReport = .{
        .fsid = fsid,
        .label_len = opts.label.len,
        .num_devices = num_devs,
        .total_bytes = total_bytes,
        .bytes_used = bytes_used,
        .sector_size = opts.sector_size,
        .node_size = opts.node_size,
        .csum_type = opts.csum_type,
        .compat_ro_flags = compat_ro,
        .incompat_flags = incompat,
        .data_chunk_type = data_chunk.chunk_type,
        .meta_chunk_type = meta_chunk.chunk_type,
        .sys_chunk_type = sys_chunk.chunk_type,
    };
    @memcpy(report.label_buf[0..opts.label.len], opts.label);
    return report;
}
