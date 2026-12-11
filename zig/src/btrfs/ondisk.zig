const std = @import("std");
const builtin = @import("builtin");
const c = @import("constants.zig");
const csum = @import("csum.zig");

pub const ParseError = error{
    TooShort,
    InvalidMagic,
    BytenrMismatch,
    UnsupportedCsumType,
    ChecksumMismatch,
    InvalidSuperblock,
    UnknownExtentType,
    OutOfMemory,
};

/// btrfs_disk_key (17 bytes).
pub const DiskKey = struct {
    objectid: u64 = 0,
    key_type: u8 = 0,
    offset: u64 = 0,

    pub fn order(self: DiskKey, other: DiskKey) std.math.Order {
        if (self.objectid != other.objectid) return std.math.order(self.objectid, other.objectid);
        if (self.key_type != other.key_type) return std.math.order(self.key_type, other.key_type);
        return std.math.order(self.offset, other.offset);
    }

    pub fn eql(self: DiskKey, other: DiskKey) bool {
        return self.objectid == other.objectid and self.key_type == other.key_type and self.offset == other.offset;
    }

    pub fn parse(b: []const u8) DiskKey {
        return .{
            .objectid = std.mem.readInt(u64, b[0..8], .little),
            .key_type = b[8],
            .offset = std.mem.readInt(u64, b[9..17], .little),
        };
    }

    pub fn write(self: DiskKey, b: []u8) void {
        std.mem.writeInt(u64, b[0..8], self.objectid, .little);
        b[8] = self.key_type;
        std.mem.writeInt(u64, b[9..17], self.offset, .little);
    }
};

/// btrfs_timespec (12 bytes).
pub const Timespec = struct {
    sec: i64 = 0,
    nsec: u32 = 0,

    pub fn parse(b: []const u8) Timespec {
        return .{
            .sec = @bitCast(std.mem.readInt(u64, b[0..8], .little)),
            .nsec = std.mem.readInt(u32, b[8..12], .little),
        };
    }

    pub fn write(self: Timespec, b: []u8) void {
        std.mem.writeInt(u64, b[0..8], @bitCast(self.sec), .little);
        std.mem.writeInt(u32, b[8..12], self.nsec, .little);
    }

    pub fn isZero(self: Timespec) bool {
        return self.sec == 0 and self.nsec == 0;
    }

    pub fn eql(self: Timespec, other: Timespec) bool {
        return self.sec == other.sec and self.nsec == other.nsec;
    }

    /// Returns current UTC timestamp (Win32 GetSystemTimeAsFileTime on Windows, clock_gettime on Linux).
    pub fn nowUtc() Timespec {
        if (comptime builtin.os.tag == .windows) {
            const FILETIME = extern struct {
                low: u32,
                high: u32,
            };
            const K32 = struct {
                extern "kernel32" fn GetSystemTimeAsFileTime(ft: *FILETIME) callconv(.winapi) void;
            };
            var ft: FILETIME = undefined;
            K32.GetSystemTimeAsFileTime(&ft);
            const ticks: u64 = (@as(u64, ft.high) << 32) | @as(u64, ft.low);
            const epoch_diff: u64 = 116444736000000000;
            if (ticks <= epoch_diff) return .{ .sec = 0, .nsec = 0 };
            const unix_ticks = ticks - epoch_diff;
            return .{
                .sec = @intCast(unix_ticks / 10_000_000),
                .nsec = @intCast((unix_ticks % 10_000_000) * 100),
            };
        } else if (comptime builtin.os.tag == .linux) {
            var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
            _ = std.os.linux.clock_gettime(.REALTIME, &ts);
            return .{
                .sec = @intCast(ts.sec),
                .nsec = @intCast(@max(@as(i64, 0), @as(i64, ts.nsec))),
            };
        } else {
            return .{ .sec = 0, .nsec = 0 };
        }
    }
};

var g_ondisk_uuid_seq: std.atomic.Value(u64) = .init(1);

/// Cross-platform monotonic clock in milliseconds (GetTickCount64 on Windows, CLOCK_MONOTONIC on Linux).
pub fn monotonicMillis() u64 {
    if (comptime builtin.os.tag == .windows) {
        const K32 = struct {
            extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
        };
        return K32.GetTickCount64();
    } else if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        const s: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
        const ns: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
        return s * 1000 + ns / 1_000_000;
    } else {
        return 0;
    }
}

/// Cross-platform RFC 4122 v4 UUID generator (zero libc dependency, works on Windows & Linux).
pub fn randomUuidV4(extra_salt: []const u8) [16]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("btrfs-win-zig-uuid-v4");
    h.update(extra_salt);
    const seq = g_ondisk_uuid_seq.fetchAdd(1, .monotonic);
    h.update(std.mem.asBytes(&seq));
    const tick = monotonicMillis();
    h.update(std.mem.asBytes(&tick));
    const stack_salt: usize = @intFromPtr(&seq);
    h.update(std.mem.asBytes(&stack_salt));

    if (comptime builtin.os.tag == .windows) {
        const K32 = struct {
            extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) i32;
            extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
        };
        var qpc: i64 = 0;
        _ = K32.QueryPerformanceCounter(&qpc);
        const pid = K32.GetCurrentProcessId();
        h.update(std.mem.asBytes(&qpc));
        h.update(std.mem.asBytes(&pid));
    } else if (comptime builtin.os.tag == .linux) {
        var rnd: [16]u8 = @splat(0);
        _ = std.os.linux.getrandom(&rnd, rnd.len, 0);
        h.update(&rnd);
    }

    var digest: [32]u8 = undefined;
    h.final(&digest);
    var out: [16]u8 = undefined;
    @memcpy(&out, digest[0..16]);
    out[6] = (out[6] & 0x0f) | 0x40;
    out[8] = (out[8] & 0x3f) | 0x80;
    return out;
}

