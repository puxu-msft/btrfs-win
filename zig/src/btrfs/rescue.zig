const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const csum = @import("csum.zig");
const ondisk = @import("ondisk.zig");

pub const RescueError = error{
    NoDevices,
    NoValidSuperblock,
    FsidMismatch,
    DuplicateDevId,
    IncompleteVolume,
    UnsupportedFeature,
    ConfirmationRequired,
    ReadOnlyDevice,
};

pub const ZeroLogOptions = struct {
    dry_run: bool = false,
    confirm: bool = false,
    understand_data_loss: bool = false,
};

pub const ZeroLogReport = struct {
    fsid: [16]u8 = @splat(0),
    label_buf: [256]u8 = @splat(0),
    label_len: usize = 0,
    generation: u64 = 0,
    csum_type: u16 = 0,
    num_devices: u64 = 0,
    previous_log_root: u64 = 0,
    previous_log_root_transid: u64 = 0,
    previous_log_root_level: u8 = 0,
    already_clean: bool = false,
    dry_run: bool = false,
    target_devices: usize = 0,
    target_superblocks: usize = 0,
    devices_updated: usize = 0,
    superblocks_updated: usize = 0,

    pub fn labelSlice(self: *const ZeroLogReport) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

const MemberSlot = struct {
    dev: blockdev.Device,
    sb: ondisk.Superblock,
};

fn readBestSuperblock(dev: blockdev.Device) !ondisk.Superblock {
    var best: ?ondisk.Superblock = null;
    var buf: [c.superblock_size]u8 = undefined;
    for (c.superblock_offsets) |off| {
        if (off + c.superblock_size > dev.size()) continue;
        _ = dev.readAt(&buf, off) catch continue;
        const sb = ondisk.Superblock.parse(&buf, off) catch continue;
        if (best == null or sb.generation > best.?.generation) {
            best = sb;
        }
    }
    return best orelse RescueError.NoValidSuperblock;
}

/// Inspects all member devices of a Btrfs volume and (only when both `confirm` and
/// `understand_data_loss` are true and `dry_run` is false) zeroes `log_root`,
/// `log_root_transid`, and `log_root_level` across every superblock mirror on every
/// member device, recomputing each superblock's `csum_type` checksum with pre/post sync barriers.
pub fn zeroLog(
    allocator: std.mem.Allocator,
    devs: []const blockdev.Device,
    opts: ZeroLogOptions,
) !ZeroLogReport {
    if (devs.len == 0) return RescueError.NoDevices;

    var members = try allocator.alloc(MemberSlot, devs.len);
    defer allocator.free(members);

    var best_sb: ?ondisk.Superblock = null;
    var fsid: [16]u8 = undefined;
    var any_ro = false;

    for (devs, 0..) |dev, i| {
        if (dev.readOnly()) any_ro = true;
        const sb = try readBestSuperblock(dev);
        if (i == 0) {
            fsid = sb.fsid;
        } else if (!std.mem.eql(u8, &sb.fsid, &fsid)) {
            return RescueError.FsidMismatch;
        }
        for (0..i) |prev| {
            if (members[prev].sb.dev_item.devid == sb.dev_item.devid) {
                return RescueError.DuplicateDevId;
            }
        }
        members[i] = .{ .dev = dev, .sb = sb };
        if (best_sb == null or sb.generation > best_sb.?.generation or
            (sb.generation == best_sb.?.generation and sb.dev_item.devid < best_sb.?.dev_item.devid))
        {
            best_sb = sb;
        }
    }

    // Sort members by ascending DevID for deterministic superblock update order.
    std.mem.sort(MemberSlot, members, {}, struct {
        fn lt(_: void, a: MemberSlot, b: MemberSlot) bool {
            return a.sb.dev_item.devid < b.sb.dev_item.devid;
        }
    }.lt);

    const auth_sb = best_sb.?;
    if (@as(u64, members.len) != auth_sb.num_devices) {
        return RescueError.IncompleteVolume;
    }
    if ((auth_sb.incompat_flags & ~c.incompat_flags_supported) != 0) {
        return RescueError.UnsupportedFeature;
    }
    if ((auth_sb.compat_ro_flags & ~c.compat_ro_flags_known) != 0) {
        return RescueError.UnsupportedFeature;
    }
    _ = csum.csumSize(auth_sb.csum_type) catch return RescueError.UnsupportedFeature;

    var rep: ZeroLogReport = .{
        .fsid = auth_sb.fsid,
        .generation = auth_sb.generation,
        .csum_type = auth_sb.csum_type,
        .num_devices = auth_sb.num_devices,
        .previous_log_root = auth_sb.log_root,
        .previous_log_root_transid = auth_sb.log_root_transid,
        .previous_log_root_level = auth_sb.log_root_level,
        .dry_run = opts.dry_run,
        .target_devices = members.len,
    };
    const lbl = auth_sb.labelSlice();
    @memcpy(rep.label_buf[0..lbl.len], lbl);
    rep.label_len = lbl.len;

    var has_non_zero_log = auth_sb.log_root != 0 or auth_sb.log_root_transid != 0 or auth_sb.log_root_level != 0;
    var buf: [c.superblock_size]u8 = undefined;
    for (members) |m| {
        const dev_size = m.dev.size();
        for (c.superblock_offsets) |sb_off| {
            if (sb_off + c.superblock_size > dev_size) continue;
            rep.target_superblocks += 1;
            _ = m.dev.readAt(&buf, sb_off) catch continue;
            if (ondisk.Superblock.parse(&buf, sb_off)) |mirror_sb| {
                if (mirror_sb.log_root != 0 or mirror_sb.log_root_transid != 0 or mirror_sb.log_root_level != 0) {
                    has_non_zero_log = true;
                    if (rep.previous_log_root == 0 and mirror_sb.log_root != 0) {
                        rep.previous_log_root = mirror_sb.log_root;
                        rep.previous_log_root_transid = mirror_sb.log_root_transid;
                        rep.previous_log_root_level = mirror_sb.log_root_level;
                    }
                }
            } else |_| {}
        }
    }

    if (!has_non_zero_log) {
        rep.already_clean = true;
        return rep;
    }
    if (opts.dry_run) {
        return rep;
    }
    if (!opts.confirm or !opts.understand_data_loss) {
        return RescueError.ConfirmationRequired;
    }
    if (any_ro) {
        return RescueError.ReadOnlyDevice;
    }

    // Barrier 1: flush all member devices before rewriting superblocks.
    for (members) |m| {
        try m.dev.sync();
    }

    var clean_sb = auth_sb;
    clean_sb.log_root = 0;
    clean_sb.log_root_transid = 0;
    clean_sb.log_root_level = 0;

    var raw_sb: [c.superblock_size]u8 = undefined;
    for (members) |m| {
        var dev_sb = clean_sb;
        dev_sb.dev_item = m.sb.dev_item;
        const dev_size = m.dev.size();
        var wrote_member = false;

        // Write backup mirrors first, then primary (0x10000) last.
        var idx = c.superblock_offsets.len;
        while (idx > 0) {
            idx -= 1;
            const sb_off = c.superblock_offsets[idx];
            if (sb_off + c.superblock_size > dev_size) continue;
            try dev_sb.marshal(sb_off, &raw_sb);
            _ = try m.dev.writeAt(&raw_sb, sb_off);
            rep.superblocks_updated += 1;
            wrote_member = true;
        }
        if (wrote_member) rep.devices_updated += 1;
    }

    // Barrier 2: durably sync all updated superblocks across all members.
    for (members) |m| {
        try m.dev.sync();
    }
    return rep;
}
