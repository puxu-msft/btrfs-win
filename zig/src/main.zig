const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const bw = @import("btrfs_win");
const blockdev = bw.blockdev;
const partition = bw.partition;
const vhdx = bw.vhdx;
const defender = bw.defender;
const launcher = bw.launcher;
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
    const accept_part = !std.mem.eql(u8, cmd, "mkfs") and !std.mem.eql(u8, cmd, "vhdx") and !std.mem.eql(u8, cmd, "defender") and !std.mem.eql(u8, cmd, "launcher");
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
        } else if (std.mem.eql(u8, cmd, "ads")) {
            break :blk cmdAds(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "chattr")) {
            break :blk cmdChattr(allocator, io, rest);
        } else if (std.mem.eql(u8, cmd, "scrub")) {
            break :blk cmdScrub(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "balance")) {
            break :blk cmdBalance(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "resize")) {
            break :blk cmdResize(allocator, io, stdout, rest);
        } else if (std.mem.eql(u8, cmd, "device")) {
            break :blk cmdDevice(allocator, io, stdout, rest);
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
        } else if (std.mem.eql(u8, cmd, "rescue")) {
            break :blk cmdRescue(allocator, io, stdout, stderr, rest);
        } else if (std.mem.eql(u8, cmd, "launcher")) {
            break :blk cmdLauncher(allocator, io, stdout, stderr, rest);
        } else if (std.mem.eql(u8, cmd, "case-sensitive")) {
            break :blk cmdCaseSensitive(allocator, io, stdout, rest);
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
        } else if (err != error.CheckRemainingErrors and err != error.RescueConfirmationRequired) {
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
        \\  inspect [-degraded] [-part N] [-scan-dir DIR] <devices>  Show superblock, devices, chunks, block groups, and subvolumes
        \\  inspect -partitions <disk-or-image>                 Scan MBR/GPT partition table and probe Btrfs partitions
        \\  inspect -zones <zoned-device-or-image>              Report HM-SMR / ZBC zone table, write pointers, and active quotas
        \\  inspect -backends [<devices>]                       Show build backends and runtime CPU features
        \\  ls [-degraded] [-subvol ID] [-scan-dir DIR] <devices> [path]     List directory entries
        \\  cat [-degraded] [-subvol ID] [-scan-dir DIR] <devices> <path>    Print file contents to stdout
        \\  verify [-degraded] [-scan-dir DIR] <devices>                     Verify all tree blocks, checksums, and compressed extents
        \\  check [-repair] [-data] [-degraded] [-scan-dir DIR] <devices>    Offline 7-dimension integrity check and lightweight repair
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
        \\  ads inspect [-part N] [-scan-dir DIR] <devices>      Inspect default vs WinBtrfs ADS xattr layouts
        \\  ads migrate -to default|winbtrfs [-dry-run] [-conflict error|skip|overwrite] [-part N] [-scan-dir DIR] <devices>
        \\  chattr <devices> <path> <+C|-C|+m|-m>                Toggle NOCOW/NODATASUM or NOCOMPRESS flags
        \\  scrub [-repair] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [-scan-dir DIR] [devices]
        \\  balance [-dconvert PROF] [-mconvert PROF] [-dusage PCT] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [-scan-dir DIR] [devices]
        \\  resize [-devid ID] [-part N] [-scan-dir DIR] <devices> <size|+delta|-delta|max>
        \\  device add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device>
        \\  device remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>
        \\  discard [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [-scan-dir DIR] [devices]
        \\  send [-p PARENT] [-proto 1|2] [-compressed] <devices> <subvol> <outfile|->
        \\  receive <devices> <target_dir> <infile|->            Receive Linux btrfs-stream v1/v2
        \\  quota show|enable [-simple]|limit <devices> ...      Manage simple quota (squota) and qgroup limits
        \\  verity enable|measure <devices> <path>               Enable or measure fs-verity SHA-256 Merkle tree
        \\  mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data PROF] [-metadata PROF] [-features f1,f2] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-zoned-emu] [-zone-size 16M] [-conv-zones 0] [-max-open-zones 16] [-max-active-zones 0] [-force] <devices>
        \\  vhdx diff [-force] <parent.vhdx> <child.avhdx>       Create differencing VHDX child referencing parent
        \\  vhdx compact [-no-vhdx-log] <file.vhdx>              Reclaim holes and shrink physical VHDX size (journaled by default)
        \\  vhdx resize [-vhdx-log] <file.vhdx> <new_size>       Grow (or safely shrink) dynamic VHDX container capacity
        \\  defender status|add -confirm [-process] <target>|remove [-process] <target>
        \\  rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>  [HIGH RISK] Clear superblock log_root offline
        \\  launcher validate|export-reg|register|unregister|status|run ...  Manage WinFsp.Launcher service & manifests
        \\  mount [-ro] [-degraded] [-degraded-rw] [-sync] [-discard] [-vhdx-log] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-ads-layout default|winbtrfs] [-acl] [-uid N] [-gid N] [-uid-map PATH] [-unc \btrfs\share] [-subvol ID|PATH] [-part N] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync always|on-flush] [-dirty-mb N] [-backpressure-mb N] [-flush-interval-ms N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-control-pipe NAME] [-no-live-upgrade] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-scan-dir DIR] [-debug] <devices> [mountpoint]
        \\  case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] <devices_or_mount> <dir> [on|off]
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
        const v = try winfsp.OpenedVolume.openWithVhdx(allocator, io, spec, scan_dir, read_only, opts, vhdx_opts, g_cli_part_num);
        return .{ .dev_set = v.dev_set, .fs = v.fs };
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
    if (args.len != 0 and isFlag(args[0], "zones")) {
        if (args.len != 2) return error.InvalidArguments;
        var holder = try blockdev.OpenedDevice.openZoned(allocator, args[1], true);
        defer holder.close();
        const dev = holder.device();
        const zi = dev.zonedInfo() orelse return blockdev.Error.NotZoned;
        const zones = try dev.reportZones(allocator, 0, zi.num_zones);
        defer allocator.free(zones);

        try out.print("Model:           {s}\n", .{zi.model.name()});
        try out.print("Emulated:        {}\n", .{zi.emulated});
        try out.print("DiskSize:        {d}\n", .{dev.size()});
        try out.print("SectorSize:      {d}\n", .{dev.sectorSize()});
        try out.print("ZoneSize:        {d}\n", .{zi.zone_size});
        try out.print("NumZones:        {d}\n", .{zi.num_zones});
        try out.print("MaxOpenZones:    {d}\n", .{zi.max_open_zones});
        try out.print("MaxActiveZones:  {d}\n", .{zi.max_active_zones});
        try out.print("\nZones ({d}):\n", .{zones.len});
        try out.print("  {s:<5} {s:<14} {s:<12} {s:<12} {s:<12} {s:<10} {s:<14} {s:>6}\n", .{
            "Zone", "Start", "Length", "Capacity", "Type", "Condition", "WritePointer", "Used%",
        });
        for (zones, 0..) |z, zi_idx| {
            const pct: f64 = if (z.capacity > 0)
                (@as(f64, @floatFromInt(z.usedBytes())) * 100.0) / @as(f64, @floatFromInt(z.capacity))
            else
                0.0;
            try out.print("  {d:<5} 0x{x:0>12} {d:<12} {d:<12} {s:<12} {s:<10} 0x{x:0>12} {d:>5.1}%\n", .{
                zi_idx, z.start, z.length, z.capacity, z.zone_type.name(), z.condition.name(), z.write_pointer, pct,
            });
        }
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
    var degraded = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    {
        var ai: usize = 0;
        while (ai < args.len) : (ai += 1) {
            const a = args[ai];
            if (isFlag(a, "degraded")) {
                degraded = true;
            } else if (isFlag(a, "scan-dir")) {
                if (ai + 1 >= args.len) return error.InvalidArguments;
                ai += 1;
                scan_dir = args[ai];
            } else if (flagValueEq(a, "scan-dir")) |v| {
                scan_dir = v;
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
    }
    if (pos.items.len != 1) return error.InvalidArguments;
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{ .degraded = degraded });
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
    if (fs.is_zoned) {
        try out.print("Zoned:           yes (zone_size={d})\n", .{fs.zone_size});
    } else {
        try out.print("Zoned:           no\n", .{});
    }
    if (fs.isReadOnlyForced()) {
        try out.print("ReadOnlyForced:  true ({s})\n", .{fs.readOnlyReason()});
    } else {
        try out.print("ReadOnlyForced:  false\n", .{});
    }
    if (fs.isDegraded()) {
        try out.print("Degraded:        true (missing={d})\n", .{fs.missing_dev_ids.items.len});
    }
    try out.print("DefaultSubvol:   {d}\n", .{fs.defaultSubvolId()});

    var all_ids: std.ArrayList(u64) = .empty;
    defer all_ids.deinit(allocator);
    var dit = fs.all_dev_items.keyIterator();
    while (dit.next()) |k| try all_ids.append(allocator, k.*);
    std.mem.sort(u64, all_ids.items, {}, std.sort.asc(u64));
    try out.print("\nDevices ({d}):\n", .{all_ids.items.len});
    for (all_ids.items) |id| {
        const di = fs.all_dev_items.get(id).?;
        const tag: []const u8 = if (fs.getDeviceSlot(id) != null) "" else " [MISSING]";
        try out.print("  devid={d} total={d} used={d} uuid={s}{s}\n", .{
            di.devid,
            di.total_bytes,
            di.bytes_used,
            btrfs.ondisk.formatUuid(di.uuid, &uuid_buf),
            tag,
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
    var degraded = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isFlag(args[i], "degraded")) {
            degraded = true;
        } else if (isFlag(args[i], "subvol")) {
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

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{ .degraded = degraded });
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
    var degraded = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (isFlag(args[i], "degraded")) {
            degraded = true;
        } else if (isFlag(args[i], "subvol")) {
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

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{ .degraded = degraded });
    defer vol.close();
    const fs = vol.fs;

    const sv = if (subvol == 0) fs.defaultSubvolId() else subvol;
    const data = try fs.readFileInSubvol(allocator, sv, pos.items[1]);
    defer allocator.free(data);

    try Io.File.stdout().writeStreamingAll(io, data);
}

fn cmdVerify(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var degraded = false;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "degraded")) {
            degraded = true;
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
    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{ .degraded = degraded });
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
    var degraded = false;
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
        } else if (isFlag(a, "degraded")) {
            degraded = true;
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
    if (repair and degraded) return error.InvalidArguments;
    if (pos.items.len != 1) return error.InvalidArguments;

    var dev_set = try blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(allocator, io, pos.items[0], scan_dir, !repair, .{}, g_cli_part_num);
    defer dev_set.close();

    var rep = try btrfs.check.checkVolume(allocator, dev_set.devices(), .{
        .repair = repair,
        .check_data = check_data,
        .degraded = degraded,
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

fn runOnlineMaintCli(
    allocator: std.mem.Allocator,
    out: *Io.Writer,
    mount_point: []const u8,
    control_pipe: []const u8,
    task_type: []const u8,
    req: btrfs.maintenance.MaintenanceStartRequest,
    status_only: bool,
    cancel_only: bool,
    async_mode: bool,
    timeout_sec: u32,
) !void {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    const lu = winfsp.live_upgrade;

    var pipe_owned: ?[]u8 = null;
    defer if (pipe_owned) |p| allocator.free(p);
    const pipe_name: []const u8 = if (control_pipe.len > 0)
        control_pipe
    else blk: {
        pipe_owned = try lu.defaultControlPipeName(allocator, mount_point);
        break :blk pipe_owned.?;
    };

    var reply = if (status_only)
        try lu.sendMaintenanceStatus(allocator, pipe_name, task_type, 15_000)
    else if (cancel_only)
        try lu.sendMaintenanceCancel(allocator, pipe_name, task_type, 15_000)
    else if (async_mode)
        try lu.sendMaintenanceStart(allocator, pipe_name, req, 15_000)
    else
        try lu.runMaintenanceViaPipe(allocator, pipe_name, req, @as(u64, @max(timeout_sec, 5)) * 1000);
    defer reply.deinit(allocator);

    switch (reply) {
        .err => |e| {
            try out.print("error: {s}: {s}\n", .{ e.code, e.message });
            return error.OnlineMaintenanceFailed;
        },
        .ok => |parsed| {
            const st = parsed.value;
            if (!status_only and !cancel_only and !async_mode and st.summary != null and st.summary.?.len > 0) {
                try out.print("{s}\n", .{st.summary.?});
            } else {
                try lu.formatMaintenanceStatusLine(out, st);
                try out.writeByte('\n');
            }
            if (status_only or cancel_only or async_mode) return;
            if (std.mem.eql(u8, st.state, btrfs.maintenance.state_cancelled)) return error.MaintenanceCancelled;
            if (std.mem.eql(u8, st.state, btrfs.maintenance.state_failed)) return error.OnlineMaintenanceFailed;
            if (std.mem.eql(u8, task_type, btrfs.maintenance.type_scrub)) {
                if (st.scrub) |sc| {
                    if (req.repair) {
                        if (sc.unrepairable > 0) return error.ScrubUnrepairableErrors;
                    } else if (sc.metadataErrors + sc.dataErrors + sc.unrepairable > 0) {
                        return error.ScrubErrorsFound;
                    }
                }
            }
        },
    }
}

fn cmdScrub(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var repair = false;
    var scan_dir: []const u8 = "";
    var mount_point: []const u8 = "";
    var control_pipe: []const u8 = "";
    var status_only = false;
    var cancel_only = false;
    var async_mode = false;
    var timeout_sec: u32 = 600;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "repair")) {
            repair = true;
        } else if (isFlag(a, "status")) {
            status_only = true;
        } else if (isFlag(a, "cancel")) {
            cancel_only = true;
        } else if (isFlag(a, "async")) {
            async_mode = true;
        } else if (isFlag(a, "mount")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            mount_point = args[i];
        } else if (flagValueEq(a, "mount")) |v| {
            mount_point = v;
        } else if (isFlag(a, "control-pipe") or isFlag(a, "pipe")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            control_pipe = args[i];
        } else if (flagValueEq(a, "control-pipe")) |v| {
            control_pipe = v;
        } else if (flagValueEq(a, "pipe")) |v| {
            control_pipe = v;
        } else if (isFlag(a, "timeout-sec")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            timeout_sec = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArguments;
        } else if (flagValueEq(a, "timeout-sec")) |v| {
            timeout_sec = std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments;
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
    if (mount_point.len > 0 or control_pipe.len > 0) {
        if (pos.items.len > 0) return error.InvalidArguments;
        return runOnlineMaintCli(allocator, out, mount_point, control_pipe, btrfs.maintenance.type_scrub, .{
            .type = btrfs.maintenance.type_scrub,
            .repair = repair,
        }, status_only, cancel_only, async_mode, timeout_sec);
    }
    if (status_only or cancel_only or async_mode) return error.InvalidArguments;
    if (pos.items.len != 1) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, !repair, .{});
    defer vol.close();

    const rep = try vol.fs.scrub(repair);
    try out.print("scrub: meta_blocks={d} data_extents={d} mirrors={d} bytes={d} corrupt={d} repaired={d} parity_errors={d} parity_repaired={d} unrepairable={d}\n", .{
        rep.meta_blocks_checked,
        rep.data_extents_checked,
        rep.mirrors_checked,
        rep.bytes_scrubbed,
        rep.corrupt_mirrors,
        rep.repaired_mirrors,
        rep.parity_errors,
        rep.parity_repaired,
        rep.unrepairable_errors,
    });

    if (repair) {
        if (rep.unrepairable_errors > 0) return error.ScrubUnrepairableErrors;
    } else {
        if (rep.totalErrors() > 0) return error.ScrubErrorsFound;
    }
}

fn cmdBalance(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var opts: btrfs.BalanceOptions = .{};
    var dconvert_str: ?[]const u8 = null;
    var mconvert_str: ?[]const u8 = null;
    var dusage_opt: ?i32 = null;
    var scan_dir: []const u8 = "";
    var mount_point: []const u8 = "";
    var control_pipe: []const u8 = "";
    var status_only = false;
    var cancel_only = false;
    var async_mode = false;
    var timeout_sec: u32 = 600;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "dconvert")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            dconvert_str = args[i];
            opts.data_profile = btrfs.ondisk.parseRaidProfile(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "dconvert")) |v| {
            dconvert_str = v;
            opts.data_profile = btrfs.ondisk.parseRaidProfile(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "mconvert")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            mconvert_str = args[i];
            opts.meta_profile = btrfs.ondisk.parseRaidProfile(args[i]) orelse return error.InvalidArguments;
        } else if (flagValueEq(a, "mconvert")) |v| {
            mconvert_str = v;
            opts.meta_profile = btrfs.ondisk.parseRaidProfile(v) orelse return error.InvalidArguments;
        } else if (isFlag(a, "dusage")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            const pct = try std.fmt.parseInt(u8, args[i], 10);
            if (pct > 100) return error.InvalidArguments;
            opts.data_usage_max_pct = pct;
            dusage_opt = pct;
        } else if (flagValueEq(a, "dusage")) |v| {
            const pct = try std.fmt.parseInt(u8, v, 10);
            if (pct > 100) return error.InvalidArguments;
            opts.data_usage_max_pct = pct;
            dusage_opt = pct;
        } else if (isFlag(a, "status")) {
            status_only = true;
        } else if (isFlag(a, "cancel")) {
            cancel_only = true;
        } else if (isFlag(a, "async")) {
            async_mode = true;
        } else if (isFlag(a, "mount")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            mount_point = args[i];
        } else if (flagValueEq(a, "mount")) |v| {
            mount_point = v;
        } else if (isFlag(a, "control-pipe") or isFlag(a, "pipe")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            control_pipe = args[i];
        } else if (flagValueEq(a, "control-pipe")) |v| {
            control_pipe = v;
        } else if (flagValueEq(a, "pipe")) |v| {
            control_pipe = v;
        } else if (isFlag(a, "timeout-sec")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            timeout_sec = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArguments;
        } else if (flagValueEq(a, "timeout-sec")) |v| {
            timeout_sec = std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments;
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
    if (mount_point.len > 0 or control_pipe.len > 0) {
        if (pos.items.len > 0) return error.InvalidArguments;
        return runOnlineMaintCli(allocator, out, mount_point, control_pipe, btrfs.maintenance.type_balance, .{
            .type = btrfs.maintenance.type_balance,
            .dconvert = dconvert_str,
            .mconvert = mconvert_str,
            .dusage = dusage_opt,
        }, status_only, cancel_only, async_mode, timeout_sec);
    }
    if (status_only or cancel_only or async_mode) return error.InvalidArguments;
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
    var scan_dir: []const u8 = "";
    var mount_point: []const u8 = "";
    var control_pipe: []const u8 = "";
    var status_only = false;
    var cancel_only = false;
    var async_mode = false;
    var timeout_sec: u32 = 600;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "status")) {
            status_only = true;
        } else if (isFlag(a, "cancel")) {
            cancel_only = true;
        } else if (isFlag(a, "async")) {
            async_mode = true;
        } else if (isFlag(a, "mount")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            mount_point = args[i];
        } else if (flagValueEq(a, "mount")) |v| {
            mount_point = v;
        } else if (isFlag(a, "control-pipe") or isFlag(a, "pipe")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            control_pipe = args[i];
        } else if (flagValueEq(a, "control-pipe")) |v| {
            control_pipe = v;
        } else if (flagValueEq(a, "pipe")) |v| {
            control_pipe = v;
        } else if (isFlag(a, "timeout-sec")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            timeout_sec = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArguments;
        } else if (flagValueEq(a, "timeout-sec")) |v| {
            timeout_sec = std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments;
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
    if (mount_point.len > 0 or control_pipe.len > 0) {
        if (pos.items.len > 0) return error.InvalidArguments;
        return runOnlineMaintCli(allocator, out, mount_point, control_pipe, btrfs.maintenance.type_discard, .{
            .type = btrfs.maintenance.type_discard,
        }, status_only, cancel_only, async_mode, timeout_sec);
    }
    if (status_only or cancel_only or async_mode) return error.InvalidArguments;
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
    var zoned_emu = false;
    var zone_size: u64 = 16 * 1024 * 1024;
    var conv_zones: u32 = 0;
    var max_open_zones: u32 = 16;
    var max_active_zones: u32 = 0;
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
        } else if (isFlag(a, "zoned-emu")) {
            zoned_emu = true;
        } else if (flagValueEq(a, "zoned-emu")) |v| {
            zoned_emu = try parseBoolFlagVal(v);
        } else if (isFlag(a, "zone-size")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            zone_size = try btrfs.mkfs.parseByteSize(args[i]);
        } else if (flagValueEq(a, "zone-size")) |v| {
            zone_size = try btrfs.mkfs.parseByteSize(v);
        } else if (isFlag(a, "conv-zones")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            conv_zones = try std.fmt.parseInt(u32, args[i], 10);
        } else if (flagValueEq(a, "conv-zones")) |v| {
            conv_zones = try std.fmt.parseInt(u32, v, 10);
        } else if (isFlag(a, "max-open-zones")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            max_open_zones = try std.fmt.parseInt(u32, args[i], 10);
        } else if (flagValueEq(a, "max-open-zones")) |v| {
            max_open_zones = try std.fmt.parseInt(u32, v, 10);
        } else if (isFlag(a, "max-active-zones")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            max_active_zones = try std.fmt.parseInt(u32, args[i], 10);
        } else if (flagValueEq(a, "max-active-zones")) |v| {
            max_active_zones = try std.fmt.parseInt(u32, v, 10);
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

    const rep = if (zoned_emu) blk: {
        if (use_vhdx or vhdx_fixed) return error.InvalidArguments;
        break :blk try btrfs.mkfs.prepareAndFormatZonedEmuPaths(allocator, paths, size_bytes, .{
            .model = .host_managed,
            .zone_size = zone_size,
            .sector_size = opts.sector_size,
            .conv_zones = conv_zones,
            .max_open_zones = max_open_zones,
            .max_active_zones = max_active_zones,
        }, force, opts);
    } else try btrfs.mkfs.prepareAndFormatPathsWithOptions(allocator, paths, size_bytes, use_vhdx, vhdx_fixed, vhdx_log, force, opts);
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

    if (std.mem.eql(u8, sub, "resize")) {
        var enable_log = false;
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        for (rest) |a| {
            if (isFlag(a, "vhdx-log")) {
                enable_log = true;
            } else if (flagValueEq(a, "vhdx-log")) |v| {
                enable_log = try parseBoolFlagVal(v);
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 2) return error.InvalidArguments;
        const new_size = try btrfs.lifecycle.parseByteSize(pos.items[1]);
        const rep = try vhdx.resize(allocator, pos.items[0], new_size, .{ .enable_log_journal = enable_log });
        try out.print("vhdx resize: {s} {d} -> {d} (bat_relocated={})\n", .{
            pos.items[0], rep.old_virtual_size, rep.new_virtual_size, rep.bat_relocated,
        });
        return;
    }

    return error.InvalidArguments;
}

fn cmdResize(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var devid: u64 = 0;
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "devid")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            devid = try std.fmt.parseInt(u64, args[i], 10);
        } else if (flagValueEq(a, "devid")) |v| {
            devid = try std.fmt.parseInt(u64, v, 10);
        } else if (isFlag(a, "scan-dir")) {
            if (i + 1 >= args.len) return error.InvalidArguments;
            i += 1;
            scan_dir = args[i];
        } else if (flagValueEq(a, "scan-dir")) |v| {
            scan_dir = v;
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try pos.append(allocator, args[i]);
            break;
        } else if (a.len > 0 and a[0] == '-' and !(a.len >= 2 and std.ascii.isDigit(a[1]))) {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }
    if (pos.items.len != 2) return error.InvalidArguments;

    const split = btrfs.lifecycle.splitResizeSpec(pos.items[1]);
    if (split.has_prefix and devid == 0) devid = split.devid;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
    defer vol.close();
    const rep = try btrfs.lifecycle.resizeDevice(vol.fs, devid, split.spec);
    try out.print("resize: devid={d} {d} -> {d} (total_bytes={d}, chunks_relocated={d})\n", .{
        rep.devid, rep.old_bytes, rep.new_bytes, rep.total_bytes, rep.chunks_relocated,
    });
}

