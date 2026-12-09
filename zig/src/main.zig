const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const bw = @import("btrfs_win");
const blockdev = bw.blockdev;
const partition = bw.partition;
const vhdx = bw.vhdx;
const defender = bw.defender;
const btrfs = bw.btrfs;
const winfsp = bw.winfsp;

// Win32 Console Ctrl+C handler for clean unmount on Ctrl+C / CTRL_BREAK / CTRL_CLOSE.
var g_ctrl_c_requested: std.atomic.Value(bool) = .init(false);

const WinConsole = struct {
    const BOOL = i32;
    const DWORD = u32;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?*const fn (DWORD) callconv(.winapi) BOOL,
        add: BOOL,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;

    fn ctrlHandler(_: DWORD) callconv(.winapi) BOOL {
        g_ctrl_c_requested.store(true, .release);
        return 1;
    }
};

var g_cli_part_num: u32 = 0;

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
    const raw_rest = args[2..];

    // Pre-extract `-part N` / `--part=N` for all volume-opening commands so every command
    // (`inspect`, `ls`, `cat`, `verify`, `check`, `write`, `scrub`, `balance`, `discard`, `mount`, etc.)
    // uniformly supports partition slicing regardless of flag position.
    g_cli_part_num = 0;
    var filtered_args: std.ArrayList([]const u8) = .empty;
    defer filtered_args.deinit(allocator);
    const accept_part = !std.mem.eql(u8, cmd, "mkfs") and !std.mem.eql(u8, cmd, "vhdx") and !std.mem.eql(u8, cmd, "defender");
    if (accept_part) {
        var ai: usize = 0;
        while (ai < raw_rest.len) : (ai += 1) {
            const a = raw_rest[ai];
            if (isFlag(a, "part")) {
                if (ai + 1 >= raw_rest.len) {
                    try stderr.writeAll("error: -part requires a 1-based partition number\n");
                    try stderr.flush();
                    std.process.exit(2);
                }
                ai += 1;
                g_cli_part_num = std.fmt.parseInt(u32, raw_rest[ai], 10) catch {
                    try stderr.writeAll("error: invalid -part value\n");
                    try stderr.flush();
                    std.process.exit(2);
                };
            } else if (flagValueEq(a, "part")) |v| {
                g_cli_part_num = std.fmt.parseInt(u32, v, 10) catch {
                    try stderr.writeAll("error: invalid -part value\n");
                    try stderr.flush();
                    std.process.exit(2);
                };
            } else {
                try filtered_args.append(allocator, a);
            }
        }
    } else {
        try filtered_args.appendSlice(allocator, raw_rest);
    }
    const rest = filtered_args.items;

    const result: anyerror!void = blk: {
        if (std.mem.eql(u8, cmd, "inspect")) {
            break :blk cmdInspect(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "ls")) {
            break :blk cmdLs(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "cat")) {
            break :blk cmdCat(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "verify")) {
            break :blk cmdVerify(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "check")) {
            break :blk cmdCheck(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "write")) {
            break :blk cmdWrite(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "mkdir")) {
            break :blk cmdMkdir(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "rm")) {
            break :blk cmdRm(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "mv")) {
            break :blk cmdMv(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "truncate")) {
            break :blk cmdTruncate(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "symlink")) {
            break :blk cmdSymlink(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "subvol")) {
            break :blk cmdSubvol(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "reflink")) {
            break :blk cmdReflink(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "ln")) {
            break :blk cmdLn(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "xattr")) {
            break :blk cmdXattr(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "chattr")) {
            break :blk cmdChattr(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "scrub")) {
            break :blk cmdScrub(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "balance")) {
            break :blk cmdBalance(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "discard")) {
            break :blk cmdDiscard(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "send")) {
            break :blk cmdSend(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "receive")) {
            break :blk cmdReceive(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "quota")) {
            break :blk cmdQuota(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "verity")) {
            break :blk cmdVerity(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "mkfs")) {
            break :blk cmdMkfs(allocator, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "vhdx")) {
            break :blk cmdVhdx(allocator, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "defender")) {
            break :blk cmdDefender(allocator, io, stdout, stderr, rest);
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
        if (err == error.MultipleBtrfsPartitions) {
            try stderr.writeAll("error: MultipleBtrfsPartitions: multiple Btrfs partitions found on disk; run `inspect -partitions <device>` and specify `-part N`\n");
            try stderr.flush();
        } else if (err != error.CheckRemainingErrors) {
            try stderr.print("error: {s}\n", .{@errorName(err)});
            try stderr.flush();
        }
        std.process.exit(1);
    }
}

fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\Usage: btrfs-win-zig <command> [args...]
        \\  (<devices> accepts a single path or comma-separated multi-device list d1.img,d2.img,...; use -part N for GPT/MBR partition slicing)
        \\Commands:
        \\  inspect [-part N] [-scan-dir DIR] <devices>         Show superblock, devices, chunks, block groups, and subvolumes
        \\  inspect -partitions <disk-or-image>                 Scan MBR/GPT partition table and probe Btrfs partitions
        \\  inspect -backends [<devices>]                       Show build backends and runtime CPU features
        \\  ls [-subvol ID] [-scan-dir DIR] <devices> [path]     List directory entries
        \\  cat [-subvol ID] [-scan-dir DIR] <devices> <path>    Print file contents to stdout
        \\  verify [-scan-dir DIR] <devices>                     Verify all tree blocks, checksums, and compressed extents
        \\  check [-repair] [-data] [-scan-dir DIR] <devices>    Offline 7-dimension integrity check and lightweight repair
        \\  write [-compress none|zlib|zstd|lzo] [-nocow] [-scan-dir DIR] <devices> <path> [srcfile]
        \\  mkdir [-scan-dir DIR] <devices> <path>               Create directory
        \\  rm [-scan-dir DIR] <devices> <path>                  Remove file, symlink, or empty directory
        \\  mv [-scan-dir DIR] <devices> <oldpath> <newpath>     Rename file or directory
        \\  truncate [-scan-dir DIR] <devices> <path> <size>     Truncate file to <size> bytes
        \\  symlink [-scan-dir DIR] <devices> <target> <link>    Create symbolic link
        \\  subvol list|create|snapshot [-r]|delete|set-ro|get-default|set-default ...
        \\  reflink <devices> <src> <dst> [src_off dst_off len]  Zero-copy clone file or byte range
        \\  ln <devices> <existing_path> <new_link_path>         Create hard link
        \\  xattr ls|get|set|rm <devices> <path> [name] [value]  Manage extended attributes
        \\  chattr <devices> <path> <+C|-C|+m|-m>                Toggle NOCOW/NODATASUM or NOCOMPRESS flags
        \\  scrub [-repair] [-scan-dir DIR] <devices>            Verify (and optionally repair) all mirrors
        \\  balance [-dconvert PROF] [-mconvert PROF] [-dusage PCT] [-scan-dir DIR] <devices>
        \\  discard [-scan-dir DIR] <devices>                    Discard/TRIM unallocated and free disk regions
        \\  send [-p PARENT] [-proto 1|2] [-compressed] <devices> <subvol> <outfile|->
        \\  receive <devices> <target_dir> <infile|->            Receive Linux btrfs-stream v1/v2
        \\  quota show|enable [-simple]|limit <devices> ...      Manage simple quota (squota) and qgroup limits
        \\  verity enable|measure <devices> <path>               Enable or measure fs-verity SHA-256 Merkle tree
        \\  mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data PROF] [-metadata PROF] [-features f1,f2] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-force] <devices>
        \\  vhdx diff [-force] <parent.vhdx> <child.avhdx>       Create differencing VHDX child referencing parent
        \\  vhdx compact <file.vhdx>                             Reclaim holes and shrink physical VHDX size
        \\  defender status|add -confirm [-process] <target>|remove [-process] <target>
        \\  mount [-ro] [-sync] [-discard] [-vhdx-log] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-acl] [-unc \btrfs\share] [-subvol ID|PATH] [-part N] [-compress none|zlib|zstd|lzo] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-scan-dir DIR] [-debug] <devices> [mountpoint]
        \\
    );
}

const OpenedVolume = struct {
    dev_set: blockdev.OpenedDeviceSet,
    fs: *btrfs.FS,

    fn open(allocator: std.mem.Allocator, io: Io, spec: []const u8, scan_dir: []const u8, read_only: bool, opts: btrfs.OpenOptions) !OpenedVolume {
        return openWithVhdx(allocator, io, spec, scan_dir, read_only, opts, .{});
    }

    fn openWithVhdx(
        allocator: std.mem.Allocator,
        io: Io,
        spec: []const u8,
        scan_dir: []const u8,
        read_only: bool,
        opts: btrfs.OpenOptions,
        vhdx_opts: vhdx.VhdxOpenOptions,
    ) !OpenedVolume {
        var dev_set = try blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(allocator, io, spec, scan_dir, read_only, vhdx_opts, g_cli_part_num);
        errdefer dev_set.close();
        const fs = try btrfs.FS.openMulti(allocator, dev_set.devices(), opts);
        return .{ .dev_set = dev_set, .fs = fs };
    }

    fn close(self: *OpenedVolume) void {
        self.fs.close();
        self.dev_set.close();
    }
};

fn extractScanDir(allocator: std.mem.Allocator, args: []const []const u8, pos: *std.ArrayList([]const u8)) ![]const u8 {
    var scan_dir: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, a);
        }
    }
    return scan_dir;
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

