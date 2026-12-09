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
        } else if (std.mem.eql(u8, cmd, "upgrade")) {
            break :blk cmdUpgrade(allocator, stdout, rest);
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
        \\  vhdx compact [-no-vhdx-log] <file.vhdx>              Reclaim holes and shrink physical VHDX size (journaled by default)
        \\  defender status|add -confirm [-process] <target>|remove [-process] <target>
        \\  mount [-ro] [-sync] [-discard] [-vhdx-log] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-acl] [-unc \btrfs\share] [-subvol ID|PATH] [-part N] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync always|on-flush] [-dirty-mb N] [-backpressure-mb N] [-flush-interval-ms N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-control-pipe NAME] [-no-live-upgrade] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-scan-dir DIR] [-debug] <devices> [mountpoint]
        \\  upgrade [-mount X: | -pipe NAME] [-exe PATH] [-volname NAME] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync always|on-flush] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-status] [-simulate-fail] [-timeout-sec N]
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
        var eff_opts = opts;
        if (eff_opts.vhdx_open_ns == 0) eff_opts.vhdx_open_ns = dev_set.open_duration_ns;
        const fs = try btrfs.FS.openMulti(allocator, dev_set.devices(), eff_opts);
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
        var enable_log = true;
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        for (rest) |a| {
            if (isFlag(a, "no-vhdx-log")) {
                enable_log = false;
            } else if (isFlag(a, "vhdx-log")) {
                enable_log = true;
            } else if (flagValueEq(a, "vhdx-log")) |v| {
                enable_log = try parseBoolFlagVal(v);
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 1) return error.InvalidArguments;
        const rep = try vhdx.compactWithOptions(allocator, pos.items[0], .{ .enable_log_journal = enable_log });
        try out.print(
            "vhdx compact: blocks_moved={d} before={d} after={d} reclaimed={d} vhdx_log={}\n",
            .{ rep.blocks_moved, rep.bytes_before, rep.bytes_after, rep.bytes_reclaimed, enable_log },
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

fn takeFlagValue(args: []const []const u8, idx: *usize, name: []const u8) !?[]const u8 {
    const a = args[idx.*];
    if (isFlag(a, name)) {
        if (idx.* + 1 >= args.len) return error.InvalidArguments;
        idx.* += 1;
        return args[idx.*];
    }
    if (flagValueEq(a, name)) |v| return v;
    return null;
}

fn writeMetricsSnapshotBestEffort(
    allocator: std.mem.Allocator,
    path: []const u8,
    fs: *btrfs.FS,
    dev_set: *const blockdev.OpenedDeviceSet,
    winfsp_metrics: ?*const btrfs.metrics.WinFspMetrics,
    file_info_timeout_ms: ?u32,
    dir_case_cache_max_dirs: usize,
    dir_case_cache_max_entries: usize,
    live_upgrade_active: bool,
    enable_streams: bool,
) void {
    if (path.len == 0) return;
    const vhdx_agg = dev_set.aggregateVhdxMetrics();
    const snap_in = fs.buildMetricsSnapshotInput(
        dev_set.open_duration_ns,
        if (vhdx_agg.devices > 0) vhdx_agg else null,
        winfsp_metrics,
        file_info_timeout_ms,
        dir_case_cache_max_dirs,
        dir_case_cache_max_entries,
        live_upgrade_active,
        enable_streams,
    );
    const json = btrfs.metrics.serializeMetricsSnapshotJson(allocator, snap_in) catch return;
    defer allocator.free(json);
    btrfs.metrics.writeFileAtomic(allocator, path, json) catch {};
}

fn formatMountConfigSummaryJson(
    allocator: std.mem.Allocator,
    fs: *btrfs.FS,
    file_info_timeout_ms: u32,
    live_upgrade_active: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    const sb = fs.superblock();
    const dirty_mb = @as(f64, @floatFromInt(fs.dirty_threshold_bytes)) / (1024.0 * 1024.0);
    const bp_mb = @as(f64, @floatFromInt(fs.dirty_backpressure_bytes)) / (1024.0 * 1024.0);
    const flush_ms: i64 = if (fs.writeback_enabled and fs.flush_interval_ms > 0) @intCast(fs.flush_interval_ms) else -1;
    try w.writeAll("\"profile\":");
    try btrfs.metrics.writeJsonEscaped(w, fs.profile.name());
    try w.writeAll(",\"post_sb_sync\":");
    try btrfs.metrics.writeJsonEscaped(w, fs.post_sb_sync.name());
    try w.writeAll(",\"compression\":");
    try btrfs.metrics.writeJsonEscaped(w, btrfs.compress.compressAlgoName(fs.default_compress));
    try w.writeAll(",\"csum\":");
    try btrfs.metrics.writeJsonEscaped(w, btrfs.csum.csumTypeName(sb.csum_type));
    try w.print(
        ",\"dirty_mb\":{d:.2},\"backpressure_mb\":{d:.2},\"flush_interval_ms\":{d},\"node_cache_capacity\":{d},\"file_info_timeout_ms\":",
        .{ dirty_mb, bp_mb, flush_ms, fs.node_cache.capacity() },
    );
    if (file_info_timeout_ms == btrfs.metrics.file_info_timeout_infinite) {
        try w.writeAll("\"infinite\"");
    } else {
        try w.print("{d}", .{file_info_timeout_ms});
    }
    try w.print(",\"live_upgrade_active\":{}", .{live_upgrade_active});
    return out.toOwnedSlice();
}

fn cmdMount(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    const lu = winfsp.live_upgrade;
    var cfg: lu.LiveUpgradeMountConfig = .{
        .part = g_cli_part_num,
    };
    var enable_live_upgrade = true;
    var takeover_pipe: []const u8 = "";

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "ro")) {
            cfg.readOnly = true;
        } else if (isFlag(a, "sync")) {
            cfg.syncMode = true;
        } else if (isFlag(a, "discard")) {
            cfg.discard = true;
        } else if (isFlag(a, "vhdx-log")) {
            cfg.vhdxLog = true;
        } else if (flagValueEq(a, "vhdx-log")) |v| {
            cfg.vhdxLog = try parseBoolFlagVal(v);
        } else if (isFlag(a, "hide-dot-files")) {
            cfg.hideDotFiles = true;
        } else if (flagValueEq(a, "hide-dot-files")) |v| {
            cfg.hideDotFiles = try parseBoolFlagVal(v);
        } else if (isFlag(a, "case-sensitive")) {
            cfg.caseSensitive = true;
        } else if (flagValueEq(a, "case-sensitive")) |v| {
            cfg.caseSensitive = try parseBoolFlagVal(v);
        } else if (isFlag(a, "streams")) {
            cfg.enableStreams = true;
        } else if (flagValueEq(a, "streams")) |v| {
            cfg.enableStreams = try parseBoolFlagVal(v);
        } else if (isFlag(a, "no-streams")) {
            cfg.enableStreams = false;
        } else if (flagValueEq(a, "no-streams")) |v| {
            cfg.enableStreams = !(try parseBoolFlagVal(v));
        } else if (isFlag(a, "acl")) {
            cfg.enableAcl = true;
        } else if (flagValueEq(a, "acl")) |v| {
            cfg.enableAcl = try parseBoolFlagVal(v);
        } else if (isFlag(a, "debug")) {
            cfg.debugLog = true;
        } else if (isFlag(a, "no-live-upgrade")) {
            enable_live_upgrade = false;
        } else if (try takeFlagValue(args, &i, "takeover-pipe")) |v| {
            takeover_pipe = v;
        } else if (try takeFlagValue(args, &i, "unc")) |v| {
            cfg.uncPrefix = v;
        } else if (try takeFlagValue(args, &i, "subvol")) |v| {
            cfg.subvol = v;
        } else if (try takeFlagValue(args, &i, "compress")) |v| {
            cfg.compression = btrfs.compress.parseCompressAlgo(v) orelse return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "volname")) |v| {
            cfg.volumeName = v;
        } else if (try takeFlagValue(args, &i, "ready-file")) |v| {
            cfg.readyFile = v;
        } else if (try takeFlagValue(args, &i, "stop-file")) |v| {
            cfg.stopFile = v;
        } else if (try takeFlagValue(args, &i, "scan-dir")) |v| {
            cfg.scanDir = v;
        } else if (try takeFlagValue(args, &i, "profile")) |v| {
            const p = btrfs.metrics.TuningProfile.parse(v) catch return error.InvalidArguments;
            cfg.profile = p.name();
        } else if (try takeFlagValue(args, &i, "post-sb-sync")) |v| {
            const m = btrfs.metrics.PostSbSyncMode.parse(v) catch return error.InvalidArguments;
            cfg.postSbSync = m.name();
        } else if (try takeFlagValue(args, &i, "dirty-mb")) |v| {
            cfg.dirtyMb = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "backpressure-mb")) |v| {
            cfg.backpressureMb = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "flush-interval-ms")) |v| {
            const parsed_f = std.fmt.parseInt(i64, v, 10) catch return error.InvalidArguments;
            cfg.flushIntervalMs = if (parsed_f < 0) -1 else if (parsed_f == 0) 0 else @max(@as(i64, 100), parsed_f);
        } else if (try takeFlagValue(args, &i, "node-cache-nodes")) |v| {
            cfg.nodeCacheNodes = @max(@as(usize, 64), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "comp-cache-mb")) |v| {
            cfg.compCacheMb = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "staged-max-ops")) |v| {
            cfg.stagedMaxOps = @max(@as(usize, 64), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "staged-max-dirty-nodes")) |v| {
            cfg.stagedMaxDirtyNodes = @max(@as(usize, 16), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "staged-max-delayed-refs")) |v| {
            cfg.stagedMaxDelayedRefs = @max(@as(usize, 64), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "file-info-timeout-ms")) |v| {
            cfg.fileInfoTimeoutMs = try btrfs.metrics.parseFileInfoTimeoutMs(v);
        } else if (try takeFlagValue(args, &i, "case-cache-dirs")) |v| {
            cfg.dirCaseCacheMaxDirs = @max(@as(usize, 1), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "case-cache-entries")) |v| {
            cfg.dirCaseCacheMaxEntries = @max(@as(usize, 1), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "metrics-file")) |v| {
            cfg.metricsFile = v;
        } else if (try takeFlagValue(args, &i, "metrics-interval-sec")) |v| {
            cfg.metricsIntervalSec = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "event-log")) |v| {
            cfg.eventLog = v;
        } else if (try takeFlagValue(args, &i, "control-pipe")) |v| {
            cfg.controlPipe = v;
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }

    if (takeover_pipe.len > 0) {
        if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
        return runTakeoverStandby(allocator, io, out, takeover_pipe);
    }

    if (pos.items.len < 1 or pos.items.len > 2) return error.InvalidArguments;
    cfg.deviceSpec = pos.items[0];
    cfg.mountPoint = if (pos.items.len == 2) pos.items[1] else "";

    const event_log: ?*btrfs.metrics.BtrfsEventLog = if (cfg.eventLog.len > 0)
        try btrfs.metrics.BtrfsEventLog.init(allocator, cfg.eventLog)
    else
        null;
    defer if (event_log) |el| el.deinit();

    const tuning = cfg.resolveTuning();
    const open_opts = cfg.buildOpenOptions(event_log, 0);
    var vol = try OpenedVolume.openWithVhdx(
        allocator,
        io,
        cfg.deviceSpec,
        cfg.scanDirStr(),
        cfg.readOnly,
        open_opts,
        .{ .enable_log_journal = cfg.vhdxLog and !cfg.readOnly },
    );
    var vol_owned = true;
    defer if (vol_owned) vol.close();

    if (cfg.subvol.len > 0) {
        _ = try vol.fs.setMountSubvol(cfg.subvol);
    }

    var effective_ro = cfg.readOnly;
    if (vol.fs.isReadOnlyForced()) {
        effective_ro = true;
        try out.print("Warning: volume degraded to read-only ({s})\n", .{vol.fs.readOnlyReason()});
        try out.flush();
    }

    const eff_writeback = !effective_ro and !cfg.syncMode;
    const host = try winfsp.Host.mount(allocator, vol.fs, vol.dev_set.devices()[0], .{
        .mount_point = cfg.mountPoint,
        .unc_prefix = cfg.uncPrefix,
        .volume_name = cfg.volumeName,
        .read_only = effective_ro,
        .writeback = eff_writeback,
        .sync_mode = cfg.syncMode,
        .discard = cfg.discard and !effective_ro,
        .compress = cfg.compression,
        .flush_interval_ms = tuning.flush_interval_ms,
        .hide_dot_files = cfg.hideDotFiles,
        .case_sensitive = cfg.caseSensitive,
        .enable_streams = cfg.enableStreams,
        .enable_acl = cfg.enableAcl,
        .debug_log = cfg.debugLog,
        .file_info_timeout_ms = tuning.file_info_timeout_ms,
        .dir_case_cache_max_dirs = tuning.dir_case_cache_max_dirs,
        .dir_case_cache_max_entries = tuning.dir_case_cache_max_entries,
        .enable_live_upgrade = enable_live_upgrade,
    });
    defer host.deinit();

    const eff_mp = try host.effectiveMountPoint(allocator);
    defer allocator.free(eff_mp);
    cfg.mountPoint = eff_mp;

    var auto_pipe_owned: ?[]u8 = null;
    defer if (auto_pipe_owned) |ap| allocator.free(ap);
    if (cfg.controlPipe.len == 0 and enable_live_upgrade) {
        auto_pipe_owned = try lu.defaultControlPipeName(allocator, eff_mp);
        cfg.controlPipe = auto_pipe_owned.?;
    }

    vol_owned = false; // ownership transferred to runMountedHostLoop
    try runMountedHostLoop(
        allocator,
        io,
        out,
        host,
        vol,
        cfg,
        event_log,
        effective_ro,
        true,
        0,
        null,
    );
}

