const std = @import("std");
const blockdev = @import("blockdev.zig");
const btrfs_c = @import("btrfs/constants.zig");
const ondisk = @import("btrfs/ondisk.zig");

pub const PartitionError = error{
    PartitionNotFound,
    MultipleBtrfsPartitions,
    InvalidPartitionTable,
    OutOfMemory,
};

pub const TableKind = enum {
    none,
    mbr,
    gpt,

    pub fn name(self: TableKind) []const u8 {
        return switch (self) {
            .none => "none",
            .mbr => "MBR",
            .gpt => "GPT",
        };
    }
};

pub const PartitionInfo = struct {
    index: u32 = 0, // 1-based partition number
    start_lba: u64 = 0,
    end_lba: u64 = 0, // inclusive
    offset_bytes: u64 = 0,
    length_bytes: u64 = 0,
    type_guid: [16]u8 = @splat(0),
    part_guid: [16]u8 = @splat(0),
    mbr_type: u8 = 0,
    name_buf: [128]u8 = @splat(0),
    name_len: usize = 0,

    is_btrfs: bool = false,
    btrfs_fsid: [16]u8 = @splat(0),
    btrfs_label_buf: [256]u8 = @splat(0),
    btrfs_label_len: usize = 0,

    pub fn nameSlice(self: *const PartitionInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn btrfsLabelSlice(self: *const PartitionInfo) []const u8 {
        return self.btrfs_label_buf[0..self.btrfs_label_len];
    }
};

pub const PartitionScanResult = struct {
    table_kind: TableKind = .none,
    corrupt_gpt: bool = false,
    sector_size: u64 = 512,
    disk_size: u64 = 0,
    raw_btrfs: bool = false,
    raw_btrfs_fsid: [16]u8 = @splat(0),
    raw_btrfs_label_buf: [256]u8 = @splat(0),
    raw_btrfs_label_len: usize = 0,
    partitions: []PartitionInfo = &.{},

    pub fn deinit(self: *PartitionScanResult, allocator: std.mem.Allocator) void {
        if (self.partitions.len > 0) allocator.free(self.partitions);
        self.partitions = &.{};
    }

    pub fn rawLabelSlice(self: *const PartitionScanResult) []const u8 {
        return self.raw_btrfs_label_buf[0..self.raw_btrfs_label_len];
    }
};

/// Bounded, overflow-safe sub-range view over an underlying `blockdev.Device` representing one partition.
pub const PartitionSliceDevice = struct {
    inner: blockdev.Device,
    base_off: u64,
    slice_len: u64,

    pub fn init(inner: blockdev.Device, base_off: u64, slice_len: u64) blockdev.Error!PartitionSliceDevice {
        const inner_sz = inner.size();
        if (base_off > inner_sz or slice_len > inner_sz - base_off) {
            return blockdev.Error.OutOfBounds;
        }
        return .{
            .inner = inner,
            .base_off = base_off,
            .slice_len = slice_len,
        };
    }

    pub fn device(self: *PartitionSliceDevice) blockdev.Device {
        return .{ .ptr = self, .vtable = &vtable };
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

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) blockdev.Error!usize {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        if (off > self.slice_len or buf.len > self.slice_len - off) return blockdev.Error.OutOfBounds;
        return self.inner.readAt(buf, self.base_off + off);
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) blockdev.Error!usize {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        if (off > self.slice_len or data.len > self.slice_len - off) return blockdev.Error.OutOfBounds;
        return self.inner.writeAt(data, self.base_off + off);
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) blockdev.Error!void {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        if (off > self.slice_len or len > self.slice_len - off) return blockdev.Error.OutOfBounds;
        return self.inner.discard(self.base_off + off, len);
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        return self.slice_len;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        return self.inner.sectorSize();
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        return self.inner.readOnly();
    }

    fn syncImpl(ctx: *anyopaque) blockdev.Error!void {
        const self: *PartitionSliceDevice = @ptrCast(@alignCast(ctx));
        return self.inner.sync();
    }

    fn closeImpl(_: *anyopaque) void {
        // Underlying device lifetime is managed by OpenedDeviceSet.
    }
};

const BtrfsProbe = struct {
    found: bool = false,
    fsid: [16]u8 = @splat(0),
    label_buf: [256]u8 = @splat(0),
    label_len: usize = 0,
};

/// Probes `base_off + 0x10000` (magic `_BHRfS_M` at `+0x10040`) for a valid Btrfs superblock.
pub fn probeBtrfsAt(dev: blockdev.Device, base_off: u64, span_len: u64) BtrfsProbe {
    const sb_off = btrfs_c.superblock_offset_0;
    const sb_sz: u64 = btrfs_c.superblock_size;
    const dev_sz = dev.size();
    if (span_len < sb_off + sb_sz) return .{};
    if (base_off > dev_sz or sb_off + sb_sz > dev_sz - base_off) return .{};

    var raw: [btrfs_c.superblock_size]u8 = undefined;
    _ = dev.readAt(&raw, base_off + sb_off) catch return .{};
    if (!std.mem.eql(u8, raw[0x40..0x48], &btrfs_c.superblock_magic)) return .{};

    const sb = ondisk.Superblock.parse(&raw, sb_off) catch {
        // Fallback: magic matched at +0x10040 even if checksum algo differs; still extract fsid/label safely.
        var out: BtrfsProbe = .{ .found = true };
        @memcpy(&out.fsid, raw[0x20..0x30]);
        var lbl_end: usize = 0;
        while (lbl_end < 256 and raw[0x12b + lbl_end] != 0) : (lbl_end += 1) {}
        @memcpy(out.label_buf[0..lbl_end], raw[0x12b .. 0x12b + lbl_end]);
        out.label_len = lbl_end;
        return out;
    };

    var out: BtrfsProbe = .{
        .found = true,
        .fsid = sb.fsid,
    };
    const lbl = sb.labelSlice();
    @memcpy(out.label_buf[0..lbl.len], lbl);
    out.label_len = lbl.len;
    return out;
}

const Crc32Ieee = std.hash.Crc32;
const gpt_signature = "EFI PART";

const GptHeader = struct {
    header_size: u32,
    my_lba: u64,
    alt_lba: u64,
    first_usable_lba: u64,
    last_usable_lba: u64,
    entries_lba: u64,
    num_entries: u32,
    entry_size: u32,
    entries_crc32: u32,
};

fn parseGptHeaderAt(dev: blockdev.Device, lba: u64, sector_size: u64, disk_size: u64) ?GptHeader {
    if (sector_size < 512 or sector_size > 4096) return null;
    const max_lbas = disk_size / sector_size;
    if (lba >= max_lbas) return null;
    const off = lba * sector_size;
    if (off > disk_size or sector_size > disk_size - off) return null;

    var buf: [4096]u8 = undefined;
    const sec = buf[0..@intCast(sector_size)];
    _ = dev.readAt(sec, off) catch return null;

    if (!std.mem.eql(u8, sec[0..8], gpt_signature)) return null;
    const hdr_size = std.mem.readInt(u32, sec[12..16], .little);
    if (hdr_size < 92 or hdr_size > sector_size) return null;

    const stored_crc = std.mem.readInt(u32, sec[16..20], .little);
    var tmp: [4096]u8 = undefined;
    @memcpy(tmp[0..hdr_size], sec[0..hdr_size]);
    std.mem.writeInt(u32, tmp[16..20], 0, .little);
    if (Crc32Ieee.hash(tmp[0..hdr_size]) != stored_crc) return null;

    const my_lba = std.mem.readInt(u64, sec[24..32], .little);
    const alt_lba = std.mem.readInt(u64, sec[32..40], .little);
    const first_usable = std.mem.readInt(u64, sec[40..48], .little);
    const last_usable = std.mem.readInt(u64, sec[48..56], .little);
    const entries_lba = std.mem.readInt(u64, sec[72..80], .little);
    const num_entries = std.mem.readInt(u32, sec[80..84], .little);
    const entry_size = std.mem.readInt(u32, sec[84..88], .little);
    const entries_crc = std.mem.readInt(u32, sec[88..92], .little);

    if (my_lba != lba) return null;
    if (first_usable > last_usable or last_usable >= max_lbas) return null;
    if (num_entries == 0 or num_entries > 4096) return null;
    if (entry_size < 128 or entry_size > 1024 or (entry_size % 8) != 0) return null;
    if (entries_lba >= max_lbas) return null;

    const entries_off = entries_lba * sector_size;
    const entries_bytes: u64 = @as(u64, num_entries) * @as(u64, entry_size);
    if (entries_off > disk_size or entries_bytes > disk_size - entries_off) return null;

    return .{
        .header_size = hdr_size,
        .my_lba = my_lba,
        .alt_lba = alt_lba,
        .first_usable_lba = first_usable,
        .last_usable_lba = last_usable,
        .entries_lba = entries_lba,
        .num_entries = num_entries,
        .entry_size = entry_size,
        .entries_crc32 = entries_crc,
    };
}

fn tryParseGptCopyAt(
    allocator: std.mem.Allocator,
    dev: blockdev.Device,
    lba: u64,
    sector_size: u64,
    disk_size: u64,
) !?[]PartitionInfo {
    const hdr = parseGptHeaderAt(dev, lba, sector_size, disk_size) orelse return null;

    const entries_off = hdr.entries_lba * sector_size;
    const entries_bytes: usize = @intCast(@as(u64, hdr.num_entries) * @as(u64, hdr.entry_size));
    const table_raw = try allocator.alloc(u8, entries_bytes);
    defer allocator.free(table_raw);
    _ = dev.readAt(table_raw, entries_off) catch return null;

    if (Crc32Ieee.hash(table_raw) != hdr.entries_crc32) return null;

    var parts: std.ArrayList(PartitionInfo) = .empty;
    errdefer parts.deinit(allocator);

    for (0..hdr.num_entries) |i| {
        const base = i * hdr.entry_size;
        const type_guid = table_raw[base .. base + 16];
        if (std.mem.allEqual(u8, type_guid, 0)) continue;

        const first_lba = std.mem.readInt(u64, table_raw[base + 32 ..][0..8], .little);
        const last_lba = std.mem.readInt(u64, table_raw[base + 40 ..][0..8], .little);
        if (first_lba < hdr.first_usable_lba or first_lba > hdr.last_usable_lba) continue;
        if (last_lba < first_lba or last_lba > hdr.last_usable_lba) continue;

        const num_sectors = (last_lba - first_lba) + 1;
        // Overflow-safe multiplication & bounds check using subtraction.
        if (first_lba > disk_size / sector_size) continue;
        const part_off = first_lba * sector_size;
        if (num_sectors > (disk_size - part_off) / sector_size) continue;
        const part_len = num_sectors * sector_size;

        var info: PartitionInfo = .{
            .index = @intCast(i + 1),
            .start_lba = first_lba,
            .end_lba = last_lba,
            .offset_bytes = part_off,
            .length_bytes = part_len,
        };
        @memcpy(&info.type_guid, type_guid);
        @memcpy(&info.part_guid, table_raw[base + 16 .. base + 32]);

        // Decode UTF-16LE GPT partition name (36 code units at offset 56..128).
        var u16_name: [36]u16 = undefined;
        var u16_len: usize = 0;
        while (u16_len < 36) : (u16_len += 1) {
            const ch = std.mem.readInt(u16, table_raw[base + 56 + u16_len * 2 ..][0..2], .little);
            if (ch == 0) break;
            u16_name[u16_len] = ch;
        }
        if (u16_len > 0) {
            if (std.unicode.wtf16LeToWtf8Alloc(allocator, u16_name[0..u16_len])) |utf8| {
                defer allocator.free(utf8);
                const copy_len = @min(utf8.len, info.name_buf.len);
                @memcpy(info.name_buf[0..copy_len], utf8[0..copy_len]);
                info.name_len = copy_len;
            } else |_| {}
        }

        const probe = probeBtrfsAt(dev, part_off, part_len);
        if (probe.found) {
            info.is_btrfs = true;
            info.btrfs_fsid = probe.fsid;
            info.btrfs_label_buf = probe.label_buf;
            info.btrfs_label_len = probe.label_len;
        }

        try parts.append(allocator, info);
    }

    return try parts.toOwnedSlice(allocator);
}

fn hasGptSignatureAt(dev: blockdev.Device, lba: u64, sector_size: u64, disk_size: u64) bool {
    const max_lbas = disk_size / sector_size;
    if (lba >= max_lbas) return false;
    const off = lba * sector_size;
    if (off > disk_size or 8 > disk_size - off) return false;
    var sig: [8]u8 = undefined;
    _ = dev.readAt(&sig, off) catch return false;
    return std.mem.eql(u8, &sig, gpt_signature);
}

fn hasProtectiveMbr(dev: blockdev.Device, disk_size: u64) bool {
    if (disk_size < 512) return false;
    var mbr: [512]u8 = undefined;
    _ = dev.readAt(&mbr, 0) catch return false;
    if (mbr[510] != 0x55 or mbr[511] != 0xAA) return false;
    var has_ee = false;
    for (0..4) |i| {
        const base = 446 + i * 16;
        const ptype = mbr[base + 4];
        const count_lba = std.mem.readInt(u32, mbr[base + 12 ..][0..4], .little);
        if (ptype == 0 or count_lba == 0) continue;
        if (ptype == 0xEE) {
            has_ee = true;
        } else {
            return false;
        }
    }
    return has_ee;
}

const GptParseOutcome = union(enum) {
    none,
    corrupt,
    ok: []PartitionInfo,
};

fn tryParseGpt(allocator: std.mem.Allocator, dev: blockdev.Device, sector_size: u64, disk_size: u64) !GptParseOutcome {
    const max_lbas = disk_size / sector_size;
    if (max_lbas < 4) return .none;

    // Validate header + entry array atomically per copy:
    // 1. Primary GPT at LBA 1
    if (try tryParseGptCopyAt(allocator, dev, 1, sector_size, disk_size)) |parts| {
        return .{ .ok = parts };
    }
    // 2. If primary header was valid and named an alternate LBA distinct from max_lbas - 1, try it too.
    if (parseGptHeaderAt(dev, 1, sector_size, disk_size)) |prim_hdr| {
        if (prim_hdr.alt_lba != 1 and prim_hdr.alt_lba != max_lbas - 1) {
            if (try tryParseGptCopyAt(allocator, dev, prim_hdr.alt_lba, sector_size, disk_size)) |parts| {
                return .{ .ok = parts };
            }
        }
    }
    // 3. Backup GPT at last LBA (max_lbas - 1)
    if (try tryParseGptCopyAt(allocator, dev, max_lbas - 1, sector_size, disk_size)) |parts| {
        return .{ .ok = parts };
    }

    if (hasGptSignatureAt(dev, 1, sector_size, disk_size) or
        hasGptSignatureAt(dev, max_lbas - 1, sector_size, disk_size))
    {
        return .corrupt;
    }
    return .none;
}

fn tryParseMbr(allocator: std.mem.Allocator, dev: blockdev.Device, sector_size: u64, disk_size: u64) !?[]PartitionInfo {
    if (disk_size < 512) return null;
    var mbr: [512]u8 = undefined;
    _ = dev.readAt(&mbr, 0) catch return null;
    if (mbr[510] != 0x55 or mbr[511] != 0xAA) return null;

    const max_lbas = disk_size / sector_size;
    var parts: std.ArrayList(PartitionInfo) = .empty;
    errdefer parts.deinit(allocator);

    var non_empty: usize = 0;
    var is_protective_only = true;

    for (0..4) |i| {
        const base = 446 + i * 16;
        const ptype = mbr[base + 4];
        const start_lba: u64 = std.mem.readInt(u32, mbr[base + 8 ..][0..4], .little);
        const count_lba: u64 = std.mem.readInt(u32, mbr[base + 12 ..][0..4], .little);
        if (ptype == 0 or count_lba == 0) continue;
        non_empty += 1;
        if (ptype != 0xEE) is_protective_only = false;
        if (ptype == 0xEE) continue; // Protective GPT MBR entry

        if (start_lba == 0 or start_lba > max_lbas or count_lba > max_lbas - start_lba) continue;
        const part_off = start_lba * sector_size;
        const part_len = count_lba * sector_size;
        if (part_off > disk_size or part_len > disk_size - part_off) continue;

        var info: PartitionInfo = .{
            .index = @intCast(i + 1),
            .start_lba = start_lba,
            .end_lba = start_lba + count_lba - 1,
            .offset_bytes = part_off,
            .length_bytes = part_len,
            .mbr_type = ptype,
        };
        const probe = probeBtrfsAt(dev, part_off, part_len);
        if (probe.found) {
            info.is_btrfs = true;
            info.btrfs_fsid = probe.fsid;
            info.btrfs_label_buf = probe.label_buf;
            info.btrfs_label_len = probe.label_len;
        }
        try parts.append(allocator, info);
    }

    if (non_empty == 0 or is_protective_only or parts.items.len == 0) {
        parts.deinit(allocator);
        return null;
    }
    return try parts.toOwnedSlice(allocator);
}

/// Scans `dev` for a raw Btrfs superblock and/or GPT/MBR partition table (supporting 512B and 4Kn geometries).
pub fn scanPartitions(allocator: std.mem.Allocator, dev: blockdev.Device) !PartitionScanResult {
    const disk_size = dev.size();
    const hw_sector: u64 = if (dev.sectorSize() >= 4096) 4096 else 512;

    var res: PartitionScanResult = .{
        .table_kind = .none,
        .sector_size = hw_sector,
        .disk_size = disk_size,
    };

    const raw_probe = probeBtrfsAt(dev, 0, disk_size);
    if (raw_probe.found) {
        res.raw_btrfs = true;
        res.raw_btrfs_fsid = raw_probe.fsid;
        res.raw_btrfs_label_buf = raw_probe.label_buf;
        res.raw_btrfs_label_len = raw_probe.label_len;
    }

    // Try GPT using actual device sector geometry first, then the alternate geometry (512 vs 4096) for images.
    const try_order: [2]u64 = if (hw_sector == 4096) .{ 4096, 512 } else .{ 512, 4096 };
    var saw_corrupt_gpt = false;
    for (try_order) |ss| {
        switch (try tryParseGpt(allocator, dev, ss, disk_size)) {
            .ok => |parts| {
                res.table_kind = .gpt;
                res.sector_size = ss;
                res.partitions = parts;
                return res;
            },
            .corrupt => {
                saw_corrupt_gpt = true;
            },
            .none => {},
        }
    }

    // Fall back to MBR (using actual device sector size for 4Kn compatibility).
    if (try tryParseMbr(allocator, dev, hw_sector, disk_size)) |parts| {
        res.table_kind = .mbr;
        res.sector_size = hw_sector;
        res.partitions = parts;
        return res;
    }

    if (saw_corrupt_gpt or hasProtectiveMbr(dev, disk_size)) {
        res.corrupt_gpt = true;
    }

    return res;
}

pub const SelectedSlice = struct {
    sliced: bool = false,
    part_index: u32 = 0,
    offset_bytes: u64 = 0,
    length_bytes: u64 = 0,
};

/// Resolves `-part N`:
/// - `part_num == 0`: if a raw Btrfs superblock exists at offset 0x10000, use raw device;
///   otherwise auto-select the sole Btrfs partition, or fail with `MultipleBtrfsPartitions` if >= 2 exist.
/// - `part_num > 0`: explicitly select 1-based partition `part_num`, or fail with `PartitionNotFound`.
pub fn selectPartition(allocator: std.mem.Allocator, dev: blockdev.Device, part_num: u32) (PartitionError || std.mem.Allocator.Error)!SelectedSlice {
    if (part_num == 0) {
        // Fast path: raw Btrfs image/volume (zero partition-scan overhead!).
        if (probeBtrfsAt(dev, 0, dev.size()).found) {
            return .{ .sliced = false };
        }
    }

    var scan = try scanPartitions(allocator, dev);
    defer scan.deinit(allocator);

    if (scan.corrupt_gpt) return PartitionError.InvalidPartitionTable;

    if (part_num > 0) {
        for (scan.partitions) |p| {
            if (p.index == part_num) {
                return .{
                    .sliced = true,
                    .part_index = p.index,
                    .offset_bytes = p.offset_bytes,
                    .length_bytes = p.length_bytes,
                };
            }
        }
        return PartitionError.PartitionNotFound;
    }

    var btrfs_count: usize = 0;
    var sole: ?PartitionInfo = null;
    for (scan.partitions) |p| {
        if (p.is_btrfs) {
            btrfs_count += 1;
            sole = p;
        }
    }
    if (btrfs_count == 1) {
        const p = sole.?;
        return .{
            .sliced = true,
            .part_index = p.index,
            .offset_bytes = p.offset_bytes,
            .length_bytes = p.length_bytes,
        };
    }
    if (btrfs_count > 1) return PartitionError.MultipleBtrfsPartitions;
    return .{ .sliced = false };
}

// --- Unit Tests (GPT primary/backup CRC32, MBR 512B/4Kn, auto-detect, multi-Btrfs guard, PartitionSliceDevice bounds) ---

fn writeSyntheticGptDisk(
    buf: []u8,
    sector_size: u64,
    parts: []const struct { index_0: usize, first_lba: u64, last_lba: u64, name: []const u8 },
    corrupt_primary_hdr: bool,
) void {
    @memset(buf, 0);
    const max_lbas = buf.len / sector_size;
    // Protective MBR at LBA 0
    buf[446 + 4] = 0xEE;
    std.mem.writeInt(u32, buf[446 + 8 ..][0..4], 1, .little);
    std.mem.writeInt(u32, buf[446 + 12 ..][0..4], @intCast(@min(max_lbas - 1, 0xFFFFFFFF)), .little);
    buf[510] = 0x55;
    buf[511] = 0xAA;

    const num_entries: u32 = 128;
    const entry_size: u32 = 128;
    const table_bytes: usize = num_entries * entry_size;
    const table_lbas: u64 = (table_bytes + sector_size - 1) / sector_size;

    const prim_entries_lba: u64 = 2;
    const backup_hdr_lba: u64 = max_lbas - 1;
    const backup_entries_lba: u64 = backup_hdr_lba - table_lbas;
    const first_usable: u64 = prim_entries_lba + table_lbas;
    const last_usable: u64 = backup_entries_lba - 1;

    const prim_table = buf[@intCast(prim_entries_lba * sector_size) .. @intCast(prim_entries_lba * sector_size + table_bytes)];
    for (parts) |p| {
        const base = p.index_0 * entry_size;
        // Linux filesystem GUID {0FC63DAF-8483-4772-8E79-3D69D8477DE4}
        @memcpy(prim_table[base .. base + 16], &[_]u8{ 0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47, 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4 });
        prim_table[base + 16] = @intCast(p.index_0 + 1);
        std.mem.writeInt(u64, prim_table[base + 32 ..][0..8], p.first_lba, .little);
        std.mem.writeInt(u64, prim_table[base + 40 ..][0..8], p.last_lba, .little);
        for (p.name, 0..) |ch, ci| {
            if (ci >= 35) break;
            std.mem.writeInt(u16, prim_table[base + 56 + ci * 2 ..][0..2], ch, .little);
        }
    }
    const entries_crc = Crc32Ieee.hash(prim_table);
    @memcpy(buf[@intCast(backup_entries_lba * sector_size) .. @intCast(backup_entries_lba * sector_size + table_bytes)], prim_table);

    const writeHdr = struct {
        fn call(dst: []u8, my_lba: u64, alt_lba: u64, fu: u64, lu: u64, ent_lba: u64, n_ent: u32, e_sz: u32, e_crc: u32) void {
            @memcpy(dst[0..8], gpt_signature);
            std.mem.writeInt(u32, dst[8..12], 0x00010000, .little);
            std.mem.writeInt(u32, dst[12..16], 92, .little);
            std.mem.writeInt(u64, dst[24..32], my_lba, .little);
            std.mem.writeInt(u64, dst[32..40], alt_lba, .little);
            std.mem.writeInt(u64, dst[40..48], fu, .little);
            std.mem.writeInt(u64, dst[48..56], lu, .little);
            std.mem.writeInt(u64, dst[72..80], ent_lba, .little);
            std.mem.writeInt(u32, dst[80..84], n_ent, .little);
            std.mem.writeInt(u32, dst[84..88], e_sz, .little);
            std.mem.writeInt(u32, dst[88..92], e_crc, .little);
            std.mem.writeInt(u32, dst[16..20], Crc32Ieee.hash(dst[0..92]), .little);
        }
    }.call;

    writeHdr(buf[@intCast(sector_size)..][0..92], 1, backup_hdr_lba, first_usable, last_usable, prim_entries_lba, num_entries, entry_size, entries_crc);
    writeHdr(buf[@intCast(backup_hdr_lba * sector_size)..][0..92], backup_hdr_lba, 1, first_usable, last_usable, backup_entries_lba, num_entries, entry_size, entries_crc);
    if (corrupt_primary_hdr) {
        buf[@intCast(sector_size + 20)] ^= 0xFF;
    }
}

test "partition: GPT primary/backup CRC32, Btrfs auto-detect, multi-Btrfs rejection, MBR 4Kn, and slice bounds" {
    const alloc = std.testing.allocator;
    const mkfs = @import("btrfs/mkfs.zig");

    // 1. Synthetic GPT disk (48 MiB, 512B sectors) with 2 partitions: p1 non-Btrfs, p2 Btrfs.
    const disk_size: usize = 48 * 1024 * 1024;
    const disk = try alloc.alloc(u8, disk_size);
    defer alloc.free(disk);
    writeSyntheticGptDisk(disk, 512, &.{
        .{ .index_0 = 0, .first_lba = 2048, .last_lba = 2048 + 4096 - 1, .name = "other" },
        .{ .index_0 = 1, .first_lba = 8192, .last_lba = 8192 + 65536 - 1, .name = "btrfs_main" },
    }, false);

    var md = blockdev.MemoryDevice.init(disk, 512, false);
    var p2_slice = try PartitionSliceDevice.init(md.device(), 8192 * 512, 65536 * 512);
    var opts = mkfs.defaultMkfsOptions();
    opts.label = "GPT_UNIT";
    _ = try mkfs.format(alloc, &.{p2_slice.device()}, opts);

    // Slice bounds guard must reject out-of-range read/write.
    var one: [16]u8 = undefined;
    try std.testing.expectError(blockdev.Error.OutOfBounds, p2_slice.device().readAt(&one, 65536 * 512));

    var scan = try scanPartitions(alloc, md.device());
    defer scan.deinit(alloc);
    try std.testing.expectEqual(TableKind.gpt, scan.table_kind);
    try std.testing.expectEqual(@as(usize, 2), scan.partitions.len);
    try std.testing.expect(!scan.partitions[0].is_btrfs);
    try std.testing.expect(scan.partitions[1].is_btrfs);
    try std.testing.expectEqualStrings("btrfs_main", scan.partitions[1].nameSlice());
    try std.testing.expectEqualStrings("GPT_UNIT", scan.partitions[1].btrfsLabelSlice());

    // Auto-select (-part 0) picks sole Btrfs partition #2!
    const sel_auto = try selectPartition(alloc, md.device(), 0);
    try std.testing.expect(sel_auto.sliced);
    try std.testing.expectEqual(@as(u32, 2), sel_auto.part_index);

    // Corrupt primary GPT header -> backup GPT header seamlessly recovers!
    disk[512 + 20] ^= 0xFF;
    const sel_backup = try selectPartition(alloc, md.device(), 2);
    try std.testing.expectEqual(@as(u32, 2), sel_backup.part_index);
    try std.testing.expectError(PartitionError.PartitionNotFound, selectPartition(alloc, md.device(), 9));

    // ZIG-GPT-BACKUP regression (512B): primary header intact, primary entry array corrupted -> MUST fall back to backup GPT!
    writeSyntheticGptDisk(disk, 512, &.{
        .{ .index_0 = 0, .first_lba = 2048, .last_lba = 2048 + 4096 - 1, .name = "other" },
        .{ .index_0 = 1, .first_lba = 8192, .last_lba = 8192 + 65536 - 1, .name = "btrfs_main" },
    }, false);
    _ = try mkfs.format(alloc, &.{p2_slice.device()}, opts);
    // Corrupt primary entry array at LBA 2 while leaving primary header at LBA 1 intact.
    disk[2 * 512 + 10] ^= 0xA5;
    const sel_entry_fallback_512 = try selectPartition(alloc, md.device(), 0);
    try std.testing.expect(sel_entry_fallback_512.sliced);
    try std.testing.expectEqual(@as(u32, 2), sel_entry_fallback_512.part_index);
    // Corrupt backup entry array too -> recognized corrupt GPT MUST fail with InvalidPartitionTable (never silently treated as raw!).
    const backup_entries_off_512 = (disk_size / 512 - 1 - 32) * 512;
    disk[backup_entries_off_512 + 10] ^= 0x5A;
    try std.testing.expectError(PartitionError.InvalidPartitionTable, selectPartition(alloc, md.device(), 0));

    // ZIG-GPT-BACKUP regression (4Kn): primary header intact, primary entry array corrupted -> MUST fall back to backup GPT!
    writeSyntheticGptDisk(disk, 4096, &.{
        .{ .index_0 = 0, .first_lba = 256, .last_lba = 256 + 512 - 1, .name = "other4k" },
        .{ .index_0 = 1, .first_lba = 1024, .last_lba = 1024 + 8192 - 1, .name = "btrfs_4kn" },
    }, false);
    var md_gpt_4kn = blockdev.MemoryDevice.init(disk, 4096, false);
    var p2_4kn = try PartitionSliceDevice.init(md_gpt_4kn.device(), 1024 * 4096, 8192 * 4096);
    _ = try mkfs.format(alloc, &.{p2_4kn.device()}, opts);
    disk[2 * 4096 + 12] ^= 0xFF;
    const sel_entry_fallback_4k = try selectPartition(alloc, md_gpt_4kn.device(), 0);
    try std.testing.expect(sel_entry_fallback_4k.sliced);
    try std.testing.expectEqual(@as(u32, 2), sel_entry_fallback_4k.part_index);
    const backup_entries_off_4k = (disk_size / 4096 - 1 - 4) * 4096;
    disk[backup_entries_off_4k + 12] ^= 0xFF;
    try std.testing.expectError(PartitionError.InvalidPartitionTable, selectPartition(alloc, md_gpt_4kn.device(), 0));

    // 2. Multi-Btrfs GPT disk -> -part 0 must fail with MultipleBtrfsPartitions while -part 1 / -part 2 succeed!
    writeSyntheticGptDisk(disk, 512, &.{
        .{ .index_0 = 0, .first_lba = 2048, .last_lba = 2048 + 36864 - 1, .name = "b1" },
        .{ .index_0 = 1, .first_lba = 40960, .last_lba = 40960 + 36864 - 1, .name = "b2" },
    }, false);
    var s1 = try PartitionSliceDevice.init(md.device(), 2048 * 512, 36864 * 512);
    var s2 = try PartitionSliceDevice.init(md.device(), 40960 * 512, 36864 * 512);
    _ = try mkfs.format(alloc, &.{s1.device()}, mkfs.defaultMkfsOptions());
    _ = try mkfs.format(alloc, &.{s2.device()}, mkfs.defaultMkfsOptions());
    try std.testing.expectError(PartitionError.MultipleBtrfsPartitions, selectPartition(alloc, md.device(), 0));
    try std.testing.expectEqual(@as(u32, 1), (try selectPartition(alloc, md.device(), 1)).part_index);
    try std.testing.expectEqual(@as(u32, 2), (try selectPartition(alloc, md.device(), 2)).part_index);

    // 3. MBR with 4Kn (4096-byte sector geometry) support.
    @memset(disk, 0);
    disk[446 + 4] = 0x83; // Linux
    std.mem.writeInt(u32, disk[446 + 8 ..][0..4], 256, .little); // 256 * 4096 = 1 MiB
    std.mem.writeInt(u32, disk[446 + 12 ..][0..4], 8192, .little); // 8192 * 4096 = 32 MiB
    disk[510] = 0x55;
    disk[511] = 0xAA;

    var md_4kn = blockdev.MemoryDevice.init(disk, 4096, false);
    var mbr_s = try PartitionSliceDevice.init(md_4kn.device(), 256 * 4096, 8192 * 4096);
    var opts_mbr = mkfs.defaultMkfsOptions();
    opts_mbr.label = "MBR_4KN";
    _ = try mkfs.format(alloc, &.{mbr_s.device()}, opts_mbr);

    var mscan = try scanPartitions(alloc, md_4kn.device());
    defer mscan.deinit(alloc);
    try std.testing.expectEqual(TableKind.mbr, mscan.table_kind);
    try std.testing.expectEqual(@as(u64, 4096), mscan.sector_size);
    try std.testing.expectEqual(@as(usize, 1), mscan.partitions.len);
    try std.testing.expect(mscan.partitions[0].is_btrfs);
    try std.testing.expectEqualStrings("MBR_4KN", mscan.partitions[0].btrfsLabelSlice());
}