fn resolveCanonicalPathBestEffort(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    if (Io.Dir.cwd().realPathFileAlloc(io, path, allocator)) |abs| {
        if (std.mem.startsWith(u8, abs, "\\\\?\\")) {
            defer allocator.free(abs);
            return allocator.dupe(u8, abs[4..]);
        }
        return abs;
    } else |_| {}
    if (comptime builtin.os.tag == .windows) {
        return defender.normalizeWindowsPath(allocator, path) catch allocator.dupe(u8, path);
    }
    return allocator.dupe(u8, path);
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

fn cmdInspect(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len != 0 and isFlag(args[0], "backends")) {
        if (args.len > 2) return error.InvalidArguments;
        var features: [256]u8 = undefined;
        try out.print("codec_backend: {s}\nhash_backend: {s}\ncpu_features: {s}\n", .{
            @tagName(btrfs.compress.codec_backend),
            @tagName(btrfs.csum.hash_backend),
            btrfs.cpu_features.get().formatActive(&features),
        });
        return;
    }
    if (args.len != 0 and isFlag(args[0], "partitions")) {
        if (args.len != 2) return error.InvalidArguments;
        var holder = try blockdev.OpenedDevice.open(allocator, args[1], true);
        defer holder.close();
        var scan = try partition.scanPartitions(allocator, holder.device());
        defer scan.deinit(allocator);

        var uuid_buf: [36]u8 = undefined;
        try out.print("Table:      {s} (sector_size={d}, disk_size={d})\n", .{
            scan.table_kind.name(),
            scan.sector_size,
            scan.disk_size,
        });
        if (scan.raw_btrfs) {
            try out.print("RawBtrfs:   true label=\"{s}\" fsid={s}\n", .{
                scan.rawLabelSlice(),
                btrfs.ondisk.formatUuid(scan.raw_btrfs_fsid, &uuid_buf),
            });
        }
        try out.print("Partitions: {d}\n", .{scan.partitions.len});
        for (scan.partitions) |p| {
            try out.print("  part={d} lba={d}..{d} offset={d} size={d}", .{
                p.index,
                p.start_lba,
                p.end_lba,
                p.offset_bytes,
                p.length_bytes,
            });
            if (p.name_len > 0) {
                try out.print(" name=\"{s}\"", .{p.nameSlice()});
            }
            if (p.is_btrfs) {
                try out.print(" fs=Btrfs label=\"{s}\" fsid={s}\n", .{
                    p.btrfsLabelSlice(),
                    btrfs.ondisk.formatUuid(p.btrfs_fsid, &uuid_buf),
                });
            } else {
                try out.writeAll(" fs=other\n");
            }
        }
        return;
    }
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 1) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
    defer vol.close();
    const fs = vol.fs;

    const sb = fs.superblock();
    var uuid_buf: [36]u8 = undefined;
    try out.print("Label:           \"{s}\"\n", .{sb.labelSlice()});
    try out.print("FSID:            {s}\n", .{btrfs.ondisk.formatUuid(sb.fsid, &uuid_buf)});
    try out.print("Generation:      {d}\n", .{sb.generation});
    try out.print("NumDevices:      {d} (mounted={d})\n", .{ sb.num_devices, fs.devices.items.len });
    try out.print("CsumType:        {d} ({s})\n", .{ sb.csum_type, btrfs.csum.csumTypeName(sb.csum_type) });
    try out.print("SectorSize:      {d}\n", .{sb.sectorsize});
    try out.print("NodeSize:        {d}\n", .{sb.nodesize});
    try out.print("TotalBytes:      {d}\n", .{sb.total_bytes});
    try out.print("BytesUsed:       {d}\n", .{sb.bytes_used});
    try out.print("CompatROFlags:   0x{x}\n", .{sb.compat_ro_flags});
    try out.print("IncompatFlags:   0x{x}\n", .{sb.incompat_flags});
    if (fs.isReadOnlyForced()) {
        try out.print("ReadOnlyForced:  true ({s})\n", .{fs.readOnlyReason()});
    } else {
        try out.print("ReadOnlyForced:  false\n", .{});
    }
    try out.print("DefaultSubvol:   {d}\n", .{fs.defaultSubvolId()});

    try out.print("\nDevices ({d}):\n", .{fs.devices.items.len});
    for (fs.devices.items) |slot| {
        try out.print("  devid={d} total={d} used={d} uuid={s}\n", .{
            slot.devid,
            slot.dev_item.total_bytes,
            slot.dev_item.bytes_used,
            btrfs.ondisk.formatUuid(slot.dev_item.uuid, &uuid_buf),
        });
    }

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

fn cmdLs(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var subvol: u64 = 0;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isFlag(args[i], "subvol")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            subvol = try std.fmt.parseInt(u64, args[i], 10);
        } else if (flagValueEq(args[i], "subvol")) |v| {
            subvol = try std.fmt.parseInt(u64, v, 10);
        } else if (isFlag(args[i], "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(args[i], "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, args[i]);
        }
    }
    if (pos.items.len < 1 or pos.items.len > 2) return error.InvalidArguments;
    const p = if (pos.items.len == 2) pos.items[1] else "/";

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
    defer vol.close();
    const fs = vol.fs;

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
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isFlag(args[i], "subvol")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            subvol = try std.fmt.parseInt(u64, args[i], 10);
        } else if (flagValueEq(args[i], "subvol")) |v| {
            subvol = try std.fmt.parseInt(u64, v, 10);
        } else if (isFlag(args[i], "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(args[i], "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, args[i]);
        }
    }
    if (pos.items.len != 2) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
    defer vol.close();
    const fs = vol.fs;

    const sv = if (subvol == 0) fs.defaultSubvolId() else subvol;
    const data = try fs.readFileInSubvol(allocator, sv, pos.items[1]);
    defer allocator.free(data);

    try Io.File.stdout().writeStreamingAll(io, data);
}

fn cmdVerify(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 1) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
    defer vol.close();

    const rep = try vol.fs.verify();
    try out.print("OK: roots={d} tree_blocks={d} files={d} data_sectors={d}\n", .{
        rep.roots_checked,
        rep.tree_blocks_checked,
        rep.files_checked,
        rep.data_sectors_checked,
    });
}

fn cmdCheck(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var repair = false;
    var check_data = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "repair")) {
            repair = true;
        } else if (flagValueEq(a, "repair")) |v| {
            repair = try parseBoolFlagVal(v);
        } else if (isFlag(a, "data")) {
            check_data = true;
        } else if (flagValueEq(a, "data")) |v| {
            check_data = try parseBoolFlagVal(v);
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }
    if (pos.items.len != 1) return error.InvalidArguments;

    var dev_set = try blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(allocator, io, pos.items[0], scan_dir, !repair, .{}, g_cli_part_num);
    defer dev_set.close();

    var rep = try btrfs.check.checkVolume(allocator, dev_set.devices(), .{
        .repair = repair,
        .check_data = check_data,
    });
    defer rep.deinit(allocator);

    for (rep.issues.items) |it| {
        const tag: []const u8 = if (it.repaired) "REPAIRED" else "ERROR";
        try out.print("  [dim {d}] {s}: {s}\n", .{ it.dim, tag, it.message });
    }
    try out.print("check: errors={d} repaired={d} remaining={d}\n", .{
        rep.errors,
        rep.repaired,
        rep.remaining,
    });
    if (rep.remaining > 0) return error.CheckRemainingErrors;
}

fn cmdWrite(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var comp_algo: ?u8 = null;
    var nocow = false;
    var scan_dir: []const u8 = "";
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
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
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

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();

    if (comp_algo != null or nocow) {
        try vol.fs.writeFileWithOptions(pos.items[1], data, 0o644, .{
            .compress = comp_algo,
            .nocow = nocow,
        });
    } else {
        try vol.fs.writeFile(pos.items[1], data, 0o644);
    }
}

fn cmdMkdir(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 2) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.mkdir(pos.items[1], 0o755);
}

fn cmdRm(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 2) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.remove(pos.items[1]);
}

