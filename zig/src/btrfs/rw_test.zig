const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const wsl_test_util = @import("wsl_test_util.zig");

const VerifyEntry = struct {
    path: []const u8,
    kind: enum { file, dir, symlink },
    size: u64 = 0,
    sha256: []const u8 = "",
    target: []const u8 = "",
};

fn sha256HexAlloc(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const out = try allocator.alloc(u8, 64);
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

fn deterministicPayload(allocator: std.mem.Allocator, seed: []const u8, length: usize) ![]u8 {
    const out = try allocator.alloc(u8, length);
    var pos: usize = 0;
    var counter: usize = 0;
    var msg_buf: [128]u8 = undefined;
    while (pos < length) : (counter += 1) {
        const msg = std.fmt.bufPrint(&msg_buf, "{s}:{d}", .{ seed, counter }) catch unreachable;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(msg, &digest, .{});
        const take = @min(digest.len, length - pos);
        @memcpy(out[pos .. pos + take], digest[0..take]);
        pos += take;
    }
    return out;
}

fn copyFixtureToTmp(allocator: std.mem.Allocator, io: std.Io, fixture_name: []const u8, out_name: []const u8) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, "..\\tmp\\zig-test");

    const src_path = try std.fmt.allocPrint(allocator, "..\\tests\\fixtures\\{s}", .{fixture_name});
    defer allocator.free(src_path);

    const dst_path = try std.fmt.allocPrint(allocator, "..\\tmp\\zig-test\\{s}", .{out_name});
    errdefer allocator.free(dst_path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, src_path, allocator, .limited(256 * 1024 * 1024)) catch {
        return error.SkipZigTest;
    };
    defer allocator.free(raw);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_path, .data = raw });
    return dst_path;
}

fn writeManifestJson(allocator: std.mem.Allocator, io: std.Io, path: []const u8, entries: []const VerifyEntry, exact: bool) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n  \"exact\": ");
    try buf.appendSlice(allocator, if (exact) "true" else "false");
    try buf.appendSlice(allocator, ",\n  \"entries\": [\n");
    for (entries, 0..) |e, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ",\n");
        switch (e.kind) {
            .dir => {
                const line = try std.fmt.allocPrint(allocator, "    {{\"path\": \"{s}\", \"type\": \"dir\"}}", .{e.path});
                defer allocator.free(line);
                try buf.appendSlice(allocator, line);
            },
            .symlink => {
                const line = try std.fmt.allocPrint(allocator, "    {{\"path\": \"{s}\", \"type\": \"symlink\", \"target\": \"{s}\"}}", .{ e.path, e.target });
                defer allocator.free(line);
                try buf.appendSlice(allocator, line);
            },
            .file => {
                const line = try std.fmt.allocPrint(
                    allocator,
                    "    {{\"path\": \"{s}\", \"type\": \"file\", \"size\": {d}, \"sha256\": \"{s}\"}}",
                    .{ e.path, e.size, e.sha256 },
                );
                defer allocator.free(line);
                try buf.appendSlice(allocator, line);
            },
        }
    }
    try buf.appendSlice(allocator, "\n  ]\n}\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}

fn verifyWithLinuxOracle(
    allocator: std.mem.Allocator,
    io: std.Io,
    img_path: []const u8,
    manifest_path: []const u8,
    entries: []const VerifyEntry,
    exact: bool,
    rw_probe: bool,
) !void {
    try wsl_test_util.requireWslUbuntu2404Btrfs(allocator, io);
    try writeManifestJson(allocator, io, manifest_path, entries, exact);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "powershell.exe",
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        "..\\tests\\golden.ps1",
        "-Action",
        "verify",
        "-ImagePath",
        img_path,
        "-ManifestPath",
        manifest_path,
    });
    if (rw_probe) try argv.append(allocator, "-RwProbe");

    const res = try std.process.run(allocator, io, .{ .argv = argv.items });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (!res.term.success()) {
        std.debug.print("Linux oracle FAILED for {s}:\nSTDOUT:\n{s}\nSTDERR:\n{s}\n", .{ img_path, res.stdout, res.stderr });
        return error.LinuxOracleVerificationFailed;
    }
}