/// btrfs_dev_item (98 bytes).
pub const DevItem = struct {
    devid: u64 = 0,
    total_bytes: u64 = 0,
    bytes_used: u64 = 0,
    io_align: u32 = 0,
    io_width: u32 = 0,
    sector_size: u32 = 0,
    dev_type: u64 = 0,
    generation: u64 = 0,
    start_offset: u64 = 0,
    dev_group: u32 = 0,
    seek_speed: u8 = 0,
    bandwidth: u8 = 0,
    uuid: [16]u8 = @splat(0),
    fsid: [16]u8 = @splat(0),

    pub fn parse(b: []const u8) ParseError!DevItem {
        if (b.len < c.dev_item_size) return ParseError.TooShort;
        var d: DevItem = .{
            .devid = std.mem.readInt(u64, b[0x00..0x08], .little),
            .total_bytes = std.mem.readInt(u64, b[0x08..0x10], .little),
            .bytes_used = std.mem.readInt(u64, b[0x10..0x18], .little),
            .io_align = std.mem.readInt(u32, b[0x18..0x1c], .little),
            .io_width = std.mem.readInt(u32, b[0x1c..0x20], .little),
            .sector_size = std.mem.readInt(u32, b[0x20..0x24], .little),
            .dev_type = std.mem.readInt(u64, b[0x24..0x2c], .little),
            .generation = std.mem.readInt(u64, b[0x2c..0x34], .little),
            .start_offset = std.mem.readInt(u64, b[0x34..0x3c], .little),
            .dev_group = std.mem.readInt(u32, b[0x3c..0x40], .little),
            .seek_speed = b[0x40],
            .bandwidth = b[0x41],
        };
        @memcpy(&d.uuid, b[0x42..0x52]);
        @memcpy(&d.fsid, b[0x52..0x62]);
        return d;
    }

    pub fn write(self: DevItem, b: []u8) void {
        std.mem.writeInt(u64, b[0x00..0x08], self.devid, .little);
        std.mem.writeInt(u64, b[0x08..0x10], self.total_bytes, .little);
        std.mem.writeInt(u64, b[0x10..0x18], self.bytes_used, .little);
        std.mem.writeInt(u32, b[0x18..0x1c], self.io_align, .little);
        std.mem.writeInt(u32, b[0x1c..0x20], self.io_width, .little);
        std.mem.writeInt(u32, b[0x20..0x24], self.sector_size, .little);
        std.mem.writeInt(u64, b[0x24..0x2c], self.dev_type, .little);
        std.mem.writeInt(u64, b[0x2c..0x34], self.generation, .little);
        std.mem.writeInt(u64, b[0x34..0x3c], self.start_offset, .little);
        std.mem.writeInt(u32, b[0x3c..0x40], self.dev_group, .little);
        b[0x40] = self.seek_speed;
        b[0x41] = self.bandwidth;
        @memcpy(b[0x42..0x52], &self.uuid);
        @memcpy(b[0x52..0x62], &self.fsid);
    }
};

/// btrfs_root_backup (168 bytes).
pub const RootBackup = struct {
    tree_root: u64 = 0,
    tree_root_gen: u64 = 0,
    chunk_root: u64 = 0,
    chunk_root_gen: u64 = 0,
    extent_root: u64 = 0,
    extent_root_gen: u64 = 0,
    fs_root: u64 = 0,
    fs_root_gen: u64 = 0,
    dev_root: u64 = 0,
    dev_root_gen: u64 = 0,
    csum_root: u64 = 0,
    csum_root_gen: u64 = 0,
    total_bytes: u64 = 0,
    bytes_used: u64 = 0,
    num_devices: u64 = 0,
    unused_64: [4]u64 = @splat(0),
    tree_root_level: u8 = 0,
    chunk_root_level: u8 = 0,
    extent_root_level: u8 = 0,
    fs_root_level: u8 = 0,
    dev_root_level: u8 = 0,
    csum_root_level: u8 = 0,
    unused_8: [10]u8 = @splat(0),

    pub fn parse(b: []const u8) RootBackup {
        var r: RootBackup = .{
            .tree_root = std.mem.readInt(u64, b[0x00..0x08], .little),
            .tree_root_gen = std.mem.readInt(u64, b[0x08..0x10], .little),
            .chunk_root = std.mem.readInt(u64, b[0x10..0x18], .little),
            .chunk_root_gen = std.mem.readInt(u64, b[0x18..0x20], .little),
            .extent_root = std.mem.readInt(u64, b[0x20..0x28], .little),
            .extent_root_gen = std.mem.readInt(u64, b[0x28..0x30], .little),
            .fs_root = std.mem.readInt(u64, b[0x30..0x38], .little),
            .fs_root_gen = std.mem.readInt(u64, b[0x38..0x40], .little),
            .dev_root = std.mem.readInt(u64, b[0x40..0x48], .little),
            .dev_root_gen = std.mem.readInt(u64, b[0x48..0x50], .little),
            .csum_root = std.mem.readInt(u64, b[0x50..0x58], .little),
            .csum_root_gen = std.mem.readInt(u64, b[0x58..0x60], .little),
            .total_bytes = std.mem.readInt(u64, b[0x60..0x68], .little),
            .bytes_used = std.mem.readInt(u64, b[0x68..0x70], .little),
            .num_devices = std.mem.readInt(u64, b[0x70..0x78], .little),
            .tree_root_level = b[0x98],
            .chunk_root_level = b[0x99],
            .extent_root_level = b[0x9a],
            .fs_root_level = b[0x9b],
            .dev_root_level = b[0x9c],
            .csum_root_level = b[0x9d],
        };
        for (0..4) |i| {
            r.unused_64[i] = std.mem.readInt(u64, b[0x78 + i * 8 ..][0..8], .little);
        }
        @memcpy(&r.unused_8, b[0x9e..0xa8]);
        return r;
    }

    pub fn write(self: RootBackup, b: []u8) void {
        std.mem.writeInt(u64, b[0x00..0x08], self.tree_root, .little);
        std.mem.writeInt(u64, b[0x08..0x10], self.tree_root_gen, .little);
        std.mem.writeInt(u64, b[0x10..0x18], self.chunk_root, .little);
        std.mem.writeInt(u64, b[0x18..0x20], self.chunk_root_gen, .little);
        std.mem.writeInt(u64, b[0x20..0x28], self.extent_root, .little);
        std.mem.writeInt(u64, b[0x28..0x30], self.extent_root_gen, .little);
        std.mem.writeInt(u64, b[0x30..0x38], self.fs_root, .little);
        std.mem.writeInt(u64, b[0x38..0x40], self.fs_root_gen, .little);
        std.mem.writeInt(u64, b[0x40..0x48], self.dev_root, .little);
        std.mem.writeInt(u64, b[0x48..0x50], self.dev_root_gen, .little);
        std.mem.writeInt(u64, b[0x50..0x58], self.csum_root, .little);
        std.mem.writeInt(u64, b[0x58..0x60], self.csum_root_gen, .little);
        std.mem.writeInt(u64, b[0x60..0x68], self.total_bytes, .little);
        std.mem.writeInt(u64, b[0x68..0x70], self.bytes_used, .little);
        std.mem.writeInt(u64, b[0x70..0x78], self.num_devices, .little);
        for (0..4) |i| {
            std.mem.writeInt(u64, b[0x78 + i * 8 ..][0..8], self.unused_64[i], .little);
        }
        b[0x98] = self.tree_root_level;
        b[0x99] = self.chunk_root_level;
        b[0x9a] = self.extent_root_level;
        b[0x9b] = self.fs_root_level;
        b[0x9c] = self.dev_root_level;
        b[0x9d] = self.csum_root_level;
        @memcpy(b[0x9e..0xa8], &self.unused_8);
    }
};

