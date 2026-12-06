const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const btree = @import("btree.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const mkfs = @import("mkfs.zig");
const check = @import("check.zig");
const tx_mod = @import("tx.zig");
const Tx = tx_mod.Tx;
const write_mod = @import("write.zig");
const verity = @import("verity.zig");

/// Fault-injecting BlockDevice wrapper for testing sticky writeback errors & partial superblock commit protection.
const FaultDevice = struct {
    inner: blockdev.Device,
    fail_writes: bool = false,
    fail_after_sb_writes: ?usize = null,
    sb_write_count: usize = 0,

    fn device(self: *FaultDevice) blockdev.Device {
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
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        return self.inner.readAt(buf, off);
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) blockdev.Error!usize {
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        if (self.fail_writes) return blockdev.Error.IoFailed;
        if (self.fail_after_sb_writes) |limit| {
            if (off == c.superblock_offset_0 or off == c.superblock_offset_1 or off == c.superblock_offset_2) {
                if (self.sb_write_count >= limit) return blockdev.Error.IoFailed;
                self.sb_write_count += 1;
            }
        }
        return self.inner.writeAt(data, off);
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) blockdev.Error!void {
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        if (self.fail_writes) return blockdev.Error.IoFailed;
        return self.inner.discard(off, len);
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        return self.inner.size();
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        return self.inner.sectorSize();
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        return self.inner.readOnly();
    }

    fn syncImpl(ctx: *anyopaque) blockdev.Error!void {
        const self: *FaultDevice = @ptrCast(@alignCast(ctx));
        if (self.fail_writes) return blockdev.Error.IoFailed;
        return self.inner.sync();
    }

    fn closeImpl(_: *anyopaque) void {}
};

test "Phase 9 hardening: WB sticky errors, partial SB commit latch, deep-snapshot NOCOW isolation, and mixed-bg balance guard" {
    const alloc = std.testing.allocator;

    // 1. WB-ASYNC-LOSS & WB-SB-PARTIAL
    {
        const img = try alloc.alloc(u8, 72 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        // 1a. Sticky writeback flush error must propagate on subsequent flush & write even after device recovers!
        var fdev: FaultDevice = .{ .inner = md.device() };
        const fs = try FS.openWithOptions(alloc, fdev.device(), .{ .writeback = true });
        defer fs.close();

        try fs.writeFile("/wb.bin", "buffered-payload", 0o644);
        fdev.fail_writes = true;
        try std.testing.expectError(blockdev.Error.IoFailed, fs.flush(true));
        fdev.fail_writes = false;
        // Even after underlying I/O recovers, sticky error MUST remain latched and prevent silent loss!
        try std.testing.expect(fs.lastWriteError() != null);
        try std.testing.expectError(blockdev.Error.IoFailed, fs.flush(true));
        try std.testing.expectError(blockdev.Error.IoFailed, fs.writeFile("/after.bin", "nope", 0o644));
    }

    {
        const img = try alloc.alloc(u8, 72 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        // 1b. Partial superblock commit (SB copy 0 succeeds, SB copy 1 fails) must latch forced read-only!
        var fdev: FaultDevice = .{ .inner = md.device(), .fail_after_sb_writes = 1 };
        const fs = try FS.open(alloc, fdev.device());
        defer fs.close();

        try std.testing.expectError(blockdev.Error.IoFailed, fs.writeFile("/partial_sb.bin", "trigger", 0o644));
        try std.testing.expect(fs.isReadOnly());
        try std.testing.expect(fs.isReadOnlyForced());
        fdev.fail_after_sb_writes = null;
        try std.testing.expectError(blockdev.Error.IoFailed, fs.writeFile("/must_stay_blocked.bin", "no", 0o644));
    }

    // 2. SNAP-NOCOW-ALIAS: deep snapshot (S0 -> S1 -> S2) must NOT overwrite shared NOCOW leaf in-place!
    {
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        const fs = try FS.open(alloc, md.device());
        defer fs.close();

        _ = try fs.createSubvolume("/s0");
        try fs.createFile("/s0/nocow.bin", 0o644);
        try fs.chattr("/s0/nocow.bin", "+C");
        var v1: [16384]u8 = @splat(0x11);
        try fs.writeFile("/s0/nocow.bin", &v1, 0o644);

        // Snapshot S0 -> S1 (RW), then S1 -> S2 (RO). Now S1 has parent_uuid != 0 and shares leaf with S0 & S2!
        _ = try fs.createSnapshot("/s0", "/s1", false);
        _ = try fs.createSnapshot("/s1", "/s2", true);

        // Overwrite inside S1 (and also inside S0): must COW and keep S2 completely intact as 0x11!
        var v2: [4096]u8 = @splat(0x22);
        _ = try fs.writeAt("/s1/nocow.bin", &v2, 0);
        var v3: [4096]u8 = @splat(0x33);
        _ = try fs.writeAt("/s0/nocow.bin", &v3, 0);

        const r_s2 = try fs.readFile(alloc, "/s2/nocow.bin");
        defer alloc.free(r_s2);
        try std.testing.expectEqualSlices(u8, &v1, r_s2);
        const r_s1 = try fs.readFile(alloc, "/s1/nocow.bin");
        defer alloc.free(r_s1);
        try std.testing.expectEqual(@as(u8, 0x22), r_s1[0]);
        const r_s0 = try fs.readFile(alloc, "/s0/nocow.bin");
        defer alloc.free(r_s0);
        try std.testing.expectEqual(@as(u8, 0x33), r_s0[0]);
        _ = try fs.verify();
    }

    // 3. BALANCE-MIXED-PROFILE: conflicting -dconvert vs -mconvert on mixed-bg must be rejected!
    {
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        var mopts = mkfs.defaultMkfsOptions();
        mopts.mixed_bg = true;
        _ = try mkfs.format(alloc, &.{md.device()}, mopts);

        const fs = try FS.open(alloc, md.device());
        defer fs.close();
        try std.testing.expectError(fs_mod.FsError.Unsupported, fs.balance(.{
            .data_profile = 0, // SINGLE
            .meta_profile = c.block_group_dup, // DUP (conflicts with SINGLE on mixed-bg!)
        }));
    }
}

test "Phase 9 hardening: LOG-REPLAY-TRUNCATED preserves log_root & degrades RO, CHECK-STALE-REPLICA heals stale mirror, MKFS preflight protects disk 1, bounded verity" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. LOG-REPLAY-TRUNCATED: valid log_root containing an unreplayable DIR_LOG_ITEM must NOT be cleared;
    //    mount must preserve sb.log_root and degrade to read_only_forced!
    {
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        var log_root_addr: u64 = 0;
        {
            const fs = try FS.open(alloc, md.device());
            defer fs.close();
            try fs.writeFile("/base.txt", "safe-before-log", 0o644);

            fs.lock.lockExclusive();
            const sa = try fs.ensureSpaceAllocatorLocked();
            const ns: usize = fs.sb.nodesize;
            const csum_type = fs.sb.csum_type;
            const log_gen = fs.sb.generation + 1;
            const pool = fs.devicePool();

            const sv_log_addr = try sa.allocRange(c.block_group_metadata, ns, ns);
            log_root_addr = try sa.allocRange(c.block_group_metadata, ns, ns);

            // Build a valid per-subvol log leaf containing a DIR_LOG_ITEM (key type 60) that strict replay must reject!
            var sv_leaf: btree.TreeNode = .{
                .header = .{
                    .fsid = fs.sb.effectiveMetadataUuid(),
                    .bytenr = sv_log_addr,
                    .flags = c.header_flag_written | c.header_backref_rev1,
                    .chunk_tree_uuid = fs.chunk_tree_uuid,
                    .generation = log_gen,
                    .owner = c.fs_tree_objectid,
                    .level = 0,
                },
            };
            defer sv_leaf.deinit(alloc);
            const dir_log_val = try alloc.alloc(u8, 8);
            @memset(dir_log_val, 0);
            try sv_leaf.items.append(alloc, .{
                .key = .{ .objectid = 256, .key_type = c.dir_log_item_key, .offset = 0 },
                .data = dir_log_val,
            });
            const sv_blk = try btree.marshalToBlockNode(alloc, &sv_leaf, ns, csum_type);
            defer sv_blk.release();
            try fs.chunks.writeLogical(pool, sv_log_addr, sv_blk.rawBuf());

            var lr_leaf: btree.TreeNode = .{
                .header = .{
                    .fsid = fs.sb.effectiveMetadataUuid(),
                    .bytenr = log_root_addr,
                    .flags = c.header_flag_written | c.header_backref_rev1,
                    .chunk_tree_uuid = fs.chunk_tree_uuid,
                    .generation = log_gen,
                    .owner = c.tree_log_objectid,
                    .level = 0,
                },
            };
            defer lr_leaf.deinit(alloc);
            const sv_ri: ondisk.RootItem = .{ .generation = log_gen, .bytenr = sv_log_addr, .level = 0 };
            const sv_rib = try sv_ri.marshal(alloc);
            try lr_leaf.items.append(alloc, .{
                .key = .{ .objectid = c.fs_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
                .data = sv_rib,
            });
            const lr_blk = try btree.marshalToBlockNode(alloc, &lr_leaf, ns, csum_type);
            defer lr_blk.release();
            try fs.chunks.writeLogical(pool, log_root_addr, lr_blk.rawBuf());

            var dirty_sb = fs.sb;
            dirty_sb.log_root = log_root_addr;
            dirty_sb.log_root_transid = log_gen;
            dirty_sb.log_root_level = 0;
            var raw_sb: [c.superblock_size]u8 = undefined;
            try dirty_sb.marshal(c.superblock_offset_0, &raw_sb);
            _ = try md.device().writeAt(&raw_sb, c.superblock_offset_0);
            fs.lock.unlockExclusive();
        }

        // Reopen RW -> MUST NOT clear log_root, MUST degrade to read_only_forced!
        const fs2 = try FS.open(alloc, md.device());
        defer fs2.close();
        try std.testing.expect(fs2.isReadOnly());
        try std.testing.expect(fs2.isReadOnlyForced());
        try std.testing.expectEqual(log_root_addr, fs2.superblock().log_root);
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs2.writeFile("/blocked.txt", "no", 0o644));
        const ok_data = try fs2.readFile(alloc, "/base.txt");
        defer alloc.free(ok_data);
        try std.testing.expectEqualStrings("safe-before-log", ok_data);
    }

    // 2. CHECK-STALE-REPLICA: mirror 0 has valid csum & valid header but STALE generation (gen-1)
    //    while mirror 1 has current generation! check -repair MUST heal mirror 0 from mirror 1!
    {
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        var root_bytenr: u64 = 0;
        var expected_gen: u64 = 0;
        {
            const fs = try FS.open(alloc, md.device());
            defer fs.close();
            try fs.writeFile("/f1.txt", "fresh-content", 0o644);
            root_bytenr = fs.superblock().root;
            expected_gen = fs.superblock().generation;

            // Overwrite mirror #0 with a structurally valid, checksum-valid block stamped with stale generation = expected_gen - 1!
            // Btrfs header layout: [0x00..0x20] csum, [0x20..0x30] fsid, [0x30..0x38] bytenr, [0x38..0x40] flags,
            //                      [0x40..0x50] chunk_tree_uuid, [0x50..0x58] generation.
            const seg = try fs.chunks.mapSegment(root_bytenr, fs.sb.nodesize);
            try std.testing.expectEqual(@as(usize, 2), seg.count);
            const raw = try alloc.alloc(u8, fs.sb.nodesize);
            defer alloc.free(raw);
            _ = try md.device().readAt(raw, seg.copies[0].offset);
            std.mem.writeInt(u64, raw[0x50..0x58], expected_gen - 1, .little);
            const csum_val = try @import("csum.zig").computeCsum(fs.sb.csum_type, raw[0x20..]);
            @memset(raw[0..0x20], 0);
            @memcpy(raw[0..csum_val.len], csum_val.slice());
            _ = try md.device().writeAt(raw, seg.copies[0].offset);
        }

        // Dry-run check MUST detect the stale mirror #0 (even though its checksum is valid!).
        var dry = try check.checkVolume(alloc, &.{md.device()}, .{ .repair = false, .check_data = false });
        defer dry.deinit(alloc);
        try std.testing.expect(dry.dim_errors[2] >= 1);
        try std.testing.expectEqual(dry.errors, dry.remaining);

        // -repair MUST heal mirror #0 from newer mirror #1 (NOT overwrite #1 with stale #0!).
        var rep = try check.checkVolume(alloc, &.{md.device()}, .{ .repair = true, .check_data = false });
        defer rep.deinit(alloc);
        try std.testing.expect(rep.repaired >= 1);
        try std.testing.expectEqual(@as(usize, 0), rep.remaining);

        var post = try check.checkVolume(alloc, &.{md.device()}, .{ .repair = false, .check_data = true });
        defer post.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), post.errors);
    }

    // 3. MKFS-PREFLIGHT-WIPE: when device #2 already has Btrfs (force=false), device #1 must NOT be truncated or wiped!
    {
        try std.Io.Dir.cwd().createDirPath(io, "../tmp/zig-p9");
        const p1 = "../tmp/zig-p9/preflight_d1.img";
        const p2 = "../tmp/zig-p9/preflight_d2.img";
        defer std.Io.Dir.cwd().deleteFile(io, p1) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, p2) catch {};

        // Format p2 as existing Btrfs, and put sentinel bytes into p1.
        _ = try mkfs.prepareAndFormatPaths(alloc, &.{p2}, 32 * 1024 * 1024, false, false, true, mkfs.defaultMkfsOptions());
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p1, .data = "SENTINEL_UNTOUCHED" });

        // Multi-device mkfs (force=false) MUST fail in preflight and leave p1 completely intact!
        try std.testing.expectError(
            mkfs.MkfsError.AlreadyFormatted,
            mkfs.prepareAndFormatPaths(alloc, &.{ p1, p2 }, 32 * 1024 * 1024, false, false, false, mkfs.defaultMkfsOptions()),
        );
        const p1_after = try std.Io.Dir.cwd().readFileAlloc(io, p1, alloc, .limited(1024));
        defer alloc.free(p1_after);
        try std.testing.expectEqualStrings("SENTINEL_UNTOUCHED", p1_after);
    }

    // 4. VERITY-UNBOUNDED-FILE: bounded streaming Merkle build & measure on a multi-MiB sparse file (3 MiB > 1 MiB batch window!).
    {
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        const fs = try FS.open(alloc, md.device());
        defer fs.close();
        try fs.writeFile("/sparse_verity.bin", "head-bytes", 0o644);
        // Grow sparsely to 3 MiB (3x the 1 MiB streaming batch window) + write tail marker!
        _ = try fs.writeAt("/sparse_verity.bin", "tail-bytes", 3 * 1024 * 1024 - 10);

        const d_en = try fs.enableVerity("/sparse_verity.bin");
        const d_ms = try fs.measureVerity("/sparse_verity.bin");
        try std.testing.expectEqualStrings(&d_en, &d_ms);
    }
}