test "COW ReadWrite across default, block-group-tree, and classic v1 layouts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslUbuntu2404Btrfs(alloc, io);

    const LayoutCase = struct {
        name: []const u8,
        fixture: []const u8,
        init_bytes: []const u8,
    };
    const cases = [_]LayoutCase{
        .{ .name = "default_fst", .fixture = "rw_base_default.img", .init_bytes = "initial readme\n" },
        .{ .name = "block_group_tree", .fixture = "rw_base_bgt.img", .init_bytes = "initial bgt readme\n" },
        .{ .name = "classic_v1", .fixture = "rw_base_classic.img", .init_bytes = "initial classic readme\n" },
    };

    for (cases) |tc| {
        const out_name = try std.fmt.allocPrint(alloc, "layout_{s}.img", .{tc.name});
        defer alloc.free(out_name);
        const img_path = try copyFixtureToTmp(alloc, io, tc.fixture, out_name);
        defer alloc.free(img_path);

        const small_data = "hello from Zig COW engine!\n";
        const seed_large = try std.fmt.allocPrint(alloc, "large_{s}", .{tc.name});
        defer alloc.free(seed_large);
        const large_data = try deterministicPayload(alloc, seed_large, 256 * 1024 + 123);
        defer alloc.free(large_data);

        const patch = try deterministicPayload(alloc, "patch_mid", 7000);
        defer alloc.free(patch);
        const patch_off: u64 = 65536 + 500;

        const expected_large = try alloc.dupe(u8, large_data);
        defer alloc.free(expected_large);
        @memcpy(expected_large[@intCast(patch_off) .. @intCast(patch_off + patch.len)], patch);

        const promo_data = try deterministicPayload(alloc, "promo", 5000);
        defer alloc.free(promo_data);
        const expected_promo = try std.mem.concat(alloc, u8, &.{ "tiny", promo_data });
        defer alloc.free(expected_promo);

        const sparse_head = try deterministicPayload(alloc, "sp_head", 4096);
        defer alloc.free(sparse_head);
        const sparse_mid = try deterministicPayload(alloc, "sp_mid", 8192);
        defer alloc.free(sparse_mid);
        const expected_sparse = try alloc.alloc(u8, 204800);
        defer alloc.free(expected_sparse);
        @memset(expected_sparse, 0);
        @memcpy(expected_sparse[0..sparse_head.len], sparse_head);
        @memcpy(expected_sparse[131072 .. 131072 + sparse_mid.len], sparse_mid);

        const trunc_src = try alloc.alloc(u8, 20000);
        defer alloc.free(trunc_src);
        @memset(trunc_src, 'A');
        const expected_trunc = try alloc.alloc(u8, 12000);
        defer alloc.free(expected_trunc);
        @memset(expected_trunc, 0);
        @memcpy(expected_trunc[0..5000], trunc_src[0..5000]);

        const expected_init = try std.mem.concat(alloc, u8, &.{ tc.init_bytes, "APPENDED\n" });
        defer alloc.free(expected_init);

        const fixed_time: ondisk.Timespec = .{ .sec = 1781526600, .nsec = 0 }; // 2026-06-15T12:30:00Z

        {
            var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
            defer dev_holder.close();
            const fs = try FS.open(alloc, dev_holder.device());
            defer fs.close();

            try fs.createFile("/empty_new.txt", 0o644);
            try fs.writeFile("/inline_new.txt", small_data, 0o644);
            try fs.writeFile("/large.bin", large_data, 0o644);
            _ = try fs.writeAt("/large.bin", patch, patch_off);

            // Inline -> regular promotion
            try fs.writeFile("/promoted.bin", "tiny", 0o644);
            _ = try fs.writeAt("/promoted.bin", promo_data, 4);

            // Sparse write + grow
            try fs.createFile("/sparse_cow.bin", 0o644);
            _ = try fs.writeAt("/sparse_cow.bin", sparse_head, 0);
            _ = try fs.writeAt("/sparse_cow.bin", sparse_mid, 131072);
            try fs.truncate("/sparse_cow.bin", 204800);

            // Truncate shrink mid-sector + re-grow
            try fs.writeFile("/trunc_test.bin", trunc_src, 0o644);
            try fs.truncate("/trunc_test.bin", 5000);
            try fs.truncate("/trunc_test.bin", 12000);

            // Nested mkdir & non-empty dir rejection
            try fs.mkdir("/work", 0o755);
            try fs.mkdir("/work/sub", 0o755);
            try fs.writeFile("/work/sub/temp.txt", "temporary", 0o644);
            try std.testing.expectError(fs_mod.FsError.NotEmpty, fs.remove("/work/sub"));

            // Rename cross-dir overwrite + same-dir rename
            try fs.writeFile("/work/victim.txt", "old victim payload", 0o644);
            try fs.rename("/work/sub/temp.txt", "/work/victim.txt");
            try fs.rename("/work/victim.txt", "/work/renamed.txt");
            try fs.remove("/work/sub");

            // Modify existing Linux-created file + remove dir
            _ = try fs.writeAt("/init.txt", "APPENDED\n", tc.init_bytes.len);
            try fs.remove("/existing_dir/child.txt");
            try fs.remove("/existing_dir");

            // Symlink, Chmod, SetTimes
            try fs.symlink("work/renamed.txt", "/link_to_renamed");
            try fs.chmod("/inline_new.txt", 0o600);
            try fs.setTimes("/inline_new.txt", fixed_time, fixed_time, fixed_time);
        }

        // Reopen RO and self-verify
        {
            var ro_dev = try blockdev.OpenedDevice.open(alloc, img_path, true);
            defer ro_dev.close();
            const ro_fs = try FS.open(alloc, ro_dev.device());
            defer ro_fs.close();

            _ = try ro_fs.verify();
            var st = try ro_fs.stat(alloc, "/inline_new.txt");
            defer st.deinit(alloc);
            try std.testing.expectEqual(@as(u32, 0o600), st.mode & 0o777);
            try std.testing.expect(st.mtime.eql(fixed_time));
        }

        const h_empty = try sha256HexAlloc(alloc, "");
        defer alloc.free(h_empty);
        const h_init = try sha256HexAlloc(alloc, expected_init);
        defer alloc.free(h_init);
        const h_small = try sha256HexAlloc(alloc, small_data);
        defer alloc.free(h_small);
        const h_large = try sha256HexAlloc(alloc, expected_large);
        defer alloc.free(h_large);
        const h_promo = try sha256HexAlloc(alloc, expected_promo);
        defer alloc.free(h_promo);
        const h_sparse = try sha256HexAlloc(alloc, expected_sparse);
        defer alloc.free(h_sparse);
        const h_trunc = try sha256HexAlloc(alloc, expected_trunc);
        defer alloc.free(h_trunc);
        const h_temp = try sha256HexAlloc(alloc, "temporary");
        defer alloc.free(h_temp);

        const entries = [_]VerifyEntry{
            .{ .path = "empty_new.txt", .kind = .file, .size = 0, .sha256 = h_empty },
            .{ .path = "init.txt", .kind = .file, .size = expected_init.len, .sha256 = h_init },
            .{ .path = "inline_new.txt", .kind = .file, .size = small_data.len, .sha256 = h_small },
            .{ .path = "large.bin", .kind = .file, .size = expected_large.len, .sha256 = h_large },
            .{ .path = "link_to_renamed", .kind = .symlink, .target = "work/renamed.txt" },
            .{ .path = "promoted.bin", .kind = .file, .size = expected_promo.len, .sha256 = h_promo },
            .{ .path = "sparse_cow.bin", .kind = .file, .size = expected_sparse.len, .sha256 = h_sparse },
            .{ .path = "trunc_test.bin", .kind = .file, .size = expected_trunc.len, .sha256 = h_trunc },
            .{ .path = "work", .kind = .dir },
            .{ .path = "work/renamed.txt", .kind = .file, .size = 9, .sha256 = h_temp },
        };

        const mpath = try std.fmt.allocPrint(alloc, "..\\tmp\\zig-test\\layout_{s}.json", .{tc.name});
        defer alloc.free(mpath);
        try verifyWithLinuxOracle(alloc, io, img_path, mpath, &entries, true, true);
    }
}