/// btrfs_super_block (4096 bytes).
pub const Superblock = struct {
    csum: [32]u8 = @splat(0),
    fsid: [16]u8 = @splat(0),
    bytenr: u64 = 0,
    flags: u64 = 0,
    magic: [8]u8 = @splat(0),
    generation: u64 = 0,
    root: u64 = 0,
    chunk_root: u64 = 0,
    log_root: u64 = 0,
    log_root_transid: u64 = 0,
    total_bytes: u64 = 0,
    bytes_used: u64 = 0,
    root_dir_objectid: u64 = 0,
    num_devices: u64 = 0,
    sectorsize: u32 = 0,
    nodesize: u32 = 0,
    unused_leafsize: u32 = 0,
    stripesize: u32 = 0,
    sys_chunk_array_size: u32 = 0,
    chunk_root_generation: u64 = 0,
    compat_flags: u64 = 0,
    compat_ro_flags: u64 = 0,
    incompat_flags: u64 = 0,
    csum_type: u16 = 0,
    root_level: u8 = 0,
    chunk_root_level: u8 = 0,
    log_root_level: u8 = 0,
    dev_item: DevItem = .{},
    label: [256]u8 = @splat(0),
    cache_generation: u64 = 0,
    uuid_tree_generation: u64 = 0,
    metadata_uuid: [16]u8 = @splat(0),
    reserved: [224]u8 = @splat(0),
    sys_chunk_array: [2048]u8 = @splat(0),
    super_roots: [4]RootBackup = .{ .{}, .{}, .{}, .{} },
    raw_tail: [565]u8 = @splat(0),

    pub fn effectiveMetadataUuid(self: *const Superblock) [16]u8 {
        if ((self.incompat_flags & c.incompat_metadata_uuid) != 0) {
            return self.metadata_uuid;
        }
        return self.fsid;
    }

    pub fn labelSlice(self: *const Superblock) []const u8 {
        if (std.mem.indexOfScalar(u8, &self.label, 0)) |idx| {
            return self.label[0..idx];
        }
        return &self.label;
    }

    pub fn parse(raw: []const u8, expected_bytenr: u64) ParseError!Superblock {
        if (raw.len != c.superblock_size) return ParseError.TooShort;

        var sb: Superblock = .{};
        @memcpy(&sb.csum, raw[0x000..0x020]);
        @memcpy(&sb.fsid, raw[0x020..0x030]);
        sb.bytenr = std.mem.readInt(u64, raw[0x030..0x038], .little);
        sb.flags = std.mem.readInt(u64, raw[0x038..0x040], .little);
        @memcpy(&sb.magic, raw[0x040..0x048]);
        if (!std.mem.eql(u8, &sb.magic, &c.superblock_magic)) return ParseError.InvalidMagic;
        if (sb.bytenr != expected_bytenr) return ParseError.BytenrMismatch;

        sb.csum_type = std.mem.readInt(u16, raw[0x0c4..0x0c6], .little);
        csum.verifyCsum(sb.csum_type, raw[0x020..c.superblock_size], &sb.csum) catch |err| switch (err) {
            error.UnsupportedCsumType => return ParseError.UnsupportedCsumType,
            error.ChecksumMismatch => return ParseError.ChecksumMismatch,
        };

        sb.generation = std.mem.readInt(u64, raw[0x048..0x050], .little);
        sb.root = std.mem.readInt(u64, raw[0x050..0x058], .little);
        sb.chunk_root = std.mem.readInt(u64, raw[0x058..0x060], .little);
        sb.log_root = std.mem.readInt(u64, raw[0x060..0x068], .little);
        sb.log_root_transid = std.mem.readInt(u64, raw[0x068..0x070], .little);
        sb.total_bytes = std.mem.readInt(u64, raw[0x070..0x078], .little);
        sb.bytes_used = std.mem.readInt(u64, raw[0x078..0x080], .little);
        sb.root_dir_objectid = std.mem.readInt(u64, raw[0x080..0x088], .little);
        sb.num_devices = std.mem.readInt(u64, raw[0x088..0x090], .little);
        sb.sectorsize = std.mem.readInt(u32, raw[0x090..0x094], .little);
        sb.nodesize = std.mem.readInt(u32, raw[0x094..0x098], .little);
        sb.unused_leafsize = std.mem.readInt(u32, raw[0x098..0x09c], .little);
        sb.stripesize = std.mem.readInt(u32, raw[0x09c..0x0a0], .little);
        sb.sys_chunk_array_size = std.mem.readInt(u32, raw[0x0a0..0x0a4], .little);
        sb.chunk_root_generation = std.mem.readInt(u64, raw[0x0a4..0x0ac], .little);
        sb.compat_flags = std.mem.readInt(u64, raw[0x0ac..0x0b4], .little);
        sb.compat_ro_flags = std.mem.readInt(u64, raw[0x0b4..0x0bc], .little);
        sb.incompat_flags = std.mem.readInt(u64, raw[0x0bc..0x0c4], .little);
        sb.root_level = raw[0x0c6];
        sb.chunk_root_level = raw[0x0c7];
        sb.log_root_level = raw[0x0c8];
        sb.dev_item = try DevItem.parse(raw[0x0c9..0x12b]);
        @memcpy(&sb.label, raw[0x12b..0x22b]);
        sb.cache_generation = std.mem.readInt(u64, raw[0x22b..0x233], .little);
        sb.uuid_tree_generation = std.mem.readInt(u64, raw[0x233..0x23b], .little);
        @memcpy(&sb.metadata_uuid, raw[0x23b..0x24b]);
        @memcpy(&sb.reserved, raw[0x24b..0x32b]);
        if (sb.sys_chunk_array_size > sb.sys_chunk_array.len) return ParseError.InvalidSuperblock;
        @memcpy(&sb.sys_chunk_array, raw[0x32b..0xb2b]);
        for (0..4) |i| {
            const off = 0xb2b + i * c.root_backup_size;
            sb.super_roots[i] = RootBackup.parse(raw[off .. off + c.root_backup_size]);
        }
        @memcpy(&sb.raw_tail, raw[0xdcb..0x1000]);

        if (sb.sectorsize == 0 or (sb.sectorsize & (sb.sectorsize - 1)) != 0) return ParseError.InvalidSuperblock;
        if (sb.nodesize < c.header_size or (sb.nodesize & (sb.nodesize - 1)) != 0) return ParseError.InvalidSuperblock;
        return sb;
    }

    pub fn marshal(self: *const Superblock, bytenr: u64, out: *[c.superblock_size]u8) csum.CsumError!void {
        @memset(out, 0);
        @memcpy(out[0x020..0x030], &self.fsid);
        std.mem.writeInt(u64, out[0x030..0x038], bytenr, .little);
        std.mem.writeInt(u64, out[0x038..0x040], self.flags, .little);
        @memcpy(out[0x040..0x048], &c.superblock_magic);
        std.mem.writeInt(u64, out[0x048..0x050], self.generation, .little);
        std.mem.writeInt(u64, out[0x050..0x058], self.root, .little);
        std.mem.writeInt(u64, out[0x058..0x060], self.chunk_root, .little);
        std.mem.writeInt(u64, out[0x060..0x068], self.log_root, .little);
        std.mem.writeInt(u64, out[0x068..0x070], self.log_root_transid, .little);
        std.mem.writeInt(u64, out[0x070..0x078], self.total_bytes, .little);
        std.mem.writeInt(u64, out[0x078..0x080], self.bytes_used, .little);
        std.mem.writeInt(u64, out[0x080..0x088], self.root_dir_objectid, .little);
        std.mem.writeInt(u64, out[0x088..0x090], self.num_devices, .little);
        std.mem.writeInt(u32, out[0x090..0x094], self.sectorsize, .little);
        std.mem.writeInt(u32, out[0x094..0x098], self.nodesize, .little);
        std.mem.writeInt(u32, out[0x098..0x09c], self.unused_leafsize, .little);
        std.mem.writeInt(u32, out[0x09c..0x0a0], self.stripesize, .little);
        std.mem.writeInt(u32, out[0x0a0..0x0a4], self.sys_chunk_array_size, .little);
        std.mem.writeInt(u64, out[0x0a4..0x0ac], self.chunk_root_generation, .little);
        std.mem.writeInt(u64, out[0x0ac..0x0b4], self.compat_flags, .little);
        std.mem.writeInt(u64, out[0x0b4..0x0bc], self.compat_ro_flags, .little);
        std.mem.writeInt(u64, out[0x0bc..0x0c4], self.incompat_flags, .little);
        std.mem.writeInt(u16, out[0x0c4..0x0c6], self.csum_type, .little);
        out[0x0c6] = self.root_level;
        out[0x0c7] = self.chunk_root_level;
        out[0x0c8] = self.log_root_level;
        self.dev_item.write(out[0x0c9..0x12b]);
        @memcpy(out[0x12b..0x22b], &self.label);
        std.mem.writeInt(u64, out[0x22b..0x233], self.cache_generation, .little);
        std.mem.writeInt(u64, out[0x233..0x23b], self.uuid_tree_generation, .little);
        @memcpy(out[0x23b..0x24b], &self.metadata_uuid);
        @memcpy(out[0x24b..0x32b], &self.reserved);
        @memcpy(out[0x32b..0xb2b], &self.sys_chunk_array);
        for (0..4) |i| {
            const off = 0xb2b + i * c.root_backup_size;
            self.super_roots[i].write(out[off .. off + c.root_backup_size]);
        }
        @memcpy(out[0xdcb..0x1000], &self.raw_tail);

        const computed = try csum.computeCsum(self.csum_type, out[0x020..c.superblock_size]);
        @memcpy(out[0x000..0x020], &computed.bytes);
    }
};