fn cmdMv(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.rename(pos.items[1], pos.items[2]);
}

fn cmdTruncate(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3) return error.InvalidArguments;
    const sz = try std.fmt.parseInt(u64, pos.items[2], 10);
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.truncate(pos.items[1], sz);
}

fn cmdSymlink(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.symlink(pos.items[1], pos.items[2]);
}

fn cmdSubvol(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 2) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "list")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 1) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
        defer vol.close();
        const svs = try vol.fs.listSubvolumes(allocator);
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
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 2) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        const id = try vol.fs.createSubvolume(pos.items[1]);
        try out.print("Created subvolume {s} (id={d})\n", .{ pos.items[1], id });
        return;
    }

    if (std.mem.eql(u8, sub, "snapshot")) {
        var read_only = false;
        var scan_dir: []const u8 = "";
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (isFlag(a, "r") or isFlag(a, "readonly") or isFlag(a, "ro")) {
                read_only = true;
            } else if (isFlag(a, "scan-dir")) {
                if (i + 1 >= rest.len) return error.InvalidArguments;
                i += 1;
                scan_dir = rest[i];
            } else if (flagValueEq(a, "scan-dir")) |v| {
                scan_dir = v;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 3) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        const id = try vol.fs.createSnapshot(pos.items[1], pos.items[2], read_only);
        try out.print("Created snapshot {s} of {s} (id={d}, ro={})\n", .{ pos.items[2], pos.items[1], id, read_only });
        return;
    }

    if (std.mem.eql(u8, sub, "delete")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 2) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        try vol.fs.deleteSubvolume(pos.items[1]);
        try out.print("Deleted subvolume {s}\n", .{pos.items[1]});
        return;
    }

    if (std.mem.eql(u8, sub, "set-ro")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 3) return error.InvalidArguments;
        const ro_val: bool = if (std.ascii.eqlIgnoreCase(pos.items[2], "true") or std.mem.eql(u8, pos.items[2], "1"))
            true
        else if (std.ascii.eqlIgnoreCase(pos.items[2], "false") or std.mem.eql(u8, pos.items[2], "0"))
            false
        else
            return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        try vol.fs.setSubvolumeReadOnly(pos.items[1], ro_val);
        return;
    }

    if (std.mem.eql(u8, sub, "get-default")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 1) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
        defer vol.close();
        const def_id = vol.fs.defaultSubvolId();
        var def_path: []const u8 = "<toplevel>";
        var owned_svs: ?[]btrfs.SubvolInfo = null;
        defer if (owned_svs) |svs| btrfs.freeSubvolInfos(allocator, svs);
        if (def_id != btrfs.constants.fs_tree_objectid) {
            if (vol.fs.listSubvolumes(allocator)) |svs| {
                owned_svs = svs;
                for (svs) |sv| {
                    if (sv.id == def_id) {
                        def_path = sv.path;
                        break;
                    }
                }
            } else |_| {}
        }
        try out.print("ID {d} path {s}\n", .{ def_id, def_path });
        return;
    }

    if (std.mem.eql(u8, sub, "set-default")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 2) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        const new_def = try vol.fs.setDefaultSubvol(pos.items[1]);
        try out.print("Default subvolume set to ID {d}\n", .{new_def});
        return;
    }

    return error.InvalidArguments;
}

fn cmdReflink(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3 and pos.items.len != 6) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();

    if (pos.items.len == 3) {
        try vol.fs.cloneFile(pos.items[1], pos.items[2]);
    } else {
        const src_off = try std.fmt.parseInt(u64, pos.items[3], 10);
        const dst_off = try std.fmt.parseInt(u64, pos.items[4], 10);
        const length = try std.fmt.parseInt(u64, pos.items[5], 10);
        try vol.fs.cloneRange(pos.items[1], pos.items[2], src_off, dst_off, length);
    }
}

fn cmdLn(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.link(pos.items[1], pos.items[2]);
}

fn cmdXattr(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 3) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, rest, &pos);

    if (std.mem.eql(u8, sub, "ls") or std.mem.eql(u8, sub, "list")) {
        if (pos.items.len != 2) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
        defer vol.close();
        const names = try vol.fs.listXattrs(allocator, pos.items[1]);
        defer btrfs.freeXattrNames(allocator, names);
        for (names) |n| {
            try out.print("{s}\n", .{n});
        }
        return;
    }

    if (std.mem.eql(u8, sub, "get")) {
        if (pos.items.len != 3) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
        defer vol.close();
        const val = try vol.fs.getXattr(allocator, pos.items[1], pos.items[2]);
        defer allocator.free(val);
        try Io.File.stdout().writeStreamingAll(io, val);
        return;
    }

    if (std.mem.eql(u8, sub, "set")) {
        if (pos.items.len != 4) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        try vol.fs.setXattr(pos.items[1], pos.items[2], pos.items[3]);
        return;
    }

    if (std.mem.eql(u8, sub, "rm") or std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "del")) {
        if (pos.items.len != 3) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        try vol.fs.removeXattr(pos.items[1], pos.items[2]);
        return;
    }

    return error.InvalidArguments;
}

fn cmdChattr(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    try vol.fs.chattr(pos.items[1], pos.items[2]);
}

fn cmdScrub(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var repair = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "repair")) {
            repair = true;
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, a);
        }
    }
    if (pos.items.len != 1) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, !repair, .{});
    defer vol.close();

    const rep = try vol.fs.scrub(repair);
    try out.print("scrub: meta_blocks={d} data_extents={d} mirrors={d} bytes={d} corrupt={d} repaired={d} unrepairable={d}\n", .{
        rep.meta_blocks_checked,
        rep.data_extents_checked,
        rep.mirrors_checked,
        rep.bytes_scrubbed,
        rep.corrupt_mirrors,
        rep.repaired_mirrors,
        rep.unrepairable_errors,
    });

    if (repair) {
        if (rep.unrepairable_errors > 0) return error.ScrubUnrepairableErrors;
    } else {
        if (rep.corrupt_mirrors > 0 or rep.unrepairable_errors > 0) return error.ScrubErrorsFound;
    }
}