test "COW B-tree 220-file split/merge/collapse and 10 MiB dynamic DATA chunk allocation" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslUbuntu2404Btrfs(alloc, io);

    const img_path = try copyFixtureToTmp(alloc, io, "rw_base_default.img", "stress_btree_chunk.img");
    defer alloc.free(img_path);

    const big_data = try deterministicPayload(alloc, "big_10m", 10 * 1024 * 1024);
    defer alloc.free(big_data);

    {
        var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
        defer dev_holder.close();
        const fs = try FS.open(alloc, dev_holder.device());
        defer fs.close();

        try fs.mkdir("/stress", 0o755);
        var name_buf: [64]u8 = undefined;
        var pay_buf: [96]u8 = undefined;
        for (0..220) |i| {
            const name = std.fmt.bufPrint(&name_buf, "/stress/item_{d:0>4}.txt", .{i}) catch unreachable;
            const payload = std.fmt.bufPrint(&pay_buf, "payload-{d:0>4}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .{i}) catch unreachable;
            try fs.writeFile(name, payload, 0o644);
        }

        // Verify FS_TREE split to multi-level B-tree (level >= 1)
        const fs_root_item = fs.subvols.get(c.fs_tree_objectid).?;
        try std.testing.expect(fs_root_item.level >= 1);

        // Delete 200 of 220 files to exercise leaf merging & root collapse
        for (0..200) |i| {
            const name = std.fmt.bufPrint(&name_buf, "/stress/item_{d:0>4}.txt", .{i}) catch unreachable;
            try fs.remove(name);
        }

        // Write 10 MiB file -> forces dynamic DATA chunk allocation
        const chunks_before = fs.chunks.chunks.items.len;
        try fs.writeFile("/big_10m.bin", big_data, 0o644);
        try std.testing.expect(fs.chunks.chunks.items.len > chunks_before);

        _ = try fs.verify();
    }

    var entries: std.ArrayList(VerifyEntry) = .empty;
    defer entries.deinit(alloc);
    var owned_strings: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_strings.items) |s| alloc.free(s);
        owned_strings.deinit(alloc);
    }

    const h_big = try sha256HexAlloc(alloc, big_data);
    try owned_strings.append(alloc, h_big);
    const h_child = try sha256HexAlloc(alloc, "existing child\n");
    try owned_strings.append(alloc, h_child);
    const h_init = try sha256HexAlloc(alloc, "initial readme\n");
    try owned_strings.append(alloc, h_init);

    try entries.appendSlice(alloc, &.{
        .{ .path = "big_10m.bin", .kind = .file, .size = big_data.len, .sha256 = h_big },
        .{ .path = "existing_dir", .kind = .dir },
        .{ .path = "existing_dir/child.txt", .kind = .file, .size = 15, .sha256 = h_child },
        .{ .path = "init.txt", .kind = .file, .size = 15, .sha256 = h_init },
        .{ .path = "stress", .kind = .dir },
    });

    for (200..220) |i| {
        const p = try std.fmt.allocPrint(alloc, "stress/item_{d:0>4}.txt", .{i});
        try owned_strings.append(alloc, p);
        const pay = try std.fmt.allocPrint(alloc, "payload-{d:0>4}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .{i});
        defer alloc.free(pay);
        const h = try sha256HexAlloc(alloc, pay);
        try owned_strings.append(alloc, h);
        try entries.append(alloc, .{ .path = p, .kind = .file, .size = pay.len, .sha256 = h });
    }

    try verifyWithLinuxOracle(alloc, io, img_path, "..\\tmp\\zig-test\\stress_btree_chunk.json", entries.items, true, true);
}