/// btrfs_header (101 bytes).
pub const Header = struct {
    csum: [32]u8 = @splat(0),
    fsid: [16]u8 = @splat(0),
    bytenr: u64 = 0,
    flags: u64 = 0,
    chunk_tree_uuid: [16]u8 = @splat(0),
    generation: u64 = 0,
    owner: u64 = 0,
    nritems: u32 = 0,
    level: u8 = 0,

    pub fn parse(b: []const u8) ParseError!Header {
        if (b.len < c.header_size) return ParseError.TooShort;
        var h: Header = .{
            .bytenr = std.mem.readInt(u64, b[0x30..0x38], .little),
            .flags = std.mem.readInt(u64, b[0x38..0x40], .little),
            .generation = std.mem.readInt(u64, b[0x50..0x58], .little),
            .owner = std.mem.readInt(u64, b[0x58..0x60], .little),
            .nritems = std.mem.readInt(u32, b[0x60..0x64], .little),
            .level = b[0x64],
        };
        @memcpy(&h.csum, b[0x00..0x20]);
        @memcpy(&h.fsid, b[0x20..0x30]);
        @memcpy(&h.chunk_tree_uuid, b[0x40..0x50]);
        return h;
    }

    pub fn write(self: Header, b: []u8) void {
        @memcpy(b[0x00..0x20], &self.csum);
        @memcpy(b[0x20..0x30], &self.fsid);
        std.mem.writeInt(u64, b[0x30..0x38], self.bytenr, .little);
        std.mem.writeInt(u64, b[0x38..0x40], self.flags, .little);
        @memcpy(b[0x40..0x50], &self.chunk_tree_uuid);
        std.mem.writeInt(u64, b[0x50..0x58], self.generation, .little);
        std.mem.writeInt(u64, b[0x58..0x60], self.owner, .little);
        std.mem.writeInt(u32, b[0x60..0x64], self.nritems, .little);
        b[0x64] = self.level;
    }
};

/// btrfs_item (25 bytes).
pub const ItemHeader = struct {
    key: DiskKey,
    offset: u32,
    size: u32,

    pub fn parse(b: []const u8) ItemHeader {
        return .{
            .key = DiskKey.parse(b[0..17]),
            .offset = std.mem.readInt(u32, b[17..21], .little),
            .size = std.mem.readInt(u32, b[21..25], .little),
        };
    }

    pub fn write(self: ItemHeader, b: []u8) void {
        self.key.write(b[0..17]);
        std.mem.writeInt(u32, b[17..21], self.offset, .little);
        std.mem.writeInt(u32, b[21..25], self.size, .little);
    }
};

/// btrfs_key_ptr (33 bytes).
pub const KeyPtr = struct {
    key: DiskKey,
    blockptr: u64,
    generation: u64,

    pub fn parse(b: []const u8) KeyPtr {
        return .{
            .key = DiskKey.parse(b[0..17]),
            .blockptr = std.mem.readInt(u64, b[17..25], .little),
            .generation = std.mem.readInt(u64, b[25..33], .little),
        };
    }

    pub fn write(self: KeyPtr, b: []u8) void {
        self.key.write(b[0..17]);
        std.mem.writeInt(u64, b[17..25], self.blockptr, .little);
        std.mem.writeInt(u64, b[25..33], self.generation, .little);
    }
};

/// btrfs_stripe (32 bytes).
pub const Stripe = struct {
    devid: u64 = 0,
    offset: u64 = 0,
    dev_uuid: [16]u8 = @splat(0),
};

/// btrfs_chunk (48 + 32*num_stripes bytes).
pub const ChunkItem = struct {
    logical: u64 = 0,
    length: u64 = 0,
    owner: u64 = 0,
    stripe_len: u64 = 0,
    chunk_type: u64 = 0,
    io_align: u32 = 0,
    io_width: u32 = 0,
    sector_size: u32 = 0,
    num_stripes: u16 = 0,
    sub_stripes: u16 = 0,
    stripes: []Stripe = &.{},

    pub fn deinit(self: *ChunkItem, allocator: std.mem.Allocator) void {
        if (self.stripes.len > 0) allocator.free(self.stripes);
        self.stripes = &.{};
    }

    pub fn clone(self: ChunkItem, allocator: std.mem.Allocator) std.mem.Allocator.Error!ChunkItem {
        var copy = self;
        copy.stripes = try allocator.dupe(Stripe, self.stripes);
        return copy;
    }

    pub const ParseResult = struct {
        item: ChunkItem,
        consumed: usize,
    };

    pub fn parse(allocator: std.mem.Allocator, logical: u64, b: []const u8) ParseError!ParseResult {
        if (b.len < c.chunk_fixed_size) return ParseError.TooShort;
        const num_stripes = std.mem.readInt(u16, b[0x2c..0x2e], .little);
        const total_len = c.chunk_fixed_size + @as(usize, num_stripes) * c.stripe_size;
        if (b.len < total_len) return ParseError.TooShort;

        const stripes = try allocator.alloc(Stripe, num_stripes);
        errdefer allocator.free(stripes);
        for (0..num_stripes) |i| {
            const off = c.chunk_fixed_size + i * c.stripe_size;
            stripes[i] = .{
                .devid = std.mem.readInt(u64, b[off..][0..8], .little),
                .offset = std.mem.readInt(u64, b[off + 8 ..][0..8], .little),
            };
            @memcpy(&stripes[i].dev_uuid, b[off + 16 ..][0..16]);
        }

        return .{
            .item = .{
                .logical = logical,
                .length = std.mem.readInt(u64, b[0x00..0x08], .little),
                .owner = std.mem.readInt(u64, b[0x08..0x10], .little),
                .stripe_len = std.mem.readInt(u64, b[0x10..0x18], .little),
                .chunk_type = std.mem.readInt(u64, b[0x18..0x20], .little),
                .io_align = std.mem.readInt(u32, b[0x20..0x24], .little),
                .io_width = std.mem.readInt(u32, b[0x24..0x28], .little),
                .sector_size = std.mem.readInt(u32, b[0x28..0x2c], .little),
                .num_stripes = num_stripes,
                .sub_stripes = std.mem.readInt(u16, b[0x2e..0x30], .little),
                .stripes = stripes,
            },
            .consumed = total_len,
        };
    }
};