fn cmdBalance(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var opts: btrfs.BalanceOptions = .{};
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "dconvert")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.data_profile = btrfs.ondisk.parseRaidProfile(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "dconvert")) |v| {
            opts.data_profile = btrfs.ondisk.parseRaidProfile(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "mconvert")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.meta_profile = btrfs.ondisk.parseRaidProfile(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "mconvert")) |v| {
            opts.meta_profile = btrfs.ondisk.parseRaidProfile(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "dusage")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            const pct = try std.fmt.parseInt(u8, args[i], 10);
            if (pct > 100) return error.InvalidArguments;
            opts.data_usage_max_pct = pct;
        } else if (flagValueEq(a, "dusage")) |v| {
            const pct = try std.fmt.parseInt(u8, v, 10);
            if (pct > 100) return error.InvalidArguments;
            opts.data_usage_max_pct = pct;
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, a);
        }
    }
    if (pos.items.len != 1) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();

    const rep = try vol.fs.balance(opts);
    try out.print("balance: data_chunks={d} meta_chunks={d} data_extents_moved={d}\n", .{
        rep.data_chunks_relocated,
        rep.meta_chunks_relocated,
        rep.data_extents_moved,
    });
}

fn cmdDiscard(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 1) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();

    const rep = try vol.fs.discard();
    try out.print("discard: extents={d} bytes={d}\n", .{
        rep.extents_discarded,
        rep.bytes_discarded,
    });
}

fn cmdSend(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var parent: ?[]const u8 = null;
    var proto: u32 = 0;
    var compressed = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "p")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            parent = args[i];
        } else if (flagValueEq(a, "p")) |v| {
            parent = v;
        } else if (isFlag(a, "proto")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            proto = try std.fmt.parseInt(u32, args[i], 10);
        } else if (flagValueEq(a, "proto")) |v| {
            proto = try std.fmt.parseInt(u32, v, 10);
        } else if (isFlag(a, "compressed")) {
            compressed = true;
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, a);
        }
    }
    if (pos.items.len != 3) return error.InvalidArguments;

    const out_path = pos.items[2];
    if (!std.mem.eql(u8, out_path, "-")) {
        // Prevent accidental self-truncation when `<outfile>` aliases any source Btrfs device/image!
        const src_paths = try blockdev.splitDevicePaths(allocator, pos.items[0]);
        defer allocator.free(src_paths);
        const out_norm = try resolveCanonicalPathBestEffort(allocator, io, out_path);
        defer allocator.free(out_norm);
        for (src_paths) |sp| {
            const sp_norm = try resolveCanonicalPathBestEffort(allocator, io, sp);
            defer allocator.free(sp_norm);
            const same = if (comptime builtin.os.tag == .windows)
                std.ascii.eqlIgnoreCase(out_norm, sp_norm)
            else
                std.mem.eql(u8, out_norm, sp_norm);
            if (same) return error.OutputAliasesSourceDevice;
        }
    }

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
    defer vol.close();

    const opts: btrfs.SendOptions = .{
        .parent_path = parent,
        .proto = proto,
        .compressed = compressed,
    };

    if (std.mem.eql(u8, out_path, "-")) {
        var out_buf: [65536]u8 = undefined;
        var fw: Io.File.Writer = .init(.stdout(), io, &out_buf);
        try vol.fs.send(pos.items[1], &fw.interface, opts);
        try fw.interface.flush();
    } else {
        const file = if (std.fs.path.isAbsolute(out_path))
            try Io.Dir.createFileAbsolute(io, out_path, .{})
        else
            try Io.Dir.cwd().createFile(io, out_path, .{});
        defer file.close(io);
        var out_buf: [65536]u8 = undefined;
        var fw = file.writer(io, &out_buf);
        try vol.fs.send(pos.items[1], &fw.interface, opts);
        try fw.interface.flush();
    }
}

fn cmdReceive(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 3) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();

    const in_path = pos.items[2];
    var rep = if (std.mem.eql(u8, in_path, "-")) blk: {
        var in_buf: [65536]u8 = undefined;
        var fr = Io.File.stdin().readerStreaming(io, &in_buf);
        break :blk try vol.fs.receive(pos.items[1], &fr.interface);
    } else blk: {
        const file = if (std.fs.path.isAbsolute(in_path))
            try Io.Dir.openFileAbsolute(io, in_path, .{})
        else
            try Io.Dir.cwd().openFile(io, in_path, .{});
        defer file.close(io);
        var in_buf: [65536]u8 = undefined;
        var fr = file.reader(io, &in_buf);
        break :blk try vol.fs.receive(pos.items[1], &fr.interface);
    };
    defer rep.deinit(allocator);

    try out.print("Received subvolume id={d} path={s} proto={d} cmds={d}\n", .{
        rep.subvol_id,
        rep.subvol_path,
        rep.proto,
        rep.commands_count,
    });
}

