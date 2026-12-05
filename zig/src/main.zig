const std = @import("std");
const Io = std.Io;
const bw = @import("btrfs_win");
const blockdev = bw.blockdev;
const btrfs = bw.btrfs;
const winfsp = bw.winfsp;

// Win32 Console Ctrl+C handler for clean unmount on Ctrl+C / CTRL_BREAK / CTRL_CLOSE.
var g_ctrl_c_requested: std.atomic.Value(bool) = .init(false);

const BOOL = i32;
const DWORD = u32;
extern "kernel32" fn SetConsoleCtrlHandler(
    handler: ?*const fn (DWORD) callconv(.winapi) BOOL,
    add: BOOL,
) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;

fn consoleCtrlHandler(_: DWORD) callconv(.winapi) BOOL {
    g_ctrl_c_requested.store(true, .release);
    return 1;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_fw: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const stderr = &stderr_fw.interface;

    if (args.len < 2) {
        try printUsage(stderr);
        try stderr.flush();
        std.process.exit(2);
    }

    const cmd = args[1];
    const rest = args[2..];

    const result: anyerror!void = blk: {
        if (std.mem.eql(u8, cmd, "inspect")) {
            break :blk cmdInspect(allocator, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "ls")) {
            break :blk cmdLs(allocator, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "cat")) {
            break :blk cmdCat(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "verify")) {
            break :blk cmdVerify(allocator, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "write")) {
            break :blk cmdWrite(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "mkdir")) {
            break :blk cmdMkdir(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "rm")) {
            break :blk cmdRm(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "mv")) {
            break :blk cmdMv(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "truncate")) {
            break :blk cmdTruncate(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "symlink")) {
            break :blk cmdSymlink(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "subvol")) {
            break :blk cmdSubvol(allocator, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "reflink")) {
            break :blk cmdReflink(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "ln")) {
            break :blk cmdLn(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "xattr")) {
            break :blk cmdXattr(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "chattr")) {
            break :blk cmdChattr(allocator, rest);
        } else if (std.mem.eql(u8, cmd, "mount")) {
            break :blk cmdMount(allocator, io, stdout, rest);
        } else {
            try printUsage(stderr);
            try stderr.flush();
            std.process.exit(2);
        }
    };

    try stdout.flush();
    if (result) |_| {} else |err| {
        try stderr.print("error: {s}\n", .{@errorName(err)});
        try stderr.flush();
        std.process.exit(1);
    }
}

fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\Usage: btrfs-win-zig <command> [args...]
        \\Commands:
        \\  inspect <image>                                      Show superblock, chunks, block groups, and subvolumes
        \\  ls [-subvol ID] <image> [path]                       List directory entries
        \\  cat [-subvol ID] <image> <path>                      Print file contents to stdout
        \\  verify <image>                                       Verify all tree blocks, checksums, and compressed extents
        \\  write [-compress none|zlib|zstd|lzo] [-nocow] <image> <path> [srcfile]
        \\  mkdir <image> <path>                                 Create directory on image
        \\  rm <image> <path>                                    Remove file, symlink, or empty directory
        \\  mv <image> <oldpath> <newpath>                       Rename file or directory
        \\  truncate <image> <path> <size>                       Truncate file to <size> bytes
        \\  symlink <image> <target> <linkpath>                  Create symbolic link
        \\  subvol list <image>                                  List subvolumes
        \\  subvol create <image> <path>                         Create subvolume
        \\  subvol snapshot [-r] <image> <src_path> <dst_path>   Create COW snapshot
        \\  subvol delete <image> <path>                         Delete subvolume or snapshot
        \\  subvol set-ro <image> <path> <true|false>            Toggle subvolume read-only flag
        \\  reflink <image> <src> <dst> [src_off dst_off len]    Zero-copy clone file or byte range
        \\  ln <image> <existing_path> <new_link_path>           Create hard link
        \\  xattr ls|get|set|rm <image> <path> [name] [value]    Manage extended attributes
        \\  chattr <image> <path> <+C|-C|+m|-m>                  Toggle NOCOW/NODATASUM or NOCOMPRESS flags
        \\  mount [-ro] [-sync] [-compress none|zlib|zstd|lzo] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-debug] <image-or-dev> [mountpoint]
        \\
    );
}