/// btrfs_inode_item (160 bytes).
pub const InodeItem = struct {
    generation: u64 = 0,
    transid: u64 = 0,
    size: u64 = 0,
    nbytes: u64 = 0,
    block_group: u64 = 0,
    nlink: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u32 = 0,
    rdev: u64 = 0,
    flags: u64 = 0,
    sequence: u64 = 0,
    reserved: [4]u64 = @splat(0),
    atime: Timespec = .{},
    ctime: Timespec = .{},
    mtime: Timespec = .{},
    otime: Timespec = .{},

    pub fn isDir(self: InodeItem) bool {
        return (self.mode & c.mode_type_mask) == c.mode_dir;
    }

    pub fn isRegular(self: InodeItem) bool {
        return (self.mode & c.mode_type_mask) == c.mode_reg;
    }

    pub fn isSymlink(self: InodeItem) bool {
        return (self.mode & c.mode_type_mask) == c.mode_symlink;
    }

    pub fn parse(b: []const u8) ParseError!InodeItem {
        if (b.len < c.inode_item_size) return ParseError.TooShort;
        var in: InodeItem = .{
            .generation = std.mem.readInt(u64, b[0x00..0x08], .little),
            .transid = std.mem.readInt(u64, b[0x08..0x10], .little),
            .size = std.mem.readInt(u64, b[0x10..0x18], .little),
            .nbytes = std.mem.readInt(u64, b[0x18..0x20], .little),
            .block_group = std.mem.readInt(u64, b[0x20..0x28], .little),
            .nlink = std.mem.readInt(u32, b[0x28..0x2c], .little),
            .uid = std.mem.readInt(u32, b[0x2c..0x30], .little),
            .gid = std.mem.readInt(u32, b[0x30..0x34], .little),
            .mode = std.mem.readInt(u32, b[0x34..0x38], .little),
            .rdev = std.mem.readInt(u64, b[0x38..0x40], .little),
            .flags = std.mem.readInt(u64, b[0x40..0x48], .little),
            .sequence = std.mem.readInt(u64, b[0x48..0x50], .little),
            .atime = Timespec.parse(b[0x70..0x7c]),
            .ctime = Timespec.parse(b[0x7c..0x88]),
            .mtime = Timespec.parse(b[0x88..0x94]),
            .otime = Timespec.parse(b[0x94..0xa0]),
        };
        for (0..4) |i| {
            in.reserved[i] = std.mem.readInt(u64, b[0x50 + i * 8 ..][0..8], .little);
        }
        return in;
    }

    pub fn write(self: InodeItem, b: []u8) void {
        std.mem.writeInt(u64, b[0x00..0x08], self.generation, .little);
        std.mem.writeInt(u64, b[0x08..0x10], self.transid, .little);
        std.mem.writeInt(u64, b[0x10..0x18], self.size, .little);
        std.mem.writeInt(u64, b[0x18..0x20], self.nbytes, .little);
        std.mem.writeInt(u64, b[0x20..0x28], self.block_group, .little);
        std.mem.writeInt(u32, b[0x28..0x2c], self.nlink, .little);
        std.mem.writeInt(u32, b[0x2c..0x30], self.uid, .little);
        std.mem.writeInt(u32, b[0x30..0x34], self.gid, .little);
        std.mem.writeInt(u32, b[0x34..0x38], self.mode, .little);
        std.mem.writeInt(u64, b[0x38..0x40], self.rdev, .little);
        std.mem.writeInt(u64, b[0x40..0x48], self.flags, .little);
        std.mem.writeInt(u64, b[0x48..0x50], self.sequence, .little);
        for (0..4) |i| {
            std.mem.writeInt(u64, b[0x50 + i * 8 ..][0..8], self.reserved[i], .little);
        }
        self.atime.write(b[0x70..0x7c]);
        self.ctime.write(b[0x7c..0x88]);
        self.mtime.write(b[0x88..0x94]);
        self.otime.write(b[0x94..0xa0]);
    }

    pub fn toBytes(self: InodeItem) [c.inode_item_size]u8 {
        var b: [c.inode_item_size]u8 = undefined;
        self.write(&b);
        return b;
    }
};