fn cmdDevice(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 2) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "add")) {
        var force = false;
        var scan_dir: []const u8 = "";
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (isFlag(a, "force") or std.mem.eql(u8, a, "-f")) {
                force = true;
            } else if (isFlag(a, "scan-dir")) {
                if (i + 1 >= rest.len) return error.InvalidArguments;
                i += 1;
                scan_dir = rest[i];
            } else if (flagValueEq(a, "scan-dir")) |v| {
                scan_dir = v;
            } else if (std.mem.eql(u8, a, "--")) {
                i += 1;
                while (i < rest.len) : (i += 1) try pos.append(allocator, rest[i]);
                break;
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 2) return error.InvalidArguments;

        var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, false, .{});
        defer vol.close();

        // Reject re-adding a path that is already open in this volume even when -force is set!
        if (blockdev.canonicalizePathAlloc(allocator, pos.items[1])) |canon_new| {
            defer allocator.free(canon_new);
            for (vol.dev_set.paths()) |ep| {
                if (std.ascii.eqlIgnoreCase(ep, canon_new)) {
                    return btrfs.lifecycle.LifecycleError.DuplicateDevice;
                }
            }
        } else |_| {}

        var new_dev_set = try blockdev.OpenedDeviceSet.openSpecWithOptions(allocator, pos.items[1], false, .{}, 0);
        defer new_dev_set.close();
        if (new_dev_set.devices().len != 1) return error.InvalidArguments;

        const rep = try btrfs.lifecycle.addDevice(vol.fs, new_dev_set.devices()[0], force);
        var uuid_buf: [36]u8 = undefined;
        try out.print("device add: devid={d} uuid={s} size={d} (num_devices={d}, total_bytes={d})\n", .{
            rep.devid, btrfs.ondisk.formatUuid(rep.uuid, &uuid_buf), rep.dev_bytes, rep.num_devices, rep.total_bytes,
        });
        return;
    }

    if (std.mem.eql(u8, sub, "remove")) {
        var scan_dir: []const u8 = "";
        var pos: std.ArrayList([]const u8) = .empty;
        defer pos.deinit(allocator);
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (isFlag(a, "scan-dir")) {
                if (i + 1 >= rest.len) return error.InvalidArguments;
                i += 1;
                scan_dir = rest[i];
            } else if (flagValueEq(a, "scan-dir")) |v| {
                scan_dir = v;
            } else if (std.mem.eql(u8, a, "--")) {
                i += 1;
                while (i < rest.len) : (i += 1) try pos.append(allocator, rest[i]);
                break;
            } else if (a.len > 0 and a[0] == '-') {
                return error.InvalidArguments;
            } else {
                try pos.append(allocator, a);
            }
        }
        if (pos.items.len != 2) return error.InvalidArguments;

        const is_missing_arg = std.ascii.eqlIgnoreCase(std.mem.trim(u8, pos.items[1], " \t"), "missing");
        const is_numeric_arg = if (std.fmt.parseInt(u64, std.mem.trim(u8, pos.items[1], " \t"), 10)) |id| id > 0 else |_| false;

        var dev_set = try blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(allocator, io, pos.items[0], scan_dir, false, .{}, g_cli_part_num);
        defer dev_set.close();

        var need_degraded = is_missing_arg;
        if (!need_degraded and is_numeric_arg) {
            // Check if superblock expects more devices than provided and numeric target is absent.
            const first_sb = try btrfs.fs.readBestSuperblock(dev_set.devices()[0]);
            if (dev_set.devices().len < first_sb.num_devices) {
                const target_num = std.fmt.parseInt(u64, std.mem.trim(u8, pos.items[1], " \t"), 10) catch 0;
                var present = false;
                for (dev_set.devices()) |d| {
                    const dsb = btrfs.fs.readBestSuperblock(d) catch continue;
                    if (dsb.dev_item.devid == target_num) {
                        present = true;
                        break;
                    }
                }
                if (!present) need_degraded = true;
            }
        }

        const fs = try btrfs.FS.openMulti(allocator, dev_set.devices(), .{
            .degraded = need_degraded,
            .degraded_rw = need_degraded,
        });
        defer fs.close();

        const resolved = try btrfs.lifecycle.resolveDeviceTarget(fs, pos.items[1], dev_set.paths(), dev_set.devices());
        const rep = try btrfs.lifecycle.removeDevice(fs, resolved.devid, resolved.is_missing);
        try out.print("device remove: devid={d} chunks_relocated={d} superblocks_wiped={} (num_devices={d}, total_bytes={d})\n", .{
            rep.devid, rep.chunks_relocated, rep.superblocks_wiped, rep.num_devices, rep.total_bytes,
        });
        return;
    }

    return error.InvalidArguments;
}