fn cmdQuota(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 2) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "show")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 1) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
        defer vol.close();

        var rep = try vol.fs.quotaShow(allocator);
        defer rep.deinit(allocator);
        const mode: []const u8 = if (!rep.enabled)
            "disabled"
        else if (rep.simple_mode)
            "simple"
        else
            "full";
        try out.print("mode={s} enable_gen={d} generation={d}\n", .{
            mode,
            rep.status.enable_gen,
            rep.status.generation,
        });
        var qbuf: [32]u8 = undefined;
        for (rep.groups) |g| {
            try out.print("qgroupid={s} referenced={d} exclusive={d} referenced_compressed={d} exclusive_compressed={d} max_referenced={d} max_exclusive={d}\n", .{
                btrfs.quota.formatQgroupId(g.qgroupid, &qbuf),
                g.info.referenced,
                g.info.exclusive,
                g.info.referenced_compressed,
                g.info.exclusive_compressed,
                g.limit.max_referenced,
                g.limit.max_exclusive,
            });
        }
        return;
    }

    if (std.mem.eql(u8, sub, "enable")) {
        var simple = true;
        var scan_dir: []const u8 = "";
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (isFlag(a, "simple")) {
                simple = true;
            } else if (flagValueEq(a, "simple")) |v| {
                simple = std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1");
            } else if (isFlag(a, "scan-dir")) {
                if (i + 1 >= rest.len) return error.InvalidArguments;
                i += 1;
                scan_dir = rest[i];
            } else if (flagValueEq(a, "scan-dir")) |v| {
                scan_dir = v;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 1) return error.InvalidArguments;
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        try vol.fs.quotaEnable(simple);
        try out.print("Quota enabled (simple={})\n", .{simple});
        return;
    }

    if (std.mem.eql(u8, sub, "limit")) {
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        const scan_dir = try extractScanDir(allocator, rest, &pos);
        if (pos.items.len != 3 and pos.items.len != 4) return error.InvalidArguments;
        const max_ref = try std.fmt.parseInt(u64, pos.items[2], 10);
        const max_excl: ?u64 = if (pos.items.len == 4) try std.fmt.parseInt(u64, pos.items[3], 10) else null;

        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        const qid = try vol.fs.quotaSetLimit(pos.items[1], max_ref, max_excl);
        var qbuf: [32]u8 = undefined;
        try out.print("Quota limit set on qgroup {s} max_referenced={d} max_exclusive={d}\n", .{
            btrfs.quota.formatQgroupId(qid, &qbuf),
            max_ref,
            max_excl orelse 0,
        });
        return;
    }

    return error.InvalidArguments;
}

fn cmdVerity(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 3) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, rest, &pos);
    if (pos.items.len != 2) return error.InvalidArguments;

    if (std.mem.eql(u8, sub, "enable")) {
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();
        const digest = try vol.fs.enableVerity(pos.items[1]);
        try out.print("{s}\n", .{&digest});
        return;
    }

    if (std.mem.eql(u8, sub, "measure")) {
        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
        defer vol.close();
        const digest = try vol.fs.measureVerity(pos.items[1]);
        try out.print("{s}\n", .{&digest});
        return;
    }

    return error.InvalidArguments;
}

fn parseBoolFlagVal(v: []const u8) !bool {
    if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1")) return true;
    if (std.ascii.eqlIgnoreCase(v, "false") or std.mem.eql(u8, v, "0")) return false;
    return error.InvalidArguments;
}

fn cmdMkfs(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    var opts = btrfs.mkfs.defaultMkfsOptions();
    var size_bytes: u64 = 0;
    var use_vhdx = false;
    var vhdx_fixed = false;
    var vhdx_log = false;
    var force = false;

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "label")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.label = args[i];
        } else if (flagValueEq(a, "label")) |v| {
            opts.label = v;
        } else if (isFlag(a, "csum")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.csum_type = try btrfs.mkfs.parseCsumType(args[i]);
        } else if (flagValueEq(a, "csum")) |v| {
            opts.csum_type = try btrfs.mkfs.parseCsumType(v);
        } else if (isFlag(a, "data")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.data_profile = btrfs.ondisk.parseRaidProfile(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "data")) |v| {
            opts.data_profile = btrfs.ondisk.parseRaidProfile(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "metadata")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.metadata_profile = btrfs.ondisk.parseRaidProfile(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "metadata")) |v| {
            opts.metadata_profile = btrfs.ondisk.parseRaidProfile(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "features")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            try btrfs.mkfs.parseMkfsFeatures(args[i], &opts);
        } else if (flagValueEq(a, "features")) |v| {
            try btrfs.mkfs.parseMkfsFeatures(v, &opts);
        } else if (isFlag(a, "sectorsize")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.sector_size = try std.fmt.parseInt(u32, args[i], 10);
        } else if (flagValueEq(a, "sectorsize")) |v| {
            opts.sector_size = try std.fmt.parseInt(u32, v, 10);
        } else if (isFlag(a, "nodesize")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            opts.node_size = try std.fmt.parseInt(u32, args[i], 10);
        } else if (flagValueEq(a, "nodesize")) |v| {
            opts.node_size = try std.fmt.parseInt(u32, v, 10);
        } else if (isFlag(a, "size")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            size_bytes = try btrfs.mkfs.parseByteSize(args[i]);
        } else if (flagValueEq(a, "size")) |v| {
            size_bytes = try btrfs.mkfs.parseByteSize(v);
        } else if (isFlag(a, "vhdx")) {
            use_vhdx = true;
        } else if (flagValueEq(a, "vhdx")) |v| {
            use_vhdx = try parseBoolFlagVal(v);
        } else if (isFlag(a, "vhdx-fixed")) {
            vhdx_fixed = true;
        } else if (flagValueEq(a, "vhdx-fixed")) |v| {
            vhdx_fixed = try parseBoolFlagVal(v);
        } else if (isFlag(a, "vhdx-log")) {
            vhdx_log = true;
        } else if (flagValueEq(a, "vhdx-log")) |v| {
            vhdx_log = try parseBoolFlagVal(v);
        } else if (isFlag(a, "force")) {
            force = true;
        } else if (flagValueEq(a, "force")) |v| {
            force = try parseBoolFlagVal(v);
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }

    if (pos.items.len != 1) return error.InvalidArguments;
    const paths = try blockdev.splitDevicePaths(allocator, pos.items[0]);
    defer allocator.free(paths);

    const rep = try btrfs.mkfs.prepareAndFormatPathsWithOptions(allocator, paths, size_bytes, use_vhdx, vhdx_fixed, vhdx_log, force, opts);
    var uuid_buf: [36]u8 = undefined;
    var data_buf: [64]u8 = undefined;
    var meta_buf: [64]u8 = undefined;
    var sys_buf: [64]u8 = undefined;
    try out.print(
        "mkfs: fsid={s} label=\"{s}\" devices={d} total={d} used={d} csum={s} sector={d} node={d} data={s} meta={s} sys={s} compat_ro=0x{x} incompat=0x{x}\n",
        .{
            btrfs.ondisk.formatUuid(rep.fsid, &uuid_buf),
            rep.labelSlice(),
            rep.num_devices,
            rep.total_bytes,
            rep.bytes_used,
            btrfs.csum.csumTypeName(rep.csum_type),
            rep.sector_size,
            rep.node_size,
            btrfs.ondisk.formatBlockGroupFlags(rep.data_chunk_type, &data_buf),
            btrfs.ondisk.formatBlockGroupFlags(rep.meta_chunk_type, &meta_buf),
            btrfs.ondisk.formatBlockGroupFlags(rep.sys_chunk_type, &sys_buf),
            rep.compat_ro_flags,
            rep.incompat_flags,
        },
    );
}