/// btrfs_root_item (239 bytes v1, 439 bytes v2).
pub const RootItem = struct {
    inode: InodeItem = .{},
    generation: u64 = 0,
    root_dirid: u64 = 0,
    bytenr: u64 = 0,
    byte_limit: u64 = 0,
    bytes_used: u64 = 0,
    last_snapshot: u64 = 0,
    flags: u64 = 0,
    refs: u32 = 0,
    drop_progress: DiskKey = .{},
    drop_level: u8 = 0,
    level: u8 = 0,

    is_v2: bool = false,
    generation_v2: u64 = 0,
    uuid: [16]u8 = @splat(0),
    parent_uuid: [16]u8 = @splat(0),
    received_uuid: [16]u8 = @splat(0),
    ctransid: u64 = 0,
    otransid: u64 = 0,
    stransid: u64 = 0,
    rtransid: u64 = 0,
    ctime: Timespec = .{},
    otime: Timespec = .{},
    stime: Timespec = .{},
    rtime: Timespec = .{},
    reserved: [8]u64 = @splat(0),

    pub fn parse(b: []const u8) ParseError!RootItem {
        if (b.len < c.root_item_size_v1) return ParseError.TooShort;
        var r: RootItem = .{
            .inode = try InodeItem.parse(b[0x000..0x0a0]),
            .generation = std.mem.readInt(u64, b[0x0a0..0x0a8], .little),
            .root_dirid = std.mem.readInt(u64, b[0x0a8..0x0b0], .little),
            .bytenr = std.mem.readInt(u64, b[0x0b0..0x0b8], .little),
            .byte_limit = std.mem.readInt(u64, b[0x0b8..0x0c0], .little),
            .bytes_used = std.mem.readInt(u64, b[0x0c0..0x0c8], .little),
            .last_snapshot = std.mem.readInt(u64, b[0x0c8..0x0d0], .little),
            .flags = std.mem.readInt(u64, b[0x0d0..0x0d8], .little),
            .refs = std.mem.readInt(u32, b[0x0d8..0x0dc], .little),
            .drop_progress = DiskKey.parse(b[0x0dc..0x0ed]),
            .drop_level = b[0x0ed],
            .level = b[0x0ee],
        };
        if (b.len >= c.root_item_size_v2) {
            r.is_v2 = true;
            r.generation_v2 = std.mem.readInt(u64, b[0x0ef..0x0f7], .little);
            @memcpy(&r.uuid, b[0x0f7..0x107]);
            @memcpy(&r.parent_uuid, b[0x107..0x117]);
            @memcpy(&r.received_uuid, b[0x117..0x127]);
            r.ctransid = std.mem.readInt(u64, b[0x127..0x12f], .little);
            r.otransid = std.mem.readInt(u64, b[0x12f..0x137], .little);
            r.stransid = std.mem.readInt(u64, b[0x137..0x13f], .little);
            r.rtransid = std.mem.readInt(u64, b[0x13f..0x147], .little);
            r.ctime = Timespec.parse(b[0x147..0x153]);
            r.otime = Timespec.parse(b[0x153..0x15f]);
            r.stime = Timespec.parse(b[0x15f..0x16b]);
            r.rtime = Timespec.parse(b[0x16b..0x177]);
            for (0..8) |i| {
                r.reserved[i] = std.mem.readInt(u64, b[0x177 + i * 8 ..][0..8], .little);
            }
        }
        return r;
    }

    pub fn marshal(self: RootItem, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const sz: usize = if (self.is_v2) c.root_item_size_v2 else c.root_item_size_v1;
        const b = try allocator.alloc(u8, sz);
        self.inode.write(b[0x000..0x0a0]);
        std.mem.writeInt(u64, b[0x0a0..0x0a8], self.generation, .little);
        std.mem.writeInt(u64, b[0x0a8..0x0b0], self.root_dirid, .little);
        std.mem.writeInt(u64, b[0x0b0..0x0b8], self.bytenr, .little);
        std.mem.writeInt(u64, b[0x0b8..0x0c0], self.byte_limit, .little);
        std.mem.writeInt(u64, b[0x0c0..0x0c8], self.bytes_used, .little);
        std.mem.writeInt(u64, b[0x0c8..0x0d0], self.last_snapshot, .little);
        std.mem.writeInt(u64, b[0x0d0..0x0d8], self.flags, .little);
        std.mem.writeInt(u32, b[0x0d8..0x0dc], self.refs, .little);
        self.drop_progress.write(b[0x0dc..0x0ed]);
        b[0x0ed] = self.drop_level;
        b[0x0ee] = self.level;
        if (self.is_v2) {
            std.mem.writeInt(u64, b[0x0ef..0x0f7], self.generation_v2, .little);
            @memcpy(b[0x0f7..0x107], &self.uuid);
            @memcpy(b[0x107..0x117], &self.parent_uuid);
            @memcpy(b[0x117..0x127], &self.received_uuid);
            std.mem.writeInt(u64, b[0x127..0x12f], self.ctransid, .little);
            std.mem.writeInt(u64, b[0x12f..0x137], self.otransid, .little);
            std.mem.writeInt(u64, b[0x137..0x13f], self.stransid, .little);
            std.mem.writeInt(u64, b[0x13f..0x147], self.rtransid, .little);
            self.ctime.write(b[0x147..0x153]);
            self.otime.write(b[0x153..0x15f]);
            self.stime.write(b[0x15f..0x16b]);
            self.rtime.write(b[0x16b..0x177]);
            for (0..8) |i| {
                std.mem.writeInt(u64, b[0x177 + i * 8 ..][0..8], self.reserved[i], .little);
            }
        }
        return b;
    }
};