fn isFlag(arg: []const u8, name: []const u8) bool {
    if (arg.len == name.len + 1 and arg[0] == '-' and std.mem.eql(u8, arg[1..], name)) return true;
    if (arg.len == name.len + 2 and arg[0] == '-' and arg[1] == '-' and std.mem.eql(u8, arg[2..], name)) return true;
    return false;
}

/// Parses `-name=val` / `--name=val`, returning `val` if matched.
fn flagValueEq(arg: []const u8, name: []const u8) ?[]const u8 {
    if (arg.len > name.len + 2 and arg[0] == '-' and std.mem.startsWith(u8, arg[1..], name) and arg[1 + name.len] == '=') {
        return arg[2 + name.len ..];
    }
    if (arg.len > name.len + 3 and arg[0] == '-' and arg[1] == '-' and std.mem.startsWith(u8, arg[2..], name) and arg[2 + name.len] == '=') {
        return arg[3 + name.len ..];
    }
    return null;
}

fn writeFilePath(io: Io, path: []const u8, data: []const u8) !void {
    const file = if (std.fs.path.isAbsolute(path))
        try Io.Dir.createFileAbsolute(io, path, .{})
    else
        try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

fn renamePath(io: Io, old_path: []const u8, new_path: []const u8) !void {
    if (std.fs.path.isAbsolute(old_path) and std.fs.path.isAbsolute(new_path)) {
        try Io.Dir.renameAbsolute(old_path, new_path, io);
    } else {
        try Io.Dir.rename(Io.Dir.cwd(), old_path, Io.Dir.cwd(), new_path, io);
    }
}

fn pathExists(io: Io, path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        const f = Io.Dir.openFileAbsolute(io, path, .{}) catch return false;
        f.close(io);
        return true;
    }
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn readFilePathAlloc(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        const file = try Io.Dir.openFileAbsolute(io, path, .{});
        defer file.close(io);
        var rbuf: [8192]u8 = undefined;
        var reader = file.reader(io, &rbuf);
        var aw: Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        _ = try reader.interface.streamRemaining(&aw.writer);
        return aw.toOwnedSlice();
    }
    return Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024 * 1024));
}

fn cmdInspect(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len != 1) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], true);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();

    const sb = fs.superblock();
    var uuid_buf: [36]u8 = undefined;
    try out.print("Label:           \"{s}\"\n", .{sb.labelSlice()});
    try out.print("FSID:            {s}\n", .{btrfs.ondisk.formatUuid(sb.fsid, &uuid_buf)});
    try out.print("Generation:      {d}\n", .{sb.generation});
    try out.print("CsumType:        {d} ({s})\n", .{ sb.csum_type, btrfs.csum.csumTypeName(sb.csum_type) });
    try out.print("SectorSize:      {d}\n", .{sb.sectorsize});
    try out.print("NodeSize:        {d}\n", .{sb.nodesize});
    try out.print("TotalBytes:      {d}\n", .{sb.total_bytes});
    try out.print("BytesUsed:       {d}\n", .{sb.bytes_used});
    try out.print("CompatROFlags:   0x{x}\n", .{sb.compat_ro_flags});
    try out.print("IncompatFlags:   0x{x}\n", .{sb.incompat_flags});
    try out.print("DefaultSubvol:   {d}\n", .{fs.defaultSubvolId()});

    const chunks = try fs.chunksCopy(allocator);
    defer {
        for (chunks) |*ch| ch.deinit(allocator);
        allocator.free(chunks);
    }
    var flags_buf: [64]u8 = undefined;
    try out.print("\nChunks ({d}):\n", .{chunks.len});
    for (chunks) |ch| {
        try out.print("  logical=0x{x:0>10} len={d:>10} stripes={d} flags={s}\n", .{
            ch.logical,
            ch.length,
            ch.num_stripes,
            btrfs.ondisk.formatBlockGroupFlags(ch.chunk_type, &flags_buf),
        });
    }

    const bgs = try fs.blockGroups(allocator);
    defer allocator.free(bgs);
    try out.print("\nBlock Groups ({d}):\n", .{bgs.len});
    for (bgs) |bg| {
        try out.print("  start=0x{x:0>10} len={d:>10} used={d:>10} flags={s}\n", .{
            bg.start,
            bg.length,
            bg.used,
            btrfs.ondisk.formatBlockGroupFlags(bg.flags, &flags_buf),
        });
    }

    const svs = try fs.listSubvolumes(allocator);
    defer btrfs.freeSubvolInfos(allocator, svs);
    try out.print("\nSubvolumes ({d}):\n", .{svs.len});
    for (svs) |sv| {
        const ro_str = if (sv.read_only) "ro" else "rw";
        try out.print("  id={d} parent={d} gen={d} [{s}] path={s}\n", .{
            sv.id,
            sv.parent_id,
            sv.generation,
            ro_str,
            sv.path,
        });
    }
}