fn cmdVhdx(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 2) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "diff")) {
        var force = false;
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        for (rest) |a| {
            if (isFlag(a, "force")) {
                force = true;
            } else if (flagValueEq(a, "force")) |v| {
                force = try parseBoolFlagVal(v);
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 2) return error.InvalidArguments;
        try vhdx.createDifferencing(allocator, pos.items[0], pos.items[1], force);
        try out.print("Created differencing VHDX: {s} (parent={s})\n", .{ pos.items[1], pos.items[0] });
        return;
    }

    if (std.mem.eql(u8, sub, "compact")) {
        if (rest.len != 1) return error.InvalidArguments;
        const rep = try vhdx.compact(allocator, rest[0]);
        try out.print(
            "vhdx compact: blocks_moved={d} before={d} after={d} reclaimed={d}\n",
            .{ rep.blocks_moved, rep.bytes_before, rep.bytes_after, rep.bytes_reclaimed },
        );
        return;
    }

    return error.InvalidArguments;
}

fn formatOptBool(v: ?bool) []const u8 {
    return if (v) |b| (if (b) "true" else "false") else "unknown";
}

fn cmdDefender(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 1) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "status")) {
        if (rest.len != 0) return error.InvalidArguments;
        var st = try defender.getStatus(allocator, io);
        defer st.deinit(allocator);

        try out.print("admin: {}\n", .{st.is_admin});
        try out.print("antivirus_enabled: {s}\n", .{formatOptBool(st.antivirus_enabled)});
        try out.print("realtime_protection: {s}\n", .{formatOptBool(st.realtime_protection_enabled)});
        try out.print("tamper_protection: {s}\n", .{formatOptBool(st.tamper_protection_enabled)});
        if (st.status_error) |se| {
            try out.print("status_error: {s}\n", .{se});
        }
        if (st.preference_error) |pe| {
            try out.print("preference_error: {s}\n", .{pe});
        }
        try out.print("exclusion_paths ({d}):\n", .{st.exclusion_paths.len});
        for (st.exclusion_paths) |p| {
            try out.print("  {s}\n", .{p});
        }
        try out.print("exclusion_processes ({d}):\n", .{st.exclusion_processes.len});
        for (st.exclusion_processes) |p| {
            try out.print("  {s}\n", .{p});
        }
        return;
    }

    if (std.mem.eql(u8, sub, "add")) {
        var confirm = false;
        var is_process = false;
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);

        for (rest) |a| {
            if (isFlag(a, "confirm")) {
                confirm = true;
            } else if (flagValueEq(a, "confirm")) |v| {
                confirm = try parseBoolFlagVal(v);
            } else if (isFlag(a, "process")) {
                is_process = true;
            } else if (flagValueEq(a, "process")) |v| {
                is_process = try parseBoolFlagVal(v);
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 1) return error.InvalidArguments;

        if (!confirm) {
            try err_out.writeAll(defender.risk_warning_text);
            return defender.DefenderError.ConfirmationRequired;
        }

        const applied = defender.addExclusion(allocator, io, pos.items[0], is_process, confirm) catch |err| {
            switch (err) {
                defender.DefenderError.UnsafeTarget => {
                    try err_out.writeAll("Refusing to add unsafe, system root, wildcard, or protected system path/process to Windows Defender exclusions.\n");
                },
                defender.DefenderError.AdminRequired => {
                    try err_out.writeAll("Administrator privileges are required to modify Windows Defender exclusions.\n");
                },
                else => {},
            }
            return err;
        };
        defer allocator.free(applied);
        const kind = if (is_process) "process" else "path";
        try out.print("Added Windows Defender {s} exclusion: {s}\n", .{ kind, applied });
        return;
    }

    if (std.mem.eql(u8, sub, "remove")) {
        var is_process = false;
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);

        for (rest) |a| {
            if (isFlag(a, "process")) {
                is_process = true;
            } else if (flagValueEq(a, "process")) |v| {
                is_process = try parseBoolFlagVal(v);
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 1) return error.InvalidArguments;

        const removed = defender.removeExclusion(allocator, io, pos.items[0], is_process) catch |err| {
            if (err == defender.DefenderError.AdminRequired) {
                try err_out.writeAll("Administrator privileges are required to modify Windows Defender exclusions.\n");
            }
            return err;
        };
        defer allocator.free(removed);
        const kind = if (is_process) "process" else "path";
        try out.print("Removed Windows Defender {s} exclusion: {s}\n", .{ kind, removed });
        return;
    }

    return error.InvalidArguments;
}