/// One btrfs_dir_item entry (borrows name/data slices from underlying item payload).
pub const DirItem = struct {
    location: DiskKey = .{},
    transid: u64 = 0,
    data_len: u16 = 0,
    name_len: u16 = 0,
    file_type: u8 = 0,
    name: []const u8 = &.{},
    data: []const u8 = &.{},

    pub fn parseAll(allocator: std.mem.Allocator, b: []const u8) ParseError![]DirItem {
        var list: std.ArrayList(DirItem) = .empty;
        errdefer list.deinit(allocator);
        var pos: usize = 0;
        while (pos < b.len) {
            if (pos + c.dir_item_hdr_size > b.len) return ParseError.TooShort;
            const loc = DiskKey.parse(b[pos .. pos + 17]);
            const transid = std.mem.readInt(u64, b[pos + 17 ..][0..8], .little);
            const data_len = std.mem.readInt(u16, b[pos + 25 ..][0..2], .little);
            const name_len = std.mem.readInt(u16, b[pos + 27 ..][0..2], .little);
            const ft = b[pos + 29];
            pos += c.dir_item_hdr_size;
            const end = pos + name_len + data_len;
            if (end > b.len) return ParseError.TooShort;
            try list.append(allocator, .{
                .location = loc,
                .transid = transid,
                .data_len = data_len,
                .name_len = name_len,
                .file_type = ft,
                .name = b[pos .. pos + name_len],
                .data = b[pos + name_len .. end],
            });
            pos = end;
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn marshalAll(allocator: std.mem.Allocator, items: []const DirItem) std.mem.Allocator.Error![]u8 {
        var total: usize = 0;
        for (items) |di| {
            total += c.dir_item_hdr_size + di.name.len + di.data.len;
        }
        const out = try allocator.alloc(u8, total);
        var pos: usize = 0;
        for (items) |di| {
            di.location.write(out[pos .. pos + 17]);
            std.mem.writeInt(u64, out[pos + 17 ..][0..8], di.transid, .little);
            std.mem.writeInt(u16, out[pos + 25 ..][0..2], @intCast(di.data.len), .little);
            std.mem.writeInt(u16, out[pos + 27 ..][0..2], @intCast(di.name.len), .little);
            out[pos + 29] = di.file_type;
            pos += c.dir_item_hdr_size;
            @memcpy(out[pos .. pos + di.name.len], di.name);
            pos += di.name.len;
            if (di.data.len > 0) {
                @memcpy(out[pos .. pos + di.data.len], di.data);
                pos += di.data.len;
            }
        }
        return out;
    }
};

/// One INODE_REF entry (borrows name slice from underlying item payload).
pub const InodeRef = struct {
    index: u64 = 0,
    name: []const u8 = &.{},

    pub fn parseAll(allocator: std.mem.Allocator, b: []const u8) ParseError![]InodeRef {
        var list: std.ArrayList(InodeRef) = .empty;
        errdefer list.deinit(allocator);
        var pos: usize = 0;
        while (pos < b.len) {
            if (pos + c.inode_ref_hdr_size > b.len) return ParseError.TooShort;
            const idx = std.mem.readInt(u64, b[pos..][0..8], .little);
            const name_len = std.mem.readInt(u16, b[pos + 8 ..][0..2], .little);
            pos += c.inode_ref_hdr_size;
            if (pos + name_len > b.len) return ParseError.TooShort;
            try list.append(allocator, .{ .index = idx, .name = b[pos .. pos + name_len] });
            pos += name_len;
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn marshalAll(allocator: std.mem.Allocator, refs: []const InodeRef) std.mem.Allocator.Error![]u8 {
        var total: usize = 0;
        for (refs) |r| total += c.inode_ref_hdr_size + r.name.len;
        const out = try allocator.alloc(u8, total);
        var pos: usize = 0;
        for (refs) |r| {
            std.mem.writeInt(u64, out[pos..][0..8], r.index, .little);
            std.mem.writeInt(u16, out[pos + 8 ..][0..2], @intCast(r.name.len), .little);
            pos += c.inode_ref_hdr_size;
            @memcpy(out[pos .. pos + r.name.len], r.name);
            pos += r.name.len;
        }
        return out;
    }
};

/// btrfs_file_extent_item (inline_data borrows from item payload when parsed).
pub const FileExtent = struct {
    file_offset: u64 = 0,
    generation: u64 = 0,
    ram_bytes: u64 = 0,
    compression: u8 = 0,
    encryption: u8 = 0,
    other_encoding: u16 = 0,
    extent_type: u8 = 0,

    inline_data: []const u8 = &.{},

    disk_bytenr: u64 = 0,
    disk_num_bytes: u64 = 0,
    offset: u64 = 0,
    num_bytes: u64 = 0,

    pub fn parse(file_offset: u64, b: []const u8) ParseError!FileExtent {
        if (b.len < c.file_extent_inline_offset) return ParseError.TooShort;
        var fe: FileExtent = .{
            .file_offset = file_offset,
            .generation = std.mem.readInt(u64, b[0x00..0x08], .little),
            .ram_bytes = std.mem.readInt(u64, b[0x08..0x10], .little),
            .compression = b[0x10],
            .encryption = b[0x11],
            .other_encoding = std.mem.readInt(u16, b[0x12..0x14], .little),
            .extent_type = b[0x14],
        };
        switch (fe.extent_type) {
            c.file_extent_inline => {
                fe.inline_data = b[c.file_extent_inline_offset..];
                fe.num_bytes = fe.ram_bytes;
            },
            c.file_extent_reg, c.file_extent_prealloc => {
                if (b.len < c.file_extent_reg_size) return ParseError.TooShort;
                fe.disk_bytenr = std.mem.readInt(u64, b[0x15..0x1d], .little);
                fe.disk_num_bytes = std.mem.readInt(u64, b[0x1d..0x25], .little);
                fe.offset = std.mem.readInt(u64, b[0x25..0x2d], .little);
                fe.num_bytes = std.mem.readInt(u64, b[0x2d..0x35], .little);
            },
            else => return ParseError.UnknownExtentType,
        }
        return fe;
    }

    pub fn marshal(self: FileExtent, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        if (self.extent_type == c.file_extent_inline) {
            const b = try allocator.alloc(u8, c.file_extent_inline_offset + self.inline_data.len);
            std.mem.writeInt(u64, b[0x00..0x08], self.generation, .little);
            std.mem.writeInt(u64, b[0x08..0x10], self.ram_bytes, .little);
            b[0x10] = self.compression;
            b[0x11] = self.encryption;
            std.mem.writeInt(u16, b[0x12..0x14], self.other_encoding, .little);
            b[0x14] = self.extent_type;
            if (self.inline_data.len > 0) {
                @memcpy(b[c.file_extent_inline_offset..], self.inline_data);
            }
            return b;
        }
        const b = try allocator.alloc(u8, c.file_extent_reg_size);
        std.mem.writeInt(u64, b[0x00..0x08], self.generation, .little);
        std.mem.writeInt(u64, b[0x08..0x10], self.ram_bytes, .little);
        b[0x10] = self.compression;
        b[0x11] = self.encryption;
        std.mem.writeInt(u16, b[0x12..0x14], self.other_encoding, .little);
        b[0x14] = self.extent_type;
        std.mem.writeInt(u64, b[0x15..0x1d], self.disk_bytenr, .little);
        std.mem.writeInt(u64, b[0x1d..0x25], self.disk_num_bytes, .little);
        std.mem.writeInt(u64, b[0x25..0x2d], self.offset, .little);
        std.mem.writeInt(u64, b[0x2d..0x35], self.num_bytes, .little);
        return b;
    }
};

/// btrfs_block_group_item (24 bytes).
pub const BlockGroupItem = struct {
    start: u64 = 0,
    length: u64 = 0,
    used: u64 = 0,
    chunk_objectid: u64 = 0,
    flags: u64 = 0,

    pub fn parse(key: DiskKey, b: []const u8) ParseError!BlockGroupItem {
        if (b.len < c.block_group_item_size) return ParseError.TooShort;
        return .{
            .start = key.objectid,
            .length = key.offset,
            .used = std.mem.readInt(u64, b[0..8], .little),
            .chunk_objectid = std.mem.readInt(u64, b[8..16], .little),
            .flags = std.mem.readInt(u64, b[16..24], .little),
        };
    }

    pub fn toBytes(self: BlockGroupItem) [c.block_group_item_size]u8 {
        var b: [c.block_group_item_size]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], self.used, .little);
        std.mem.writeInt(u64, b[8..16], self.chunk_objectid, .little);
        std.mem.writeInt(u64, b[16..24], self.flags, .little);
        return b;
    }
};

/// One INODE_EXTREF entry (18 bytes + name; borrows name slice from underlying item payload).
pub const InodeExtRef = struct {
    parent_objectid: u64 = 0,
    index: u64 = 0,
    name: []const u8 = &.{},

    pub fn parseAll(allocator: std.mem.Allocator, b: []const u8) ParseError![]InodeExtRef {
        var list: std.ArrayList(InodeExtRef) = .empty;
        errdefer list.deinit(allocator);
        var pos: usize = 0;
        while (pos < b.len) {
            if (pos + c.inode_extref_hdr_size > b.len) return ParseError.TooShort;
            const parent = std.mem.readInt(u64, b[pos..][0..8], .little);
            const idx = std.mem.readInt(u64, b[pos + 8 ..][0..8], .little);
            const name_len = std.mem.readInt(u16, b[pos + 16 ..][0..2], .little);
            pos += c.inode_extref_hdr_size;
            if (pos + name_len > b.len) return ParseError.TooShort;
            try list.append(allocator, .{
                .parent_objectid = parent,
                .index = idx,
                .name = b[pos .. pos + name_len],
            });
            pos += name_len;
        }
        return list.toOwnedSlice(allocator);
    }

    pub fn marshalAll(allocator: std.mem.Allocator, refs: []const InodeExtRef) std.mem.Allocator.Error![]u8 {
        var total: usize = 0;
        for (refs) |r| total += c.inode_extref_hdr_size + r.name.len;
        const out = try allocator.alloc(u8, total);
        var pos: usize = 0;
        for (refs) |r| {
            std.mem.writeInt(u64, out[pos..][0..8], r.parent_objectid, .little);
            std.mem.writeInt(u64, out[pos + 8 ..][0..8], r.index, .little);
            std.mem.writeInt(u16, out[pos + 16 ..][0..2], @intCast(r.name.len), .little);
            pos += c.inode_extref_hdr_size;
            @memcpy(out[pos .. pos + r.name.len], r.name);
            pos += r.name.len;
        }
        return out;
    }
};

/// btrfs_root_ref / btrfs_root_backref (18 bytes + name).
pub const RootRef = struct {
    dirid: u64 = 0,
    sequence: u64 = 0,
    name: []const u8 = &.{},

    pub fn parse(b: []const u8) ParseError!RootRef {
        if (b.len < 18) return ParseError.TooShort;
        const name_len = std.mem.readInt(u16, b[16..18], .little);
        if (18 + name_len > b.len) return ParseError.TooShort;
        return .{
            .dirid = std.mem.readInt(u64, b[0..8], .little),
            .sequence = std.mem.readInt(u64, b[8..16], .little),
            .name = b[18 .. 18 + name_len],
        };
    }

    pub fn marshal(self: RootRef, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const out = try allocator.alloc(u8, c.root_ref_hdr_size + self.name.len);
        std.mem.writeInt(u64, out[0..8], self.dirid, .little);
        std.mem.writeInt(u64, out[8..16], self.sequence, .little);
        std.mem.writeInt(u16, out[16..18], @intCast(self.name.len), .little);
        @memcpy(out[18..], self.name);
        return out;
    }
};

/// One btrfs_raid_stride entry (16 bytes LE) inside a RAID_STRIPE_KEY (230) item.
pub const RaidStride = struct {
    devid: u64 = 0,
    physical: u64 = 0,
};

/// btrfs_stripe_extent: Linux 6.18 UAPI headerless `N * 16B btrfs_raid_stride` wire layout.
/// Reader also accepts validated legacy btrfs-progs v6.6.3 `8B header + N * 16B` layout (marked `legacy_header = true`).
pub const StripeExtent = struct {
    encoding: u8 = 0,
    legacy_header: bool = false,
    strides: []RaidStride = &.{},

    pub fn deinit(self: *StripeExtent, allocator: std.mem.Allocator) void {
        if (self.strides.len > 0) allocator.free(self.strides);
        self.strides = &.{};
    }

    pub fn parse(allocator: std.mem.Allocator, b: []const u8) ParseError!StripeExtent {
        if (b.len >= c.raid_stride_size and (b.len % c.raid_stride_size) == 0) {
            // Modern Linux 6.18 UAPI headerless layout: N * 16B {le64 devid, le64 physical}.
            const count = b.len / c.raid_stride_size;
            const strides = try allocator.alloc(RaidStride, count);
            for (0..count) |i| {
                const off = i * c.raid_stride_size;
                strides[i] = .{
                    .devid = std.mem.readInt(u64, b[off..][0..8], .little),
                    .physical = std.mem.readInt(u64, b[off + 8 ..][0..8], .little),
                };
            }
            return .{
                .encoding = 0,
                .legacy_header = false,
                .strides = strides,
            };
        }
        // Validated legacy v6.6.3 8B-header fallback: encoding <= 7, 7 reserved zero bytes, followed by N * 16B.
        if (b.len >= c.raid_stripe_hdr_size + c.raid_stride_size and
            (b.len - c.raid_stripe_hdr_size) % c.raid_stride_size == 0 and
            b[0] <= 7 and std.mem.allEqual(u8, b[1..c.raid_stripe_hdr_size], 0))
        {
            const payload = b.len - c.raid_stripe_hdr_size;
            const count = payload / c.raid_stride_size;
            const strides = try allocator.alloc(RaidStride, count);
            for (0..count) |i| {
                const off = c.raid_stripe_hdr_size + i * c.raid_stride_size;
                strides[i] = .{
                    .devid = std.mem.readInt(u64, b[off..][0..8], .little),
                    .physical = std.mem.readInt(u64, b[off + 8 ..][0..8], .little),
                };
            }
            return .{
                .encoding = b[0],
                .legacy_header = true,
                .strides = strides,
            };
        }
        return ParseError.TooShort;
    }

    /// Always marshals in the modern Linux 6.18 UAPI headerless `16 * N` wire format.
    pub fn marshal(self: StripeExtent, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const out = try allocator.alloc(u8, self.strides.len * c.raid_stride_size);
        for (self.strides, 0..) |st, i| {
            const off = i * c.raid_stride_size;
            std.mem.writeInt(u64, out[off..][0..8], st.devid, .little);
            std.mem.writeInt(u64, out[off + 8 ..][0..8], st.physical, .little);
        }
        return out;
    }
};

pub fn parseRaidProfile(name: []const u8) ?u64 {
    if (std.ascii.eqlIgnoreCase(name, "single")) return 0;
    if (std.ascii.eqlIgnoreCase(name, "dup")) return c.block_group_dup;
    if (std.ascii.eqlIgnoreCase(name, "raid0")) return c.block_group_raid0;
    if (std.ascii.eqlIgnoreCase(name, "raid1")) return c.block_group_raid1;
    if (std.ascii.eqlIgnoreCase(name, "raid10")) return c.block_group_raid10;
    if (std.ascii.eqlIgnoreCase(name, "raid1c3")) return c.block_group_raid1c3;
    if (std.ascii.eqlIgnoreCase(name, "raid1c4")) return c.block_group_raid1c4;
    if (std.ascii.eqlIgnoreCase(name, "raid5")) return c.block_group_raid5;
    if (std.ascii.eqlIgnoreCase(name, "raid6")) return c.block_group_raid6;
    return null;
}

pub fn stripeEncodingFromChunkType(chunk_type: u64) u8 {
    return switch (chunk_type & c.block_group_profile_mask) {
        c.block_group_raid0 => c.stripe_encoding_raid0,
        c.block_group_raid1 => c.stripe_encoding_raid1,
        c.block_group_dup => c.stripe_encoding_dup,
        c.block_group_raid10 => c.stripe_encoding_raid10,
        c.block_group_raid5 => c.stripe_encoding_raid5,
        c.block_group_raid6 => c.stripe_encoding_raid6,
        c.block_group_raid1c3 => c.stripe_encoding_raid1c3,
        c.block_group_raid1c4 => c.stripe_encoding_raid1c4,
        else => c.stripe_encoding_none,
    };
}

pub fn formatUuid(u: [16]u8, buf: *[36]u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}",
        .{ u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15] },
    ) catch unreachable;
}

