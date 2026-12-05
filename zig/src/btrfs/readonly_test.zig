const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const chunk = @import("chunk.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;

fn sha256Hex(data: []const u8, out: *[64]u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

fn fixturesDir() []const u8 {
    // Tests run from zig/ cwd; golden fixtures live at ../tests/fixtures
    return "..\\tests\\fixtures";
}

fn walkPaths(
    allocator: std.mem.Allocator,
    fs: *FS,
    rel: []const u8,
    actual: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    const p = if (rel.len == 0)
        try allocator.dupe(u8, "/")
    else
        try std.fmt.allocPrint(allocator, "/{s}", .{rel});
    defer allocator.free(p);

    const entries = try fs.readDir(allocator, p);
    defer fs_mod.freeDirEntries(allocator, entries);

    for (entries) |e| {
        const child = if (rel.len == 0)
            try allocator.dupe(u8, e.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel, e.name });
        {
            errdefer allocator.free(child);
            if (try actual.fetchPut(allocator, child, {})) |old| {
                allocator.free(old.key);
            }
        }
        if (e.file_type == c.ft_dir or e.is_subvol) {
            try walkPaths(allocator, fs, child, actual);
        }
    }
}

test "ReadOnly all 10 golden fixtures against manifest.json" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const manifest_path = try std.fmt.allocPrint(alloc, "{s}\\manifest.json", .{fixturesDir()});
    defer alloc.free(manifest_path);

    const manifest_raw = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, alloc, .limited(16 * 1024 * 1024)) catch {
        return error.SkipZigTest;
    };
    defer alloc.free(manifest_raw);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, manifest_raw, .{});
    defer parsed.deinit();

    const images_obj = parsed.value.object.get("images").?.object;
    try std.testing.expectEqual(@as(usize, 10), images_obj.count());

    var img_it = images_obj.iterator();
    while (img_it.next()) |img_entry| {
        const spec = img_entry.value_ptr.*.object;
        const file_name = spec.get("file").?.string;
        const subvolumes = spec.get("subvolumes").?.array;
        const entries = spec.get("entries").?.array;

        const img_path = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ fixturesDir(), file_name });
        defer alloc.free(img_path);

        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, true);
        defer dev_holder.close();

        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        // 1. Full filesystem verify (all tree blocks + csums + compressed extents)
        const rep = try fs.verify();
        try std.testing.expect(rep.tree_blocks_checked > 0);

        // 2. StatFS & BlockGroups
        const stfs = fs.statFS();
        try std.testing.expect(stfs.total_bytes > 0);
        try std.testing.expect(stfs.sector_size > 0);
        try std.testing.expect(stfs.node_size > 0);

        const bgs = try fs.blockGroups(alloc);
        defer alloc.free(bgs);
        try std.testing.expect(bgs.len > 0);

        // 3. Subvolumes count
        const svs = try fs.listSubvolumes(alloc);
        defer fs_mod.freeSubvolInfos(alloc, svs);
        try std.testing.expectEqual(subvolumes.items.len, svs.len);

        // 4. Recursive ReadDir walk vs manifest entries
        var actual_paths: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var kit = actual_paths.keyIterator();
            while (kit.next()) |k| alloc.free(k.*);
            actual_paths.deinit(alloc);
        }
        try walkPaths(alloc, fs, "", &actual_paths);
        try std.testing.expectEqual(entries.items.len, actual_paths.count());

        for (entries.items) |ent_val| {
            const ent = ent_val.object;
            const rel_path = ent.get("path").?.string;
            const ent_type = ent.get("type").?.string;
            try std.testing.expect(actual_paths.contains(rel_path));

            const abs_path = try std.fmt.allocPrint(alloc, "/{s}", .{rel_path});
            defer alloc.free(abs_path);

            var fi = try fs.stat(alloc, abs_path);
            defer fi.deinit(alloc);

            if (std.mem.eql(u8, ent_type, "dir")) {
                try std.testing.expect(fi.isDir());
            } else if (std.mem.eql(u8, ent_type, "symlink")) {
                try std.testing.expect(fi.isSymlink());
                const target = try fs.readLink(alloc, abs_path);
                defer alloc.free(target);
                try std.testing.expectEqualStrings(ent.get("target").?.string, target);
            } else if (std.mem.eql(u8, ent_type, "file")) {
                try std.testing.expect(fi.isRegular());
                const expected_size: u64 = @intCast(ent.get("size").?.integer);
                try std.testing.expectEqual(expected_size, fi.size);
                if (ent.get("nlink")) |nl| {
                    try std.testing.expectEqual(@as(u32, @intCast(nl.integer)), fi.nlink);
                }

                const data = try fs.readFile(alloc, abs_path);
                defer alloc.free(data);
                try std.testing.expectEqual(expected_size, data.len);

                var hex_buf: [64]u8 = undefined;
                const got_hex = sha256Hex(data, &hex_buf);
                try std.testing.expectEqualStrings(ent.get("sha256").?.string, got_hex);

                // Unaligned mid-file ReadAt verification on larger files
                if (data.len >= 10000) {
                    const off: u64 = 4093;
                    var slice_buf: [5000]u8 = undefined;
                    const res = try fs.readAt(abs_path, &slice_buf, off);
                    try std.testing.expectEqualSlices(u8, data[@intCast(off) .. @intCast(off + res.bytes_read)], slice_buf[0..res.bytes_read]);
                }
            }
        }
    }
}