fn cmdMount(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var ro = false;
    var strict_sync = false;
    var enable_discard = false;
    var vhdx_log = false;
    var hide_dot_files = false;
    var case_sensitive = false;
    var enable_streams = true;
    var enable_acl = false;
    var debug_log = false;
    var comp_algo: u8 = btrfs.constants.compress_none;
    var unc_prefix: []const u8 = "";
    var mount_subvol: []const u8 = "";
    var vol_name: []const u8 = "";
    var ready_file: []const u8 = "";
    var stop_file: []const u8 = "";
    var scan_dir: []const u8 = "";

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "ro")) {
            ro = true;
        } else if (isFlag(a, "sync")) {
            strict_sync = true;
        } else if (isFlag(a, "discard")) {
            enable_discard = true;
        } else if (isFlag(a, "vhdx-log")) {
            vhdx_log = true;
        } else if (flagValueEq(a, "vhdx-log")) |v| {
            vhdx_log = try parseBoolFlagVal(v);
        } else if (isFlag(a, "hide-dot-files")) {
            hide_dot_files = true;
        } else if (flagValueEq(a, "hide-dot-files")) |v| {
            hide_dot_files = try parseBoolFlagVal(v);
        } else if (isFlag(a, "case-sensitive")) {
            case_sensitive = true;
        } else if (flagValueEq(a, "case-sensitive")) |v| {
            case_sensitive = try parseBoolFlagVal(v);
        } else if (isFlag(a, "streams")) {
            enable_streams = true;
        } else if (flagValueEq(a, "streams")) |v| {
            enable_streams = try parseBoolFlagVal(v);
        } else if (isFlag(a, "no-streams")) {
            enable_streams = false;
        } else if (flagValueEq(a, "no-streams")) |v| {
            enable_streams = !(try parseBoolFlagVal(v));
        } else if (isFlag(a, "acl")) {
            enable_acl = true;
        } else if (flagValueEq(a, "acl")) |v| {
            enable_acl = try parseBoolFlagVal(v);
        } else if (isFlag(a, "unc")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            unc_prefix = args[i];
        } else if (flagValueEq(a, "unc")) |v| {
            unc_prefix = v;
        } else if (isFlag(a, "subvol")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            mount_subvol = args[i];
        } else if (flagValueEq(a, "subvol")) |v| {
            mount_subvol = v;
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
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else {
            try pos.append(allocator, a);
        }
    }

    if (pos.items.len < 1 or pos.items.len > 2) return error.InvalidArguments;
    const src = pos.items[0];
    const mount_point = if (pos.items.len == 2) pos.items[1] else "";

    const use_writeback = !ro and !strict_sync;
    var vol = try OpenedVolume.openWithVhdx(allocator, io, src, scan_dir, ro, .{
        .writeback = use_writeback,
        .compress = comp_algo,
        .discard = enable_discard,
    }, .{ .enable_log_journal = vhdx_log and !ro });
    defer vol.close();

    if (mount_subvol.len > 0) {
        _ = try vol.fs.setMountSubvol(mount_subvol);
    }

    if (vol.fs.isReadOnlyForced()) {
        ro = true;
        try out.print("Warning: volume degraded to read-only ({s})\n", .{vol.fs.readOnlyReason()});
        try out.flush();
    }

    const eff_writeback = !ro and !strict_sync;
    const host = try winfsp.Host.mount(allocator, vol.fs, vol.dev_set.devices()[0], .{
        .mount_point = mount_point,
        .unc_prefix = unc_prefix,
        .volume_name = vol_name,
        .read_only = ro,
        .writeback = eff_writeback,
        .sync_mode = strict_sync,
        .discard = enable_discard and !ro,
        .compress = comp_algo,
        .hide_dot_files = hide_dot_files,
        .case_sensitive = case_sensitive,
        .enable_streams = enable_streams,
        .enable_acl = enable_acl,
        .debug_log = debug_log,
    });
    defer host.deinit();

    const eff_mp = try host.effectiveMountPoint(allocator);
    defer allocator.free(eff_mp);

    if (ready_file.len > 0) {
        const tmp_ready = try std.fmt.allocPrint(allocator, "{s}.tmp", .{ready_file});
        defer allocator.free(tmp_ready);
        const content = try std.fmt.allocPrint(allocator, "{s}\nreadOnly={}\n", .{ eff_mp, ro or vol.fs.isReadOnly() });
        defer allocator.free(content);
        if (writeFilePath(io, tmp_ready, content)) {
            renamePath(io, tmp_ready, ready_file) catch {
                writeFilePath(io, ready_file, content) catch {};
            };
        } else |_| {
            writeFilePath(io, ready_file, content) catch {};
        }
    }

    const mode_str = if (vol.fs.isReadOnlyForced())
        "read-only (forced)"
    else if (ro)
        "read-only"
    else if (eff_writeback)
        "read-write, writeback"
    else
        "read-write, sync";
    try out.print("Mounted {s} at {s} ({s}). Press Ctrl+C to unmount.\n", .{ src, eff_mp, mode_str });
    try out.flush();

    if (comptime builtin.os.tag == .windows) {
        g_ctrl_c_requested.store(false, .release);
        _ = WinConsole.SetConsoleCtrlHandler(WinConsole.ctrlHandler, 1);
        defer _ = WinConsole.SetConsoleCtrlHandler(WinConsole.ctrlHandler, 0);

        while (!host.isStopped()) {
            if (g_ctrl_c_requested.load(.acquire)) {
                try out.writeAll("Unmounting...\n");
                try out.flush();
                break;
            }
            if (stop_file.len > 0 and pathExists(io, stop_file)) {
                try out.writeAll("Stop signal received, unmounting...\n");
                try out.flush();
                break;
            }
            WinConsole.Sleep(25);
        }
        // ZIG-WIN-UNMOUNT-WRITEBACK: Always execute final unmount flush/orphan cleanup and propagate
        // any writeback or sync failure to CLI exit code (covers Ctrl+C, stop-file, AND dispatcher self-stop!).
        try host.stop();
    }
}