pub fn formatBlockGroupFlags(flags: u64, buf: []u8) []const u8 {
    var pos: usize = 0;
    const appendPart = struct {
        fn call(dst: []u8, p: *usize, s: []const u8) void {
            if (p.* > 0 and p.* < dst.len) {
                dst[p.*] = '|';
                p.* += 1;
            }
            const n = @min(s.len, dst.len - p.*);
            @memcpy(dst[p.* .. p.* + n], s[0..n]);
            p.* += n;
        }
    }.call;

    if ((flags & c.block_group_data) != 0) appendPart(buf, &pos, "DATA");
    if ((flags & c.block_group_metadata) != 0) appendPart(buf, &pos, "METADATA");
    if ((flags & c.block_group_system) != 0) appendPart(buf, &pos, "SYSTEM");
    switch (flags & c.block_group_profile_mask) {
        0 => appendPart(buf, &pos, "SINGLE"),
        c.block_group_dup => appendPart(buf, &pos, "DUP"),
        c.block_group_raid0 => appendPart(buf, &pos, "RAID0"),
        c.block_group_raid1 => appendPart(buf, &pos, "RAID1"),
        c.block_group_raid10 => appendPart(buf, &pos, "RAID10"),
        c.block_group_raid5 => appendPart(buf, &pos, "RAID5"),
        c.block_group_raid6 => appendPart(buf, &pos, "RAID6"),
        c.block_group_raid1c3 => appendPart(buf, &pos, "RAID1C3"),
        c.block_group_raid1c4 => appendPart(buf, &pos, "RAID1C4"),
        else => appendPart(buf, &pos, "PROFILE"),
    }
    return buf[0..pos];
}