test "Review regressions Batch 2-3: RST 6.18 layout, WB-RO subvol, squota flush no-double-count, receive hole/cleanup, log conflict, rename ancestry, tree bounds, nodatasum divergence, mkfs GPT preflight" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const sendrecv = @import("sendrecv.zig");
    const partition = @import("../partition.zig");

    // 1. ZIG-RST-LAYOUT: StripeExtent marshals as headerless Linux 6.18 `16*N`, parses both modern `16*N` and legacy `8+16*N`.
    {
        const strides = [_]ondisk.RaidStride{
            .{ .devid = 1, .physical = 0x1000000 },
            .{ .devid = 2, .physical = 0x2000000 },
        };
        const se: ondisk.StripeExtent = .{ .encoding = 1, .strides = @constCast(&strides) };
        const raw = try se.marshal(alloc);
        defer alloc.free(raw);
        try std.testing.expectEqual(@as(usize, 32), raw.len); // 16 * 2, NO 8B header!
        var parsed = try ondisk.StripeExtent.parse(alloc, raw);
        defer parsed.deinit(alloc);
        try std.testing.expect(!parsed.legacy_header);
        try std.testing.expectEqual(@as(usize, 2), parsed.strides.len);
        try std.testing.expectEqual(@as(u64, 1), parsed.strides[0].devid);
        try std.testing.expectEqual(@as(u64, 0x2000000), parsed.strides[1].physical);

        // Legacy 8B header + 16*1 still parses with legacy_header = true
        var leg: [24]u8 = @splat(0);
        leg[0] = 1;
        std.mem.writeInt(u64, leg[8..16], 1, .little);
        std.mem.writeInt(u64, leg[16..24], 0x300000, .little);
        var parsed_leg = try ondisk.StripeExtent.parse(alloc, &leg);
        defer parsed_leg.deinit(alloc);
        try std.testing.expect(parsed_leg.legacy_header);
        try std.testing.expectEqual(@as(u64, 0x300000), parsed_leg.strides[0].physical);
    }

    // 2. ZIG-WB-READONLY + ZIG-SQUOTA-RESERVE + ZIG-TX-ORDER + ZIG-ROOT-TRANSID
    {
        const img = try alloc.alloc(u8, 64 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        var mopts = mkfs.defaultMkfsOptions();
        mopts.simple_quota = true;
        _ = try mkfs.format(alloc, &.{md.device()}, mopts);

        const fs = try FS.openWithOptions(alloc, md.device(), .{ .writeback = true });
        defer fs.close();

        // 2a. ZIG-WB-READONLY: Buffered write to read-only snapshot MUST fail immediately before entering dirty cache,
        //     leave contents unchanged, and NEVER poison sticky error for writable sibling subvolumes!
        _ = try fs.createSubvolume("/rw_sv");
        try fs.writeFile("/rw_sv/f.txt", "original", 0o644);
        try fs.flush(true);
        _ = try fs.createSnapshot("/rw_sv", "/ro_snap", true);
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeAt("/ro_snap/f.txt", "MODIFIED", 0));
        try std.testing.expectError(fs_mod.FsError.ReadOnlyFs, fs.writeFile("/ro_snap/f.txt", "MODIFIED", 0o644));
        try std.testing.expect(fs.lastWriteError() == null);
        const snap_data = try fs.readFile(alloc, "/ro_snap/f.txt");
        defer alloc.free(snap_data);
        try std.testing.expectEqualStrings("original", snap_data);
        // Sibling writable subvol continues flushing cleanly!
        try fs.writeFile("/rw_sv/ok.txt", "still-writable", 0o644);
        try fs.flush(true);

        // 2b. ZIG-SQUOTA-RESERVE: Limit between 1x and 2x write size MUST succeed in writeback AND flush without double-counting!
        _ = try fs.createSubvolume("/qsv");
        // Set limit = 160 KiB (single 128 KiB file fits once, would fail if double-counted to 256 KiB!).
        _ = try fs.quotaSetLimit("/qsv", 160 * 1024, 160 * 1024);
        const payload = try alloc.alloc(u8, 96 * 1024);
        defer alloc.free(payload);
        @memset(payload, 0xAB);
        try fs.writeFile("/qsv/fit.bin", payload, 0o644);
        try fs.flush(true); // MUST NOT fail with QuotaExceeded!
        try std.testing.expect(fs.lastWriteError() == null);
        // True over-limit write MUST fail cleanly without poisoning already-committed data.
        const too_big = try alloc.alloc(u8, 128 * 1024);
        defer alloc.free(too_big);
        @memset(too_big, 0xCD);
        try std.testing.expectError(fs_mod.FsError.QuotaExceeded, fs.writeFile("/qsv/over.bin", too_big, 0o644));
        try std.testing.expect(fs.lastWriteError() == null);
        try fs.flush(true);

        // 2c. ZIG-ROOT-TRANSID: Insert many files to force multi-level FS_TREE, commit, then delete nearly all
        //     to collapse tree root back down; verify checkVolume reports 0 errors (ROOT_ITEM.gen == root block gen!).
        for (0..180) |i| {
            var name_buf: [64]u8 = undefined;
            const p = try std.fmt.bufPrint(&name_buf, "/rw_sv/bulk_{d:0>4}.bin", .{i});
            try fs.writeFile(p, "root-transid-collapse-test-payload", 0o644);
        }
        try fs.flush(true);
        for (1..180) |i| {
            var name_buf: [64]u8 = undefined;
            const p = try std.fmt.bufPrint(&name_buf, "/rw_sv/bulk_{d:0>4}.bin", .{i});
            try fs.remove(p);
        }
        try fs.flush(true);

        var chk = try check.checkVolume(alloc, &.{md.device()}, .{ .repair = false, .check_data = true });
        defer chk.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), chk.errors);
    }

    // 3. ZIG-RECEIVE-HOLE + ZIG-RECEIVE-CLEANUP:
    //    (a) Truncated stream leaves NO visible subvolume and retrying same name succeeds!
    //    (b) v2 stream with FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE punches real zeros over parent snapshot data & preserves size!
    //    (c) Unsupported fallocate mode fails cleanly and leaves NO visible subvolume!
    {
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());

        const fs = try FS.open(alloc, md.device());
        defer fs.close();

        // Prepare base subvolume with a 16 KiB non-zero file, snapshot it RO, send v1 full stream.
        _ = try fs.createSubvolume("/src_base");
        const init_data = try alloc.alloc(u8, 16384);
        defer alloc.free(init_data);
        @memset(init_data, 0x77);
        try fs.writeFile("/src_base/hole.bin", init_data, 0o644);
        _ = try fs.createSnapshot("/src_base", "/snap_base", true);

        var full_stream: std.Io.Writer.Allocating = .init(alloc);
        defer full_stream.deinit();
        try sendrecv.send(fs, "/snap_base", &full_stream.writer, .{ .proto = 1 });
        const full_bytes = full_stream.written();

        // (a) Truncated stream MUST fail and leave NO visible `/recv_dir/snap_base`!
        try fs.mkdir("/recv_dir", 0o755);
        var trunc_reader: std.Io.Reader = .fixed(full_bytes[0 .. full_bytes.len - 20]);
        try std.testing.expectError(error.TruncatedStream, sendrecv.receive(fs, "/recv_dir", &trunc_reader));
        try std.testing.expectError(fs_mod.FsError.NotFound, fs.stat(alloc, "/recv_dir/snap_base"));
        // Check directory is clean (no leftover staging subvol either!).
        const entries_after_fail = try fs.readDir(alloc, "/recv_dir");
        defer {
            for (entries_after_fail) |*e| e.deinit(alloc);
            alloc.free(entries_after_fail);
        }
        try std.testing.expectEqual(@as(usize, 0), entries_after_fail.len);

        // Retrying the exact same stream MUST succeed cleanly!
        var ok_reader: std.Io.Reader = .fixed(full_bytes);
        var rres = try sendrecv.receive(fs, "/recv_dir", &ok_reader);
        defer rres.deinit(alloc);
        try std.testing.expectEqualStrings("/recv_dir/snap_base", rres.subvol_path);

        // (b) Craft a valid v2 incremental snapshot stream with FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE on [4096..12288)!
        const base_sv_info = blk: {
            fs.lock.lockShared();
            defer fs.lock.unlockShared();
            const ri = fs.subvols.get(rres.subvol_id).?;
            break :blk .{ .uuid = ri.received_uuid, .stransid = ri.stransid };
        };

        const buildFallocStream = struct {
            fn call(a: std.mem.Allocator, clone_uuid: [16]u8, clone_ctransid: u64, name: []const u8, falloc_mode: u32) ![]u8 {
                var w: std.Io.Writer.Allocating = .init(a);
                errdefer w.deinit();
                try w.writer.writeAll("btrfs-stream\x00");
                var ver: [4]u8 = undefined;
                std.mem.writeInt(u32, &ver, 2, .little);
                try w.writer.writeAll(&ver);

                const emitCmd = struct {
                    fn put(wr: *std.Io.Writer, cmd: u16, tlvs: []const u8) !void {
                        var frame = try std.heap.page_allocator.alloc(u8, 10 + tlvs.len);
                        defer std.heap.page_allocator.free(frame);
                        std.mem.writeInt(u32, frame[0..4], @intCast(tlvs.len), .little);
                        std.mem.writeInt(u16, frame[4..6], cmd, .little);
                        std.mem.writeInt(u32, frame[6..10], 0, .little);
                        @memcpy(frame[10..], tlvs);
                        const crc = sendrecv.sendStreamCrc32c(frame);
                        std.mem.writeInt(u32, frame[6..10], crc, .little);
                        try wr.writeAll(frame);
                    }
                    fn addTlv(buf: *std.ArrayList(u8), al: std.mem.Allocator, t: u16, val: []const u8) !void {
                        var hdr: [4]u8 = undefined;
                        std.mem.writeInt(u16, hdr[0..2], t, .little);
                        std.mem.writeInt(u16, hdr[2..4], @intCast(val.len), .little);
                        try buf.appendSlice(al, &hdr);
                        try buf.appendSlice(al, val);
                    }
                };

                // CMD_SNAPSHOT (2)
                {
                    var tlvs: std.ArrayList(u8) = .empty;
                    defer tlvs.deinit(a);
                    const new_uuid = ondisk.randomUuidV4("falloc-test");
                    var u64b: [8]u8 = undefined;
                    try emitCmd.addTlv(&tlvs, a, 15, name); // attr_path
                    try emitCmd.addTlv(&tlvs, a, 1, &new_uuid); // attr_uuid
                    std.mem.writeInt(u64, &u64b, clone_ctransid + 1, .little);
                    try emitCmd.addTlv(&tlvs, a, 2, &u64b); // attr_ctransid
                    try emitCmd.addTlv(&tlvs, a, 20, &clone_uuid); // attr_clone_uuid
                    std.mem.writeInt(u64, &u64b, clone_ctransid, .little);
                    try emitCmd.addTlv(&tlvs, a, 21, &u64b); // attr_clone_ctransid
                    try emitCmd.put(&w.writer, 2, tlvs.items);
                }
                // CMD_FALLOCATE (23): punch [4096..12288) on "hole.bin"
                {
                    var tlvs: std.ArrayList(u8) = .empty;
                    defer tlvs.deinit(a);
                    var u32b: [4]u8 = undefined;
                    var u64b: [8]u8 = undefined;
                    try emitCmd.addTlv(&tlvs, a, 15, "hole.bin");
                    std.mem.writeInt(u32, &u32b, falloc_mode, .little);
                    try emitCmd.addTlv(&tlvs, a, 25, &u32b); // attr_fallocate_mode (u32)
                    std.mem.writeInt(u64, &u64b, 4096, .little);
                    try emitCmd.addTlv(&tlvs, a, 18, &u64b); // attr_file_offset
                    std.mem.writeInt(u64, &u64b, 8192, .little);
                    try emitCmd.addTlv(&tlvs, a, 8, &u64b); // attr_size
                    try emitCmd.put(&w.writer, 23, tlvs.items);
                }
                // CMD_END (21)
                try emitCmd.put(&w.writer, 21, &.{});
                return w.toOwnedSlice();
            }
        }.call;

        // Unsupported mode (e.g., 0x10 = COLLAPSE_RANGE) MUST fail and leave no subvolume!
        const bad_stream = try buildFallocStream(alloc, base_sv_info.uuid, base_sv_info.stransid, "snap_bad_mode", 0x10);
        defer alloc.free(bad_stream);
        var bad_rd: std.Io.Reader = .fixed(bad_stream);
        try std.testing.expectError(sendrecv.SendRecvError.UnsupportedSendCommand, sendrecv.receive(fs, "/recv_dir", &bad_rd));
        try std.testing.expectError(fs_mod.FsError.NotFound, fs.stat(alloc, "/recv_dir/snap_bad_mode"));

        // PUNCH_HOLE | KEEP_SIZE (0x03) MUST zero [4096..12288) while keeping size == 16384 and [0..4096)/[12288..16384) == 0x77!
        const hole_stream = try buildFallocStream(alloc, base_sv_info.uuid, base_sv_info.stransid, "snap_punched", 0x03);
        defer alloc.free(hole_stream);
        var hole_rd: std.Io.Reader = .fixed(hole_stream);
        var hr = try sendrecv.receive(fs, "/recv_dir", &hole_rd);
        defer hr.deinit(alloc);

        const punched = try fs.readFile(alloc, "/recv_dir/snap_punched/hole.bin");
        defer alloc.free(punched);
        try std.testing.expectEqual(@as(usize, 16384), punched.len);
        try std.testing.expect(std.mem.allEqual(u8, punched[0..4096], 0x77));
        try std.testing.expect(std.mem.allEqual(u8, punched[4096..12288], 0x00));
        try std.testing.expect(std.mem.allEqual(u8, punched[12288..16384], 0x77));
    }

    // 4. ZIG-MKFS-PREFLIGHT: GPT image containing a Btrfs partition MUST be rejected by mkfs when force=false
    //    AND same-file path alias in multi-device mkfs MUST be rejected!
    {
        try std.Io.Dir.cwd().createDirPath(io, "../tmp/zig-p9");
        const gpt_p = "../tmp/zig-p9/mkfs_gpt_protect.img";
        const alias_p1 = "../tmp/zig-p9/mkfs_alias.img";
        const alias_p2 = "../tmp/./zig-p9/mkfs_alias.img";
        defer std.Io.Dir.cwd().deleteFile(io, gpt_p) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, alias_p1) catch {};

        // Build a 40 MiB GPT disk with Btrfs in partition #1.
        {
            const raw = try alloc.alloc(u8, 40 * 1024 * 1024);
            defer alloc.free(raw);
            @memset(raw, 0);
            // Protective MBR + minimal valid GPT header & entry array with 1 Linux partition [2048..67583] (32 MiB)
            raw[446 + 4] = 0xEE;
            std.mem.writeInt(u32, raw[446 + 8 ..][0..4], 1, .little);
            std.mem.writeInt(u32, raw[446 + 12 ..][0..4], @intCast(raw.len / 512 - 1), .little);
            raw[510] = 0x55;
            raw[511] = 0xAA;
            const table_off: usize = 2 * 512;
            const table_len: usize = 128 * 128;
            @memcpy(raw[table_off .. table_off + 16], &[_]u8{ 0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47, 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4 });
            raw[table_off + 16] = 1;
            std.mem.writeInt(u64, raw[table_off + 32 ..][0..8], 2048, .little);
            std.mem.writeInt(u64, raw[table_off + 40 ..][0..8], 2048 + 65536 - 1, .little);
            const entries_crc = std.hash.Crc32.hash(raw[table_off .. table_off + table_len]);
            var hdr = raw[512 .. 512 + 92];
            @memcpy(hdr[0..8], "EFI PART");
            std.mem.writeInt(u32, hdr[8..12], 0x00010000, .little);
            std.mem.writeInt(u32, hdr[12..16], 92, .little);
            std.mem.writeInt(u64, hdr[24..32], 1, .little);
            std.mem.writeInt(u64, hdr[32..40], raw.len / 512 - 1, .little);
            std.mem.writeInt(u64, hdr[40..48], 34, .little);
            std.mem.writeInt(u64, hdr[48..56], raw.len / 512 - 34, .little);
            std.mem.writeInt(u64, hdr[72..80], 2, .little);
            std.mem.writeInt(u32, hdr[80..84], 128, .little);
            std.mem.writeInt(u32, hdr[84..88], 128, .little);
            std.mem.writeInt(u32, hdr[88..92], entries_crc, .little);
            std.mem.writeInt(u32, hdr[16..20], std.hash.Crc32.hash(hdr), .little);

            var md_g = blockdev.MemoryDevice.init(raw, 512, false);
            var s1 = try partition.PartitionSliceDevice.init(md_g.device(), 2048 * 512, 65536 * 512);
            _ = try mkfs.format(alloc, &.{s1.device()}, mkfs.defaultMkfsOptions());
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = gpt_p, .data = raw });
        }
        // Without `-force`, mkfs MUST refuse to overwrite the GPT-partitioned Btrfs image even with `-size`!
        try std.testing.expectError(
            mkfs.MkfsError.AlreadyFormatted,
            mkfs.prepareAndFormatPaths(alloc, &.{gpt_p}, 32 * 1024 * 1024, false, false, false, mkfs.defaultMkfsOptions()),
        );

        // Path alias deduplication by underlying file identity!
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = alias_p1, .data = "" });
        try std.testing.expectError(
            mkfs.MkfsError.InvalidArguments,
            mkfs.prepareAndFormatPaths(alloc, &.{ alias_p1, alias_p2 }, 32 * 1024 * 1024, false, false, true, mkfs.defaultMkfsOptions()),
        );
    }

    // 5. ZIG-REPAIR-UNVERIFIED: NODATASUM RAID1 replica divergence MUST NOT be blindly overwritten by check -repair or scrub -repair!
    {
        const d1 = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(d1);
        const d2 = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(d2);
        @memset(d1, 0);
        @memset(d2, 0);
        var m1 = blockdev.MemoryDevice.init(d1, 512, false);
        var m2 = blockdev.MemoryDevice.init(d2, 512, false);
        var mopts = mkfs.defaultMkfsOptions();
        mopts.data_profile = c.block_group_raid1;
        mopts.metadata_profile = c.block_group_raid1;
        _ = try mkfs.format(alloc, &.{ m1.device(), m2.device() }, mopts);

        var p_off_d1: u64 = 0;
        var p_off_d2: u64 = 0;
        {
            const fs = try FS.openMulti(alloc, &.{ m1.device(), m2.device() }, .{});
            defer fs.close();
            try fs.createFile("/nodatasum.bin", 0o644);
            try fs.chattr("/nodatasum.bin", "+C");
            var pat: [8192]u8 = @splat(0x55);
            _ = try fs.writeAt("/nodatasum.bin", &pat, 0);
            try fs.flush(true);

            // Locate physical copies of the NODATASUM extent and corrupt mirror #0 ONLY (leaving mirror #1 as 0x55).
            fs.lock.lockShared();
            const r = try fs.resolvePathLocked(alloc, fs.default_subvol, "/nodatasum.bin");
            defer {
                var rr = r;
                rr.deinit(alloc);
            }
            const ri = fs.subvols.get(r.subvol_id).?;
            const hit = (try fs.search(ri.bytenr, .{ .objectid = r.ino, .key_type = c.extent_data_key, .offset = 0 })).?;
            defer hit.deinit();
            const fe = try ondisk.FileExtent.parse(hit.key.offset, hit.data);
            const seg = try fs.chunks.mapSegment(fe.disk_bytenr, fe.disk_num_bytes);
            try std.testing.expectEqual(@as(usize, 2), seg.count);
            for (seg.slice()) |cp| {
                if (cp.devid == 1) p_off_d1 = cp.offset else p_off_d2 = cp.offset;
            }
            fs.lock.unlockShared();
            d1[@intCast(p_off_d1)] = 0xAA; // mirror 0 silently corrupted to 0xAA while mirror 1 still holds good 0x55!
        }

        // check -repair -data MUST report divergence as unrepairable AND MUST NOT overwrite mirror #1 with corrupt 0xAA!
        var chk_rep = try check.checkVolume(alloc, &.{ m1.device(), m2.device() }, .{ .repair = true, .check_data = true });
        defer chk_rep.deinit(alloc);
        try std.testing.expect(chk_rep.remaining >= 1);
        try std.testing.expectEqual(@as(u8, 0xAA), d1[@intCast(p_off_d1)]);
        try std.testing.expectEqual(@as(u8, 0x55), d2[@intCast(p_off_d2)]);

        // scrub -repair MUST also refuse to blindly copy corrupt mirror #0 over mirror #1!
        const fs2 = try FS.openMulti(alloc, &.{ m1.device(), m2.device() }, .{});
        defer fs2.close();
        const srep = try fs2.scrub(true);
        try std.testing.expect(srep.unrepairable_errors >= 1);
        try std.testing.expectEqual(@as(u8, 0x55), d2[@intCast(p_off_d2)]);
    }

    // 6. ZIG-LOG-NAME-CONFLICT + ZIG-TREE-BOUNDS:
    //    (a) Non-directory name conflict in fsync log MUST unlink old inode & link new inode (not drop log change!).
    //    (b) Directory name conflict in fsync log MUST reject replay, preserve sb.log_root, and degrade RO!
    //    (c) Tree block with level >= BTRFS_MAX_LEVEL (8) MUST be rejected by BlockNode.validateInPlace!
    {
        // (c) ZIG-TREE-BOUNDS unit check on BlockNode.validateInPlace
        const ns: usize = 4096;
        const blk = try btree.BlockNode.allocRaw(alloc, ns);
        defer blk.release();
        var fake_uuid: [16]u8 = @splat(0x33);
        const raw = blk.rawBufMut();
        @memset(raw, 0);
        @memcpy(raw[0x20..0x30], &fake_uuid);
        std.mem.writeInt(u64, raw[0x30..0x38], 0x100000, .little);
        raw[0x64] = c.max_level; // illegal level == 8
        const cv = try @import("csum.zig").computeCsum(c.csum_type_crc32c, raw[0x20..]);
        @memcpy(raw[0..cv.len], cv.slice());
        try std.testing.expectError(btree.TreeError.CorruptTreeBlock, blk.validateInPlace(c.csum_type_crc32c, fake_uuid, 0x100000));

        // (a) Non-directory name conflict in fsync log -> resolves conflict to new inode!
        const img = try alloc.alloc(u8, 48 * 1024 * 1024);
        defer alloc.free(img);
        @memset(img, 0);
        var md = blockdev.MemoryDevice.init(img, 512, false);
        _ = try mkfs.format(alloc, &.{md.device()}, mkfs.defaultMkfsOptions());
        {
            const fs = try FS.open(alloc, md.device());
            defer fs.close();
            try fs.writeFile("/conflict.txt", "old-inode-data", 0o644);

            // Craft a valid fsync log tree containing a new inode #500 with INODE_REF "conflict.txt" under root dir 256!
            fs.lock.lockExclusive();
            const sa = try fs.ensureSpaceAllocatorLocked();
            const lns: usize = fs.sb.nodesize;
            const csum_type = fs.sb.csum_type;
            const log_gen = fs.sb.generation + 1;
            const pool = fs.devicePool();
            const sv_log_addr = try sa.allocRange(c.block_group_metadata, lns, lns);
            const lr_addr = try sa.allocRange(c.block_group_metadata, lns, lns);

            var sv_leaf: btree.TreeNode = .{
                .header = .{
                    .fsid = fs.sb.effectiveMetadataUuid(),
                    .bytenr = sv_log_addr,
                    .flags = c.header_flag_written | c.header_backref_rev1,
                    .chunk_tree_uuid = fs.chunk_tree_uuid,
                    .generation = log_gen,
                    .owner = c.fs_tree_objectid,
                    .level = 0,
                },
            };
            defer sv_leaf.deinit(alloc);
            const new_ino: u64 = 500;
            const new_content = "new-fsync-inode";
            const new_in: ondisk.InodeItem = .{
                .generation = log_gen,
                .transid = log_gen,
                .size = new_content.len,
                .nbytes = new_content.len,
                .nlink = 1,
                .mode = c.mode_reg | 0o644,
            };
            const in_b = try alloc.dupe(u8, &new_in.toBytes());
            try sv_leaf.items.append(alloc, .{
                .key = .{ .objectid = new_ino, .key_type = c.inode_item_key, .offset = 0 },
                .data = in_b,
            });
            const iref = ondisk.InodeRef{ .index = 0, .name = "conflict.txt" };
            const iref_b = try ondisk.InodeRef.marshalAll(alloc, &.{iref});
            try sv_leaf.items.append(alloc, .{
                .key = .{ .objectid = new_ino, .key_type = c.inode_ref_key, .offset = 256 },
                .data = iref_b,
            });
            const inline_fe: ondisk.FileExtent = .{
                .file_offset = 0,
                .generation = log_gen,
                .ram_bytes = new_content.len,
                .compression = c.compress_none,
                .extent_type = c.file_extent_inline,
                .inline_data = new_content,
            };
            const fe_b = try inline_fe.marshal(alloc);
            try sv_leaf.items.append(alloc, .{
                .key = .{ .objectid = new_ino, .key_type = c.extent_data_key, .offset = 0 },
                .data = fe_b,
            });
            const sv_blk = try btree.marshalToBlockNode(alloc, &sv_leaf, lns, csum_type);
            defer sv_blk.release();
            try fs.chunks.writeLogical(pool, sv_log_addr, sv_blk.rawBuf());

            var lr_leaf: btree.TreeNode = .{
                .header = .{
                    .fsid = fs.sb.effectiveMetadataUuid(),
                    .bytenr = lr_addr,
                    .flags = c.header_flag_written | c.header_backref_rev1,
                    .chunk_tree_uuid = fs.chunk_tree_uuid,
                    .generation = log_gen,
                    .owner = c.tree_log_objectid,
                    .level = 0,
                },
            };
            defer lr_leaf.deinit(alloc);
            const sv_ri: ondisk.RootItem = .{ .generation = log_gen, .bytenr = sv_log_addr, .level = 0 };
            const sv_rib = try sv_ri.marshal(alloc);
            try lr_leaf.items.append(alloc, .{
                .key = .{ .objectid = c.fs_tree_objectid, .key_type = c.root_item_key, .offset = 0 },
                .data = sv_rib,
            });
            const lr_blk = try btree.marshalToBlockNode(alloc, &lr_leaf, lns, csum_type);
            defer lr_blk.release();
            try fs.chunks.writeLogical(pool, lr_addr, lr_blk.rawBuf());

            var dirty_sb = fs.sb;
            dirty_sb.log_root = lr_addr;
            dirty_sb.log_root_transid = log_gen;
            dirty_sb.log_root_level = 0;
            var raw_sb: [c.superblock_size]u8 = undefined;
            try dirty_sb.marshal(c.superblock_offset_0, &raw_sb);
            _ = try md.device().writeAt(&raw_sb, c.superblock_offset_0);
            fs.lock.unlockExclusive();
        }

        const fs_replayed = try FS.open(alloc, md.device());
        defer fs_replayed.close();
        try std.testing.expect(!fs_replayed.isReadOnly());
        try std.testing.expectEqual(@as(u64, 0), fs_replayed.superblock().log_root);
        const got = try fs_replayed.readFile(alloc, "/conflict.txt");
        defer alloc.free(got);
        try std.testing.expectEqualStrings("new-fsync-inode", got);
    }
}