test "DUP mirror recovery and backup superblock fallback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const img_path = try std.fmt.allocPrint(alloc, "{s}\\default_crc32c.img", .{fixturesDir()});
    defer alloc.free(img_path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, img_path, alloc, .limited(256 * 1024 * 1024)) catch {
        return error.SkipZigTest;
    };
    defer alloc.free(raw);

    var mem_dev = blockdev.MemoryDevice.init(raw, 512, false);
    const dev = mem_dev.device();

    const fs = try FS.open(alloc, dev);
    defer fs.close();

    // Corrupt primary superblock magic -> fallback to backup superblock at 64 MiB
    var saved_magic: [16]u8 = undefined;
    _ = try dev.readAt(&saved_magic, c.superblock_offset_0 + 0x40);
    const zeros: [16]u8 = @splat(0);
    _ = try dev.writeAt(&zeros, c.superblock_offset_0 + 0x40);

    {
        const fs2 = try FS.open(alloc, dev);
        defer fs2.close();
        try std.testing.expectEqual(c.superblock_offset_1, fs2.superblock().bytenr);
    }

    // Restore primary superblock
    _ = try dev.writeAt(&saved_magic, c.superblock_offset_0 + 0x40);

    // Corrupt stripe 0 of root tree block -> DUP mirror recovery via stripe 1 (RO mode preserves bad stripe 0)
    const mapping = try fs.chunks.mapSegment(fs.sb.root, fs.sb.nodesize);
    if (mapping.count == 2) {
        var orig: [64]u8 = undefined;
        _ = try dev.readAt(&orig, mapping.copies[0].offset + 128);
        var bad: [64]u8 = undefined;
        for (orig, 0..) |b, i| bad[i] = b ^ 0xff;
        _ = try dev.writeAt(&bad, mapping.copies[0].offset + 128);

        {
            var ro_dev = blockdev.MemoryDevice.init(raw, 512, true);
            const fs3 = try FS.open(alloc, ro_dev.device());
            defer fs3.close();
            const small = try fs3.readFile(alloc, "/small.txt");
            defer alloc.free(small);
            try std.testing.expect(small.len > 0);
        }

        // Corrupt stripe 1 too -> must fail with checksum error
        _ = try dev.writeAt(&bad, mapping.copies[1].offset + 128);
        try std.testing.expectError(error.ChecksumMismatch, FS.open(alloc, dev));
    }
}