fn runTakeoverStandby(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, takeover_pipe: []const u8) !void {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    const lu = winfsp.live_upgrade;

    // Pre-warm WinFsp DLL & ABI check before waiting on takeover pipe!
    _ = winfsp.host.probeLiveUpgradeAbi(allocator) catch {};

    var overrides_parsed: ?std.json.Parsed(lu.LiveUpgradeHandoffRequest) = null;
    defer if (overrides_parsed) |*op| op.deinit();

    var payload_parsed: ?std.json.Parsed(lu.LiveUpgradeHandoffPayload) = null;
    defer if (payload_parsed) |*pp| pp.deinit();

    var event_log: ?*btrfs.metrics.BtrfsEventLog = null;
    var event_log_transferred = false;
    defer if (!event_log_transferred) {
        if (event_log) |el| el.deinit();
    };

    var vol_opt: ?OpenedVolume = null;
    var host_opt: ?*winfsp.Host = null;
    var timings: lu.StandbyTakeoverTimings = .{};
    var final_cfg: lu.LiveUpgradeMountConfig = .{};
    var old_pid: u32 = 0;

    while (host_opt == null) {
        const srv = try lu.createPipeServer(allocator, takeover_pipe);
        defer lu.disconnectAndClosePipe(srv);
        try lu.waitForPipeClient(srv);

        while (true) {
            const recv_t0 = btrfs.metrics.monotonicNs();
            const frame_opt = lu.readFrameAlloc(allocator, srv) catch break;
            const recv_ms = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(recv_t0));
            const frame = frame_opt orelse break;
            defer allocator.free(frame);

            const tab_pos = std.mem.indexOfScalar(u8, frame[0..@min(frame.len, 32)], '\t');
            const cmd_str = if (tab_pos) |tp| frame[0..tp] else frame;
            const body = if (tab_pos) |tp| frame[tp + 1 ..] else "";

            if (std.mem.eql(u8, cmd_str, "PING")) {
                // Keep pure `OK\t<pid>` format for strict wire compatibility with C# and Go upgrade orchestrators.
                const reply = try std.fmt.allocPrint(allocator, "OK\t{d}", .{btrfs.metrics.currentProcessId()});
                defer allocator.free(reply);
                try lu.writeFrame(srv, reply);
            } else if (std.mem.eql(u8, cmd_str, "OVERRIDES")) {
                const parsed_ov = lu.parseJsonAlloc(lu.LiveUpgradeHandoffRequest, allocator, body) catch |err| {
                    const emsg = std.fmt.allocPrint(allocator, "ERR\tinvalid overrides: {s}", .{@errorName(err)}) catch "ERR\tinvalid overrides";
                    defer if (!std.mem.eql(u8, emsg, "ERR\tinvalid overrides")) allocator.free(emsg);
                    lu.writeFrame(srv, emsg) catch {};
                    continue;
                };
                const effective_pss_mode: btrfs.metrics.PostSbSyncMode = blk: {
                    if (parsed_ov.value.effectiveOverridePostSbSync()) |ov_pss| {
                        break :blk btrfs.metrics.PostSbSyncMode.parse(ov_pss) catch {
                            var drop_ov = parsed_ov;
                            drop_ov.deinit();
                            lu.writeFrame(srv, "ERR\tinvalid overridePostSbSync") catch {};
                            continue;
                        };
                    }
                    break :blk .always;
                };
                if (overrides_parsed) |*old_ov| old_ov.deinit();
                overrides_parsed = parsed_ov;
                // Unified 3-language protocol: ALWAYS reply exact `OK\tpost_sb_sync=<always|on-flush>`!
                const ack = try std.fmt.allocPrint(allocator, "OK\tpost_sb_sync={s}", .{effective_pss_mode.name()});
                defer allocator.free(ack);
                try lu.writeFrame(srv, ack);
            } else if (std.mem.eql(u8, cmd_str, "QUIT")) {
                try lu.writeFrame(srv, "OK");
                return;
            } else if (std.mem.eql(u8, cmd_str, "TAKEOVER")) {
                const payload_bytes: u64 = frame.len;
                const dec_t0 = btrfs.metrics.monotonicNs();
                payload_parsed = lu.parseJsonAlloc(lu.LiveUpgradeHandoffPayload, allocator, body) catch |err| {
                    const msg = std.fmt.allocPrint(allocator, "ERR\tdecode failed: {s}", .{@errorName(err)}) catch "ERR\tdecode failed";
                    defer if (!std.mem.eql(u8, msg, "ERR\tdecode failed")) allocator.free(msg);
                    lu.writeFrame(srv, msg) catch {};
                    std.process.exit(1);
                };
                const decode_ms = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(dec_t0));
                var p = payload_parsed.?.value;
                old_pid = p.oldPid;

                if (p.simulateTakeoverFailure) {
                    lu.closeDuplicatedTakeoverHandles(p.volumeHandle, p.mountHandle);
                    lu.writeFrame(srv, "ERR\tSimulated takeover validation failure (-simulate-fail)") catch {};
                    std.process.exit(1);
                }

                final_cfg = if (overrides_parsed) |ov|
                    p.config.applyOverrides(ov.value, p.mountPoint)
                else
                    p.config;
                p.config = final_cfg;
                if (overrides_parsed) |ov| {
                    if (ov.value.overrideVolumeName) |vn| {
                        if (vn.len > 0) p.volumeLabel = vn;
                    }
                }
                g_cli_part_num = final_cfg.part;

                if (final_cfg.eventLog.len > 0) {
                    event_log = btrfs.metrics.BtrfsEventLog.init(allocator, final_cfg.eventLog) catch null;
                }

                const vhdx_t0 = btrfs.metrics.monotonicNs();
                var dev_set = blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(
                    allocator,
                    io,
                    final_cfg.deviceSpec,
                    final_cfg.scanDirStr(),
                    final_cfg.readOnly,
                    .{ .enable_log_journal = final_cfg.vhdxLog and !final_cfg.readOnly },
                    final_cfg.part,
                ) catch |err| {
                    lu.closeDuplicatedTakeoverHandles(p.volumeHandle, p.mountHandle);
                    const msg = std.fmt.allocPrint(allocator, "ERR\tdevice open failed: {s}", .{@errorName(err)}) catch "ERR\tdevice open failed";
                    defer if (!std.mem.eql(u8, msg, "ERR\tdevice open failed")) allocator.free(msg);
                    lu.writeFrame(srv, msg) catch {};
                    std.process.exit(1);
                };
                const vhdx_open_ms = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(vhdx_t0));

                const fs_t0 = btrfs.metrics.monotonicNs();
                const open_opts = final_cfg.buildOpenOptions(event_log, dev_set.open_duration_ns);
                const fs = btrfs.FS.openMulti(allocator, dev_set.devices(), open_opts) catch |err| {
                    dev_set.close();
                    lu.closeDuplicatedTakeoverHandles(p.volumeHandle, p.mountHandle);
                    const msg = std.fmt.allocPrint(allocator, "ERR\tfs open failed: {s}", .{@errorName(err)}) catch "ERR\tfs open failed";
                    defer if (!std.mem.eql(u8, msg, "ERR\tfs open failed")) allocator.free(msg);
                    lu.writeFrame(srv, msg) catch {};
                    std.process.exit(1);
                };
                if (final_cfg.subvol.len > 0) {
                    _ = fs.setMountSubvol(final_cfg.subvol) catch {};
                }
                const fs_open_ms = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(fs_t0));

                var import_ms: f64 = 0;
                var start_threads_ms: f64 = 0;
                const host = winfsp.Host.attachForLiveTakeover(
                    allocator,
                    fs,
                    dev_set.devices()[0],
                    p,
                    &import_ms,
                    &start_threads_ms,
                ) catch |err| {
                    fs.close();
                    dev_set.close();
                    lu.closeDuplicatedTakeoverHandles(p.volumeHandle, p.mountHandle);
                    const msg = std.fmt.allocPrint(allocator, "ERR\tattach failed: {s}", .{@errorName(err)}) catch "ERR\tattach failed";
                    defer if (!std.mem.eql(u8, msg, "ERR\tattach failed")) allocator.free(msg);
                    lu.writeFrame(srv, msg) catch {};
                    std.process.exit(1);
                };

                vol_opt = .{ .dev_set = dev_set, .fs = fs };
                host_opt = host;
                timings = .{
                    .standbyRecvMs = recv_ms,
                    .standbyDecodeMs = decode_ms,
                    .standbyVhdxOpenMs = vhdx_open_ms,
                    .standbyFsOpenMs = fs_open_ms,
                    .standbyImportHandlesMs = import_ms,
                    .standbyStartThreadsMs = start_threads_ms,
                    .payloadBytes = payload_bytes,
                    .handlesTransferred = p.handleSlice().len,
                };

                const timings_json = lu.serializeJsonAlloc(allocator, timings) catch "{}";
                defer if (!std.mem.eql(u8, timings_json, "{}")) allocator.free(timings_json);
                const ok_reply = try std.fmt.allocPrint(allocator, "OK\t{d}\t{s}", .{ btrfs.metrics.currentProcessId(), timings_json });
                defer allocator.free(ok_reply);
                lu.writeFrame(srv, ok_reply) catch {
                    host.abortTakeoverBeforeRelease();
                    host.deinit();
                    fs.close();
                    dev_set.close();
                    std.process.exit(1);
                };
                host.releaseCustomOverlappedGate();
                break;
            } else {
                lu.writeFrame(srv, "ERR\tunknown takeover command") catch {};
            }
        }
    }

    const host = host_opt.?;
    defer host.deinit();
    event_log_transferred = true;
    defer if (event_log) |el| el.deinit();

    var auto_pipe_owned: ?[]u8 = null;
    defer if (auto_pipe_owned) |ap| allocator.free(ap);
    if (final_cfg.controlPipe.len == 0) {
        const eff_mp_tmp = host.effectiveMountPoint(allocator) catch "";
        defer if (eff_mp_tmp.len > 0) allocator.free(eff_mp_tmp);
        if (eff_mp_tmp.len > 0) {
            auto_pipe_owned = try lu.defaultControlPipeName(allocator, eff_mp_tmp);
            final_cfg.controlPipe = auto_pipe_owned.?;
        }
    }

    // Give old process a moment to detach & release the control pipe name before rebinding it.
    if (old_pid != 0) {
        _ = lu.waitForProcessExitMs(old_pid, 3000);
    }

    try runMountedHostLoop(
        allocator,
        io,
        out,
        host,
        vol_opt.?,
        final_cfg,
        event_log,
        final_cfg.readOnly,
        false,
        old_pid,
        timings,
    );
}