fn fileTypeChar(ft: u8) u8 {
    return switch (ft) {
        btrfs.constants.ft_dir => 'd',
        btrfs.constants.ft_reg_file => '-',
        btrfs.constants.ft_symlink => 'l',
        else => '?',
    };
}

fn cmdLs(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    var subvol: u64 = 0;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isFlag(args[i], "subvol")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            subvol = try std.fmt.parseInt(u64, args[i], 10);
        } else {
            try pos.append(allocator, args[i]);
        }
    }
    if (pos.items.len < 1 or pos.items.len > 2) return error.InvalidArguments;
    const p = if (pos.items.len == 2) pos.items[1] else "/";

    var dev_holder = try blockdev.OpenedDevice.open(allocator, pos.items[0], true);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();

    const sv = if (subvol == 0) fs.defaultSubvolId() else subvol;
    const entries = try fs.readDirInSubvol(allocator, sv, p);
    defer btrfs.freeDirEntries(allocator, entries);
    std.mem.sort(btrfs.DirEntry, entries, {}, btrfs.DirEntry.lessThan);

    const trimmed = std.mem.trimEnd(u8, p, "/");
    for (entries) |e| {
        const child_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ trimmed, e.name });
        defer allocator.free(child_path);

        const kind: u8 = if (e.is_subvol) 'S' else fileTypeChar(e.file_type);
        if (fs.statInSubvol(allocator, sv, child_path)) |fi_val| {
            var fi = fi_val;
            defer fi.deinit(allocator);
            if (fi.isSymlink()) {
                if (fs.readLinkInSubvol(allocator, sv, child_path)) |target| {
                    defer allocator.free(target);
                    try out.print("{c} {d:>10} {s} -> {s}\n", .{ kind, fi.size, e.name, target });
                    continue;
                } else |_| {}
            }
            try out.print("{c} {d:>10} {s}\n", .{ kind, fi.size, e.name });
        } else |_| {
            try out.print("{c} {d:>10} {s}\n", .{ kind, @as(u64, 0), e.name });
        }
    }
}

fn cmdCat(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var subvol: u64 = 0;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isFlag(args[i], "subvol")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            subvol = try std.fmt.parseInt(u64, args[i], 10);
        } else {
            try pos.append(allocator, args[i]);
        }
    }
    if (pos.items.len != 2) return error.InvalidArguments;

    var dev_holder = try blockdev.OpenedDevice.open(allocator, pos.items[0], true);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();

    const sv = if (subvol == 0) fs.defaultSubvolId() else subvol;
    const data = try fs.readFileInSubvol(allocator, sv, pos.items[1]);
    defer allocator.free(data);

    try Io.File.stdout().writeStreamingAll(io, data);
}

fn cmdVerify(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len != 1) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], true);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();

    const rep = try fs.verify();
    try out.print("OK: roots={d} tree_blocks={d} files={d} data_sectors={d}\n", .{
        rep.roots_checked,
        rep.tree_blocks_checked,
        rep.files_checked,
        rep.data_sectors_checked,
    });
}

fn cmdWrite(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var comp_algo: ?u8 = null;
    var nocow = false;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "nocow")) {
            nocow = true;
        } else if (isFlag(a, "compress")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            comp_algo = btrfs.compress.parseCompressAlgo(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "compress")) |v| {
            comp_algo = btrfs.compress.parseCompressAlgo(v) orelse return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }

    if (pos.items.len < 2 or pos.items.len > 3) return error.InvalidArguments;
    const data: []u8 = if (pos.items.len == 3)
        try readFilePathAlloc(allocator, io, pos.items[2])
    else blk: {
        var rbuf: [4096]u8 = undefined;
        var stdin_reader = Io.File.stdin().readerStreaming(io, &rbuf);
        var aw: Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        _ = try stdin_reader.interface.streamRemaining(&aw.writer);
        break :blk try aw.toOwnedSlice();
    };
    defer allocator.free(data);

    var dev_holder = try blockdev.OpenedDevice.open(allocator, pos.items[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();

    if (comp_algo != null or nocow) {
        try fs.writeFileWithOptions(pos.items[1], data, 0o644, .{
            .compress = comp_algo,
            .nocow = nocow,
        });
    } else {
        try fs.writeFile(pos.items[1], data, 0o644);
    }
}

fn cmdMkdir(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 2) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.mkdir(args[1], 0o755);
}