fn formatOptBool(v: ?bool) []const u8 {
    return if (v) |b| (if (b) "true" else "false") else "unknown";
}

fn cmdRescue(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 1) {
        try err_out.writeAll("usage: rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>\n");
        try err_out.flush();
        return error.InvalidArguments;
    }
    const sub = args[0];
    if (!std.ascii.eqlIgnoreCase(sub, "zero-log")) {
        try err_out.print("error: unknown rescue subcommand '{s}' (expected zero-log)\n", .{sub});
        try err_out.flush();
        return error.InvalidArguments;
    }

    var rest_pos: std.ArrayList([]const u8) = .empty;
    defer rest_pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args[1..], &rest_pos);

    var dry_run = false;
    var confirm = false;
    var understand_data_loss = false;
    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(allocator);

    var end_of_flags = false;
    for (rest_pos.items) |a| {
        if (end_of_flags) {
            try positional.append(allocator, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            end_of_flags = true;
        } else if (isFlag(a, "dry-run")) {
            dry_run = true;
        } else if (isFlag(a, "confirm")) {
            confirm = true;
        } else if (isFlag(a, "i-understand-data-loss")) {
            understand_data_loss = true;
        } else if (a.len > 1 and a[0] == '-') {
            try err_out.print("error: unknown rescue zero-log flag '{s}'\n", .{a});
            try err_out.flush();
            return error.InvalidArguments;
        } else {
            try positional.append(allocator, a);
        }
    }

    if (positional.items.len != 1) {
        try err_out.writeAll("usage: rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>\n");
        try err_out.flush();
        return error.InvalidArguments;
    }

    const device_spec = positional.items[0];
    const open_ro = dry_run or !confirm or !understand_data_loss;
    var dev_set = try blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(
        allocator,
        io,
        device_spec,
        scan_dir,
        open_ro,
        .{},
        g_cli_part_num,
    );
    defer dev_set.close();

    if (open_ro and !dry_run) {
        const preview = try btrfs.rescue.zeroLog(allocator, dev_set.devices(), .{ .dry_run = true });
        if (preview.already_clean) {
            try printZeroLogReport(out, &preview);
            return;
        }
        var fsid_buf: [36]u8 = undefined;
        const fsid_str = btrfs.ondisk.formatUuid(preview.fsid, &fsid_buf);
        try err_out.writeAll("HIGH-RISK RESCUE WARNING: clearing log_root permanently discards uncommitted Linux fsync tree log entries and may lose recently fsync'd data!\n");
        try err_out.print("Volume FSID:         {s}\n", .{fsid_str});
        try err_out.print("Volume Label:        \"{s}\"\n", .{preview.labelSlice()});
        try err_out.print("Generation:          {d}\n", .{preview.generation});
        try err_out.print("CsumType:            {s}\n", .{btrfs.csum.csumTypeName(preview.csum_type)});
        try err_out.print("Detected log_root:   0x{x} (transid={d}, level={d})\n", .{
            preview.previous_log_root,
            preview.previous_log_root_transid,
            preview.previous_log_root_level,
        });
        try err_out.print("Target Devices:      {d} ({d} superblock mirror(s))\n", .{
            preview.target_devices,
            preview.target_superblocks,
        });
        try err_out.writeAll("No bytes were written. Re-run with BOTH confirmation flags to proceed:\n");
        try err_out.print("  btrfs-win-zig rescue zero-log -confirm -i-understand-data-loss {s}\n", .{device_spec});
        try err_out.flush();
        return error.RescueConfirmationRequired;
    }

    const rep = try btrfs.rescue.zeroLog(allocator, dev_set.devices(), .{
        .dry_run = dry_run,
        .confirm = confirm,
        .understand_data_loss = understand_data_loss,
    });
    try printZeroLogReport(out, &rep);
}