fn runMountedHostLoop(
    allocator: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    host: *winfsp.Host,
    initial_vol: OpenedVolume,
    cfg: winfsp.live_upgrade.LiveUpgradeMountConfig,
    event_log: ?*btrfs.metrics.BtrfsEventLog,
    effective_ro: bool,
    write_ready_file: bool,
    prev_pid: u32,
    takeover_timings: ?winfsp.live_upgrade.StandbyTakeoverTimings,
) !void {
    const lu = winfsp.live_upgrade;
    var active_vol: ?OpenedVolume = initial_vol;
    var engine_lock: blockdev.RwLock = .{};
    defer {
        engine_lock.lockExclusive();
        if (active_vol) |*v| {
            v.close();
            active_vol = null;
        }
        engine_lock.unlockExclusive();
    }
    // LIFO defer order: ALWAYS stop WinFsp host BEFORE closing active_vol, even on error unwind!
    defer {
        if (!host.wasHandedOff()) {
            host.stop() catch {};
        }
    }

    const eff_mp = try host.effectiveMountPoint(allocator);
    defer allocator.free(eff_mp);

    if (write_ready_file and cfg.readyFile.len > 0) {
        const tmp_ready = try std.fmt.allocPrint(allocator, "{s}.tmp", .{cfg.readyFile});
        defer allocator.free(tmp_ready);
        const content = try std.fmt.allocPrint(allocator, "{s}\nreadOnly={}\n", .{ eff_mp, effective_ro or active_vol.?.fs.isReadOnly() });
        defer allocator.free(content);
        if (writeFilePath(io, tmp_ready, content)) {
            renamePath(io, tmp_ready, cfg.readyFile) catch {
                writeFilePath(io, cfg.readyFile, content) catch {};
            };
        } else |_| {
            writeFilePath(io, cfg.readyFile, content) catch {};
        }
    }

    const is_live = if (comptime builtin.os.tag == .windows) host.liveUpgradeActive() else false;
    const eff_fit: u32 = if (comptime builtin.os.tag == .windows) host.effective_file_info_timeout_ms else btrfs.metrics.file_info_timeout_infinite;
    const cc_dirs: usize = if (comptime builtin.os.tag == .windows) host.case_cache_max_dirs else 1024;
    const cc_entries: usize = if (comptime builtin.os.tag == .windows) host.case_cache_max_entries else 262_144;

    if (event_log) |el| {
        const cfg_json = formatMountConfigSummaryJson(allocator, active_vol.?.fs, eff_fit, is_live) catch "";
        defer if (cfg_json.len > 0) allocator.free(cfg_json);
        var ev_buf: std.Io.Writer.Allocating = .init(allocator);
        defer ev_buf.deinit();
        const ew = &ev_buf.writer;
        ew.writeAll("\"mount_point\":") catch {};
        btrfs.metrics.writeJsonEscaped(ew, eff_mp) catch {};
        ew.writeAll(",\"device_spec\":") catch {};
        btrfs.metrics.writeJsonEscaped(ew, cfg.deviceSpec) catch {};
        if (takeover_timings) |tt| {
            ew.print(
                ",\"old_pid\":{d},\"handles_transferred\":{d},\"payload_bytes\":{d},\"standby_recv_ms\":{d:.3},\"standby_decode_ms\":{d:.3},\"standby_vhdx_open_ms\":{d:.3},\"standby_fs_open_ms\":{d:.3},\"standby_import_handles_ms\":{d:.3},\"standby_start_threads_ms\":{d:.3}",
                .{ prev_pid, tt.handlesTransferred, tt.payloadBytes, tt.standbyRecvMs, tt.standbyDecodeMs, tt.standbyVhdxOpenMs, tt.standbyFsOpenMs, tt.standbyImportHandlesMs, tt.standbyStartThreadsMs },
            ) catch {};
            if (cfg_json.len > 0) {
                ew.writeByte(',') catch {};
                ew.writeAll(cfg_json) catch {};
            }
            el.writeEventRawFields("takeover_completed", ev_buf.written());
        } else {
            const m = &active_vol.?.fs.metrics;
            ew.print(
                ",\"read_only\":{},\"vhdx_open_us\":{d},\"chunk_tree_load_us\":{d},\"root_tree_load_us\":{d}",
                .{
                    effective_ro,
                    btrfs.metrics.nsToUs(m.vhdx_open_ns.load(.monotonic)),
                    btrfs.metrics.nsToUs(m.chunk_tree_load_ns.load(.monotonic)),
                    btrfs.metrics.nsToUs(m.root_tree_load_ns.load(.monotonic)),
                },
            ) catch {};
            if (cfg_json.len > 0) {
                ew.writeByte(',') catch {};
                ew.writeAll(cfg_json) catch {};
            }
            el.writeEventRawFields("mount_started", ev_buf.written());
        }
    }

    const mode_str = if (active_vol.?.fs.isReadOnlyForced())
        "read-only (forced)"
    else if (effective_ro)
        "read-only"
    else if (!cfg.syncMode)
        "read-write, writeback"
    else
        "read-write, sync";
    if (takeover_timings == null) {
        if (cfg.controlPipe.len > 0) {
            out.print("Mounted {s} at {s} ({s}, pid={d}) [upgrade-pipe={s}]. Press Ctrl+C to unmount.\n", .{
                cfg.deviceSpec, eff_mp, mode_str, btrfs.metrics.currentProcessId(), cfg.controlPipe,
            }) catch {};
        } else {
            out.print("Mounted {s} at {s} ({s}, pid={d}). Press Ctrl+C to unmount.\n", .{
                cfg.deviceSpec, eff_mp, mode_str, btrfs.metrics.currentProcessId(),
            }) catch {};
        }
        out.flush() catch {};
    }

    if (comptime builtin.os.tag == .windows) {
        g_ctrl_c_requested.store(false, .release);
        _ = WinConsole.SetConsoleCtrlHandler(WinConsole.ctrlHandler, 1);
        defer _ = WinConsole.SetConsoleCtrlHandler(WinConsole.ctrlHandler, 0);

        var loop_stop: std.atomic.Value(bool) = .init(false);

        // Background periodic metrics snapshot writer
        const MetricsWorker = struct {
            allocator: std.mem.Allocator,
            host: *winfsp.Host,
            active_vol: *?OpenedVolume,
            engine_lock: *blockdev.RwLock,
            cfg: lu.LiveUpgradeMountConfig,
            stop_flag: *std.atomic.Value(bool),

            fn run(ctx: *@This()) void {
                const interval_ms: u64 = @as(u64, @max(@as(u32, 1), ctx.cfg.metricsIntervalSec)) * 1000;
                var last_ms = btrfs.ondisk.monotonicMillis();
                while (!ctx.stop_flag.load(.acquire)) {
                    WinConsole.Sleep(100);
                    if (ctx.stop_flag.load(.acquire)) break;
                    const now_ms = btrfs.ondisk.monotonicMillis();
                    if (now_ms >= last_ms and (now_ms - last_ms) >= interval_ms) {
                        last_ms = now_ms;
                        ctx.engine_lock.lockShared();
                        if (ctx.active_vol.*) |*v| {
                            writeMetricsSnapshotBestEffort(
                                ctx.allocator,
                                ctx.cfg.metricsFile,
                                v.fs,
                                &v.dev_set,
                                &ctx.host.metrics,
                                ctx.host.effective_file_info_timeout_ms,
                                ctx.host.case_cache_max_dirs,
                                ctx.host.case_cache_max_entries,
                                ctx.host.liveUpgradeActive(),
                                ctx.cfg.enableStreams,
                            );
                        }
                        ctx.engine_lock.unlockShared();
                    }
                }
            }
        };

        var metrics_ctx: MetricsWorker = .{
            .allocator = allocator,
            .host = host,
            .active_vol = &active_vol,
            .engine_lock = &engine_lock,
            .cfg = cfg,
            .stop_flag = &loop_stop,
        };
        var metrics_thread: ?std.Thread = null;
        if (cfg.metricsFile.len > 0) {
            // Write an initial snapshot right after mount!
            writeMetricsSnapshotBestEffort(
                allocator,
                cfg.metricsFile,
                active_vol.?.fs,
                &active_vol.?.dev_set,
                &host.metrics,
                eff_fit,
                cc_dirs,
                cc_entries,
                is_live,
                cfg.enableStreams,
            );
            metrics_thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, MetricsWorker.run, .{&metrics_ctx}) catch null;
        }
        defer {
            loop_stop.store(true, .release);
            if (metrics_thread) |mt| mt.join();
        }

        // Control Pipe server thread for Plan D STATUS & HANDOFF (OVERLAPPED + CancelIoEx on unmount)
        const CtrlServer = struct {
            allocator: std.mem.Allocator,
            io: Io,
            host: *winfsp.Host,
            active_vol: *?OpenedVolume,
            engine_lock: *blockdev.RwLock,
            cfg: lu.LiveUpgradeMountConfig,
            eff_mp: []const u8,
            event_log: ?*btrfs.metrics.BtrfsEventLog,
            takeover_timings: ?lu.StandbyTakeoverTimings,
            stop_flag: *std.atomic.Value(bool),
            cancel_event: lu.CancelEvent,

            fn run(ctx: *@This()) void {
                while (!ctx.stop_flag.load(.acquire)) {
                    const srv = lu.createPipeServer(ctx.allocator, ctx.cfg.controlPipe) catch {
                        WinConsole.Sleep(100);
                        continue;
                    };
                    defer lu.disconnectAndClosePipeCancelable(srv, ctx.cancel_event, 500);
                    lu.waitForPipeClientCancelable(srv, ctx.cancel_event, 0xFFFFFFFF) catch continue;
                    if (ctx.stop_flag.load(.acquire)) break;

                    const frame = (lu.readFrameAllocCancelable(ctx.allocator, srv, ctx.cancel_event, 10000) catch continue) orelse continue;
                    defer ctx.allocator.free(frame);

                    const tab_pos = std.mem.indexOfScalar(u8, frame[0..@min(frame.len, 32)], '\t');
                    const cmd_str = if (tab_pos) |tp| frame[0..tp] else frame;
                    const body = if (tab_pos) |tp| frame[tp + 1 ..] else "";

                    if (std.mem.eql(u8, cmd_str, "STATUS")) {
                        const st: lu.LiveUpgradeStatusResponse = .{
                            .pid = btrfs.metrics.currentProcessId(),
                            .mountPoint = ctx.eff_mp,
                            .controlPipe = ctx.cfg.controlPipe,
                            .liveUpgradeActive = ctx.host.liveUpgradeActive(),
                            .fallbackReason = ctx.host.live_upgrade_fallback_reason,
                            .openHandles = ctx.host.openHandleCount(),
                            .winFspServiceVersion = ctx.host.api.service_version,
                            .deviceSpec = ctx.cfg.deviceSpec,
                            .postSbSync = ctx.cfg.effectivePostSbSync().name(),
                            .lastTakeover = ctx.takeover_timings,
                        };
                        const st_json = lu.serializeJsonAlloc(ctx.allocator, st) catch continue;
                        defer ctx.allocator.free(st_json);
                        const reply = std.fmt.allocPrint(ctx.allocator, "OK\t{s}", .{st_json}) catch continue;
                        defer ctx.allocator.free(reply);
                        lu.writeFrameCancelable(srv, reply, ctx.cancel_event, 5000) catch {};
                    } else if (std.mem.eql(u8, cmd_str, "HANDOFF")) {
                        const resp = ctx.handleHandoff(body);
                        const resp_json = lu.serializeJsonAlloc(ctx.allocator, resp) catch continue;
                        defer ctx.allocator.free(resp_json);
                        // Detach HANDOFF reply from ctx.cancel_event so host detach/exit signaling
                        // can never abort delivery of the response frame back to `upgrade`.
                        lu.writeFrameCancelable(srv, resp_json, null, 10_000) catch {};
                        if (resp.@"error".len > 0) ctx.allocator.free(resp.@"error");
                        if (resp.succeeded) {
                            ctx.stop_flag.store(true, .release);
                            break;
                        }
                    } else {
                        lu.writeFrameCancelable(srv, "ERR\tunknown control command", ctx.cancel_event, 5000) catch {};
                    }
                }
            }

            fn handleHandoff(ctx: *@This(), req_json: []const u8) lu.LiveUpgradeHandoffResponse {
                const total_t0 = btrfs.metrics.monotonicNs();
                var resp: lu.LiveUpgradeHandoffResponse = .{
                    .oldPid = btrfs.metrics.currentProcessId(),
                    .hasDetailedTimings = true,
                };
                if (!ctx.host.liveUpgradeActive()) {
                    resp.@"error" = ctx.allocator.dupe(u8, "live upgrade not active") catch "";
                    return resp;
                }

                var req_parsed = lu.parseJsonAlloc(lu.LiveUpgradeHandoffRequest, ctx.allocator, req_json) catch |err| {
                    resp.@"error" = std.fmt.allocPrint(ctx.allocator, "invalid handoff request: {s}", .{@errorName(err)}) catch "";
                    return resp;
                };
                defer req_parsed.deinit();
                const req = req_parsed.value;

                // Flush metrics snapshot before draining
                ctx.engine_lock.lockExclusive();
                defer ctx.engine_lock.unlockExclusive();

                // 1. Drain custom OVERLAPPED threads WITHOUT FspFsctlStop0/Stop!
                const drain_t0 = btrfs.metrics.monotonicNs();
                ctx.host.drainForLiveHandoff() catch |err| {
                    resp.@"error" = std.fmt.allocPrint(ctx.allocator, "drain failed: {s}", .{@errorName(err)}) catch "";
                    return resp;
                };
                resp.drainMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(drain_t0));

                // 2. Strictly flush & sync dirty writeback + staged metadata BEFORE closing FS/VHDX!
                const fc_t0 = btrfs.metrics.monotonicNs();
                if (ctx.active_vol.*) |*v| {
                    if (ctx.cfg.metricsFile.len > 0) {
                        writeMetricsSnapshotBestEffort(
                            ctx.allocator,
                            ctx.cfg.metricsFile,
                            v.fs,
                            &v.dev_set,
                            &ctx.host.metrics,
                            ctx.host.effective_file_info_timeout_ms,
                            ctx.host.case_cache_max_dirs,
                            ctx.host.case_cache_max_entries,
                            ctx.host.liveUpgradeActive(),
                            ctx.cfg.enableStreams,
                        );
                    }
                    v.fs.flushAndSyncForClose() catch |err| {
                        resp.flushCloseMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(fc_t0));
                        const forced_ro = v.fs.isReadOnlyForced();
                        if (ctx.host.resumeAfterHandoffRollback(v.fs, v.dev_set.devices()[0])) {
                            resp.rolledBack = !forced_ro;
                        } else |_| {
                            resp.rolledBack = false;
                        }
                        resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
                        resp.@"error" = std.fmt.allocPrint(ctx.allocator, "pre-handoff flush/sync failed (forced_ro={}): {s}", .{
                            forced_ro, @errorName(err),
                        }) catch "";
                        if (ctx.event_log) |el| {
                            var eb: std.Io.Writer.Allocating = .init(ctx.allocator);
                            defer eb.deinit();
                            const ew = &eb.writer;
                            ew.writeAll("\"reason\":") catch {};
                            btrfs.metrics.writeJsonEscaped(ew, resp.@"error") catch {};
                            ew.print(",\"rolled_back\":{},\"total_ms\":{d:.3}", .{ resp.rolledBack, resp.totalMs }) catch {};
                            el.writeEventRawFields("live_upgrade_rollback", eb.written());
                        }
                        return resp;
                    };
                    v.close();
                    ctx.active_vol.* = null;
                }
                resp.flushCloseMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(fc_t0));

                // 3. Export handles & duplicate kernel VolumeHandle + MountHandle into target standby PID
                const exp_t0 = btrfs.metrics.monotonicNs();
                const exported = ctx.host.exportOpenHandlesAlloc(ctx.allocator) catch |err| {
                    return ctx.rollbackAndReturn(&resp, total_t0, "export handles failed", @errorName(err));
                };
                defer winfsp.Host.freeExportedHandles(ctx.allocator, exported.handles);
                const dup_handles = ctx.host.duplicateKernelHandlesToProcess(req.targetPid) catch |err| {
                    return ctx.rollbackAndReturn(&resp, total_t0, "DuplicateHandle failed", @errorName(err));
                };
                const vol_name = ctx.host.kernelVolumeNameAlloc(ctx.allocator) catch "";
                defer if (vol_name.len > 0) ctx.allocator.free(vol_name);
                const vol_label = ctx.host.currentVolumeLabelAlloc(ctx.allocator) catch "";
                defer if (vol_label.len > 0) ctx.allocator.free(vol_label);
                resp.exportHandlesMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(exp_t0));
                resp.handlesTransferred = exported.handles.len;

                // 4. Serialize handoff payload
                const ser_t0 = btrfs.metrics.monotonicNs();
                const merged_cfg = ctx.cfg.applyOverrides(req, ctx.eff_mp);
                const payload: lu.LiveUpgradeHandoffPayload = .{
                    .protocolVersion = lu.current_protocol_version,
                    .oldPid = btrfs.metrics.currentProcessId(),
                    .volumeHandle = dup_handles.volume_handle,
                    .mountHandle = dup_handles.mount_handle,
                    .volumeName = vol_name,
                    .mountPoint = ctx.eff_mp,
                    .volumeLabel = if (req.overrideVolumeName) |ov| (if (ov.len > 0) ov else vol_label) else vol_label,
                    .nextHandleId = exported.next_handle_id,
                    .handles = exported.handles,
                    .config = merged_cfg,
                    .simulateTakeoverFailure = req.simulateFailure,
                    .requestDetailedTiming = true,
                };
                const payload_json = lu.serializeJsonAlloc(ctx.allocator, payload) catch |err| {
                    return ctx.rollbackAndReturn(&resp, total_t0, "serialize payload failed", @errorName(err));
                };
                defer ctx.allocator.free(payload_json);
                resp.serializeMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(ser_t0));
                resp.payloadBytes = lu.takeover_prefix.len + payload_json.len;

                // 5. Connect to standby takeover pipe, send TAKEOVER frame, await confirmation
                const take_t0 = btrfs.metrics.monotonicNs();
                const cli = lu.connectPipeClient(ctx.allocator, req.takeoverPipe, 10000) catch |err| {
                    return ctx.rollbackAndReturn(&resp, total_t0, "connect takeover pipe failed", @errorName(err));
                };
                defer lu.closePipe(cli);

                const send_t0 = btrfs.metrics.monotonicNs();
                lu.writeFrameParts(cli, lu.takeover_prefix, payload_json) catch |err| {
                    return ctx.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, "send takeover frame failed", @errorName(err));
                };
                resp.pipeSendMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(send_t0));

                const reply_opt = lu.readFrameAlloc(ctx.allocator, cli) catch |err| {
                    return ctx.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, "read takeover reply failed", @errorName(err));
                };
                resp.takeoverMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(take_t0));

                const reply = reply_opt orelse {
                    return ctx.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, "standby closed pipe without reply", "eof");
                };
                defer ctx.allocator.free(reply);

                if (!std.mem.startsWith(u8, reply, "OK\t")) {
                    const reason = if (std.mem.startsWith(u8, reply, "ERR\t")) reply[4..] else reply;
                    return ctx.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, "standby rejected takeover", reason);
                }

                // Parse OK\t<new_pid>[\t<standby_timings_json>]
                const rest_ok = reply[3..];
                if (std.mem.indexOfScalar(u8, rest_ok, '\t')) |tp| {
                    resp.newPid = std.fmt.parseInt(u32, rest_ok[0..tp], 10) catch req.targetPid;
                    if (lu.parseJsonAlloc(lu.StandbyTakeoverTimings, ctx.allocator, rest_ok[tp + 1 ..])) |st_p| {
                        defer st_p.deinit();
                        resp.standbyRecvMs = st_p.value.standbyRecvMs;
                        resp.standbyDecodeMs = st_p.value.standbyDecodeMs;
                        resp.standbyVhdxOpenMs = st_p.value.standbyVhdxOpenMs;
                        resp.standbyFsOpenMs = st_p.value.standbyFsOpenMs;
                        resp.standbyImportHandlesMs = st_p.value.standbyImportHandlesMs;
                        resp.standbyStartThreadsMs = st_p.value.standbyStartThreadsMs;
                    } else |_| {}
                } else {
                    resp.newPid = std.fmt.parseInt(u32, rest_ok, 10) catch req.targetPid;
                }

                // 6. Standby confirmed active! Detach locally (closes ONLY local handles, keeping kernel volume alive!).
                const det_t0 = btrfs.metrics.monotonicNs();
                ctx.host.completeHandoffAndDetach();
                resp.detachMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(det_t0));
                resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
                resp.succeeded = true;

                if (ctx.event_log) |el| {
                    var eb: std.Io.Writer.Allocating = .init(ctx.allocator);
                    defer eb.deinit();
                    const ew = &eb.writer;
                    ew.print(
                        "\"old_pid\":{d},\"new_pid\":{d},\"handles_transferred\":{d},\"drain_ms\":{d:.3},\"flush_close_ms\":{d:.3},\"takeover_ms\":{d:.3},\"detach_ms\":{d:.3},\"total_ms\":{d:.3}",
                        .{ resp.oldPid, resp.newPid, resp.handlesTransferred, resp.drainMs, resp.flushCloseMs, resp.takeoverMs, resp.detachMs, resp.totalMs },
                    ) catch {};
                    el.writeEventRawFields("live_upgrade_handoff", eb.written());
                }
                return resp;
            }

            fn confirmStandbyDeadAndRollback(
                ctx: *@This(),
                resp: *lu.LiveUpgradeHandoffResponse,
                total_t0: u64,
                standby_pid: u32,
                prefix: []const u8,
                detail: []const u8,
            ) lu.LiveUpgradeHandoffResponse {
                if (standby_pid != 0 and !lu.waitForProcessExitMs(standby_pid, 3000)) {
                    ctx.host.completeHandoffAndDetach();
                    resp.rolledBack = false;
                    resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
                    resp.@"error" = std.fmt.allocPrint(ctx.allocator, "{s}: {s} (standby pid={d} still alive; refusing dual-dispatcher rollback)", .{
                        prefix, detail, standby_pid,
                    }) catch "";
                    if (ctx.event_log) |el| {
                        var eb: std.Io.Writer.Allocating = .init(ctx.allocator);
                        defer eb.deinit();
                        const ew = &eb.writer;
                        ew.writeAll("\"reason\":") catch {};
                        btrfs.metrics.writeJsonEscaped(ew, resp.@"error") catch {};
                        ew.print(",\"rolled_back\":false,\"total_ms\":{d:.3}", .{resp.totalMs}) catch {};
                        el.writeEventRawFields("live_upgrade_rollback", eb.written());
                    }
                    return resp.*;
                }
                return ctx.rollbackAndReturn(resp, total_t0, prefix, detail);
            }

            fn rollbackAndReturn(
                ctx: *@This(),
                resp: *lu.LiveUpgradeHandoffResponse,
                total_t0: u64,
                prefix: []const u8,
                detail: []const u8,
            ) lu.LiveUpgradeHandoffResponse {
                g_cli_part_num = ctx.cfg.part;
                const open_opts = ctx.cfg.buildOpenOptions(ctx.event_log, 0);
                if (OpenedVolume.openWithVhdx(
                    ctx.allocator,
                    ctx.io,
                    ctx.cfg.deviceSpec,
                    ctx.cfg.scanDirStr(),
                    ctx.cfg.readOnly,
                    open_opts,
                    .{ .enable_log_journal = ctx.cfg.vhdxLog and !ctx.cfg.readOnly },
                )) |reopened| {
                    if (ctx.cfg.subvol.len > 0) {
                        _ = reopened.fs.setMountSubvol(ctx.cfg.subvol) catch {};
                    }
                    ctx.active_vol.* = reopened;
                    ctx.host.resumeAfterHandoffRollback(reopened.fs, reopened.dev_set.devices()[0]) catch {};
                    resp.rolledBack = true;
                } else |_| {}

                resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
                resp.@"error" = std.fmt.allocPrint(ctx.allocator, "{s}: {s}", .{ prefix, detail }) catch "";
                if (ctx.event_log) |el| {
                    var eb: std.Io.Writer.Allocating = .init(ctx.allocator);
                    defer eb.deinit();
                    const ew = &eb.writer;
                    ew.writeAll("\"reason\":") catch {};
                    btrfs.metrics.writeJsonEscaped(ew, resp.@"error") catch {};
                    ew.print(",\"rolled_back\":{},\"total_ms\":{d:.3}", .{ resp.rolledBack, resp.totalMs }) catch {};
                    el.writeEventRawFields("live_upgrade_rollback", eb.written());
                }
                return resp.*;
            }
        };

        const ctrl_cancel_ev = try lu.createCancelEvent();
        defer lu.closeCancelEvent(ctrl_cancel_ev);

        var ctrl_ctx: CtrlServer = .{
            .allocator = allocator,
            .io = io,
            .host = host,
            .active_vol = &active_vol,
            .engine_lock = &engine_lock,
            .cfg = cfg,
            .eff_mp = eff_mp,
            .event_log = event_log,
            .takeover_timings = takeover_timings,
            .stop_flag = &loop_stop,
            .cancel_event = ctrl_cancel_ev,
        };
        var ctrl_thread: ?std.Thread = null;
        if (cfg.controlPipe.len > 0) {
            ctrl_thread = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, CtrlServer.run, .{&ctrl_ctx}) catch null;
        }

        while (!host.isStopped() and !loop_stop.load(.acquire)) {
            if (g_ctrl_c_requested.load(.acquire)) {
                out.writeAll("Unmounting...\n") catch {};
                out.flush() catch {};
                break;
            }
            if (cfg.stopFile.len > 0 and pathExists(io, cfg.stopFile)) {
                out.writeAll("Stop signal received, unmounting...\n") catch {};
                out.flush() catch {};
                break;
            }
            WinConsole.Sleep(25);
        }

        loop_stop.store(true, .release);
        lu.signalCancelEvent(ctrl_cancel_ev);
        if (ctrl_thread) |ct| {
            ct.join();
        }

        if (!host.wasHandedOff()) {
            var unmount_err: ?anyerror = null;
            host.stop() catch |err| {
                unmount_err = err;
            };
            engine_lock.lockExclusive();
            if (active_vol) |*v| {
                // Explicitly flush & sync before normal unmount exit so durability failures are surfaced (non-zero exit)!
                v.fs.flushAndSyncForClose() catch |err| {
                    if (unmount_err == null) unmount_err = err;
                };
                if (cfg.metricsFile.len > 0) {
                    writeMetricsSnapshotBestEffort(
                        allocator,
                        cfg.metricsFile,
                        v.fs,
                        &v.dev_set,
                        &host.metrics,
                        host.effective_file_info_timeout_ms,
                        host.case_cache_max_dirs,
                        host.case_cache_max_entries,
                        host.liveUpgradeActive(),
                        cfg.enableStreams,
                    );
                }
                if (event_log) |el| {
                    var eb: std.Io.Writer.Allocating = .init(allocator);
                    defer eb.deinit();
                    const ew = &eb.writer;
                    ew.writeAll("\"mount_point\":") catch {};
                    btrfs.metrics.writeJsonEscaped(ew, eff_mp) catch {};
                    ew.print(",\"generation\":{d},\"commits_total\":{d}", .{
                        v.fs.superblock().generation,
                        v.fs.metrics.commits_total.load(.monotonic),
                    }) catch {};
                    if (unmount_err) |ue| {
                        ew.writeAll(",\"flush_error\":") catch {};
                        btrfs.metrics.writeJsonEscaped(ew, @errorName(ue)) catch {};
                    }
                    el.writeEventRawFields("unmount_completed", eb.written());
                }
            }
            engine_lock.unlockExclusive();
            if (unmount_err) |ue| {
                out.print("mount: final unmount flush/sync failed: {s}\n", .{@errorName(ue)}) catch {};
                out.flush() catch {};
                return ue;
            }
        }
    }
}