fn cmdRm(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 2) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.remove(args[1]);
}

fn cmdMv(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 3) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.rename(args[1], args[2]);
}

fn cmdTruncate(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 3) return error.InvalidArguments;
    const sz = try std.fmt.parseInt(u64, args[2], 10);
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.truncate(args[1], sz);
}

fn cmdSymlink(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 3) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.symlink(args[1], args[2]);
}

fn cmdSubvol(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 2) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "list")) {
        if (rest.len != 1) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], true);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        const svs = try fs.listSubvolumes(allocator);
        defer btrfs.freeSubvolInfos(allocator, svs);
        for (svs) |sv| {
            const ro_str = if (sv.read_only) "ro" else "rw";
            try out.print("ID {d} gen {d} parent {d} [{s}] path {s}\n", .{
                sv.id,
                sv.generation,
                sv.parent_id,
                ro_str,
                sv.path,
            });
        }
        return;
    }

    if (std.mem.eql(u8, sub, "create")) {
        if (rest.len != 2) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], false);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        const id = try fs.createSubvolume(rest[1]);
        try out.print("Created subvolume {s} (id={d})\n", .{ rest[1], id });
        return;
    }

    if (std.mem.eql(u8, sub, "snapshot")) {
        var read_only = false;
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        for (rest) |a| {
            if (isFlag(a, "r") or isFlag(a, "readonly") or isFlag(a, "ro")) {
                read_only = true;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 3) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, pos.items[0], false);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        const id = try fs.createSnapshot(pos.items[1], pos.items[2], read_only);
        try out.print("Created snapshot {s} of {s} (id={d}, ro={})\n", .{ pos.items[2], pos.items[1], id, read_only });
        return;
    }

    if (std.mem.eql(u8, sub, "delete")) {
        if (rest.len != 2) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], false);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        try fs.deleteSubvolume(rest[1]);
        try out.print("Deleted subvolume {s}\n", .{rest[1]});
        return;
    }

    if (std.mem.eql(u8, sub, "set-ro")) {
        if (rest.len != 3) return error.InvalidArguments;
        const ro_val: bool = if (std.ascii.eqlIgnoreCase(rest[2], "true") or std.mem.eql(u8, rest[2], "1"))
            true
        else if (std.ascii.eqlIgnoreCase(rest[2], "false") or std.mem.eql(u8, rest[2], "0"))
            false
        else
            return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], false);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        try fs.setSubvolumeReadOnly(rest[1], ro_val);
        return;
    }

    return error.InvalidArguments;
}

fn cmdReflink(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 3 and args.len != 6) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();

    if (args.len == 3) {
        try fs.cloneFile(args[1], args[2]);
    } else {
        const src_off = try std.fmt.parseInt(u64, args[3], 10);
        const dst_off = try std.fmt.parseInt(u64, args[4], 10);
        const length = try std.fmt.parseInt(u64, args[5], 10);
        try fs.cloneRange(args[1], args[2], src_off, dst_off, length);
    }
}

fn cmdLn(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 3) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.link(args[1], args[2]);
}

fn cmdXattr(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 3) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "ls") or std.mem.eql(u8, sub, "list")) {
        if (rest.len != 2) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], true);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        const names = try fs.listXattrs(allocator, rest[1]);
        defer btrfs.freeXattrNames(allocator, names);
        for (names) |n| {
            try out.print("{s}\n", .{n});
        }
        return;
    }

    if (std.mem.eql(u8, sub, "get")) {
        if (rest.len != 3) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], true);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        const val = try fs.getXattr(allocator, rest[1], rest[2]);
        defer allocator.free(val);
        try Io.File.stdout().writeStreamingAll(io, val);
        return;
    }

    if (std.mem.eql(u8, sub, "set")) {
        if (rest.len != 4) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], false);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        try fs.setXattr(rest[1], rest[2], rest[3]);
        return;
    }

    if (std.mem.eql(u8, sub, "rm") or std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "del")) {
        if (rest.len != 3) return error.InvalidArguments;
        var dev_holder = try blockdev.OpenedDevice.open(allocator, rest[0], false);
        defer dev_holder.close();
        const fs = try btrfs.FS.open(allocator, dev_holder.device());
        defer fs.close();
        try fs.removeXattr(rest[1], rest[2]);
        return;
    }

    return error.InvalidArguments;
}