fn printZeroLogReport(out: *Io.Writer, rep: *const btrfs.ZeroLogReport) !void {
    var fsid_buf: [36]u8 = undefined;
    const fsid_str = btrfs.ondisk.formatUuid(rep.fsid, &fsid_buf);
    try out.print("Volume FSID:         {s}\n", .{fsid_str});
    try out.print("Volume Label:        \"{s}\"\n", .{rep.labelSlice()});
    try out.print("Generation:          {d}\n", .{rep.generation});
    try out.print("CsumType:            {s}\n", .{btrfs.csum.csumTypeName(rep.csum_type)});
    try out.print("Previous log_root:   0x{x} (transid={d}, level={d})\n", .{
        rep.previous_log_root,
        rep.previous_log_root_transid,
        rep.previous_log_root_level,
    });
    if (rep.already_clean) {
        try out.writeAll("Status:              no-op (log_root is already 0; no bytes written)\n");
    } else if (rep.dry_run) {
        try out.print("Status:              dry-run (would clear log_root across {d} device(s), {d} superblock mirror(s); no bytes written)\n", .{
            rep.target_devices,
            rep.target_superblocks,
        });
    } else {
        try out.print("DevicesUpdated:      {d}\n", .{rep.devices_updated});
        try out.print("SuperblocksUpdated:  {d}\n", .{rep.superblocks_updated});
        try out.writeAll("Status:              cleared (log_root=0, log_root_transid=0, log_root_level=0)\n");
    }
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
        } else if (isFlag(a, "degraded")) {
            cfg.degraded = true;
        } else if (isFlag(a, "degraded-rw")) {
            cfg.degraded = true;
            cfg.degradedRw = true;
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
        } else if (try takeFlagValue(args, &i, "ads-layout")) |v| {
            const al = btrfs.AdsLayout.parse(v) catch return error.InvalidArguments;
            cfg.adsLayout = al.name();
        } else if (isFlag(a, "acl")) {
            cfg.enableAcl = true;
        } else if (flagValueEq(a, "acl")) |v| {
            cfg.enableAcl = try parseBoolFlagVal(v);
        } else if (try takeFlagValue(args, &i, "uid")) |v| {
            cfg.defaultUid = std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10) catch return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "gid")) |v| {
            cfg.defaultGid = std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10) catch return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "uid-map")) |v| {
            cfg.uidMapPath = std.mem.trim(u8, v, " \t");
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

    try runMountFromConfig(allocator, io, out, cfg, enable_live_upgrade);
}

fn runMountFromConfig(
    allocator: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    cfg_in: winfsp.live_upgrade.LiveUpgradeMountConfig,
    enable_live_upgrade: bool,
) !void {
    const lu = winfsp.live_upgrade;
    var cfg = cfg_in;

    // Fail-closed pre-validation of -uid/-gid/-uid-map BEFORE opening disk images or creating WinFsp host!
    const preloaded_uid_map = try winfsp.uid_map.UidMap.load(allocator, io, cfg.uidMapPath, cfg.defaultUid, cfg.defaultGid);
    defer if (preloaded_uid_map) |um| {
        um.deinit();
        allocator.destroy(um);
    };

    const event_log: ?*btrfs.metrics.BtrfsEventLog = if (cfg.eventLog.len > 0)
        try btrfs.metrics.BtrfsEventLog.init(allocator, cfg.eventLog)
    else
        null;
    defer if (event_log) |el| el.deinit();

    if (cfg.readOnly and cfg.degradedRw) return error.InvalidArguments;
    if (cfg.degraded and !cfg.degradedRw) cfg.readOnly = true;

    const tuning = cfg.resolveTuning();
    const open_opts = cfg.buildOpenOptions(event_log, 0);
    const open_ro = cfg.readOnly or (cfg.degraded and !cfg.degradedRw);
    var vol = try winfsp.OpenedVolume.openWithVhdx(
        allocator,
        io,
        cfg.deviceSpec,
        cfg.scanDirStr(),
        open_ro,
        open_opts,
        .{ .enable_log_journal = cfg.vhdxLog and !open_ro },
        cfg.part,
    );
    var vol_owned = true;
    defer if (vol_owned) vol.close();

    if (cfg.subvol.len > 0) {
        _ = try vol.fs.setMountSubvol(cfg.subvol);
    }

    var effective_ro = open_ro or vol.fs.isReadOnly();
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
        .ads_layout = cfg.effectiveAdsLayout(),
        .enable_acl = cfg.enableAcl,
        .default_uid = cfg.defaultUid,
        .default_gid = cfg.defaultGid,
        .uid_map_path = cfg.uidMapPath,
        .uid_map = preloaded_uid_map,
        .debug_log = cfg.debugLog,
        .file_info_timeout_ms = tuning.file_info_timeout_ms,
        .dir_case_cache_max_dirs = tuning.dir_case_cache_max_dirs,
        .dir_case_cache_max_entries = tuning.dir_case_cache_max_entries,
        .enable_live_upgrade = enable_live_upgrade,
    });
    var host_owned = true;
    defer if (host_owned) {
        host.stop() catch {};
        host.deinit();
    };

    const eff_mp = try host.effectiveMountPoint(allocator);
    defer allocator.free(eff_mp);
    cfg.mountPoint = eff_mp;

    var auto_pipe_owned: ?[]u8 = null;
    defer if (auto_pipe_owned) |ap| allocator.free(ap);
    // Always keep control pipe active so online scrub/balance/discard RPC commands work
    // even when -no-live-upgrade is passed (HANDOFF still checks liveUpgradeActive()).
    if (cfg.controlPipe.len == 0) {
        auto_pipe_owned = try lu.defaultControlPipeName(allocator, eff_mp);
        cfg.controlPipe = auto_pipe_owned.?;
    }

    var session = try winfsp.MountSession.init(allocator, io, host, vol, cfg, event_log, effective_ro, null);
    vol_owned = false;
    host_owned = false;
    defer session.deinit();

    try runMountedHostLoop(&session, out, true, 0);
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
    defer if (event_log) |el| el.deinit();

    var vol_opt: ?winfsp.OpenedVolume = null;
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
    var vol = vol_opt.?;
    var owns_resources = true;
    defer if (owns_resources) {
        host.stop() catch {};
        vol.close();
        host.deinit();
    };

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

    var session = try winfsp.MountSession.init(allocator, io, host, vol, final_cfg, event_log, final_cfg.readOnly, timings);
    owns_resources = false;
    defer session.deinit();

    try runMountedHostLoop(&session, out, false, old_pid);
}