test "COW all 4 checksum types and zlib/zstd/lzo compressed partial overwrite" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    try wsl_test_util.requireWslUbuntu2404Btrfs(alloc, io);

    for ([_][]const u8{ "csum_xxhash.img", "csum_sha256.img", "csum_blake2.img" }) |csum_img| {
        const out_name = try std.fmt.allocPrint(alloc, "rw_{s}", .{csum_img});
        defer alloc.free(out_name);
        const img_path = try copyFixtureToTmp(alloc, io, csum_img, out_name);
        defer alloc.free(img_path);

        const seed = try std.fmt.allocPrint(alloc, "csum_write_{s}", .{csum_img});
        defer alloc.free(seed);
        const payload = try deterministicPayload(alloc, seed, 64 * 1024);
        defer alloc.free(payload);

        {
            var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
            defer dev_holder.close();
            const fs = try FS.open(alloc, dev_holder.device());
            defer fs.close();

            try fs.writeFile("/zig_written.bin", payload, 0o644);
            if (std.mem.eql(u8, csum_img, "csum_sha256.img")) {
                const readback = try fs.readFile(alloc, "/zig_written.bin");
                defer alloc.free(readback);
                try std.testing.expectEqualSlices(u8, payload, readback);

                const last_sector = payload[payload.len - 4096 ..];
                @memset(last_sector, 0);
                _ = try fs.writeAt("/zig_written.bin", last_sector, payload.len - 4096);
                var info = try fs.stat(alloc, "/zig_written.bin");
                defer info.deinit(alloc);
                try std.testing.expectEqual(@as(u64, payload.len), info.size);
                try std.testing.expectEqual(@as(u64, payload.len - 4096), info.nbytes);
            }
            try fs.remove("/hard_b.txt");
            _ = try fs.verify();
        }

        const h_pay = try sha256HexAlloc(alloc, payload);
        defer alloc.free(h_pay);
        const h_hard = try sha256HexAlloc(alloc, "shared inode hardlink content\n");
        defer alloc.free(h_hard);

        const entries = [_]VerifyEntry{
            .{ .path = "zig_written.bin", .kind = .file, .size = payload.len, .sha256 = h_pay },
            .{ .path = "hard_a.txt", .kind = .file, .size = 30, .sha256 = h_hard },
        };
        const mpath = try std.fmt.allocPrint(alloc, "..\\tmp\\zig-test\\rw_{s}.json", .{csum_img});
        defer alloc.free(mpath);
        try verifyWithLinuxOracle(alloc, io, img_path, mpath, &entries, false, true);
    }

    // Partial COW overwrite in the middle of Linux-compressed zlib, zstd, and lzo files
    {
        const img_path = try copyFixtureToTmp(alloc, io, "compressed.img", "rw_compressed.img");
        defer alloc.free(img_path);

        var entries: std.ArrayList(VerifyEntry) = .empty;
        defer entries.deinit(alloc);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |s| alloc.free(s);
            owned.deinit(alloc);
        }

        {
            var dev_holder = try blockdev.OpenedDevice.open(alloc, img_path, false);
            defer dev_holder.close();
            const fs = try FS.open(alloc, dev_holder.device());
            defer fs.close();

            for ([_][]const u8{ "zlib", "zstd", "lzo" }) |algo| {
                const abs_p = try std.fmt.allocPrint(alloc, "/{s}/large_text.txt", .{algo});
                defer alloc.free(abs_p);
                const rel_p = try std.fmt.allocPrint(alloc, "{s}/large_text.txt", .{algo});
                try owned.append(alloc, rel_p);

                const orig = try fs.readFile(alloc, abs_p);
                defer alloc.free(orig);

                const seed = try std.fmt.allocPrint(alloc, "comp_patch_{s}", .{algo});
                defer alloc.free(seed);
                const patch = try deterministicPayload(alloc, seed, 10000);
                defer alloc.free(patch);

                _ = try fs.writeAt(abs_p, patch, 20000);

                const expected = try alloc.dupe(u8, orig);
                defer alloc.free(expected);
                @memcpy(expected[20000 .. 20000 + patch.len], patch);

                const h = try sha256HexAlloc(alloc, expected);
                try owned.append(alloc, h);
                try entries.append(alloc, .{
                    .path = rel_p,
                    .kind = .file,
                    .size = expected.len,
                    .sha256 = h,
                });
            }
            _ = try fs.verify();
        }

        try verifyWithLinuxOracle(alloc, io, img_path, "..\\tmp\\zig-test\\rw_compressed.json", entries.items, false, true);
    }
}