fn cmdUpgrade(allocator: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !void {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    const lu = winfsp.live_upgrade;

    var pipe_name: []const u8 = "";
    var mount_point: []const u8 = "";
    var exe_path: []const u8 = "";
    var status_only = false;
    var simulate_fail = false;
    var timeout_sec: u32 = 15;
    var req: lu.LiveUpgradeHandoffRequest = .{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "status")) {
            status_only = true;
        } else if (isFlag(a, "simulate-fail")) {
            simulate_fail = true;
        } else if (try takeFlagValue(args, &i, "pipe")) |v| {
            pipe_name = v;
        } else if (try takeFlagValue(args, &i, "control-pipe")) |v| {
            pipe_name = v;
        } else if (try takeFlagValue(args, &i, "mount")) |v| {
            mount_point = v;
        } else if (try takeFlagValue(args, &i, "exe")) |v| {
            exe_path = v;
        } else if (try takeFlagValue(args, &i, "volname")) |v| {
            req.overrideVolumeName = v;
        } else if (try takeFlagValue(args, &i, "compress")) |v| {
            req.overrideCompression = btrfs.compress.parseCompressAlgo(v) orelse return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "profile")) |v| {
            const p = btrfs.metrics.TuningProfile.parse(v) catch return error.InvalidArguments;
            req.overrideProfile = p.name();
        } else if (try takeFlagValue(args, &i, "post-sb-sync")) |v| {
            const m = btrfs.metrics.PostSbSyncMode.parse(v) catch return error.InvalidArguments;
            req.overridePostSbSync = m.name();
        } else if (try takeFlagValue(args, &i, "metrics-file")) |v| {
            req.overrideMetricsFile = v;
        } else if (try takeFlagValue(args, &i, "metrics-interval-sec")) |v| {
            req.overrideMetricsIntervalSec = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "event-log")) |v| {
            req.overrideEventLog = v;
        } else if (try takeFlagValue(args, &i, "flush-interval-ms")) |v| {
            const parsed_f = std.fmt.parseInt(i64, v, 10) catch return error.InvalidArguments;
            req.overrideFlushIntervalMs = if (parsed_f < 0) -1 else if (parsed_f == 0) 0 else @max(@as(i64, 100), parsed_f);
        } else if (try takeFlagValue(args, &i, "dirty-mb")) |v| {
            req.overrideDirtyMb = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "backpressure-mb")) |v| {
            req.overrideBackpressureMb = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "node-cache-nodes")) |v| {
            req.overrideNodeCacheNodes = @max(@as(usize, 64), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "comp-cache-mb")) |v| {
            req.overrideCompCacheMb = @max(@as(u32, 1), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "staged-max-ops")) |v| {
            req.overrideStagedMaxOps = @max(@as(usize, 64), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "staged-max-dirty-nodes")) |v| {
            req.overrideStagedMaxDirtyNodes = @max(@as(usize, 16), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "staged-max-delayed-refs")) |v| {
            req.overrideStagedMaxDelayedRefs = @max(@as(usize, 64), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "file-info-timeout-ms")) |v| {
            req.overrideFileInfoTimeoutMs = try btrfs.metrics.parseFileInfoTimeoutMs(v);
        } else if (try takeFlagValue(args, &i, "case-cache-dirs")) |v| {
            req.overrideDirCaseCacheMaxDirs = @max(@as(usize, 1), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "case-cache-entries")) |v| {
            req.overrideDirCaseCacheMaxEntries = @max(@as(usize, 1), std.fmt.parseInt(usize, v, 10) catch return error.InvalidArguments);
        } else if (try takeFlagValue(args, &i, "timeout-sec")) |v| {
            timeout_sec = @max(@as(u32, 3), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else if (mount_point.len == 0) {
            mount_point = a;
        } else {
            return error.InvalidArguments;
        }
    }

    var pipe_owned: ?[]u8 = null;
    defer if (pipe_owned) |po| allocator.free(po);
    if (pipe_name.len == 0) {
        if (mount_point.len == 0) return error.InvalidArguments;
        pipe_owned = try lu.defaultControlPipeName(allocator, mount_point);
        pipe_name = pipe_owned.?;
    }

    const timeout_ms = timeout_sec * 1000;

    // 1. Query STATUS on active control pipe
    var st_parsed: std.json.Parsed(lu.LiveUpgradeStatusResponse) = undefined;
    {
        const st_cli = try lu.connectPipeClient(allocator, pipe_name, timeout_ms);
        defer lu.closePipe(st_cli);
        try lu.writeFrame(st_cli, "STATUS");
        const reply = (try lu.readFrameAlloc(allocator, st_cli)) orelse return error.IoFailed;
        defer allocator.free(reply);
        if (!std.mem.startsWith(u8, reply, "OK\t")) return error.IoFailed;
        st_parsed = try lu.parseJsonAlloc(lu.LiveUpgradeStatusResponse, allocator, reply[3..]);
    }
    defer st_parsed.deinit();
    const st = st_parsed.value;

    if (status_only) {
        try out.print(
            "mount={s} pid={d} pipe={s} live_upgrade={} open_handles={d} winfsp=0x{x:0>8} devices={s}",
            .{ st.mountPoint, st.pid, st.controlPipe, st.liveUpgradeActive, st.openHandles, st.winFspServiceVersion, st.deviceSpec },
        );
        if (st.fallbackReason.len > 0) {
            try out.print(" fallback=\"{s}\"", .{st.fallbackReason});
        }
        try out.writeByte('\n');
        return;
    }

    if (!st.liveUpgradeActive) return error.LiveUpgradeNotActive;

    var exe_owned: ?[]u8 = null;
    defer if (exe_owned) |eo| allocator.free(eo);
    const target_exe = if (exe_path.len > 0) exe_path else blk: {
        exe_owned = try lu.getCurrentExecutablePathAlloc(allocator);
        break :blk exe_owned.?;
    };

    // 2. Spawn detached standby process
    const takeover_pipe = try std.fmt.allocPrint(allocator, "btrfs-win-takeover-{d}-{d}", .{
        btrfs.metrics.currentProcessId(),
        btrfs.metrics.monotonicNs(),
    });
    defer allocator.free(takeover_pipe);

    const standby_args = try std.fmt.allocPrint(allocator, "mount --takeover-pipe {s}", .{takeover_pipe});
    defer allocator.free(standby_args);

    const spawned_pid = try lu.spawnDetachedStandby(allocator, target_exe, standby_args);

    req.takeoverPipe = takeover_pipe;
    req.simulateFailure = simulate_fail;

    var standby_pid: u32 = spawned_pid;
    {
        const ping_cli = lu.connectPipeClient(allocator, takeover_pipe, timeout_ms) catch |err| {
            lu.terminateProcessBestEffort(spawned_pid);
            return err;
        };
        defer lu.closePipe(ping_cli);
        lu.writeFrame(ping_cli, "PING") catch |err| {
            lu.terminateProcessBestEffort(spawned_pid);
            return err;
        };
        const ping_reply = (lu.readFrameAlloc(allocator, ping_cli) catch |err| {
            lu.terminateProcessBestEffort(spawned_pid);
            return err;
        }) orelse {
            lu.terminateProcessBestEffort(spawned_pid);
            return error.IoFailed;
        };
        defer allocator.free(ping_reply);
        if (!std.mem.startsWith(u8, ping_reply, "OK\t")) {
            lu.terminateProcessBestEffort(spawned_pid);
            return error.IoFailed;
        }
        standby_pid = std.fmt.parseInt(u32, ping_reply[3..], 10) catch spawned_pid;
        req.targetPid = standby_pid;

        // Unified 3-language OVERRIDES protocol: ALWAYS send the resolved effective post_sb_sync
        // (`always` or `on-flush`, including inherited policy) and require exact `OK\tpost_sb_sync=<expected>`!
        const effective_target_pss = if (req.effectiveOverridePostSbSync()) |ov|
            (btrfs.metrics.PostSbSyncMode.parse(ov) catch .always)
        else
            (btrfs.metrics.PostSbSyncMode.parse(st.effectivePostSbSyncStr()) catch .always);
        req.overridePostSbSync = effective_target_pss.name();

        const ov_json = try lu.serializeJsonAlloc(allocator, req);
        defer allocator.free(ov_json);
        try lu.writeFrameParts(ping_cli, "OVERRIDES\t", ov_json);
        const ov_ack = (lu.readFrameAlloc(allocator, ping_cli) catch |err| {
            lu.terminateProcessBestEffort(standby_pid);
            return err;
        }) orelse {
            lu.terminateProcessBestEffort(standby_pid);
            return error.IoFailed;
        };
        defer allocator.free(ov_ack);

        const expected_ack = try std.fmt.allocPrint(allocator, "OK\tpost_sb_sync={s}", .{effective_target_pss.name()});
        defer allocator.free(expected_ack);
        if (!std.mem.eql(u8, ov_ack, expected_ack)) {
            lu.writeFrame(ping_cli, "QUIT") catch {};
            if (lu.readFrameAlloc(allocator, ping_cli) catch null) |qack| allocator.free(qack);
            if (!lu.waitForProcessExitMs(standby_pid, 1500)) {
                lu.terminateProcessBestEffort(standby_pid);
            }
            try out.print("upgrade: FAILED target standby rejected OVERRIDES (expected \"{s}\", got \"{s}\"); aborting\n", .{
                expected_ack,
                ov_ack,
            });
            try out.flush();
            return error.UnsupportedTargetPostSbSync;
        }
    }

    // 3. Instruct active mount process to execute Plan D handoff
    var resp_parsed: std.json.Parsed(lu.LiveUpgradeHandoffResponse) = undefined;
    {
        const ctrl_cli = try lu.connectPipeClient(allocator, pipe_name, timeout_ms);
        defer lu.closePipe(ctrl_cli);
        const req_json = try lu.serializeJsonAlloc(allocator, req);
        defer allocator.free(req_json);
        try lu.writeFrameParts(ctrl_cli, "HANDOFF\t", req_json);
        const raw_resp = (try lu.readFrameAlloc(allocator, ctrl_cli)) orelse return error.IoFailed;
        defer allocator.free(raw_resp);
        resp_parsed = try lu.parseJsonAlloc(lu.LiveUpgradeHandoffResponse, allocator, raw_resp);
    }
    defer resp_parsed.deinit();
    const hr = resp_parsed.value;

    if (hr.succeeded) {
        const old_exited = lu.waitForProcessExitMs(hr.oldPid, 5000);
        try out.print(
            "upgrade: OK mount={s} pid={d}->{d} old_exited={} handles={d} payload_bytes={d} " ++
                "drain={d:.2}ms flush_close={d:.2}ms export={d:.2}ms serialize={d:.2}ms pipe_send={d:.2}ms " ++
                "recv={d:.2}ms decode={d:.2}ms vhdx={d:.2}ms fs={d:.2}ms import={d:.2}ms threads={d:.2}ms " ++
                "takeover={d:.2}ms detach={d:.2}ms total={d:.2}ms\n",
            .{
                st.mountPoint,
                hr.oldPid,
                hr.newPid,
                old_exited,
                hr.handlesTransferred,
                hr.payloadBytes,
                hr.drainMs,
                hr.flushCloseMs,
                hr.exportHandlesMs,
                hr.serializeMs,
                hr.pipeSendMs,
                hr.standbyRecvMs,
                hr.standbyDecodeMs,
                hr.standbyVhdxOpenMs,
                hr.standbyFsOpenMs,
                hr.standbyImportHandlesMs,
                hr.standbyStartThreadsMs,
                hr.takeoverMs,
                hr.detachMs,
                hr.totalMs,
            },
        );
        return;
    }

    lu.terminateProcessBestEffort(standby_pid);
    try out.print(
        "upgrade: FAILED mount={s} pid={d} rolled_back={} total={d:.2}ms err=\"{s}\"\n",
        .{ st.mountPoint, hr.oldPid, hr.rolledBack, hr.totalMs, hr.@"error" },
    );
    try out.flush();
    return error.LiveUpgradeFailed;
}