fn runMountedHostLoop(
    session: *winfsp.MountSession,
    out: *Io.Writer,
    write_ready_file: bool,
    prev_pid: u32,
) !void {
    const lu = winfsp.live_upgrade;
    const allocator = session.allocator;
    const io = session.io;
    const cfg = session.cfg;

    if (write_ready_file and cfg.readyFile.len > 0) {
        const tmp_ready = try std.fmt.allocPrint(allocator, "{s}.tmp", .{cfg.readyFile});
        defer allocator.free(tmp_ready);
        const content = try std.fmt.allocPrint(allocator, "{s}\nreadOnly={}\n", .{ session.eff_mp, session.isReadOnlyEffective() });
        defer allocator.free(content);
        if (writeFilePath(io, tmp_ready, content)) {
            renamePath(io, tmp_ready, cfg.readyFile) catch {
                writeFilePath(io, cfg.readyFile, content) catch {};
            };
        } else |_| {
            writeFilePath(io, cfg.readyFile, content) catch {};
        }
    }

    session.logLifecycleStart(prev_pid);

    const mode_str = if (session.isReadOnlyForced())
        "read-only (forced)"
    else if (session.effective_ro)
        "read-only"
    else if (!cfg.syncMode)
        "read-write, writeback"
    else
        "read-write, sync";
    if (session.takeover_timings == null) {
        if (cfg.controlPipe.len > 0) {
            out.print("Mounted {s} at {s} ({s}, pid={d}) [upgrade-pipe={s}]. Press Ctrl+C to unmount.\n", .{
                cfg.deviceSpec, session.eff_mp, mode_str, btrfs.metrics.currentProcessId(), cfg.controlPipe,
            }) catch {};
        } else {
            out.print("Mounted {s} at {s} ({s}, pid={d}). Press Ctrl+C to unmount.\n", .{
                cfg.deviceSpec, session.eff_mp, mode_str, btrfs.metrics.currentProcessId(),
            }) catch {};
        }
        out.flush() catch {};
    }

    if (comptime builtin.os.tag == .windows) {
        g_ctrl_c_requested.store(false, .release);
        _ = WinConsole.SetConsoleCtrlHandler(WinConsole.ctrlHandler, 1);
        defer _ = WinConsole.SetConsoleCtrlHandler(WinConsole.ctrlHandler, 0);

        var loop_stop: std.atomic.Value(bool) = .init(false);

        const MetricsWorker = struct {
            session: *winfsp.MountSession,
            stop_flag: *std.atomic.Value(bool),

            fn run(ctx: *@This()) void {
                const interval_ms: u64 = @as(u64, @max(@as(u32, 1), ctx.session.cfg.metricsIntervalSec)) * 1000;
                var last_ms = btrfs.ondisk.monotonicMillis();
                while (!ctx.stop_flag.load(.acquire)) {
                    WinConsole.Sleep(100);
                    if (ctx.stop_flag.load(.acquire)) break;
                    const now_ms = btrfs.ondisk.monotonicMillis();
                    if (now_ms >= last_ms and (now_ms - last_ms) >= interval_ms) {
                        last_ms = now_ms;
                        ctx.session.writeMetricsSnapshot();
                    }
                }
            }
        };

        var metrics_ctx: MetricsWorker = .{ .session = session, .stop_flag = &loop_stop };
        var metrics_thread: ?std.Thread = null;
        if (cfg.metricsFile.len > 0) {
            session.writeMetricsSnapshot();
            metrics_thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, MetricsWorker.run, .{&metrics_ctx}) catch null;
        }
        defer {
            loop_stop.store(true, .release);
            if (metrics_thread) |mt| mt.join();
        }

        const CtrlServer = struct {
            session: *winfsp.MountSession,
            stop_flag: *std.atomic.Value(bool),
            cancel_event: lu.CancelEvent,

            fn run(ctx: *@This()) void {
                const alloc = ctx.session.allocator;
                while (!ctx.stop_flag.load(.acquire)) {
                    const srv = lu.createPipeServer(alloc, ctx.session.cfg.controlPipe) catch {
                        WinConsole.Sleep(100);
                        continue;
                    };
                    var disconnect_cancel: ?lu.CancelEvent = ctx.cancel_event;
                    var disconnect_drain_ms: u32 = 500;
                    defer lu.disconnectAndClosePipeCancelable(srv, disconnect_cancel, disconnect_drain_ms);
                    lu.waitForPipeClientCancelable(srv, ctx.cancel_event, 0xFFFFFFFF) catch continue;
                    if (ctx.stop_flag.load(.acquire)) break;

                    const frame = (lu.readFrameAllocCancelable(alloc, srv, ctx.cancel_event, 10000) catch continue) orelse continue;
                    defer alloc.free(frame);

                    const tab_pos = std.mem.indexOfScalar(u8, frame[0..@min(frame.len, 32)], '\t');
                    const cmd_str = if (tab_pos) |tp| frame[0..tp] else frame;
                    const body = if (tab_pos) |tp| frame[tp + 1 ..] else "";

                    if (std.mem.eql(u8, cmd_str, "STATUS")) {
                        const st = ctx.session.buildStatusResponse();
                        const st_json = lu.serializeJsonAlloc(alloc, st) catch continue;
                        defer alloc.free(st_json);
                        const reply = std.fmt.allocPrint(alloc, "OK\t{s}", .{st_json}) catch continue;
                        defer alloc.free(reply);
                        lu.writeFrameCancelable(srv, reply, ctx.cancel_event, 5000) catch {};
                    } else if (std.mem.eql(u8, cmd_str, "MAINT_START") or std.mem.eql(u8, cmd_str, "MAINT_STATUS") or std.mem.eql(u8, cmd_str, "MAINT_CANCEL")) {
                        if (ctx.session.handleMaintenanceControlCommandAlloc(cmd_str, body) catch null) |reply| {
                            defer alloc.free(reply);
                            lu.writeFrameCancelable(srv, reply, ctx.cancel_event, 5000) catch {};
                        }
                    } else if (std.mem.eql(u8, cmd_str, "CASE_GET") or std.mem.eql(u8, cmd_str, "CASE_SET")) {
                        if (ctx.session.handleCaseSensitiveControlCommandAlloc(cmd_str, body) catch null) |reply| {
                            defer alloc.free(reply);
                            lu.writeFrameCancelable(srv, reply, ctx.cancel_event, 5000) catch {};
                        }
                    } else if (std.mem.eql(u8, cmd_str, "HANDOFF")) {
                        const resp = ctx.session.executeHandoff(body);
                        const resp_json = lu.serializeJsonAlloc(alloc, resp) catch continue;
                        defer alloc.free(resp_json);
                        // Detach both write and disconnect drain from ctx.cancel_event so host detach/exit
                        // signaling never truncates the HANDOFF response before the client finishes reading it.
                        disconnect_cancel = null;
                        disconnect_drain_ms = 2000;
                        lu.writeFrameCancelable(srv, resp_json, null, 10_000) catch {};
                        if (resp.@"error".len > 0) alloc.free(resp.@"error");
                        if (resp.succeeded) {
                            ctx.stop_flag.store(true, .release);
                            break;
                        }
                    } else {
                        lu.writeFrameCancelable(srv, "ERR\tunknown control command", ctx.cancel_event, 5000) catch {};
                    }
                }
            }
        };

        const ctrl_cancel_ev = try lu.createCancelEvent();
        defer lu.closeCancelEvent(ctrl_cancel_ev);

        var ctrl_ctx: CtrlServer = .{
            .session = session,
            .stop_flag = &loop_stop,
            .cancel_event = ctrl_cancel_ev,
        };
        var ctrl_thread: ?std.Thread = null;
        if (cfg.controlPipe.len > 0) {
            ctrl_thread = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, CtrlServer.run, .{&ctrl_ctx}) catch null;
        }

        while (!session.host.isStopped() and !loop_stop.load(.acquire)) {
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

        session.unmountCleanly() catch |ue| {
            out.print("mount: final unmount flush/sync failed: {s}\n", .{@errorName(ue)}) catch {};
            out.flush() catch {};
            return ue;
        };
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
        } else if (try takeFlagValue(args, &i, "uid")) |v| {
            req.overrideDefaultUid = std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10) catch return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "gid")) |v| {
            req.overrideDefaultGid = std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10) catch return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "uid-map")) |v| {
            const trimmed_map = std.mem.trim(u8, v, " \t");
            if (trimmed_map.len > 0) {
                var threaded = std.Io.Threaded.init(allocator, .{});
                defer threaded.deinit();
                if (try winfsp.uid_map.UidMap.load(allocator, threaded.io(), trimmed_map, req.overrideDefaultUid, req.overrideDefaultGid)) |check_um| {
                    check_um.deinit();
                    allocator.destroy(check_um);
                }
            }
            req.overrideUidMapPath = trimmed_map;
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

fn cmdAds(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 1) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];
    if (std.ascii.eqlIgnoreCase(sub, "inspect")) {
        return cmdAdsInspect(allocator, io, out, rest);
    }
    if (std.ascii.eqlIgnoreCase(sub, "migrate")) {
        return cmdAdsMigrate(allocator, io, out, rest);
    }
    return error.InvalidArguments;
}