fn cmdChattr(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 3) return error.InvalidArguments;
    var dev_holder = try blockdev.OpenedDevice.open(allocator, args[0], false);
    defer dev_holder.close();
    const fs = try btrfs.FS.open(allocator, dev_holder.device());
    defer fs.close();
    try fs.chattr(args[1], args[2]);
}

fn cmdMount(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var ro = false;
    var strict_sync = false;
    var debug_log = false;
    var comp_algo: u8 = btrfs.constants.compress_none;
    var vol_name: []const u8 = "";
    var ready_file: []const u8 = "";
    var stop_file: []const u8 = "";

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "ro")) {
            ro = true;
        } else if (isFlag(a, "sync")) {
            strict_sync = true;
        } else if (isFlag(a, "debug")) {
            debug_log = true;
        } else if (isFlag(a, "compress")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            comp_algo = btrfs.compress.parseCompressAlgo(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "compress")) |v| {
            comp_algo = btrfs.compress.parseCompressAlgo(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "volname")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            vol_name = args[i];
        } else if (flagValueEq(a, "volname")) |v| {
            vol_name = v;
        } else if (isFlag(a, "ready-file")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            ready_file = args[i];
        } else if (flagValueEq(a, "ready-file")) |v| {
            ready_file = v;
        } else if (isFlag(a, "stop-file")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            stop_file = args[i];
        } else if (flagValueEq(a, "stop-file")) |v| {
            stop_file = v;
        } else {
            try pos.append(allocator, a);
        }
    }

    if (pos.items.len < 1 or pos.items.len > 2) return error.InvalidArguments;
    const src = pos.items[0];
    const mount_point = if (pos.items.len == 2) pos.items[1] else "";

    var dev_holder = try blockdev.OpenedDevice.open(allocator, src, ro);
    defer dev_holder.close();

    const use_writeback = !ro and !strict_sync;
    const fs = try btrfs.FS.openWithOptions(allocator, dev_holder.device(), .{
        .writeback = use_writeback,
        .compress = comp_algo,
    });
    defer fs.close();

    const host = try winfsp.Host.mount(allocator, fs, dev_holder.device(), .{
        .mount_point = mount_point,
        .volume_name = vol_name,
        .read_only = ro,
        .writeback = use_writeback,
        .sync_mode = strict_sync,
        .compress = comp_algo,
        .debug_log = debug_log,
    });
    defer host.deinit();

    const eff_mp = try host.effectiveMountPoint(allocator);
    defer allocator.free(eff_mp);

    if (ready_file.len > 0) {
        const tmp_ready = try std.fmt.allocPrint(allocator, "{s}.tmp", .{ready_file});
        defer allocator.free(tmp_ready);
        const content = try std.fmt.allocPrint(allocator, "{s}\n", .{eff_mp});
        defer allocator.free(content);
        if (writeFilePath(io, tmp_ready, content)) {
            renamePath(io, tmp_ready, ready_file) catch {
                writeFilePath(io, ready_file, content) catch {};
            };
        } else |_| {
            writeFilePath(io, ready_file, content) catch {};
        }
    }

    const mode_str = if (ro) "read-only" else if (use_writeback) "read-write, writeback" else "read-write, sync";
    try out.print("Mounted {s} at {s} ({s}). Press Ctrl+C to unmount.\n", .{ src, eff_mp, mode_str });
    try out.flush();

    g_ctrl_c_requested.store(false, .release);
    _ = SetConsoleCtrlHandler(consoleCtrlHandler, 1);
    defer _ = SetConsoleCtrlHandler(consoleCtrlHandler, 0);

    while (!host.isStopped()) {
        if (g_ctrl_c_requested.load(.acquire)) {
            try out.writeAll("Unmounting...\n");
            try out.flush();
            host.stop();
            break;
        }
        if (stop_file.len > 0 and pathExists(io, stop_file)) {
            try out.writeAll("Stop signal received, unmounting...\n");
            try out.flush();
            host.stop();
            break;
        }
        Sleep(25);
    }
}