fn cmdAdsInspect(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);
    const scan_dir = try extractScanDir(allocator, args, &pos);
    if (pos.items.len != 1) return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, true, .{});
    defer vol.close();

    var rep = try btrfs.ads.inspectAdsLayout(vol.fs, allocator);
    defer rep.deinit(allocator);

    try out.writeAll("ADS Layout Inspection:\n");
    try out.print("  subvolumes_scanned: {d} (writable={d}, readonly={d})\n", .{ rep.subvolumes_scanned, rep.writable_subvolumes, rep.readonly_subvolumes });
    try out.print("  inodes_with_ads: {d}\n", .{rep.inodes_with_ads});
    try out.print("  default_streams: {d} (user.ads.<name>)\n", .{rep.default_streams});
    try out.print("  winbtrfs_streams: {d} (user.<name>)\n", .{rep.winbtrfs_streams});
    try out.print("  reserved_user_xattrs: {d} (DOSATTRIB/EA/reparse/casesensitive)\n", .{rep.reserved_user_xattrs});
    try out.print("  mixed_inodes: {d}\n", .{rep.mixed_inodes});
    try out.print("  conflicts: {d}\n", .{rep.conflicts});
    try out.print("  detected_layout: {s}\n", .{rep.detected_layout});

    for (rep.subvols.items) |sv| {
        if (sv.default_streams > 0 or sv.winbtrfs_streams > 0 or sv.reserved_user_xattrs > 0 or sv.read_only) {
            const mode = if (sv.read_only) "ro" else "rw";
            try out.print(
                "  subvol id={d} path={s} mode={s} inodes={d} default={d} winbtrfs={d} reserved={d} mixed={d} conflicts={d}\n",
                .{ sv.subvol_id, sv.path, mode, sv.inodes_with_ads, sv.default_streams, sv.winbtrfs_streams, sv.reserved_user_xattrs, sv.mixed_inodes, sv.conflicts },
            );
        }
    }
    const max_shown: usize = 32;
    for (rep.conflict_details.items, 0..) |cd, idx| {
        if (idx >= max_shown) {
            try out.print("  ... and {d} more conflict(s)\n", .{rep.conflict_details.items.len - max_shown});
            break;
        }
        try out.print(
            "  conflict: subvol={d} ({s}) ino={d} {s} -> {s} ({s})\n",
            .{ cd.subvol_id, cd.subvol_path, cd.ino, cd.source_key, cd.target_key, cd.reason },
        );
    }
}

fn cmdAdsMigrate(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var to_raw: []const u8 = "";
    var dry_run = false;
    var conflict_raw: []const u8 = "error";
    var scan_dir: []const u8 = "";
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "dry-run")) {
            dry_run = true;
        } else if (try takeFlagValue(args, &i, "to")) |v| {
            to_raw = v;
        } else if (try takeFlagValue(args, &i, "conflict")) |v| {
            conflict_raw = v;
        } else if (try takeFlagValue(args, &i, "scan-dir")) |v| {
            scan_dir = v;
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }
    if (to_raw.len == 0 or pos.items.len != 1) return error.InvalidArguments;

    const target_layout = btrfs.AdsLayout.parse(to_raw) catch return error.InvalidArguments;
    const conflict_policy = btrfs.AdsConflictPolicy.parse(conflict_raw) catch return error.InvalidArguments;

    var vol = try OpenedVolume.open(allocator, io, pos.items[0], scan_dir, dry_run, .{});
    defer vol.close();

    var rep = try btrfs.ads.migrateAdsLayout(vol.fs, allocator, .{
        .target_layout = target_layout,
        .dry_run = dry_run,
        .conflict = conflict_policy,
    });
    defer rep.deinit(allocator);

    const mode_tag = if (rep.dry_run) "dry-run" else if (rep.committed) "applied" else "no-op";
    try out.print("ADS Layout Migration ({s}):\n", .{mode_tag});
    try out.print("  target_layout: {s}\n", .{rep.target_layout.name()});
    try out.print("  conflict_policy: {s}\n", .{rep.conflict_policy.name()});
    try out.print("  subvolumes_scanned: {d} (writable={d}, readonly_skipped={d})\n", .{ rep.subvolumes_scanned, rep.writable_subvolumes, rep.readonly_subvols_skipped });
    try out.print("  inodes_modified: {d}\n", .{rep.inodes_modified});
    try out.print("  migrated: {d}\n", .{rep.migrated});
    try out.print("  deduplicated_identical: {d}\n", .{rep.deduplicated});
    try out.print("  overwritten_conflicts: {d}\n", .{rep.overwritten});
    try out.print("  skipped_conflicts: {d}\n", .{rep.skipped_conflicts});
    try out.print("  reserved_preserved: {d}\n", .{rep.reserved_preserved});
    try out.print("  committed: {}\n", .{rep.committed});

    for (rep.subvols.items) |sv| {
        if (sv.skipped_read_only) {
            try out.print(
                "  skipped readonly subvol id={d} path={s} (untouched_streams={d}, reserved={d})\n",
                .{ sv.subvol_id, sv.path, sv.untouched_streams, sv.reserved_preserved },
            );
        } else if (sv.migrated > 0 or sv.deduplicated > 0 or sv.overwritten > 0 or sv.skipped_conflicts > 0) {
            try out.print(
                "  subvol id={d} path={s} migrated={d} dedup={d} overwritten={d} skipped_conflicts={d} reserved={d}\n",
                .{ sv.subvol_id, sv.path, sv.migrated, sv.deduplicated, sv.overwritten, sv.skipped_conflicts, sv.reserved_preserved },
            );
        }
    }
    const max_shown: usize = 32;
    for (rep.conflict_details.items, 0..) |cd, idx| {
        if (idx >= max_shown) {
            try out.print("  ... and {d} more conflict(s)\n", .{rep.conflict_details.items.len - max_shown});
            break;
        }
        try out.print(
            "  conflict: subvol={d} ({s}) ino={d} {s} -> {s} ({s})\n",
            .{ cd.subvol_id, cd.subvol_path, cd.ino, cd.source_key, cd.target_key, cd.reason },
        );
    }
}

fn cmdLauncher(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 1) return error.InvalidArguments;
    const sub = args[0];
    const rest = args[1..];
    if (std.ascii.eqlIgnoreCase(sub, "validate")) return cmdLauncherValidate(allocator, io, out, rest);
    if (std.ascii.eqlIgnoreCase(sub, "export-reg")) return cmdLauncherExportReg(allocator, io, out, err_out, rest);
    if (std.ascii.eqlIgnoreCase(sub, "register")) return cmdLauncherRegister(allocator, io, out, err_out, rest);
    if (std.ascii.eqlIgnoreCase(sub, "unregister")) return cmdLauncherUnregister(allocator, out, err_out, rest);
    if (std.ascii.eqlIgnoreCase(sub, "status")) return cmdLauncherStatus(allocator, io, out, rest);
    if (std.ascii.eqlIgnoreCase(sub, "run")) return cmdLauncherRun(allocator, io, out, rest);
    return error.InvalidArguments;
}

fn printLauncherManifestSummary(out: *Io.Writer, m: *const launcher.NormalizedManifest) !void {
    try out.print("Launcher Manifest OK: version={d} mounts={d}\n", .{ m.version, m.mounts.len });
    for (m.mounts) |mt| {
        const mp = if (mt.mount_point.len > 0) mt.mount_point else "(auto)";
        const unc = if (mt.unc.len > 0) mt.unc else "-";
        try out.print(
            "  - name={s} devices=\"{s}\" mountPoint={s} unc={s} readOnly={} degraded={} adsLayout={s} streams={} acl={} caseSensitive={} compress={s} profile={s} postSbSync={s} vhdxLog={} part={d}",
            .{ mt.name, mt.devices, mp, unc, mt.read_only, mt.degraded, mt.ads_layout.name(), mt.streams, mt.acl, mt.case_sensitive, mt.compress_name, mt.profile_name, mt.post_sb_sync_name, mt.vhdx_log, mt.part },
        );
        if (mt.subvol.len > 0) try out.print(" subvol=\"{s}\"", .{mt.subvol});
        if (mt.uid) |u| try out.print(" uid={d}", .{u});
        if (mt.gid) |g| try out.print(" gid={d}", .{g});
        if (mt.uid_map.len > 0) try out.print(" uidMap=\"{s}\"", .{mt.uid_map});
        if (mt.scan_dir.len > 0) try out.print(" scanDir=\"{s}\"", .{mt.scan_dir});
        if (mt.metrics_file.len > 0) try out.print(" metricsFile=\"{s}\"", .{mt.metrics_file});
        if (mt.event_log.len > 0) try out.print(" eventLog=\"{s}\"", .{mt.event_log});
        if (mt.control_pipe.len > 0) try out.print(" controlPipe=\"{s}\"", .{mt.control_pipe});
        try out.writeAll("\n");
    }
}

fn loadManifestFile(allocator: std.mem.Allocator, io: Io, path: []const u8) !launcher.NormalizedManifest {
    const raw = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024));
    defer allocator.free(raw);
    return launcher.parseAndValidateManifest(allocator, raw);
}

fn cmdLauncherValidate(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var config_path: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try takeFlagValue(args, &i, "config")) |v| {
            config_path = v;
        } else {
            return error.InvalidArguments;
        }
    }
    if (config_path.len == 0) return error.InvalidArguments;
    var m = try loadManifestFile(allocator, io, config_path);
    defer m.deinit(allocator);
    try printLauncherManifestSummary(out, &m);
}

fn cmdLauncherExportReg(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !void {
    var service_name: []const u8 = launcher.default_service_name;
    var config_path: []const u8 = "";
    var exe_path: []const u8 = "";
    var work_dir: []const u8 = "";
    var security: []const u8 = "";
    var out_path: []const u8 = "";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try takeFlagValue(args, &i, "service")) |v| {
            service_name = v;
        } else if (try takeFlagValue(args, &i, "config")) |v| {
            config_path = v;
        } else if (try takeFlagValue(args, &i, "exe")) |v| {
            exe_path = v;
        } else if (try takeFlagValue(args, &i, "workdir")) |v| {
            work_dir = v;
        } else if (try takeFlagValue(args, &i, "security")) |v| {
            security = v;
        } else if (try takeFlagValue(args, &i, "out")) |v| {
            out_path = v;
        } else {
            return error.InvalidArguments;
        }
    }

    if (config_path.len > 0) {
        var m = try loadManifestFile(allocator, io, config_path);
        m.deinit(allocator);
    }

    var cfg = try launcher.prepareServiceRegConfig(allocator, service_name, exe_path, config_path, work_dir, security);
    defer cfg.deinit(allocator);

    const sec_desc = if (cfg.security.len > 0) cfg.security else "(omitted: WinFsp default LocalSystem + Administrators only)";

    if (out_path.len > 0) {
        const text = try launcher.writeRegFileAtomic(allocator, out_path, &cfg);
        defer allocator.free(text);
        try out.print("Exported WinFsp.Launcher registry file (UTF-16LE BOM): {s}\n", .{out_path});
        try out.print("  key: {s}\\{s}\n", .{ launcher.winfsp_services_full_reg_path, cfg.service_name });
        try out.print("  Executable: {s}\n", .{cfg.executable});
        try out.print("  CommandLine: {s}\n", .{cfg.command_line});
        try out.print("  JobControl: {d}\n", .{cfg.job_control});
        if (cfg.work_directory.len > 0) try out.print("  WorkDirectory: {s}\n", .{cfg.work_directory});
        try out.print("  Security: {s}\n", .{sec_desc});
        return;
    }

    const text = try launcher.exportRegTextAlloc(allocator, &cfg);
    defer allocator.free(text);
    try out.writeAll(text);
    try err_out.print("\n# Summary: key={s}\\{s} JobControl={d} Security={s}\n", .{
        launcher.winfsp_services_full_reg_path, cfg.service_name, cfg.job_control, sec_desc,
    });
    try err_out.flush();
}

fn cmdLauncherRegister(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !void {
    var service_name: []const u8 = launcher.default_service_name;
    var config_path: []const u8 = "";
    var exe_path: []const u8 = "";
    var work_dir: []const u8 = "";
    var security: []const u8 = "";
    var confirmed = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "confirm")) {
            confirmed = true;
        } else if (try takeFlagValue(args, &i, "service")) |v| {
            service_name = v;
        } else if (try takeFlagValue(args, &i, "config")) |v| {
            config_path = v;
        } else if (try takeFlagValue(args, &i, "exe")) |v| {
            exe_path = v;
        } else if (try takeFlagValue(args, &i, "workdir")) |v| {
            work_dir = v;
        } else if (try takeFlagValue(args, &i, "security")) |v| {
            security = v;
        } else {
            return error.InvalidArguments;
        }
    }

    var cfg = try launcher.prepareServiceRegConfig(allocator, service_name, exe_path, config_path, work_dir, security);
    defer cfg.deinit(allocator);
    if (!launcher.fileExistsRegular(allocator, cfg.executable)) return launcher.LauncherError.ExecutableNotFound;
    if (config_path.len > 0) {
        var m = try loadManifestFile(allocator, io, cfg.config_path);
        m.deinit(allocator);
    }

    const backend = launcher.defaultBackend();
    launcher.registerService(backend, allocator, &cfg, confirmed) catch |err| {
        if (err == launcher.LauncherError.ConfirmationRequired) {
            try err_out.print(
                "confirmation required: will write {s}\\{s} (Executable=\"{s}\", CommandLine=\"{s}\", JobControl={d}); re-run with -confirm to apply\n",
                .{ launcher.winfsp_services_full_reg_path, cfg.service_name, cfg.executable, cfg.command_line, cfg.job_control },
            );
            try err_out.flush();
        } else if (err == launcher.LauncherError.AdminRequired) {
            try err_out.print(
                "administrator privileges required to write {s}\\{s}; run from an elevated Administrator prompt or use 'launcher export-reg -out <file>.reg'\n",
                .{ launcher.winfsp_services_full_reg_path, cfg.service_name },
            );
            try err_out.flush();
        }
        return err;
    };

    try out.print("Registered WinFsp.Launcher service: {s}\\{s}\n", .{ launcher.winfsp_services_full_reg_path, cfg.service_name });
    try out.print("  Executable: {s}\n", .{cfg.executable});
    try out.print("  CommandLine: {s}\n", .{cfg.command_line});
    try out.print("  JobControl: {d}\n", .{cfg.job_control});
}

fn cmdLauncherUnregister(allocator: std.mem.Allocator, out: *Io.Writer, err_out: *Io.Writer, args: []const []const u8) !void {
    var service_name: []const u8 = launcher.default_service_name;
    var confirmed = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "confirm")) {
            confirmed = true;
        } else if (try takeFlagValue(args, &i, "service")) |v| {
            service_name = v;
        } else {
            return error.InvalidArguments;
        }
    }

    const backend = launcher.defaultBackend();
    const existed = launcher.unregisterService(backend, allocator, service_name, confirmed) catch |err| {
        if (err == launcher.LauncherError.ConfirmationRequired) {
            try err_out.print("confirmation required: will delete {s}\\{s}; re-run with -confirm to apply\n", .{
                launcher.winfsp_services_full_reg_path, service_name,
            });
            try err_out.flush();
        } else if (err == launcher.LauncherError.AdminRequired) {
            try err_out.print("administrator privileges required to delete {s}\\{s}; run from an elevated Administrator prompt\n", .{
                launcher.winfsp_services_full_reg_path, service_name,
            });
            try err_out.flush();
        }
        return err;
    };

    if (existed) {
        try out.print("Unregistered WinFsp.Launcher service: {s}\\{s}\n", .{ launcher.winfsp_services_full_reg_path, service_name });
    } else {
        try out.print("WinFsp.Launcher service {s}\\{s} was not registered.\n", .{ launcher.winfsp_services_full_reg_path, service_name });
    }
}

fn cmdLauncherStatus(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var service_name: []const u8 = launcher.default_service_name;
    var config_path: []const u8 = "";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (try takeFlagValue(args, &i, "service")) |v| {
            service_name = v;
        } else if (try takeFlagValue(args, &i, "config")) |v| {
            config_path = v;
        } else {
            return error.InvalidArguments;
        }
    }

    var st = try launcher.queryStatus(launcher.defaultBackend(), allocator, service_name);
    defer st.deinit(allocator);

    try out.writeAll("WinFsp.Launcher Status:\n");
    try out.print("  is_admin: {}\n", .{st.is_admin});
    try out.print("  winfsp_launcher_service: installed={} state={s} start_type={s}\n", .{
        st.launcher_service.installed, st.launcher_service.state, st.launcher_service.start_type,
    });
    try out.print("  registry_key: {s}\n", .{st.registry.key_path});
    try out.print("  registered: {}\n", .{st.registry.registered});
    if (st.registry.registered) {
        try out.print("  Executable: {s}\n", .{st.registry.executable});
        try out.print("  CommandLine: {s}\n", .{st.registry.command_line});
        if (st.registry.has_job_control) {
            try out.print("  JobControl: {d}\n", .{st.registry.job_control});
        } else {
            try out.writeAll("  JobControl: (default 1)\n");
        }
        if (st.registry.work_directory.len > 0) try out.print("  WorkDirectory: {s}\n", .{st.registry.work_directory});
        if (st.registry.security.len > 0) {
            try out.print("  Security: {s}\n", .{st.registry.security});
        } else {
            try out.writeAll("  Security: (default: LocalSystem & Administrators only)\n");
        }
    }

    if (config_path.len > 0) {
        var m = try loadManifestFile(allocator, io, config_path);
        defer m.deinit(allocator);
        try printLauncherManifestSummary(out, &m);
    }
}

fn cmdLauncherRun(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    var config_path: []const u8 = "";
    var ready_file: []const u8 = "";
    var stop_file: []const u8 = "";
    var enable_live_upgrade = true;
    var debug_log = false;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (isFlag(a, "no-live-upgrade")) {
            enable_live_upgrade = false;
        } else if (isFlag(a, "debug")) {
            debug_log = true;
        } else if (try takeFlagValue(args, &i, "config")) |v| {
            config_path = v;
        } else if (try takeFlagValue(args, &i, "ready-file")) |v| {
            ready_file = v;
        } else if (try takeFlagValue(args, &i, "stop-file")) |v| {
            stop_file = v;
        } else if (std.mem.eql(u8, a, "--")) {
            for (args[i + 1 ..]) |p| try pos.append(allocator, p);
            break;
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }

    if (config_path.len == 0 or pos.items.len < 1 or pos.items.len > 2) return error.InvalidArguments;

    var m = try loadManifestFile(allocator, io, config_path);
    defer m.deinit(allocator);

    const mp_arg = if (pos.items.len == 2) pos.items[1] else "";
    var resolved = try launcher.resolveProfileSpec(allocator, &m, pos.items[0], mp_arg);
    defer resolved.deinit(allocator);

    var cfg = resolved.toMountConfig(&m);
    if (ready_file.len > 0) cfg.readyFile = ready_file;
    if (stop_file.len > 0) cfg.stopFile = stop_file;
    if (debug_log) cfg.debugLog = true;

    try runMountFromConfig(allocator, io, out, cfg, enable_live_upgrade);
}

fn parseCaseSensitiveToggle(raw: []const u8) !bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "on") or std.ascii.eqlIgnoreCase(t, "enable") or std.ascii.eqlIgnoreCase(t, "enabled") or std.ascii.eqlIgnoreCase(t, "true") or std.mem.eql(u8, t, "1")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "disable") or std.ascii.eqlIgnoreCase(t, "disabled") or std.ascii.eqlIgnoreCase(t, "false") or std.mem.eql(u8, t, "0")) {
        return false;
    }
    return error.InvalidArguments;
}

fn looksLikeDriveMount(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 2 and std.ascii.isAlphabetic(s[0]) and s[1] == ':') return true;
    if (s.len == 3 and std.ascii.isAlphabetic(s[0]) and s[1] == ':' and (s[2] == '\\' or s[2] == '/')) return true;
    return false;
}

fn runOnlineCaseSensitive(allocator: std.mem.Allocator, out: *Io.Writer, pipe_name: []const u8, is_set: bool, dir_path: []const u8, enable: bool, timeout_sec: u32) !void {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    const lu = winfsp.live_upgrade;
    const norm = try winfsp.abi.winPathToBtrfs(allocator, dir_path);
    defer allocator.free(norm);

    const Req = struct {
        path: []const u8,
        enable: bool,
    };
    const Resp = struct {
        path: []const u8 = "/",
        caseSensitive: bool = false,
        volumeCaseSensitive: bool = false,
    };
    const req_json = try lu.serializeJsonAlloc(allocator, Req{ .path = norm, .enable = enable });
    defer allocator.free(req_json);
    const cmd_name = if (is_set) "CASE_SET" else "CASE_GET";
    const frame = try std.fmt.allocPrint(allocator, "{s}\t{s}", .{ cmd_name, req_json });
    defer allocator.free(frame);

    const cli = try lu.connectPipeClient(allocator, pipe_name, @max(timeout_sec, 2) * 1000);
    defer lu.closePipe(cli);
    try lu.writeFrame(cli, frame);
    const reply = (try lu.readFrameAlloc(allocator, cli)) orelse return error.IoFailed;
    defer allocator.free(reply);
    if (std.mem.startsWith(u8, reply, "ERR\t")) {
        std.debug.print("case-sensitive: {s}\n", .{reply[4..]});
        return error.IoFailed;
    }
    if (!std.mem.startsWith(u8, reply, "OK\t")) return error.IoFailed;

    var parsed = try lu.parseJsonAlloc(Resp, allocator, reply[3..]);
    defer parsed.deinit();
    const state = if (parsed.value.caseSensitive) "enabled" else "disabled";
    try out.print("path={s} case_sensitive={s} volume_case_sensitive={}\n", .{ parsed.value.path, state, parsed.value.volumeCaseSensitive });
}

fn cmdCaseSensitive(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, args: []const []const u8) !void {
    if (args.len < 1) return error.InvalidArguments;
    const action = args[0];
    const is_get = std.ascii.eqlIgnoreCase(action, "get");
    const is_set = std.ascii.eqlIgnoreCase(action, "set");
    if (!is_get and !is_set) return error.InvalidArguments;

    var mount_point: []const u8 = "";
    var control_pipe: []const u8 = "";
    var part: u32 = g_cli_part_num;
    var subvol_spec: []const u8 = "";
    var scan_dir: []const u8 = "";
    var timeout_sec: u32 = 10;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(allocator);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try takeFlagValue(args, &i, "mount")) |v| {
            mount_point = v;
        } else if (try takeFlagValue(args, &i, "control-pipe")) |v| {
            control_pipe = v;
        } else if (try takeFlagValue(args, &i, "pipe")) |v| {
            control_pipe = v;
        } else if (try takeFlagValue(args, &i, "part")) |v| {
            part = std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments;
        } else if (try takeFlagValue(args, &i, "subvol")) |v| {
            subvol_spec = v;
        } else if (try takeFlagValue(args, &i, "scan-dir")) |v| {
            scan_dir = v;
        } else if (try takeFlagValue(args, &i, "timeout-sec")) |v| {
            timeout_sec = @max(@as(u32, 2), std.fmt.parseInt(u32, v, 10) catch return error.InvalidArguments);
        } else if (a.len > 0 and a[0] == '-') {
            return error.InvalidArguments;
        } else {
            try pos.append(allocator, a);
        }
    }

    const eff_pipe_in = std.mem.trim(u8, control_pipe, " \t\r\n");
    var eff_mount = std.mem.trim(u8, mount_point, " \t\r\n");
    const lu = winfsp.live_upgrade;

    if (eff_pipe_in.len > 0 or eff_mount.len > 0) {
        var dir_path: []const u8 = "";
        var enable = false;
        if (is_get) {
            if (pos.items.len == 1) {
                dir_path = pos.items[0];
            } else if (pos.items.len == 2 and looksLikeDriveMount(pos.items[0])) {
                if (eff_mount.len == 0) eff_mount = pos.items[0];
                dir_path = pos.items[1];
            } else {
                return error.InvalidArguments;
            }
        } else {
            if (pos.items.len == 2) {
                dir_path = pos.items[0];
                enable = try parseCaseSensitiveToggle(pos.items[1]);
            } else if (pos.items.len == 3 and looksLikeDriveMount(pos.items[0])) {
                if (eff_mount.len == 0) eff_mount = pos.items[0];
                dir_path = pos.items[1];
                enable = try parseCaseSensitiveToggle(pos.items[2]);
            } else {
                return error.InvalidArguments;
            }
        }
        var pipe_owned: ?[]u8 = null;
        defer if (pipe_owned) |po| allocator.free(po);
        const eff_pipe = if (eff_pipe_in.len > 0) eff_pipe_in else blk: {
            pipe_owned = try lu.defaultControlPipeName(allocator, eff_mount);
            break :blk pipe_owned.?;
        };
        return runOnlineCaseSensitive(allocator, out, eff_pipe, is_set, dir_path, enable, timeout_sec);
    }

    if (pos.items.len >= 2 and looksLikeDriveMount(pos.items[0])) {
        const dir_path = pos.items[1];
        var enable = false;
        if (is_set) {
            if (pos.items.len != 3) return error.InvalidArguments;
            enable = try parseCaseSensitiveToggle(pos.items[2]);
        } else if (pos.items.len != 2) {
            return error.InvalidArguments;
        }
        const eff_pipe = try lu.defaultControlPipeName(allocator, pos.items[0]);
        defer allocator.free(eff_pipe);
        return runOnlineCaseSensitive(allocator, out, eff_pipe, is_set, dir_path, enable, timeout_sec);
    }

    // Offline mode
    if (is_get) {
        if (pos.items.len != 2) return error.InvalidArguments;
        var vol = try winfsp.OpenedVolume.openWithVhdx(allocator, io, pos.items[0], scan_dir, true, .{ .read_only = true }, .{}, part);
        defer vol.close();
        if (subvol_spec.len > 0) _ = try vol.fs.setMountSubvol(subvol_spec);
        const norm = try winfsp.abi.winPathToBtrfs(allocator, pos.items[1]);
        defer allocator.free(norm);
        const cs = try vol.fs.getDirCaseSensitive(allocator, norm);
        try out.print("path={s} case_sensitive={s}\n", .{ norm, if (cs) "enabled" else "disabled" });
        return;
    }

    if (pos.items.len != 3) return error.InvalidArguments;
    const enable = try parseCaseSensitiveToggle(pos.items[2]);
    var vol = try winfsp.OpenedVolume.openWithVhdx(allocator, io, pos.items[0], scan_dir, false, .{ .read_only = false }, .{}, part);
    defer vol.close();
    if (subvol_spec.len > 0) _ = try vol.fs.setMountSubvol(subvol_spec);
    const norm = try winfsp.abi.winPathToBtrfs(allocator, pos.items[1]);
    defer allocator.free(norm);
    try vol.fs.setDirCaseSensitive(norm, enable);
    try vol.fs.flushAndSyncForClose();
    try out.print("path={s} case_sensitive={s}\n", .{ norm, if (enable) "enabled" else "disabled" });
}
