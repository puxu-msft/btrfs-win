using System.Diagnostics;
using System.Globalization;
using System.IO.Pipes;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Web;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Cli;

internal static partial class Program
{
    private static int Main(string[] args)
    {
        if (args.Length < 1)
        {
            PrintUsage();
            return 2;
        }

        string cmd = args[0];
        string[] rest = args[1..];

        try
        {
            return cmd switch
            {
                "inspect" => CmdInspect(rest),
                "ls" => CmdLs(rest),
                "cat" => CmdCat(rest),
                "verify" => CmdVerify(rest),
                "check" => CmdCheck(rest),
                "write" => CmdWrite(rest),
                "mkdir" => CmdMkdir(rest),
                "rm" => CmdRm(rest),
                "mv" => CmdMv(rest),
                "truncate" => CmdTruncate(rest),
                "symlink" => CmdSymlink(rest),
                "subvol" => CmdSubvol(rest),
                "reflink" => CmdReflink(rest),
                "ln" => CmdLn(rest),
                "xattr" => CmdXattr(rest),
                "ads" => CmdAds(rest),
                "chattr" => CmdChattr(rest),
                "scrub" => CmdScrub(rest),
                "balance" => CmdBalance(rest),
                "resize" => CmdResize(rest),
                "device" => CmdDevice(rest),
                "discard" => CmdDiscard(rest),
                "send" => CmdSend(rest),
                "receive" => CmdReceive(rest),
                "quota" => CmdQuota(rest),
                "verity" => CmdVerity(rest),
                "mkfs" => CmdMkfs(rest),
                "vhdx" => CmdVhdx(rest),
                "defender" => CmdDefender(rest),
                "rescue" => CmdRescue(rest),
                "launcher" => CmdLauncher(rest),
                "case-sensitive" => CmdCaseSensitive(rest),
                "mount" => CmdMount(rest),
                "upgrade" => CmdUpgrade(rest),
                "ui" or "api" => CmdUi(rest),
                _ => UsageError(),
            };
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"error: {ex.Message}");
            return 1;
        }
    }

    private static int UsageError()
    {
        PrintUsage();
        return 2;
    }

    private static void PrintUsage()
    {
        Console.Error.WriteLine("Usage: btrfs-win-csharp <command> [args...]");
        Console.Error.WriteLine("Note: <devices> accepts a single path or comma-separated multi-device paths (e.g. d1.img,d2.img),");
        Console.Error.WriteLine("      and commands accept [-scan-dir DIR] to discover peer devices and [-part N] (1-based MBR/GPT partition).");
        Console.Error.WriteLine("Commands:");
        Console.Error.WriteLine("  inspect [-backends] [-partitions] [-degraded] [-part N] [devices]  Show superblock/chunks/subvols, partitions, or active backends + CPU ISA");
        Console.Error.WriteLine("  ls [-degraded] [-subvol ID] <devices> [path]      List directory entries");
        Console.Error.WriteLine("  cat [-degraded] [-subvol ID] <devices> <path>     Print file contents to stdout");
        Console.Error.WriteLine("  verify [-degraded] <devices>                      Verify all tree blocks, checksums, and compressed extents");
        Console.Error.WriteLine("  check [-repair] [-data] [-degraded] <devices>     Offline 7-dimension filesystem integrity check and lightweight repair");
        Console.Error.WriteLine("  write [-compress none|zlib|zstd|lzo] [-nocow] <devices> <path> [srcfile]");
        Console.Error.WriteLine("  mkdir <devices> <path>                Create directory");
        Console.Error.WriteLine("  rm <devices> <path>                   Remove file, symlink, or empty directory");
        Console.Error.WriteLine("  mv <devices> <oldpath> <newpath>      Rename file or directory");
        Console.Error.WriteLine("  truncate <devices> <path> <size>      Truncate file to <size> bytes");
        Console.Error.WriteLine("  symlink <devices> <target> <linkpath> Create symbolic link");
        Console.Error.WriteLine("  subvol list <devices>                 List all subvolumes");
        Console.Error.WriteLine("  subvol create <devices> <path>        Create a new subvolume");
        Console.Error.WriteLine("  subvol snapshot [-r] <devices> <src> <dst>  Create a COW snapshot");
        Console.Error.WriteLine("  subvol delete <devices> <path>        Delete a subvolume");
        Console.Error.WriteLine("  subvol set-ro <devices> <path> <true|false> Toggle read-only flag on subvolume");
        Console.Error.WriteLine("  subvol get-default <devices>          Show default subvolume ID and path");
        Console.Error.WriteLine("  subvol set-default <devices> <id|path> Set default subvolume");
        Console.Error.WriteLine("  reflink <devices> <src> <dst> [src_off dst_off length]  Zero-copy clone file or range");
        Console.Error.WriteLine("  ln <devices> <existing> <new_link>    Create a hard link");
        Console.Error.WriteLine("  xattr ls|get|set|rm <devices> <path> [name [value]]     Manage extended attributes");
        Console.Error.WriteLine("  ads inspect [-part N] [-scan-dir DIR] <devices>         Inspect default vs WinBtrfs ADS xattr layouts");
        Console.Error.WriteLine("  ads migrate -to default|winbtrfs [-dry-run] [-conflict error|skip|overwrite] [-part N] [-scan-dir DIR] <devices>");
        Console.Error.WriteLine("  chattr <devices> <path> <+C|-C|+m|-m> Change inode flags (NOCOW/NODATASUM/NOCOMPRESS)");
        Console.Error.WriteLine("  scrub [-repair] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [devices]");
        Console.Error.WriteLine("  balance [-dconvert PROF] [-mconvert PROF] [-dusage PCT] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [devices]");
        Console.Error.WriteLine("  resize [-devid ID] [-part N] [-scan-dir DIR] <devices> <size|+delta|-delta|max>");
        Console.Error.WriteLine("  device add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device>");
        Console.Error.WriteLine("  device remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>");
        Console.Error.WriteLine("  discard [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [devices]");
        Console.Error.WriteLine("  send [-p <parent>] [-proto 1|2] [-compressed] <devices> <subvol> <outfile|->");
        Console.Error.WriteLine("  receive <devices> <target_dir> <infile|->");
        Console.Error.WriteLine("  quota show <devices> | quota enable [-simple] <devices> | quota limit <devices> <subvol> <max_ref> [max_excl]");
        Console.Error.WriteLine("  verity enable <devices> <path> | verity measure <devices> <path>");
        Console.Error.WriteLine("  mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data P] [-metadata P] [-features F] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-zoned-emu] [-zone-size 16M] [-conv-zones 0] [-max-open-zones 16] [-max-active-zones 0] [-force] <devices>");
        Console.Error.WriteLine("  vhdx diff [-force] <parent.vhdx> <child.avhdx> | vhdx compact [-vhdx-log] [-no-vhdx-log] <file.vhdx> | vhdx resize [-vhdx-log] <file.vhdx> <new_size>");
        Console.Error.WriteLine("  defender status | defender add -confirm [-process] <target> | defender remove [-process] <target>");
        Console.Error.WriteLine("  rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>  [HIGH RISK] Clear superblock log_root offline");
        Console.Error.WriteLine("  launcher validate|export-reg|register|unregister|status|run ...  Manage WinFsp.Launcher service & manifests");
        Console.Error.WriteLine("  case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] <devices_or_mount> <dir> [on|off]");
        Console.Error.WriteLine("  mount [-ro] [-degraded] [-degraded-rw] [-sync] [-discard] [-vhdx-log] [-part N] [-subvol ID|PATH] [-unc \\server\\share] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-ads-layout default|winbtrfs] [-acl] [-uid N] [-gid N] [-uid-map PATH] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-control-pipe NAME] [-no-live-upgrade] [-debug] <devices> [mountpoint]");
        Console.Error.WriteLine("  upgrade [-mount X: | -pipe NAME] [-exe PATH] [-volname NAME] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-status] [-simulate-fail] [-timeout-sec N]  Live cross-process upgrade of an active WinFsp mount");
        Console.Error.WriteLine("  ui|api [-listen 127.0.0.1:8787] [-state-file PATH] [-ready-file PATH] [-stop-file PATH]  Run REST API v1 control plane");
    }

    private static string[] ExtractScanDir(string[] args, out string? scanDir) =>
        ExtractCommonFlags(args, out scanDir, out _);

    private static string[] ExtractCommonFlags(string[] args, out string? scanDir, out int part)
    {
        scanDir = null;
        part = 0;
        var kept = new List<string>(args.Length);
        for (int i = 0; i < args.Length; i++)
        {
            if (TryFlagVal(args, ref i, "-scan-dir", "--scan-dir", out string sd))
                scanDir = sd;
            else if (TryFlagVal(args, ref i, "-part", "--part", out string partStr))
                part = int.Parse(partStr, CultureInfo.InvariantCulture);
            else
                kept.Add(args[i]);
        }
        return kept.ToArray();
    }

    private static int CmdInspect(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        bool showBackends = false;
        bool showPartitions = false;
        bool degraded = false;
        bool showZones = false;
        var pos = new List<string>();
        foreach (string a in args)
        {
            if (a is "-backends" or "--backends") showBackends = true;
            else if (a is "-partitions" or "--partitions") showPartitions = true;
            else if (a is "-degraded" or "--degraded") degraded = true;
            else if (a is "-zones" or "--zones") showZones = true;
            else if (a.StartsWith('-')) throw new ArgumentException($"unknown inspect flag: {a}");
            else pos.Add(a);
        }

        if (showBackends)
        {
            Console.WriteLine($"HashBackend:     {Checksums.ActiveBackendName} ({Checksums.ActiveBackendDetails})");
            Console.WriteLine($"CodecBackend:    {Compression.ActiveBackendName} ({Compression.ActiveBackendDetails})");
            Console.WriteLine($"ActiveISA:       {CpuCapabilities.FormatIsaSummary()}");
            Console.WriteLine($"HardwareCPUID:   {CpuCapabilities.FormatHardwareIsaSummary()}");
            if (pos.Count == 0 && !showPartitions && !showZones)
                return 0;
            Console.WriteLine();
        }

        if (showZones)
        {
            if (pos.Count != 1) throw new ArgumentException("usage: inspect -zones <zoned-device-or-image>");
            using var zd = BlockDeviceFactory.OpenZoned(pos[0], readOnly: true);
            var zi = zd.ZonedInfo;
            var zones = zd.ReportZones(0, zi.NumZones);
            Console.WriteLine($"Model:           {ZonedFormatting.ModelToString(zi.Model)}");
            Console.WriteLine($"Emulated:        {(zi.Emulated ? "true" : "false")}");
            Console.WriteLine($"DiskSize:        {zd.Size}");
            Console.WriteLine($"SectorSize:      {zd.SectorSize}");
            Console.WriteLine($"ZoneSize:        {zi.ZoneSize}");
            Console.WriteLine($"NumZones:        {zi.NumZones}");
            Console.WriteLine($"MaxOpenZones:    {zi.MaxOpenZones}");
            Console.WriteLine($"MaxActiveZones:  {zi.MaxActiveZones}");
            Console.WriteLine($"\nZones ({zones.Length}):");
            Console.WriteLine($"  {"Zone",-5} {"Start",-14} {"Length",-12} {"Capacity",-12} {"Type",-12} {"Condition",-10} {"WritePointer",-14} {"Used%",6}");
            for (int i = 0; i < zones.Length; i++)
            {
                var z = zones[i];
                double pct = z.Capacity > 0 ? (z.UsedBytes * 100.0) / z.Capacity : 0.0;
                Console.WriteLine(
                    $"  {i,-5} 0x{z.Start:x12} {z.Length,-12} {z.Capacity,-12} {ZonedFormatting.TypeToString(z.Type),-12} {ZonedFormatting.ConditionToString(z.Condition),-10} 0x{z.WritePointer:x12} {pct,5:F1}%");
            }
            return 0;
        }

        if (showPartitions)
        {
            if (pos.Count != 1) throw new ArgumentException("usage: inspect -partitions <disk-or-image>");
            using var rawDev = BlockDeviceFactory.OpenRawUnpartitioned(pos[0], readOnly: true);
            var probe = PartitionTable.Probe(rawDev);
            Console.WriteLine($"Scheme: {probe.Scheme} (partitions={probe.Partitions.Count}, device_bytes={rawDev.Size})");
            foreach (var p in probe.Partitions)
            {
                Console.WriteLine(
                    $"  part={p.Index} offset={p.StartOffset} length={p.Length} btrfs={(p.IsBtrfs ? "true" : "false")} " +
                    $"name=\"{p.Name}\" label=\"{p.Label}\" fsid={p.Fsid}");
            }
            return 0;
        }

        if (pos.Count != 1) throw new ArgumentException("usage: inspect [-backends] [-partitions] [-degraded] [-part N] [devices]");
        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir, part: part, allowDegraded: degraded);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { Degraded = degraded });

        var sb = fs.Superblock;
        Console.WriteLine($"Label:           \"{sb.LabelString}\"");
        Console.WriteLine($"FSID:            {BtrfsFormatting.FormatUuid(sb.Fsid)}");
        Console.WriteLine($"NumDevices:      {sb.NumDevices}");
        Console.WriteLine($"Generation:      {sb.Generation}");
        Console.WriteLine($"CsumType:        {sb.CsumType} ({Checksums.CsumTypeName(sb.CsumType)})");
        Console.WriteLine($"SectorSize:      {sb.SectorSize}");
        Console.WriteLine($"NodeSize:        {sb.NodeSize}");
        Console.WriteLine($"TotalBytes:      {sb.TotalBytes}");
        Console.WriteLine($"BytesUsed:       {sb.BytesUsed}");
        Console.WriteLine($"CompatROFlags:   0x{sb.CompatRoFlags:x}");
        Console.WriteLine($"IncompatFlags:   0x{sb.IncompatFlags:x}");
        Console.WriteLine(fs.IsZoned ? $"Zoned:           yes (zone_size={fs.ZoneSize})" : "Zoned:           no");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0)
            Console.WriteLine("RaidStripeTree:  enabled");
        if (sb.LogRoot != 0)
            Console.WriteLine($"LogRoot:         0x{sb.LogRoot:x} (transid={sb.LogRootTransId}, dirty)");
        if (fs.ReadOnlyForced)
            Console.WriteLine($"ReadOnlyForced:  true ({fs.ReadOnlyReason})");
        if (fs.Degraded)
            Console.WriteLine($"Degraded:        true (missing_dev_ids=[{string.Join(",", fs.MissingDevIds)}])");
        Console.WriteLine($"DefaultSubvol:   {fs.DefaultSubvolId}");

        var allDevs = fs.AllDevices();
        Console.WriteLine($"\nDevices ({allDevs.Count}):");
        foreach (var di in allDevs)
        {
            string extra = devs.TryGetMember(di.DevId, out var m) && m is not null
                ? $" path={m.Path}"
                : " [MISSING]";
            Console.WriteLine($"  devid={di.DevId} total={di.TotalBytes} used={di.BytesUsed} uuid={BtrfsFormatting.FormatUuid(di.Uuid)}{extra}");
        }

        var chunks = fs.Chunks;
        Console.WriteLine($"\nChunks ({chunks.Length}):");
        foreach (var c in chunks)
            Console.WriteLine($"  logical=0x{c.Logical:x10} len={c.Length,10} stripes={c.NumStripes} sub={c.SubStripes} flags={BtrfsFormatting.BlockGroupFlagsString(c.Type)}");

        var bgs = fs.BlockGroups();
        Console.WriteLine($"\nBlock Groups ({bgs.Count}):");
        foreach (var bg in bgs)
            Console.WriteLine($"  start=0x{bg.Start:x10} len={bg.Length,10} used={bg.Used,10} flags={BtrfsFormatting.BlockGroupFlagsString(bg.Flags)}");

        var svs = fs.ListSubvolumes();
        Console.WriteLine($"\nSubvolumes ({svs.Count}):");
        foreach (var sv in svs)
            Console.WriteLine($"  id={sv.Id} parent={sv.ParentId} gen={sv.Generation} [{(sv.ReadOnly ? "ro" : "rw")}] path={sv.Path}");

        return 0;
    }

    private static (ulong Subvol, bool Degraded, List<string> Positional) ParseSubvolArgs(string[] args)
    {
        ulong subvol = 0;
        bool degraded = false;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-degraded" or "--degraded")
            {
                degraded = true;
            }
            else if (a is "-subvol" or "--subvol")
            {
                if (i + 1 >= args.Length) throw new ArgumentException("missing value for -subvol");
                subvol = ulong.Parse(args[++i], CultureInfo.InvariantCulture);
            }
            else if (a.StartsWith("-subvol=", StringComparison.Ordinal) || a.StartsWith("--subvol=", StringComparison.Ordinal))
            {
                subvol = ulong.Parse(a[(a.IndexOf('=') + 1)..], CultureInfo.InvariantCulture);
            }
            else
            {
                pos.Add(a);
            }
        }
        return (subvol, degraded, pos);
    }

    private static int CmdLs(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        var (subvol, degraded, pos) = ParseSubvolArgs(args);
        if (pos.Count is < 1 or > 2) throw new ArgumentException("usage: ls [-degraded] [-subvol ID] [-part N] <devices> [path]");
        string p = pos.Count == 2 ? pos[1] : "/";

        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir, part: part, allowDegraded: degraded);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { Degraded = degraded });
        ulong sv = subvol == 0 ? fs.DefaultSubvolId : subvol;

        var entries = fs.ReadDirInSubvol(sv, p);
        entries.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));
        foreach (var e in entries)
        {
            string childPath = p.TrimEnd('/') + "/" + e.Name;
            string kind = e.IsSubvol ? "S" : FileTypeChar(e.FileType);
            try
            {
                var info = fs.StatInSubvol(sv, childPath);
                string extra = info.IsSymlink ? " -> " + fs.ReadLinkInSubvol(sv, childPath) : string.Empty;
                Console.WriteLine($"{kind} {info.Size,10} {e.Name}{extra}");
            }
            catch
            {
                Console.WriteLine($"{kind} {0,10} {e.Name}");
            }
        }
        return 0;
    }

    private static string FileTypeChar(byte ft) => ft switch
    {
        BtrfsConstants.FtDir => "d",
        BtrfsConstants.FtRegFile => "-",
        BtrfsConstants.FtSymlink => "l",
        _ => "?",
    };

    private static int CmdCat(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        var (subvol, degraded, pos) = ParseSubvolArgs(args);
        if (pos.Count != 2) throw new ArgumentException("usage: cat [-degraded] [-subvol ID] [-part N] <devices> <path>");

        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir, part: part, allowDegraded: degraded);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { Degraded = degraded });
        ulong sv = subvol == 0 ? fs.DefaultSubvolId : subvol;

        byte[] data = fs.ReadFileInSubvol(sv, pos[1]);
        using var stdout = Console.OpenStandardOutput();
        stdout.Write(data, 0, data.Length);
        stdout.Flush();
        return 0;
    }

    private static int CmdVerify(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        bool degraded = false;
        var pos = new List<string>();
        foreach (string a in args)
        {
            if (a is "-degraded" or "--degraded") degraded = true;
            else if (a.StartsWith('-')) throw new ArgumentException($"unknown verify flag: {a}");
            else pos.Add(a);
        }
        if (pos.Count != 1) throw new ArgumentException("usage: verify [-degraded] [-part N] <devices>");
        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir, part: part, allowDegraded: degraded);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { Degraded = degraded });
        var rep = fs.Verify();
        Console.WriteLine($"OK: roots={rep.RootsChecked} tree_blocks={rep.TreeBlocksChecked} files={rep.FilesChecked} data_sectors={rep.DataSectorsChecked}");
        return 0;
    }

    private static int CmdCheck(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        bool repair = false;
        bool checkData = false;
        bool degraded = false;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-repair" or "--repair") repair = true;
            else if (a is "-data" or "--data" or "--check-data-csum") checkData = true;
            else if (a is "-degraded" or "--degraded") degraded = true;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown check flag: {a}");
            else
                pos.Add(a);
        }
        if (repair && degraded)
            throw new ArgumentException("check: -repair cannot be used with -degraded; run 'device remove missing' first");
        if (pos.Count != 1)
            throw new ArgumentException("usage: check [-repair] [-data] [-degraded] [-part N] <devices>");

        using var devs = DeviceSet.Open(pos[0], readOnly: !repair, scanDir: scanDir, part: part, allowDegraded: degraded);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true, Degraded = degraded });
        var rep = fs.Check(repair: repair, checkData: checkData);

        foreach (var f in rep.Findings)
        {
            string tag = f.Repaired ? "REPAIRED" : "ERROR";
            Console.WriteLine($"  [{tag}] [dim{f.Dimension}:{f.Category}] {f.Message}");
        }
        Console.WriteLine(
            $"check: errors={rep.Errors} repaired={rep.Repaired} remaining={rep.Remaining} " +
            $"superblocks={rep.SuperblocksChecked} chunks={rep.ChunksChecked} tree_blocks={rep.TreeBlocksChecked} " +
            $"extents={rep.ExtentsChecked} subvols={rep.SubvolsChecked} data_sectors={rep.DataSectorsChecked}");
        return rep.Remaining == 0 ? 0 : 1;
    }

    private static bool TryFlagVal(string[] a, ref int i, string shortName, string longName, out string value)
    {
        string cur = a[i];
        if (cur == shortName || cur == longName)
        {
            if (i + 1 >= a.Length) throw new ArgumentException($"missing value for {cur}");
            value = a[++i];
            return true;
        }
        if (cur.StartsWith(shortName + "=", StringComparison.Ordinal))
        {
            value = cur[(shortName.Length + 1)..];
            return true;
        }
        if (cur.StartsWith(longName + "=", StringComparison.Ordinal))
        {
            value = cur[(longName.Length + 1)..];
            return true;
        }
        value = string.Empty;
        return false;
    }

    private static int CmdWrite(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        byte compression = BtrfsConstants.CompressNone;
        bool noCow = false;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-compress", "--compress", out string comp))
                compression = BtrfsOptions.ParseCompression(comp);
            else if (a is "-nocow" or "--nocow")
                noCow = true;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown write flag: {a}");
            else
                pos.Add(a);
        }

        if (pos.Count is < 2 or > 3)
            throw new ArgumentException("usage: write [-compress none|zlib|zstd|lzo] [-nocow] [-part N] <devices> <path> [srcfile]");

        byte[] data;
        if (pos.Count == 3)
        {
            data = File.ReadAllBytes(pos[2]);
        }
        else
        {
            using var ms = new MemoryStream();
            using var stdin = Console.OpenStandardInput();
            stdin.CopyTo(ms);
            data = ms.ToArray();
        }
        using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true, Compression = compression });
        fs.WriteFile(pos[1], data, 0x1A4, compression: compression, noCow: noCow);
        return 0;
    }

    private static int CmdMkdir(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        if (args.Length != 2) throw new ArgumentException("usage: mkdir [-part N] <devices> <path>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Mkdir(args[1], 0x1ED);
        return 0;
    }

    private static int CmdRm(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        if (args.Length != 2) throw new ArgumentException("usage: rm [-part N] <devices> <path>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Remove(args[1]);
        return 0;
    }

    private static int CmdMv(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        if (args.Length != 3) throw new ArgumentException("usage: mv [-part N] <devices> <oldpath> <newpath>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Rename(args[1], args[2]);
        return 0;
    }

    private static int CmdTruncate(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        if (args.Length != 3) throw new ArgumentException("usage: truncate [-part N] <devices> <path> <size>");
        ulong size = ulong.Parse(args[2], CultureInfo.InvariantCulture);
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Truncate(args[1], size);
        return 0;
    }

    private static int CmdSymlink(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        if (args.Length != 3) throw new ArgumentException("usage: symlink [-part N] <devices> <target> <linkpath>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Symlink(args[1], args[2]);
        return 0;
    }

    private static int CmdSubvol(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length < 1)
            throw new ArgumentException("usage: subvol <list|create|snapshot|delete|set-ro> ...");
        string sub = args[0];
        string[] rest = args[1..];
        switch (sub)
        {
            case "list":
            {
                if (rest.Length != 1) throw new ArgumentException("usage: subvol list <devices>");
                using var devs = DeviceSet.Open(rest[0], readOnly: true, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs);
                foreach (var sv in fs.ListSubvolumes())
                    Console.WriteLine($"ID {sv.Id} gen {sv.Generation} parent {sv.ParentId} {(sv.ReadOnly ? "ro" : "rw")} uuid {BtrfsFormatting.FormatUuid(sv.Uuid)} path {sv.Path}");
                return 0;
            }
            case "create":
            {
                if (rest.Length != 2) throw new ArgumentException("usage: subvol create <devices> <path>");
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                var sv = fs.CreateSubvolume(rest[1]);
                Console.WriteLine($"Created subvolume {sv.Path} (id={sv.Id})");
                return 0;
            }
            case "snapshot":
            {
                bool ro = false;
                var pos = new List<string>();
                foreach (string a in rest)
                {
                    if (a is "-r" or "-ro" or "--ro") ro = true;
                    else if (a.StartsWith('-')) throw new ArgumentException($"unknown snapshot flag: {a}");
                    else pos.Add(a);
                }
                if (pos.Count != 3) throw new ArgumentException("usage: subvol snapshot [-r] <devices> <src_path> <dst_path>");
                using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                var sv = fs.CreateSnapshot(pos[1], pos[2], readOnly: ro);
                Console.WriteLine($"Created {(ro ? "read-only " : "")}snapshot {sv.Path} (id={sv.Id})");
                return 0;
            }
            case "delete":
            {
                if (rest.Length != 2) throw new ArgumentException("usage: subvol delete <devices> <path>");
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.DeleteSubvolume(rest[1]);
                Console.WriteLine($"Deleted subvolume {rest[1]}");
                return 0;
            }
            case "set-ro":
            {
                if (rest.Length != 3) throw new ArgumentException("usage: subvol set-ro <devices> <path> <true|false>");
                bool ro = rest[2].Trim().ToLowerInvariant() switch
                {
                    "true" or "1" or "yes" => true,
                    "false" or "0" or "no" => false,
                    _ => throw new ArgumentException($"invalid boolean '{rest[2]}' (expected true|false)"),
                };
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.SetSubvolumeReadOnly(rest[1], ro);
                return 0;
            }
            case "get-default":
            {
                if (rest.Length != 1) throw new ArgumentException("usage: subvol get-default <devices>");
                using var devs = DeviceSet.Open(rest[0], readOnly: true, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs);
                var (id, path) = fs.GetDefaultSubvolume();
                Console.WriteLine(id == BtrfsConstants.FsTreeObjectId ? $"ID {id} (FS_TREE)" : $"ID {id} path {path}");
                return 0;
            }
            case "set-default":
            {
                if (rest.Length != 2) throw new ArgumentException("usage: subvol set-default <devices> <subvol_id_or_path>");
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                ulong newId = fs.SetDefaultSubvolume(rest[1]);
                Console.WriteLine($"Default subvolume set to ID {newId}");
                return 0;
            }
            default:
                throw new ArgumentException($"unknown subvol subcommand '{sub}' (expected list|create|snapshot|delete|set-ro|get-default|set-default)");
        }
    }

    private static int CmdReflink(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3 && args.Length != 6)
            throw new ArgumentException("usage: reflink <devices> <src_path> <dst_path> [src_off dst_off length]");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        if (args.Length == 3)
        {
            fs.CloneFile(args[1], args[2]);
        }
        else
        {
            ulong srcOff = ulong.Parse(args[3], CultureInfo.InvariantCulture);
            ulong dstOff = ulong.Parse(args[4], CultureInfo.InvariantCulture);
            ulong len = ulong.Parse(args[5], CultureInfo.InvariantCulture);
            fs.CloneRange(args[1], args[2], srcOff, dstOff, len);
        }
        return 0;
    }

    private static int CmdLn(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3) throw new ArgumentException("usage: ln <devices> <existing_path> <new_link_path>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Link(args[1], args[2]);
        return 0;
    }

    private static int CmdXattr(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length < 1)
            throw new ArgumentException("usage: xattr <ls|get|set|rm> <devices> <path> [name [value]]");
        string sub = args[0];
        string[] rest = args[1..];
        switch (sub)
        {
            case "ls":
            {
                if (rest.Length != 2) throw new ArgumentException("usage: xattr ls <devices> <path>");
                using var devs = DeviceSet.Open(rest[0], readOnly: true, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs);
                foreach (string name in fs.ListXattrs(rest[1]))
                    Console.WriteLine(name);
                return 0;
            }
            case "get":
            {
                if (rest.Length != 3) throw new ArgumentException("usage: xattr get <devices> <path> <name>");
                using var devs = DeviceSet.Open(rest[0], readOnly: true, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs);
                byte[] val = fs.GetXattr(rest[1], rest[2]);
                using var stdout = Console.OpenStandardOutput();
                stdout.Write(val, 0, val.Length);
                stdout.Flush();
                return 0;
            }
            case "set":
            {
                if (rest.Length != 4) throw new ArgumentException("usage: xattr set <devices> <path> <name> <value>");
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.SetXattr(rest[1], rest[2], System.Text.Encoding.UTF8.GetBytes(rest[3]));
                return 0;
            }
            case "rm":
            {
                if (rest.Length != 3) throw new ArgumentException("usage: xattr rm <devices> <path> <name>");
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.RemoveXattr(rest[1], rest[2]);
                return 0;
            }
            default:
                throw new ArgumentException($"unknown xattr subcommand '{sub}' (expected ls|get|set|rm)");
        }
    }

    private static int CmdChattr(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3) throw new ArgumentException("usage: chattr <devices> <path> <+C|-C|+m|-m>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.ApplyChattrSpec(args[1], args[2]);
        return 0;
    }

    private static string ResolveOnlineMaintPipe(string? mountPoint, string? controlPipe)
    {
        if (!string.IsNullOrWhiteSpace(controlPipe))
            return controlPipe.Trim();
        if (!string.IsNullOrWhiteSpace(mountPoint))
            return WinFspLiveUpgrade.DefaultControlPipeName(mountPoint.Trim());
        return string.Empty;
    }

    private static int RunOnlineMaintCli(
        string pipeName,
        string taskType,
        MaintenanceStartRequest req,
        bool statusOnly,
        bool cancelOnly,
        bool asyncMode,
        int timeoutSec)
    {
        if (timeoutSec <= 0) timeoutSec = 600;
        if (statusOnly)
        {
            var st = WinFspMaintenancePipe.SendStatus(pipeName, taskType, 15_000);
            Console.WriteLine(WinBtrfsIoctl.FormatStatusLine(st));
            return 0;
        }
        if (cancelOnly)
        {
            var st = WinFspMaintenancePipe.SendCancel(pipeName, taskType, 15_000);
            Console.WriteLine(WinBtrfsIoctl.FormatStatusLine(st));
            return 0;
        }
        if (asyncMode)
        {
            var st = WinFspMaintenancePipe.SendStart(pipeName, req, 15_000);
            Console.WriteLine(WinBtrfsIoctl.FormatStatusLine(st));
            return 0;
        }

        var done = WinFspMaintenancePipe.RunViaPipe(pipeName, req, TimeSpan.FromSeconds(timeoutSec));
        Console.WriteLine(!string.IsNullOrEmpty(done.Summary) ? done.Summary : WinBtrfsIoctl.FormatStatusLine(done));
        if (done.State == OnlineMaintenanceManager.StateCancelled)
            throw new OperationCanceledException($"online {taskType} cancelled");
        if (done.State == OnlineMaintenanceManager.StateFailed)
            throw new IOException($"online {taskType} failed: {done.Error ?? "unknown error"}");
        if (taskType == OnlineMaintenanceManager.TypeScrub && done.Scrub is { } sc)
        {
            if (req.Repair)
                return sc.Unrepairable == 0 ? 0 : 1;
            return (sc.MetadataErrors + sc.DataErrors + sc.ParityErrors + sc.Unrepairable) == 0 ? 0 : 1;
        }
        return 0;
    }

    private static int CmdScrub(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        bool repair = false;
        string? mountPoint = null;
        string? controlPipe = null;
        bool statusOnly = false;
        bool cancelOnly = false;
        bool asyncMode = false;
        int timeoutSec = 600;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-repair" or "--repair") repair = true;
            else if (TryFlagVal(args, ref i, "-mount", "--mount", out string mp)) mountPoint = mp;
            else if (TryFlagVal(args, ref i, "-control-pipe", "--control-pipe", out string cp)) controlPipe = cp;
            else if (TryFlagVal(args, ref i, "-pipe", "--pipe", out string cp2)) controlPipe = cp2;
            else if (a is "-status" or "--status") statusOnly = true;
            else if (a is "-cancel" or "--cancel") cancelOnly = true;
            else if (a is "-async" or "--async") asyncMode = true;
            else if (TryFlagVal(args, ref i, "-timeout-sec", "--timeout-sec", out string ts))
                timeoutSec = int.Parse(ts, CultureInfo.InvariantCulture);
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown scrub flag: {a}");
            else
                pos.Add(a);
        }
        string onlinePipe = ResolveOnlineMaintPipe(mountPoint, controlPipe);
        if (!string.IsNullOrEmpty(onlinePipe))
        {
            if (pos.Count > 0)
                throw new ArgumentException("scrub: unexpected positional arguments when using -mount/-control-pipe");
            return RunOnlineMaintCli(onlinePipe, OnlineMaintenanceManager.TypeScrub, new MaintenanceStartRequest
            {
                Type = OnlineMaintenanceManager.TypeScrub,
                Repair = repair,
            }, statusOnly, cancelOnly, asyncMode, timeoutSec);
        }
        if (statusOnly || cancelOnly || asyncMode)
            throw new ArgumentException("scrub: -status/-cancel/-async require -mount <mountpoint> or -control-pipe <name>");
        if (pos.Count != 1)
            throw new ArgumentException("usage: scrub [-repair] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-part N] [devices]");

        using var devs = DeviceSet.Open(pos[0], readOnly: !repair, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs);
        var rep = fs.Scrub(repair: repair);
        Console.WriteLine(
            $"Scrub {(repair ? "(repair)" : "(readonly)")}: tree_blocks={rep.TreeBlocksChecked} tree_replicas={rep.TreeReplicasChecked} " +
            $"data_extents={rep.DataExtentsChecked} data_sectors={rep.DataSectorsChecked} " +
            $"meta_errors={rep.MetadataErrors} data_errors={rep.DataErrors} parity_errors={rep.ParityErrors} parity_repaired={rep.ParityRepaired} repaired={rep.RepairedCount} unrepairable={rep.UnrepairableCount}");

        if (repair)
            return rep.UnrepairableCount == 0 ? 0 : 1;
        return rep.TotalErrors == 0 ? 0 : 1;
    }

    private static int CmdBalance(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        string? dConvertStr = null;
        string? mConvertStr = null;
        ulong? dConvert = null;
        ulong? mConvert = null;
        int? dUsageOpt = null;
        int dUsage = 100;
        string? mountPoint = null;
        string? controlPipe = null;
        bool statusOnly = false;
        bool cancelOnly = false;
        bool asyncMode = false;
        int timeoutSec = 600;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-dconvert", "--dconvert", out string dc))
            {
                dConvertStr = dc;
                dConvert = BtrfsOptions.ParseProfile(dc);
            }
            else if (TryFlagVal(args, ref i, "-mconvert", "--mconvert", out string mc))
            {
                mConvertStr = mc;
                mConvert = BtrfsOptions.ParseProfile(mc);
            }
            else if (TryFlagVal(args, ref i, "-dusage", "--dusage", out string du))
            {
                dUsage = int.Parse(du, CultureInfo.InvariantCulture);
                dUsageOpt = dUsage;
            }
            else if (TryFlagVal(args, ref i, "-mount", "--mount", out string mp)) mountPoint = mp;
            else if (TryFlagVal(args, ref i, "-control-pipe", "--control-pipe", out string cp)) controlPipe = cp;
            else if (TryFlagVal(args, ref i, "-pipe", "--pipe", out string cp2)) controlPipe = cp2;
            else if (a is "-status" or "--status") statusOnly = true;
            else if (a is "-cancel" or "--cancel") cancelOnly = true;
            else if (a is "-async" or "--async") asyncMode = true;
            else if (TryFlagVal(args, ref i, "-timeout-sec", "--timeout-sec", out string ts))
                timeoutSec = int.Parse(ts, CultureInfo.InvariantCulture);
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown balance flag: {a}");
            else
                pos.Add(a);
        }
        string onlinePipe = ResolveOnlineMaintPipe(mountPoint, controlPipe);
        if (!string.IsNullOrEmpty(onlinePipe))
        {
            if (pos.Count > 0)
                throw new ArgumentException("balance: unexpected positional arguments when using -mount/-control-pipe");
            return RunOnlineMaintCli(onlinePipe, OnlineMaintenanceManager.TypeBalance, new MaintenanceStartRequest
            {
                Type = OnlineMaintenanceManager.TypeBalance,
                Dconvert = dConvertStr,
                Mconvert = mConvertStr,
                Dusage = dUsageOpt,
            }, statusOnly, cancelOnly, asyncMode, timeoutSec);
        }
        if (statusOnly || cancelOnly || asyncMode)
            throw new ArgumentException("balance: -status/-cancel/-async require -mount <mountpoint> or -control-pipe <name>");
        if (pos.Count != 1)
            throw new ArgumentException("usage: balance [-dconvert PROFILE] [-mconvert PROFILE] [-dusage PCT] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-part N] [devices]");

        using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        var rep = fs.Balance(new BalanceOptions
        {
            DataConvertProfile = dConvert,
            MetadataConvertProfile = mConvert,
            DataUsageMaxPct = dUsage,
        });
        Console.WriteLine(
            $"Balance OK: data_chunks={rep.DataChunksRelocated} data_extents={rep.DataExtentsRelocated} " +
            $"meta_chunks={rep.MetadataChunksRelocated} meta_blocks={rep.MetadataBlocksRelocated} " +
            $"sys_chunks={rep.SystemChunksRelocated} chunks_removed={rep.ChunksRemoved}");
        return 0;
    }

    private static int CmdDiscard(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        string? mountPoint = null;
        string? controlPipe = null;
        bool statusOnly = false;
        bool cancelOnly = false;
        bool asyncMode = false;
        int timeoutSec = 600;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-mount", "--mount", out string mp)) mountPoint = mp;
            else if (TryFlagVal(args, ref i, "-control-pipe", "--control-pipe", out string cp)) controlPipe = cp;
            else if (TryFlagVal(args, ref i, "-pipe", "--pipe", out string cp2)) controlPipe = cp2;
            else if (a is "-status" or "--status") statusOnly = true;
            else if (a is "-cancel" or "--cancel") cancelOnly = true;
            else if (a is "-async" or "--async") asyncMode = true;
            else if (TryFlagVal(args, ref i, "-timeout-sec", "--timeout-sec", out string ts))
                timeoutSec = int.Parse(ts, CultureInfo.InvariantCulture);
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown discard flag: {a}");
            else
                pos.Add(a);
        }
        string onlinePipe = ResolveOnlineMaintPipe(mountPoint, controlPipe);
        if (!string.IsNullOrEmpty(onlinePipe))
        {
            if (pos.Count > 0)
                throw new ArgumentException("discard: unexpected positional arguments when using -mount/-control-pipe");
            return RunOnlineMaintCli(onlinePipe, OnlineMaintenanceManager.TypeDiscard, new MaintenanceStartRequest
            {
                Type = OnlineMaintenanceManager.TypeDiscard,
            }, statusOnly, cancelOnly, asyncMode, timeoutSec);
        }
        if (statusOnly || cancelOnly || asyncMode)
            throw new ArgumentException("discard: -status/-cancel/-async require -mount <mountpoint> or -control-pipe <name>");
        if (pos.Count != 1) throw new ArgumentException("usage: discard [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-part N] [devices]");
        using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        var rep = fs.DiscardFreeSpace();
        Console.WriteLine($"Discard OK: ranges_discarded={rep.RangesDiscarded} bytes_discarded={rep.BytesDiscarded} ranges_skipped={rep.RangesSkipped}");
        return 0;
    }

    private static int CmdSend(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        string? parentPath = null;
        int proto = 1;
        bool compressed = false;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-p", "--parent", out string p)) parentPath = p;
            else if (TryFlagVal(args, ref i, "-proto", "--proto", out string pr)) proto = int.Parse(pr, CultureInfo.InvariantCulture);
            else if (a is "-compressed" or "--compressed" or "--compressed-data") compressed = true;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a != "-" && a.StartsWith('-'))
                throw new ArgumentException($"unknown send flag: {a}");
            else
                pos.Add(a);
        }

        if (pos.Count != 3)
            throw new ArgumentException("usage: send [-p <parent_subvol>] [-proto 1|2] [-compressed] <devices> <subvol_path> <outfile|->");

        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);
        var opts = new SendOptions
        {
            ParentSubvolPath = parentPath,
            ProtocolVersion = compressed ? Math.Max(2, proto) : proto,
            CompressedData = compressed,
        };

        if (pos[2] == "-")
        {
            using var stdout = Console.OpenStandardOutput();
            fs.Send(pos[1], stdout, opts);
        }
        else
        {
            string fullOut = Path.GetFullPath(pos[2]);
            foreach (var m in devs.Members)
            {
                if (!BlockDeviceFactory.IsRawDevicePath(m.Path) &&
                    string.Equals(Path.GetFullPath(m.Path), fullOut, StringComparison.OrdinalIgnoreCase))
                {
                    throw new ArgumentException($"btrfs send: refusing to overwrite source volume device '{fullOut}'");
                }
            }
            string? outDir = Path.GetDirectoryName(fullOut);
            if (!string.IsNullOrEmpty(outDir))
                Directory.CreateDirectory(outDir);
            string tmpOut = fullOut + ".send.tmp." + Guid.NewGuid().ToString("N")[..8];
            try
            {
                SendReport rep;
                using (var fout = File.Create(tmpOut))
                    rep = fs.Send(pos[1], fout, opts);
                File.Move(tmpOut, fullOut, overwrite: true);
                Console.WriteLine($"Send OK: proto={opts.ProtocolVersion} commands={rep.CommandsWritten} bytes={rep.BytesWritten} encoded_writes={rep.EncodedWrites} clones={rep.ClonesEmitted}");
            }
            finally
            {
                try { if (File.Exists(tmpOut)) File.Delete(tmpOut); } catch { }
            }
        }
        return 0;
    }

    private static int CmdReceive(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3)
            throw new ArgumentException("usage: receive <devices> <target_dir_path> <infile|->");

        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });

        ReceiveReport rep;
        if (args[2] == "-")
        {
            using var stdin = Console.OpenStandardInput();
            rep = fs.Receive(args[1], stdin);
        }
        else
        {
            using var fin = File.OpenRead(args[2]);
            rep = fs.Receive(args[1], fin);
        }
        Console.WriteLine($"Receive OK: subvol={rep.SubvolPath} (id={rep.SubvolId}) commands={rep.CommandsProcessed} encoded_writes={rep.EncodedWritesApplied} clones={rep.ClonesApplied}");
        return 0;
    }

    private static int CmdQuota(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length < 1)
            throw new ArgumentException("usage: quota <show|enable|limit> ...");
        string sub = args[0];
        string[] rest = args[1..];

        switch (sub)
        {
            case "show":
            {
                if (rest.Length != 1) throw new ArgumentException("usage: quota show <devices>");
                using var devs = DeviceSet.Open(rest[0], readOnly: true, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs);
                var (st, groups) = fs.ShowQuotas();
                if (st is null)
                {
                    Console.WriteLine("Quotas disabled.");
                    return 0;
                }
                string mode = (st.Flags & BtrfsConstants.QgroupStatusFlagSimpleMode) != 0 ? "simple" : "qgroup";
                Console.WriteLine($"QuotaStatus: mode={mode} gen={st.Generation} enable_gen={st.EnableGen} flags=0x{st.Flags:x}");
                foreach (var g in groups)
                {
                    string maxRfer = (g.LimitFlags & BtrfsConstants.QgroupLimitMaxRfer) != 0 ? g.MaxReferenced.ToString(CultureInfo.InvariantCulture) : "none";
                    string maxExcl = (g.LimitFlags & BtrfsConstants.QgroupLimitMaxExcl) != 0 ? g.MaxExclusive.ToString(CultureInfo.InvariantCulture) : "none";
                    Console.WriteLine($"0/{g.SubvolId} referenced={g.Referenced} exclusive={g.Exclusive} max_rfer={maxRfer} max_excl={maxExcl} path={g.Path}");
                }
                return 0;
            }
            case "enable":
            {
                bool simple = true;
                var pos = new List<string>();
                foreach (string a in rest)
                {
                    if (a is "-simple" or "--simple") simple = true;
                    else if (a.StartsWith('-')) throw new ArgumentException($"unknown quota enable flag: {a}");
                    else pos.Add(a);
                }
                if (pos.Count != 1) throw new ArgumentException("usage: quota enable [-simple] <devices>");
                using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.EnableQuota(simple: simple);
                Console.WriteLine("Enabled simple quotas (squota).");
                return 0;
            }
            case "limit":
            {
                if (rest.Length is < 3 or > 4)
                    throw new ArgumentException("usage: quota limit <devices> <subvol_path> <max_ref_bytes> [max_excl_bytes]");
                ulong maxRfer = ParseQuotaBytes(rest[2]);
                ulong? maxExcl = rest.Length == 4 ? ParseQuotaBytes(rest[3]) : null;
                using var devs = DeviceSet.Open(rest[0], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.SetQuotaLimit(rest[1], maxRfer, maxExcl);
                Console.WriteLine($"Set quota limit on {rest[1]}: max_rfer={maxRfer}" + (maxExcl.HasValue ? $" max_excl={maxExcl.Value}" : ""));
                return 0;
            }
            default:
                throw new ArgumentException($"unknown quota subcommand '{sub}' (expected show|enable|limit)");
        }
    }

    private static ulong ParseQuotaBytes(string s)
    {
        string t = s.Trim();
        if (t.Equals("none", StringComparison.OrdinalIgnoreCase))
            return 0;
        ulong mult = 1;
        if (t.EndsWith("KiB", StringComparison.OrdinalIgnoreCase)) { mult = 1024; t = t[..^3]; }
        else if (t.EndsWith("MiB", StringComparison.OrdinalIgnoreCase)) { mult = 1024 * 1024; t = t[..^3]; }
        else if (t.EndsWith("GiB", StringComparison.OrdinalIgnoreCase)) { mult = 1024UL * 1024 * 1024; t = t[..^3]; }
        else if (t.EndsWith('K') || t.EndsWith('k')) { mult = 1024; t = t[..^1]; }
        else if (t.EndsWith('M') || t.EndsWith('m')) { mult = 1024 * 1024; t = t[..^1]; }
        else if (t.EndsWith('G') || t.EndsWith('g')) { mult = 1024UL * 1024 * 1024; t = t[..^1]; }
        return checked(ulong.Parse(t, CultureInfo.InvariantCulture) * mult);
    }

    private static int CmdVerity(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3)
            throw new ArgumentException("usage: verity <enable|measure> <devices> <path>");
        string sub = args[0];
        switch (sub)
        {
            case "enable":
            {
                using var devs = DeviceSet.Open(args[1], readOnly: false, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                string digest = fs.EnableVerity(args[2]);
                Console.WriteLine(digest);
                return 0;
            }
            case "measure":
            {
                using var devs = DeviceSet.Open(args[1], readOnly: true, scanDir: scanDir);
                using var fs = BtrfsFileSystem.Open(devs);
                string digest = fs.MeasureVerity(args[2]);
                Console.WriteLine(digest);
                return 0;
            }
            default:
                throw new ArgumentException($"unknown verity subcommand '{sub}' (expected enable|measure)");
        }
    }

    private static int CmdMount(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        bool ro = false;
        bool degraded = false;
        bool degradedRw = false;
        bool syncMode = false;
        bool discard = false;
        bool vhdxLog = false;
        bool hideDotFiles = false;
        bool caseSensitive = false;
        bool enableStreams = true;
        AdsLayout adsLayout = AdsLayout.Default;
        bool enableAcl = false;
        bool debug = false;
        bool enableLiveUpgrade = true;
        byte compression = BtrfsConstants.CompressNone;
        string profileName = string.Empty;
        string postSbSyncName = string.Empty;
        string volName = string.Empty;
        string uncPrefix = string.Empty;
        string subvol = string.Empty;
        string readyFile = string.Empty;
        string stopFile = string.Empty;
        string metricsFile = string.Empty;
        string eventLogPath = string.Empty;
        string controlPipe = string.Empty;
        string takeoverPipe = string.Empty;
        int metricsIntervalSec = 5;
        int flushIntervalMs = 0;
        int dirtyMb = 0;
        int backpressureMb = 0;
        int nodeCacheNodes = 0;
        int compCacheMb = 0;
        int stagedMaxOps = 0;
        int stagedMaxDirtyNodes = 0;
        int stagedMaxDelayedRefs = 0;
        uint? fileInfoTimeoutMs = null;
        int dirCaseCacheMaxDirs = 0;
        int dirCaseCacheMaxEntries = 0;
        uint? defaultUid = null;
        uint? defaultGid = null;
        string uidMapPath = string.Empty;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-ro" or "--ro") ro = true;
            else if (a is "-degraded" or "--degraded") degraded = true;
            else if (a is "-degraded-rw" or "--degraded-rw") degradedRw = true;
            else if (a is "-sync" or "--sync") syncMode = true;
            else if (a is "-discard" or "--discard") discard = true;
            else if (a is "-vhdx-log" or "--vhdx-log") vhdxLog = true;
            else if (a is "-hide-dot-files" or "--hide-dot-files") hideDotFiles = true;
            else if (a is "-case-sensitive" or "--case-sensitive") caseSensitive = true;
            else if (a is "-streams" or "--streams") enableStreams = true;
            else if (a is "-no-streams" or "--no-streams") enableStreams = false;
            else if (TryFlagVal(args, ref i, "-ads-layout", "--ads-layout", out string al)) adsLayout = AdsLayoutHelpers.ParseLayout(al);
            else if (a is "-acl" or "--acl") enableAcl = true;
            else if (TryFlagVal(args, ref i, "-uid", "--uid", out string uStr))
                defaultUid = uint.Parse(uStr.Trim(), NumberStyles.None, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-gid", "--gid", out string gStr))
                defaultGid = uint.Parse(gStr.Trim(), NumberStyles.None, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-uid-map", "--uid-map", out string ump))
                uidMapPath = ump.Trim();
            else if (a is "-debug" or "--debug") debug = true;
            else if (a is "-no-live-upgrade" or "--no-live-upgrade") enableLiveUpgrade = false;
            else if (TryFlagVal(args, ref i, "-compress", "--compress", out string comp)) compression = BtrfsOptions.ParseCompression(comp);
            else if (TryFlagVal(args, ref i, "-profile", "--profile", out string prof))
                profileName = BtrfsOptions.TuningProfileName(BtrfsOptions.ParseTuningProfile(prof));
            else if (TryFlagVal(args, ref i, "-post-sb-sync", "--post-sb-sync", out string pss))
                postSbSyncName = BtrfsOptions.PostSbSyncModeName(BtrfsOptions.ParsePostSbSyncModeStrict(pss));
            else if (TryFlagVal(args, ref i, "-volname", "--volname", out string v)) volName = v;
            else if (TryFlagVal(args, ref i, "-unc", "--unc", out string u)) uncPrefix = u;
            else if (TryFlagVal(args, ref i, "-subvol", "--subvol", out string sv)) subvol = sv;
            else if (TryFlagVal(args, ref i, "-ready-file", "--ready-file", out string rf)) readyFile = rf;
            else if (TryFlagVal(args, ref i, "-stop-file", "--stop-file", out string sf)) stopFile = sf;
            else if (TryFlagVal(args, ref i, "-metrics-file", "--metrics-file", out string mf)) metricsFile = mf;
            else if (TryFlagVal(args, ref i, "-event-log", "--event-log", out string el)) eventLogPath = el;
            else if (TryFlagVal(args, ref i, "-metrics-interval-sec", "--metrics-interval-sec", out string mis))
                metricsIntervalSec = Math.Max(1, int.Parse(mis, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-flush-interval-ms", "--flush-interval-ms", out string fim))
                flushIntervalMs = Math.Max(100, int.Parse(fim, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-dirty-mb", "--dirty-mb", out string dmb))
                dirtyMb = Math.Max(1, int.Parse(dmb, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-backpressure-mb", "--backpressure-mb", out string bmb))
                backpressureMb = Math.Max(1, int.Parse(bmb, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-node-cache-nodes", "--node-cache-nodes", out string ncn))
                nodeCacheNodes = Math.Max(64, int.Parse(ncn, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-comp-cache-mb", "--comp-cache-mb", out string ccm))
                compCacheMb = Math.Max(1, int.Parse(ccm, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-staged-max-ops", "--staged-max-ops", out string smo))
                stagedMaxOps = Math.Max(64, int.Parse(smo, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-staged-max-dirty-nodes", "--staged-max-dirty-nodes", out string smdn))
                stagedMaxDirtyNodes = Math.Max(16, int.Parse(smdn, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-staged-max-delayed-refs", "--staged-max-delayed-refs", out string smdr))
                stagedMaxDelayedRefs = Math.Max(64, int.Parse(smdr, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-file-info-timeout-ms", "--file-info-timeout-ms", out string fit))
                fileInfoTimeoutMs = WinFspMountOptions.ParseFileInfoTimeoutMs(fit);
            else if (TryFlagVal(args, ref i, "-case-cache-dirs", "--case-cache-dirs", out string ccd))
                dirCaseCacheMaxDirs = Math.Max(1, int.Parse(ccd, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-case-cache-entries", "--case-cache-entries", out string cce))
                dirCaseCacheMaxEntries = Math.Max(1, int.Parse(cce, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-control-pipe", "--control-pipe", out string cp) ||
                     TryFlagVal(args, ref i, "-upgrade-pipe", "--upgrade-pipe", out cp))
                controlPipe = cp;
            else if (TryFlagVal(args, ref i, "-takeover-pipe", "--takeover-pipe", out string tp))
                takeoverPipe = tp;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown mount flag: {a}");
            else
                pos.Add(a);
        }

        if (!string.IsNullOrEmpty(takeoverPipe))
            return RunTakeoverStandby(takeoverPipe);

        if (pos.Count is < 1 or > 2)
            throw new ArgumentException("usage: mount [-ro] [-sync] [-discard] [-vhdx-log] [-part N] [-subvol ID|PATH] [-unc \\server\\share] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-ads-layout default|winbtrfs] [-acl] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-control-pipe NAME] [-no-live-upgrade] [-debug] <devices> [mountpoint]");

        if (ro && degradedRw)
            throw new ArgumentException("mount: -ro and -degraded-rw are mutually exclusive");

        bool effDegraded = degraded || degradedRw;
        bool effRo = ro || (effDegraded && !degradedRw);

        string src = pos[0];
        string mountPoint = pos.Count == 2 ? pos[1] : string.Empty;

        var cfg = new WinFspLiveUpgradeMountConfig
        {
            DeviceSpec = src,
            ScanDir = scanDir,
            Part = part,
            MountPoint = mountPoint,
            VolumeName = volName,
            UncPrefix = uncPrefix,
            Subvol = subvol,
            ReadOnly = effRo,
            Degraded = effDegraded,
            DegradedRw = degradedRw,
            SyncMode = syncMode,
            Discard = discard,
            VhdxLog = vhdxLog,
            HideDotFiles = hideDotFiles,
            CaseSensitive = caseSensitive,
            EnableStreams = enableStreams,
            AdsLayout = AdsLayoutHelpers.Format(adsLayout),
            EnableAcl = enableAcl,
            DefaultUid = defaultUid,
            DefaultGid = defaultGid,
            UidMapPath = uidMapPath,
            DebugLog = debug,
            Compression = compression,
            ControlPipe = controlPipe,
            ReadyFile = readyFile,
            StopFile = stopFile,
            MetricsFile = metricsFile,
            MetricsIntervalSec = metricsIntervalSec,
            FlushIntervalMs = flushIntervalMs,
            DirtyMb = dirtyMb,
            Profile = profileName,
            BackpressureMb = backpressureMb,
            NodeCacheNodes = nodeCacheNodes,
            CompCacheMb = compCacheMb,
            StagedMaxOps = stagedMaxOps,
            StagedMaxDirtyNodes = stagedMaxDirtyNodes,
            StagedMaxDelayedRefs = stagedMaxDelayedRefs,
            FileInfoTimeoutMs = fileInfoTimeoutMs,
            DirCaseCacheMaxDirs = dirCaseCacheMaxDirs,
            DirCaseCacheMaxEntries = dirCaseCacheMaxEntries,
            EventLog = eventLogPath,
            PostSbSync = postSbSyncName,
        };

        return RunMountFromConfig(cfg, enableLiveUpgrade);
    }

    private static int RunMountFromConfig(WinFspLiveUpgradeMountConfig cfg, bool enableLiveUpgrade)
    {
        // Fail-closed validation of -uid/-gid/-uid-map BEFORE opening devices or starting WinFsp.
        var preloadedUidMap = WinFspUidMap.Load(cfg.UidMapPath, cfg.DefaultUid, cfg.DefaultGid);

        var eventLog = BtrfsEventLog.TryCreate(cfg.EventLog);
        var (resolvedFileInfoTimeout, maxDirs, maxEntries) = cfg.ResolveWinFspTuning();

        bool effDegraded = cfg.Degraded || cfg.DegradedRw;
        bool effRo = cfg.ReadOnly || (effDegraded && !cfg.DegradedRw);
        cfg.ReadOnly = effRo;
        cfg.Degraded = effDegraded;

        var vhdxOpts = new VhdxOpenOptions { EnableWriteLog = !effRo && cfg.VhdxLog };
        var devs = DeviceSet.Open(cfg.DeviceSpec, readOnly: effRo, scanDir: cfg.ScanDir, vhdxOptions: vhdxOpts, part: cfg.Part, allowDegraded: effDegraded);
        BtrfsFileSystem? fs = null;
        WinFspHost? host = null;
        try
        {
            fs = BtrfsFileSystem.Open(devs, cfg.BuildBtrfsOptions(eventLog));
            if (fs.ReadOnlyForced)
                Console.Error.WriteLine($"warning: forcing read-only mount ({fs.ReadOnlyReason})");

            host = WinFspHost.Mount(fs, devs, new WinFspMountOptions
            {
                MountPoint = cfg.MountPoint,
                VolumeName = cfg.VolumeName,
                UncPrefix = cfg.UncPrefix,
                Subvol = cfg.Subvol,
                ReadOnly = effRo || fs.IsReadOnly,
                SyncMode = cfg.SyncMode,
                HideDotFiles = cfg.HideDotFiles,
                CaseSensitive = cfg.CaseSensitive,
                EnableStreams = cfg.EnableStreams,
                AdsLayout = cfg.EffectiveAdsLayout,
                EnableAcl = cfg.EnableAcl,
                DefaultUid = cfg.DefaultUid,
                DefaultGid = cfg.DefaultGid,
                UidMapPath = cfg.UidMapPath,
                UidMap = preloadedUidMap,
                DebugLog = cfg.DebugLog,
                FileInfoTimeoutMs = resolvedFileInfoTimeout,
                DirCaseCacheMaxDirs = maxDirs,
                DirCaseCacheMaxEntries = maxEntries,
                EnableLiveUpgrade = enableLiveUpgrade,
            });
        }
        catch
        {
            try { host?.Dispose(); } catch { }
            try { fs?.Dispose(); } catch { }
            try { devs.Dispose(); } catch { }
            throw;
        }

        string effectiveMp = string.IsNullOrEmpty(host.MountPoint) ? cfg.MountPoint : host.MountPoint;
        if (enableLiveUpgrade && !host.LiveUpgradeActive && !string.IsNullOrEmpty(host.LiveUpgradeFallbackReason))
            Console.Error.WriteLine($"warning: live upgrade disabled (fallback to standard WinFsp dispatcher): {host.LiveUpgradeFallbackReason}");

        // Always keep control pipe active so online scrub/balance/discard RPC commands work
        // even when -no-live-upgrade is enabled (HANDOFF still checks LiveUpgradeActive).
        string effectivePipe = string.IsNullOrWhiteSpace(cfg.ControlPipe)
            ? WinFspLiveUpgrade.DefaultControlPipeName(effectiveMp)
            : cfg.ControlPipe.Trim();

        cfg.MountPoint = effectiveMp;
        cfg.ControlPipe = effectivePipe;

        return RunMountedHostLoop(
            host,
            devs,
            fs,
            cfg,
            eventLog,
            requestedRo: cfg.ReadOnly,
            writeReadyFile: true,
            waitPreviousPid: 0,
            takeoverTimings: null);
    }

    private static void WriteConfigSummaryFields(Utf8JsonWriter w, BtrfsFileSystem fs, WinFspHost host)
    {
        w.WriteString("profile", BtrfsOptions.TuningProfileName(fs.Options.Profile));
        w.WriteString("compression", BtrfsOptions.CompressionName(fs.Options.Compression));
        w.WriteString("csum", Checksums.CsumTypeName(fs.Superblock.CsumType));
        w.WriteString("post_sb_sync", BtrfsOptions.PostSbSyncModeName(fs.Options.PostSbSync));
        w.WriteNumber("dirty_mb", Math.Round(fs.Options.DirtyFlushThresholdBytes / (1024.0 * 1024.0), 2));
        w.WriteNumber("backpressure_mb", Math.Round(fs.EffectiveBackpressureBytes / (1024.0 * 1024.0), 2));
        long flushMs = fs.Options.BackgroundFlushInterval == Timeout.InfiniteTimeSpan
            ? -1
            : (long)fs.Options.BackgroundFlushInterval.TotalMilliseconds;
        w.WriteNumber("flush_interval_ms", flushMs);
        w.WriteNumber("node_cache_capacity", fs.Options.NodeCacheCapacity);
        if (host.EffectiveFileInfoTimeoutMs == WinFspAbi.FileInfoTimeoutInfinite)
            w.WriteString("file_info_timeout_ms", "infinite");
        else
            w.WriteNumber("file_info_timeout_ms", host.EffectiveFileInfoTimeoutMs);
        w.WriteBoolean("degraded", fs.Degraded);
        w.WriteBoolean("degraded_rw", fs.DegradedRW);
        w.WriteString("ads_layout", AdsLayoutHelpers.Format(host.EffectiveAdsLayout));
        w.WriteBoolean("live_upgrade_active", host.LiveUpgradeActive);
        if (host.UidMap is { } um)
        {
            w.WriteBoolean("uid_map_enabled", true);
            w.WriteBoolean("uid_map_file_configured", um.FileConfigured);
            w.WriteNumber("uid_map_users", um.UserCount);
            w.WriteNumber("uid_map_groups", um.GroupCount);
            w.WriteNumber("default_uid", um.DefaultUid);
            w.WriteNumber("default_gid", um.DefaultGid);
        }
        else
        {
            w.WriteBoolean("uid_map_enabled", false);
            w.WriteBoolean("uid_map_file_configured", false);
            w.WriteNumber("uid_map_users", 0);
            w.WriteNumber("uid_map_groups", 0);
        }
    }

    private static int RunTakeoverStandby(string takeoverPipe)
    {
        // Pre-warm WinFsp DLL, ABI check, default SD, and interface table BEFORE waiting on pipe
        // so none of this runs inside the live handoff freeze window.
        WinFspHost.PrewarmLiveUpgrade();

        WinFspLiveUpgradeHandoffPayload? payload = null;
        WinFspLiveUpgradeHandoffRequest? standbyOverrides = null;
        DeviceSet? devs = null;
        BtrfsFileSystem? fs = null;
        WinFspHost? host = null;
        BtrfsEventLog? eventLog = null;
        WinFspStandbyTakeoverTimings? standbyTimings = null;

        while (host is null)
        {
            using var pipe = WinFspLiveUpgrade.CreateControlPipeServer(takeoverPipe);
            pipe.WaitForConnection();

            while (true)
            {
                long recvT0 = Stopwatch.GetTimestamp();
                byte[]? rawFrame = WinFspLiveUpgrade.ReadFrameBytes(pipe);
                double recvMs = BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - recvT0);
                if (rawFrame is null)
                    break;

                int tab = Array.IndexOf(rawFrame, (byte)'\t', 0, Math.Min(rawFrame.Length, 32));
                string cmd = System.Text.Encoding.ASCII.GetString(rawFrame, 0, tab >= 0 ? tab : rawFrame.Length);

                if (cmd == "PING")
                {
                    WinFspLiveUpgrade.WriteFrame(pipe, $"OK\t{Environment.ProcessId}");
                }
                else if (cmd == "OVERRIDES")
                {
                    try
                    {
                        string ovJson = tab >= 0
                            ? System.Text.Encoding.UTF8.GetString(rawFrame, tab + 1, rawFrame.Length - tab - 1)
                            : string.Empty;
                        var parsed = WinFspLiveUpgrade.DeserializeHandoffRequest(ovJson);
                        PostSbSyncMode resolvedMode = parsed.OverridePostSbSync is not null
                            ? BtrfsOptions.ParsePostSbSyncModeStrict(parsed.OverridePostSbSync)
                            : PostSbSyncMode.Always;
                        standbyOverrides = parsed;
                        WinFspLiveUpgrade.WriteFrame(pipe, $"OK\tpost_sb_sync={BtrfsOptions.PostSbSyncModeName(resolvedMode)}");
                    }
                    catch (Exception ovEx)
                    {
                        WinFspLiveUpgrade.WriteFrame(pipe, "ERR\t" + ovEx.Message);
                    }
                }
                else if (cmd == "QUIT")
                {
                    WinFspLiveUpgrade.WriteFrame(pipe, "OK");
                    return 0;
                }
                else if (cmd == "TAKEOVER")
                {
                    try
                    {
                        long payloadBytes = rawFrame.Length;
                        long decT0 = Stopwatch.GetTimestamp();
                        ReadOnlySpan<byte> payloadUtf8 = tab >= 0
                            ? rawFrame.AsSpan(tab + 1)
                            : ReadOnlySpan<byte>.Empty;
                        payload = WinFspLiveUpgrade.DeserializePayloadUtf8(payloadUtf8);
                        double decodeMs = BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - decT0);
                        // Release raw frame buffer promptly before opening Btrfs engine & importing handles.
                        rawFrame = null;
                        if (payload.SimulateTakeoverFailure)
                            throw new InvalidOperationException("Simulated takeover validation failure (-simulate-fail)");

                        var cfg = standbyOverrides is not null
                            ? payload.Config.ApplyOverrides(standbyOverrides, payload.MountPoint)
                            : payload.Config;
                        payload.Config = cfg;
                        if (standbyOverrides is not null && !string.IsNullOrEmpty(standbyOverrides.OverrideVolumeName))
                            payload.VolumeLabel = standbyOverrides.OverrideVolumeName;
                        eventLog = BtrfsEventLog.TryCreate(cfg.EventLog);
                        bool standbyOpenRo = cfg.ReadOnly || (cfg.Degraded && !cfg.DegradedRw);
                        var vhdxOpts = new VhdxOpenOptions { EnableWriteLog = !standbyOpenRo && cfg.VhdxLog };

                        long vhdxT0 = Stopwatch.GetTimestamp();
                        devs = DeviceSet.Open(cfg.DeviceSpec, readOnly: standbyOpenRo, scanDir: cfg.ScanDir, vhdxOptions: vhdxOpts, part: cfg.Part, allowDegraded: cfg.Degraded || cfg.DegradedRw);
                        double vhdxOpenMs = BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - vhdxT0);

                        long fsT0 = Stopwatch.GetTimestamp();
                        fs = BtrfsFileSystem.Open(devs, cfg.BuildBtrfsOptions(eventLog));
                        double fsOpenMs = BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - fsT0);

                        host = WinFspHost.AttachForLiveTakeover(fs, devs, payload, out double importHandlesMs, out double startThreadsMs);

                        standbyTimings = new WinFspStandbyTakeoverTimings
                        {
                            StandbyRecvMs = recvMs,
                            StandbyDecodeMs = decodeMs,
                            StandbyVhdxOpenMs = vhdxOpenMs,
                            StandbyFsOpenMs = fsOpenMs,
                            StandbyImportHandlesMs = importHandlesMs,
                            StandbyStartThreadsMs = startThreadsMs,
                            PayloadBytes = payloadBytes,
                            HandlesTransferred = payload.Handles.Count,
                        };

                        string okReply = payload.RequestDetailedTiming
                            ? $"OK\t{Environment.ProcessId}\t{WinFspLiveUpgrade.SerializeStandbyTimings(standbyTimings)}"
                            : $"OK\t{Environment.ProcessId}";
                        WinFspLiveUpgrade.WriteFrame(pipe, okReply);
                        break;
                    }
                    catch (Exception ex)
                    {
                        try { host?.Dispose(); } catch { }
                        try { fs?.Dispose(); } catch { }
                        try { devs?.Dispose(); } catch { }
                        host = null;
                        fs = null;
                        devs = null;
                        if (payload is not null)
                            WinFspLiveUpgrade.CloseDuplicatedTakeoverHandles(payload.VolumeHandle, payload.MountHandle);
                        WinFspLiveUpgrade.WriteFrame(pipe, $"ERR\t{ex.Message.Replace('\r', ' ').Replace('\n', ' ')}");
                        return 1;
                    }
                }
                else
                {
                    WinFspLiveUpgrade.WriteFrame(pipe, "ERR\tunknown takeover command");
                }
            }
        }

        var finalCfg = payload!.Config;
        int prevPid = payload.OldPid;
        payload = null;
        return RunMountedHostLoop(
            host!,
            devs!,
            fs!,
            finalCfg,
            eventLog,
            requestedRo: finalCfg.ReadOnly,
            writeReadyFile: false,
            waitPreviousPid: prevPid,
            takeoverTimings: standbyTimings);
    }

    private static int RunMountedHostLoop(
        WinFspHost host,
        DeviceSet initialDevs,
        BtrfsFileSystem initialFs,
        WinFspLiveUpgradeMountConfig cfg,
        BtrfsEventLog? eventLog,
        bool requestedRo,
        bool writeReadyFile,
        int waitPreviousPid,
        WinFspStandbyTakeoverTimings? takeoverTimings)
    {
        DeviceSet? activeDevs = initialDevs;
        BtrfsFileSystem? activeFs = initialFs;
        var engineLock = new Lock();

        string effectiveMp = string.IsNullOrEmpty(host.MountPoint) ? cfg.MountPoint : host.MountPoint;
        bool effectiveRo = host.EffectiveReadOnly;
        string effectiveRoReason = host.EffectiveReadOnlyReason;
        if (writeReadyFile && !string.IsNullOrEmpty(cfg.ReadyFile))
        {
            string tmpReady = cfg.ReadyFile + ".tmp";
            string readyPayload = MountManager.FormatReadyFilePayload(effectiveMp, effectiveRo, requestedRo, effectiveRoReason);
            File.WriteAllText(tmpReady, readyPayload + "\n");
            File.Move(tmpReady, cfg.ReadyFile, overwrite: true);
        }

        if (takeoverTimings is not null)
        {
            eventLog?.WriteEvent("takeover_completed", w =>
            {
                w.WriteString("mount_point", effectiveMp);
                w.WriteString("device_spec", cfg.DeviceSpec);
                w.WriteNumber("old_pid", waitPreviousPid);
                w.WriteNumber("handles_transferred", takeoverTimings.HandlesTransferred);
                w.WriteNumber("payload_bytes", takeoverTimings.PayloadBytes);
                w.WriteNumber("standby_recv_ms", Math.Round(takeoverTimings.StandbyRecvMs, 3));
                w.WriteNumber("standby_decode_ms", Math.Round(takeoverTimings.StandbyDecodeMs, 3));
                w.WriteNumber("standby_vhdx_open_ms", Math.Round(takeoverTimings.StandbyVhdxOpenMs, 3));
                w.WriteNumber("standby_fs_open_ms", Math.Round(takeoverTimings.StandbyFsOpenMs, 3));
                w.WriteNumber("standby_import_handles_ms", Math.Round(takeoverTimings.StandbyImportHandlesMs, 3));
                w.WriteNumber("standby_start_threads_ms", Math.Round(takeoverTimings.StandbyStartThreadsMs, 3));
                WriteConfigSummaryFields(w, initialFs, host);
            });
        }
        else
        {
            eventLog?.WriteEvent("mount_started", w =>
            {
                w.WriteString("mount_point", effectiveMp);
                w.WriteString("device_spec", cfg.DeviceSpec);
                w.WriteBoolean("read_only", effectiveRo);
                w.WriteNumber("vhdx_open_us", BtrfsMetrics.ToMicroseconds(Volatile.Read(ref initialFs.Metrics.VhdxOpenTicks)));
                w.WriteNumber("chunk_tree_load_us", BtrfsMetrics.ToMicroseconds(Volatile.Read(ref initialFs.Metrics.ChunkTreeLoadTicks)));
                w.WriteNumber("root_tree_load_us", BtrfsMetrics.ToMicroseconds(Volatile.Read(ref initialFs.Metrics.RootTreeLoadTicks)));
                WriteConfigSummaryFields(w, initialFs, host);
            });
        }

        string modeLabel = effectiveRo
            ? (!string.IsNullOrEmpty(effectiveRoReason) ? $"read-only (forced: {effectiveRoReason})" : "read-only")
            : (cfg.SyncMode ? "read-write, sync" : "read-write, writeback");
        string pipeSuffix = !string.IsNullOrEmpty(cfg.ControlPipe) ? $" [upgrade-pipe={cfg.ControlPipe}]" : string.Empty;
        Console.WriteLine($"Mounted {cfg.DeviceSpec} at {effectiveMp} ({modeLabel}, pid={Environment.ProcessId}){pipeSuffix}. Press Ctrl+C to unmount.");
        Console.Out.Flush();

        using var exitSignal = new ManualResetEventSlim(false);
        ConsoleCancelEventHandler cancelHandler = (_, e) =>
        {
            e.Cancel = true;
            Console.WriteLine("Unmounting...");
            exitSignal.Set();
        };
        Console.CancelKeyPress += cancelHandler;

        using var cts = new CancellationTokenSource();
        var waitTask = Task.Run(() =>
        {
            host.Wait();
            exitSignal.Set();
        });

        Task? stopPollTask = null;
        if (!string.IsNullOrEmpty(cfg.StopFile))
        {
            stopPollTask = Task.Run(() =>
            {
                while (!cts.IsCancellationRequested)
                {
                    if (File.Exists(cfg.StopFile))
                    {
                        Console.WriteLine("Stop signal received, unmounting...");
                        exitSignal.Set();
                        return;
                    }
                    Thread.Sleep(25);
                }
            });
        }

        Timer? metricsTimer = null;
        int metricsWriting = 0;
        int metricsPaused = 0;
        void WriteMetricsSafe()
        {
            if (string.IsNullOrEmpty(cfg.MetricsFile) || Volatile.Read(ref metricsPaused) != 0)
                return;
            if (Interlocked.CompareExchange(ref metricsWriting, 1, 0) != 0)
                return;
            try
            {
                DeviceSet? dSnap;
                BtrfsFileSystem? fSnap;
                lock (engineLock)
                {
                    if (Volatile.Read(ref metricsPaused) != 0 || activeFs is null || activeDevs is null)
                        return;
                    fSnap = activeFs;
                    dSnap = activeDevs;
                }
                BtrfsMetrics.WriteSnapshotToFileAtomic(cfg.MetricsFile, fSnap, dSnap, host.Metrics, host.BuildMetricsConfigSnapshot());
            }
            catch { }
            finally { Volatile.Write(ref metricsWriting, 0); }
        }

        if (!string.IsNullOrEmpty(cfg.MetricsFile))
        {
            WriteMetricsSafe();
            TimeSpan interval = TimeSpan.FromSeconds(Math.Max(1, cfg.MetricsIntervalSec));
            metricsTimer = new Timer(_ => WriteMetricsSafe(), null, interval, interval);
        }

        Task? controlPipeTask = null;
        if (!string.IsNullOrEmpty(cfg.ControlPipe))
        {
            controlPipeTask = Task.Run(() =>
            {
                // If we just took over from a previous process, wait briefly for it to exit and release its pipe name.
                if (waitPreviousPid > 0)
                {
                    try
                    {
                        using var prev = Process.GetProcessById(waitPreviousPid);
                        prev.WaitForExit(5000);
                    }
                    catch { }
                }

                while (!cts.IsCancellationRequested && !host.WasHandedOff)
                {
                    NamedPipeServerStream? srv = null;
                    try
                    {
                        srv = WinFspLiveUpgrade.CreateControlPipeServer(cfg.ControlPipe);
                        var waitConn = srv.WaitForConnectionAsync(cts.Token);
                        waitConn.GetAwaiter().GetResult();

                        string? msg = WinFspLiveUpgrade.ReadFrame(srv);
                        if (msg is null)
                            continue;

                        int tab = msg.IndexOf('\t');
                        string cmd = tab >= 0 ? msg[..tab] : msg;
                        string arg = tab >= 0 ? msg[(tab + 1)..] : string.Empty;

                        if (cmd == "STATUS")
                        {
                            PostSbSyncMode curPostSbSync;
                            lock (engineLock)
                                curPostSbSync = activeFs?.Options.PostSbSync ?? cfg.EffectivePostSbSync;
                            var st = new WinFspLiveUpgradeStatusResponse
                            {
                                Pid = Environment.ProcessId,
                                MountPoint = effectiveMp,
                                ControlPipe = cfg.ControlPipe,
                                LiveUpgradeActive = host.LiveUpgradeActive,
                                FallbackReason = host.LiveUpgradeFallbackReason,
                                OpenHandles = host.OpenHandleCount,
                                WinFspServiceVersion = host.WinFspServiceVersion,
                                DeviceSpec = cfg.DeviceSpec,
                                PostSbSync = BtrfsOptions.PostSbSyncModeName(curPostSbSync),
                                AdsLayout = AdsLayoutHelpers.Format(host.EffectiveAdsLayout),
                                LastTakeover = takeoverTimings,
                            };
                            WinFspLiveUpgrade.WriteFrame(srv, "OK\t" + WinFspLiveUpgrade.SerializeStatus(st));
                        }
                        else if (cmd is "MAINT_START" or "MAINT_STATUS" or "MAINT_CANCEL")
                        {
                            BtrfsFileSystem? curFs;
                            lock (engineLock)
                                curFs = activeFs;
                            if (WinFspMaintenancePipe.TryHandleControlCommand(curFs, cmd, arg, out string mReply))
                                WinFspLiveUpgrade.WriteFrame(srv, mReply);
                        }
                        else if (cmd is "CASE_GET" or "CASE_SET")
                        {
                            if (WinFspCaseSensitivePipe.TryHandleControlCommand(host, cmd, arg, out string cReply))
                                WinFspLiveUpgrade.WriteFrame(srv, cReply);
                        }
                        else if (cmd == "HANDOFF")
                        {
                            var req = WinFspLiveUpgrade.DeserializeHandoffRequest(arg);
                            var resp = ExecuteLiveHandoff(req);
                            WinFspLiveUpgrade.WriteFrame(srv, WinFspLiveUpgrade.SerializeHandoffResponse(resp));
                            if (resp.Succeeded)
                            {
                                exitSignal.Set();
                                return;
                            }
                        }
                        else
                        {
                            WinFspLiveUpgrade.WriteFrame(srv, "ERR\tunknown control command");
                        }
                    }
                    catch (OperationCanceledException)
                    {
                        break;
                    }
                    catch
                    {
                        if (!cts.IsCancellationRequested)
                            Thread.Sleep(50);
                    }
                    finally
                    {
                        try { srv?.Dispose(); } catch { }
                    }
                }
            });
        }

        WinFspLiveUpgradeHandoffResponse ExecuteLiveHandoff(WinFspLiveUpgradeHandoffRequest req)
        {
            var swTotal = Stopwatch.StartNew();
            if (!host.LiveUpgradeActive)
            {
                return new WinFspLiveUpgradeHandoffResponse
                {
                    Succeeded = false,
                    OldPid = Environment.ProcessId,
                    Error = $"live upgrade not active ({host.LiveUpgradeFallbackReason})",
                };
            }
            lock (engineLock)
            {
                if (activeFs?.Maintenance.IsRunning == true)
                {
                    return new WinFspLiveUpgradeHandoffResponse
                    {
                        Succeeded = false,
                        OldPid = Environment.ProcessId,
                        Error = "live upgrade rejected: online maintenance task is currently running on this volume",
                    };
                }
            }

            long dupVol = 0, dupMount = 0;
            try
            {
                (dupVol, dupMount) = host.DuplicateKernelHandlesToProcess(req.TargetPid);
            }
            catch (Exception ex)
            {
                return new WinFspLiveUpgradeHandoffResponse
                {
                    Succeeded = false,
                    OldPid = Environment.ProcessId,
                    Error = ex.Message,
                };
            }

            // Pause periodic metrics snapshots while flushing & releasing VHDX.
            Volatile.Write(ref metricsPaused, 1);
            while (Volatile.Read(ref metricsWriting) != 0)
                Thread.Sleep(1);

            var swDrain = Stopwatch.StartNew();
            host.DrainForLiveHandoff();
            swDrain.Stop();

            // Re-check maintenance AFTER dispatcher drain (eliminates TOCTOU window where an IOCTL
            // started a maintenance worker just before DrainForLiveHandoff completed).
            bool maintStartedDuringDrain;
            BtrfsFileSystem? fsForResume;
            lock (engineLock)
            {
                maintStartedDuringDrain = activeFs?.Maintenance.IsRunning == true;
                fsForResume = activeFs;
            }
            if (maintStartedDuringDrain)
            {
                try
                {
                    using var qPipe = WinFspLiveUpgrade.ConnectControlPipeClient(req.TakeoverPipe, 3000);
                    WinFspLiveUpgrade.WriteFrame(qPipe, "QUIT");
                    _ = WinFspLiveUpgrade.ReadFrame(qPipe);
                }
                catch { }
                bool rolledBack = false;
                if (fsForResume is not null)
                {
                    try { host.ResumeAfterHandoffRollback(fsForResume); rolledBack = true; } catch { }
                }
                if (rolledBack) Volatile.Write(ref metricsPaused, 0);
                swTotal.Stop();
                return new WinFspLiveUpgradeHandoffResponse
                {
                    Succeeded = false,
                    RolledBack = rolledBack,
                    OldPid = Environment.ProcessId,
                    DrainMs = swDrain.Elapsed.TotalMilliseconds,
                    TotalMs = swTotal.Elapsed.TotalMilliseconds,
                    Error = "live upgrade rejected: online maintenance task started during handoff drain",
                };
            }

            var swFlush = Stopwatch.StartNew();
            Exception? flushEx = null;
            lock (engineLock)
            {
                try
                {
                    if (!effectiveRo && activeFs is not null)
                        activeFs.Flush();
                }
                catch (Exception ex)
                {
                    flushEx = ex;
                }

                if (flushEx is null)
                {
                    activeFs?.Dispose();
                    activeFs = null;
                    activeDevs?.Dispose();
                    activeDevs = null;
                }
            }
            swFlush.Stop();

            if (flushEx is not null)
            {
                // Flush durability barrier failed before closing engine: immediately resume dispatcher on the still-live
                // engine, unpause metrics, tell standby to exit, and return structured rollback failure instead of leaving
                // the mounted drive hung!
                try
                {
                    if (activeFs is not null)
                        host.ResumeAfterHandoffRollback(activeFs);
                }
                catch { }
                Volatile.Write(ref metricsPaused, 0);
                try
                {
                    using var qPipe = WinFspLiveUpgrade.ConnectControlPipeClient(req.TakeoverPipe, 3000);
                    WinFspLiveUpgrade.WriteFrame(qPipe, "QUIT");
                    _ = WinFspLiveUpgrade.ReadFrame(qPipe);
                }
                catch { }
                swTotal.Stop();
                return new WinFspLiveUpgradeHandoffResponse
                {
                    Succeeded = false,
                    RolledBack = true,
                    OldPid = Environment.ProcessId,
                    DrainMs = swDrain.Elapsed.TotalMilliseconds,
                    FlushCloseMs = swFlush.Elapsed.TotalMilliseconds,
                    TotalMs = swTotal.Elapsed.TotalMilliseconds,
                    Error = $"handoff flush failed (active mount resumed): {flushEx.Message}",
                };
            }

            var swTakeover = Stopwatch.StartNew();
            var swExport = Stopwatch.StartNew();
            var (handles, nextHandleId) = host.ExportOpenHandles();
            swExport.Stop();

            var nextCfg = cfg.ApplyOverrides(req, effectiveMp);
            var payload = new WinFspLiveUpgradeHandoffPayload
            {
                ProtocolVersion = WinFspLiveUpgrade.CurrentProtocolVersion,
                OldPid = Environment.ProcessId,
                VolumeHandle = dupVol,
                MountHandle = dupMount,
                VolumeName = host.KernelVolumeName,
                MountPoint = effectiveMp,
                VolumeLabel = !string.IsNullOrEmpty(req.OverrideVolumeName) ? req.OverrideVolumeName : host.CurrentVolumeLabel,
                NextHandleId = nextHandleId,
                Handles = handles,
                Config = nextCfg,
                SimulateTakeoverFailure = req.SimulateFailure,
                RequestDetailedTiming = true,
            };

            var swSerialize = Stopwatch.StartNew();
            byte[] payloadUtf8 = WinFspLiveUpgrade.SerializePayloadUtf8(payload);
            swSerialize.Stop();
            long payloadBytes = payloadUtf8.Length + 9; // "TAKEOVER\t" prefix

            double pipeSendMs = 0;
            string? takeoverReply = null;
            string? takeoverError = null;
            try
            {
                using var sPipe = WinFspLiveUpgrade.ConnectControlPipeClient(req.TakeoverPipe, 15000);
                var swPipeSend = Stopwatch.StartNew();
                WinFspLiveUpgrade.WriteTakeoverRawFrame(sPipe, payloadUtf8);
                swPipeSend.Stop();
                pipeSendMs = swPipeSend.Elapsed.TotalMilliseconds;
                takeoverReply = WinFspLiveUpgrade.ReadFrame(sPipe);
            }
            catch (Exception ex)
            {
                takeoverError = ex.Message;
            }
            swTakeover.Stop();

            if (takeoverReply is not null && takeoverReply.StartsWith("OK\t", StringComparison.Ordinal))
            {
                string rest = takeoverReply[3..];
                int secondTab = rest.IndexOf('\t');
                string pidPart = secondTab >= 0 ? rest[..secondTab] : rest;
                int newPid = int.TryParse(pidPart, NumberStyles.Integer, CultureInfo.InvariantCulture, out int p) ? p : (int)req.TargetPid;

                WinFspStandbyTakeoverTimings? stTimings = null;
                if (secondTab >= 0 && secondTab + 1 < rest.Length)
                {
                    try { stTimings = WinFspLiveUpgrade.DeserializeStandbyTimings(rest[(secondTab + 1)..]); }
                    catch { }
                }

                var swDetach = Stopwatch.StartNew();
                host.CompleteHandoffAndDetach();
                swDetach.Stop();
                swTotal.Stop();

                var okResp = new WinFspLiveUpgradeHandoffResponse
                {
                    Succeeded = true,
                    RolledBack = false,
                    OldPid = Environment.ProcessId,
                    NewPid = newPid,
                    HandlesTransferred = handles.Count,
                    PayloadBytes = stTimings?.PayloadBytes > 0 ? stTimings.PayloadBytes : payloadBytes,
                    HasDetailedTimings = true,
                    DrainMs = swDrain.Elapsed.TotalMilliseconds,
                    FlushCloseMs = swFlush.Elapsed.TotalMilliseconds,
                    ExportHandlesMs = swExport.Elapsed.TotalMilliseconds,
                    SerializeMs = swSerialize.Elapsed.TotalMilliseconds,
                    PipeSendMs = pipeSendMs,
                    StandbyRecvMs = stTimings?.StandbyRecvMs ?? 0,
                    StandbyDecodeMs = stTimings?.StandbyDecodeMs ?? 0,
                    StandbyVhdxOpenMs = stTimings?.StandbyVhdxOpenMs ?? 0,
                    StandbyFsOpenMs = stTimings?.StandbyFsOpenMs ?? 0,
                    StandbyImportHandlesMs = stTimings?.StandbyImportHandlesMs ?? 0,
                    StandbyStartThreadsMs = stTimings?.StandbyStartThreadsMs ?? 0,
                    TakeoverMs = swTakeover.Elapsed.TotalMilliseconds,
                    DetachMs = swDetach.Elapsed.TotalMilliseconds,
                    TotalMs = swTotal.Elapsed.TotalMilliseconds,
                };

                eventLog?.WriteEvent("live_upgrade_handoff", w =>
                {
                    w.WriteString("mount_point", effectiveMp);
                    w.WriteNumber("old_pid", okResp.OldPid);
                    w.WriteNumber("new_pid", okResp.NewPid);
                    w.WriteNumber("handles_transferred", okResp.HandlesTransferred);
                    w.WriteNumber("payload_bytes", okResp.PayloadBytes);
                    w.WriteNumber("drain_ms", Math.Round(okResp.DrainMs, 3));
                    w.WriteNumber("flush_close_ms", Math.Round(okResp.FlushCloseMs, 3));
                    w.WriteNumber("export_handles_ms", Math.Round(okResp.ExportHandlesMs, 3));
                    w.WriteNumber("serialize_ms", Math.Round(okResp.SerializeMs, 3));
                    w.WriteNumber("pipe_send_ms", Math.Round(okResp.PipeSendMs, 3));
                    w.WriteNumber("standby_recv_ms", Math.Round(okResp.StandbyRecvMs, 3));
                    w.WriteNumber("standby_decode_ms", Math.Round(okResp.StandbyDecodeMs, 3));
                    w.WriteNumber("standby_vhdx_open_ms", Math.Round(okResp.StandbyVhdxOpenMs, 3));
                    w.WriteNumber("standby_fs_open_ms", Math.Round(okResp.StandbyFsOpenMs, 3));
                    w.WriteNumber("standby_import_handles_ms", Math.Round(okResp.StandbyImportHandlesMs, 3));
                    w.WriteNumber("standby_start_threads_ms", Math.Round(okResp.StandbyStartThreadsMs, 3));
                    w.WriteNumber("takeover_ms", Math.Round(okResp.TakeoverMs, 3));
                    w.WriteNumber("detach_ms", Math.Round(okResp.DetachMs, 3));
                    w.WriteNumber("total_ms", Math.Round(okResp.TotalMs, 3));
                });

                return okResp;
            }

            // Rollback! Reopen VHDX and resume our own OVERLAPPED dispatcher on the still-live VolumeHandle.
            string reason = takeoverError ?? (takeoverReply ?? "standby process closed without reply");
            try
            {
                bool rollbackRo = cfg.ReadOnly || (cfg.Degraded && !cfg.DegradedRw);
                var vhdxOpts = new VhdxOpenOptions { EnableWriteLog = !rollbackRo && cfg.VhdxLog };
                var reopenedDevs = DeviceSet.Open(cfg.DeviceSpec, readOnly: rollbackRo, scanDir: cfg.ScanDir, vhdxOptions: vhdxOpts, part: cfg.Part, allowDegraded: cfg.Degraded || cfg.DegradedRw);
                var reopenedFs = BtrfsFileSystem.Open(reopenedDevs, cfg.BuildBtrfsOptions(eventLog));
                lock (engineLock)
                {
                    activeDevs = reopenedDevs;
                    activeFs = reopenedFs;
                }
                host.ResumeAfterHandoffRollback(reopenedFs);
                Volatile.Write(ref metricsPaused, 0);
            }
            catch (Exception rbEx)
            {
                reason += $" | rollback reopen failed: {rbEx.Message}";
            }

            swTotal.Stop();
            var rbResp = new WinFspLiveUpgradeHandoffResponse
            {
                Succeeded = false,
                RolledBack = true,
                OldPid = Environment.ProcessId,
                NewPid = (int)req.TargetPid,
                HandlesTransferred = handles.Count,
                PayloadBytes = payloadBytes,
                HasDetailedTimings = true,
                DrainMs = swDrain.Elapsed.TotalMilliseconds,
                FlushCloseMs = swFlush.Elapsed.TotalMilliseconds,
                ExportHandlesMs = swExport.Elapsed.TotalMilliseconds,
                SerializeMs = swSerialize.Elapsed.TotalMilliseconds,
                PipeSendMs = pipeSendMs,
                TakeoverMs = swTakeover.Elapsed.TotalMilliseconds,
                TotalMs = swTotal.Elapsed.TotalMilliseconds,
                Error = reason,
            };

            eventLog?.WriteEvent("live_upgrade_rollback", w =>
            {
                w.WriteString("mount_point", effectiveMp);
                w.WriteNumber("old_pid", rbResp.OldPid);
                w.WriteNumber("target_pid", rbResp.NewPid);
                w.WriteNumber("handles_transferred", rbResp.HandlesTransferred);
                w.WriteNumber("payload_bytes", rbResp.PayloadBytes);
                w.WriteNumber("drain_ms", Math.Round(rbResp.DrainMs, 3));
                w.WriteNumber("flush_close_ms", Math.Round(rbResp.FlushCloseMs, 3));
                w.WriteNumber("export_handles_ms", Math.Round(rbResp.ExportHandlesMs, 3));
                w.WriteNumber("serialize_ms", Math.Round(rbResp.SerializeMs, 3));
                w.WriteNumber("pipe_send_ms", Math.Round(rbResp.PipeSendMs, 3));
                w.WriteNumber("takeover_ms", Math.Round(rbResp.TakeoverMs, 3));
                w.WriteNumber("total_ms", Math.Round(rbResp.TotalMs, 3));
                w.WriteString("error", rbResp.Error);
            });

            return rbResp;
        }

        Exception? unmountError = null;
        try
        {
            exitSignal.Wait();
            if (!host.WasHandedOff)
                unmountError = host.StopAndFlush();
        }
        finally
        {
            cts.Cancel();
            Console.CancelKeyPress -= cancelHandler;
            if (metricsTimer is not null)
            {
                try { metricsTimer.Dispose(); } catch { }
                if (!host.WasHandedOff)
                    WriteMetricsSafe();
            }
            try { waitTask.Wait(TimeSpan.FromSeconds(5)); } catch { }
            try { stopPollTask?.Wait(TimeSpan.FromSeconds(2)); } catch { }
            try { controlPipeTask?.Wait(TimeSpan.FromSeconds(2)); } catch { }

            if (!host.WasHandedOff && eventLog is not null)
            {
                BtrfsFileSystem? finalFs;
                lock (engineLock)
                    finalFs = activeFs;
                if (finalFs is not null)
                {
                    double uptimeSec = (Stopwatch.GetTimestamp() - finalFs.Metrics.StartTimestamp) / (double)Stopwatch.Frequency;
                    eventLog.WriteEvent("unmount_completed", w =>
                    {
                        w.WriteString("mount_point", effectiveMp);
                        w.WriteNumber("uptime_sec", Math.Round(uptimeSec, 3));
                        w.WriteNumber("commits_total", Volatile.Read(ref finalFs.Metrics.CommitsTotal));
                        w.WriteNumber("batch_bytes_total", Volatile.Read(ref finalFs.Metrics.BatchBytesTotal));
                        w.WriteNumber("open_handles_peak", Volatile.Read(ref host.Metrics.OpenHandlesPeak));
                        if (unmountError is not null)
                            w.WriteString("error", unmountError.Message);
                    });
                }
            }

            host.Dispose();
            if (!host.WasHandedOff)
            {
                lock (engineLock)
                {
                    try { activeFs?.Dispose(); } catch { }
                    try { activeDevs?.Dispose(); } catch { }
                    activeFs = null;
                    activeDevs = null;
                }
            }
        }

        if (unmountError is not null)
        {
            Console.Error.WriteLine($"error: unclean unmount / flush failed: {unmountError.Message}");
            return 1;
        }
        return 0;
    }

    private static int CmdUpgrade(string[] args)
    {
        string pipeName = string.Empty;
        string mountPoint = string.Empty;
        string exePath = string.Empty;
        string? overrideVolName = null;
        byte? overrideCompression = null;
        string? overrideProfile = null;
        string? overridePostSbSync = null;
        string? overrideMetricsFile = null;
        int? overrideMetricsInterval = null;
        string? overrideEventLog = null;
        int? overrideFlushIntervalMs = null;
        int? overrideDirtyMb = null;
        int? overrideBackpressureMb = null;
        int? overrideNodeCacheNodes = null;
        int? overrideCompCacheMb = null;
        int? overrideStagedMaxOps = null;
        int? overrideStagedMaxDirtyNodes = null;
        int? overrideStagedMaxDelayedRefs = null;
        uint? overrideFileInfoTimeoutMs = null;
        int? overrideDirCaseCacheMaxDirs = null;
        int? overrideDirCaseCacheMaxEntries = null;
        uint? overrideDefaultUid = null;
        uint? overrideDefaultGid = null;
        string? overrideUidMapPath = null;
        bool statusOnly = false;
        bool simulateFail = false;
        int timeoutSec = 15;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-status" or "--status") statusOnly = true;
            else if (a is "-simulate-fail" or "--simulate-fail") simulateFail = true;
            else if (TryFlagVal(args, ref i, "-pipe", "--pipe", out string p) ||
                     TryFlagVal(args, ref i, "-control-pipe", "--control-pipe", out p))
                pipeName = p;
            else if (TryFlagVal(args, ref i, "-mount", "--mount", out string mp))
                mountPoint = mp;
            else if (TryFlagVal(args, ref i, "-exe", "--exe", out string ex))
                exePath = ex;
            else if (TryFlagVal(args, ref i, "-volname", "--volname", out string vn))
                overrideVolName = vn;
            else if (TryFlagVal(args, ref i, "-compress", "--compress", out string comp))
                overrideCompression = BtrfsOptions.ParseCompression(comp);
            else if (TryFlagVal(args, ref i, "-profile", "--profile", out string prof))
                overrideProfile = BtrfsOptions.TuningProfileName(BtrfsOptions.ParseTuningProfile(prof));
            else if (TryFlagVal(args, ref i, "-post-sb-sync", "--post-sb-sync", out string pss))
                overridePostSbSync = BtrfsOptions.PostSbSyncModeName(BtrfsOptions.ParsePostSbSyncModeStrict(pss));
            else if (TryFlagVal(args, ref i, "-metrics-file", "--metrics-file", out string mf))
                overrideMetricsFile = mf;
            else if (TryFlagVal(args, ref i, "-event-log", "--event-log", out string el))
                overrideEventLog = el;
            else if (TryFlagVal(args, ref i, "-metrics-interval-sec", "--metrics-interval-sec", out string mis))
                overrideMetricsInterval = Math.Max(1, int.Parse(mis, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-flush-interval-ms", "--flush-interval-ms", out string fim))
                overrideFlushIntervalMs = Math.Max(100, int.Parse(fim, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-dirty-mb", "--dirty-mb", out string dmb))
                overrideDirtyMb = Math.Max(1, int.Parse(dmb, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-backpressure-mb", "--backpressure-mb", out string bmb))
                overrideBackpressureMb = Math.Max(1, int.Parse(bmb, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-node-cache-nodes", "--node-cache-nodes", out string ncn))
                overrideNodeCacheNodes = Math.Max(64, int.Parse(ncn, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-comp-cache-mb", "--comp-cache-mb", out string ccm))
                overrideCompCacheMb = Math.Max(1, int.Parse(ccm, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-staged-max-ops", "--staged-max-ops", out string smo))
                overrideStagedMaxOps = Math.Max(64, int.Parse(smo, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-staged-max-dirty-nodes", "--staged-max-dirty-nodes", out string smdn))
                overrideStagedMaxDirtyNodes = Math.Max(16, int.Parse(smdn, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-staged-max-delayed-refs", "--staged-max-delayed-refs", out string smdr))
                overrideStagedMaxDelayedRefs = Math.Max(64, int.Parse(smdr, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-file-info-timeout-ms", "--file-info-timeout-ms", out string fit))
                overrideFileInfoTimeoutMs = WinFspMountOptions.ParseFileInfoTimeoutMs(fit);
            else if (TryFlagVal(args, ref i, "-case-cache-dirs", "--case-cache-dirs", out string ccd))
                overrideDirCaseCacheMaxDirs = Math.Max(1, int.Parse(ccd, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-case-cache-entries", "--case-cache-entries", out string cce))
                overrideDirCaseCacheMaxEntries = Math.Max(1, int.Parse(cce, CultureInfo.InvariantCulture));
            else if (TryFlagVal(args, ref i, "-uid", "--uid", out string uStr))
                overrideDefaultUid = uint.Parse(uStr.Trim(), NumberStyles.None, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-gid", "--gid", out string gStr))
                overrideDefaultGid = uint.Parse(gStr.Trim(), NumberStyles.None, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-uid-map", "--uid-map", out string ump))
            {
                string trimmedMap = ump.Trim();
                if (trimmedMap.Length > 0)
                    _ = WinFspUidMap.Load(trimmedMap, overrideDefaultUid, overrideDefaultGid);
                overrideUidMapPath = trimmedMap;
            }
            else if (TryFlagVal(args, ref i, "-timeout-sec", "--timeout-sec", out string ts))
                timeoutSec = Math.Max(3, int.Parse(ts, CultureInfo.InvariantCulture));
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown upgrade flag: {a}");
            else if (string.IsNullOrEmpty(mountPoint))
                mountPoint = a;
            else
                throw new ArgumentException($"unexpected positional argument: {a}");
        }

        if (string.IsNullOrWhiteSpace(pipeName))
        {
            if (string.IsNullOrWhiteSpace(mountPoint))
                throw new ArgumentException("usage: upgrade [-mount X: | -pipe NAME] [-exe PATH] [-volname NAME] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-status] [-simulate-fail] [-timeout-sec N]");
            pipeName = WinFspLiveUpgrade.DefaultControlPipeName(mountPoint);
        }

        int timeoutMs = timeoutSec * 1000;

        // 1. Query active mount status via control pipe
        WinFspLiveUpgradeStatusResponse status;
        using (var stPipe = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, timeoutMs))
        {
            WinFspLiveUpgrade.WriteFrame(stPipe, "STATUS");
            string? stReply = WinFspLiveUpgrade.ReadFrame(stPipe);
            if (stReply is null || !stReply.StartsWith("OK\t", StringComparison.Ordinal))
                throw new IOException($"upgrade: STATUS failed on pipe '{pipeName}': {stReply ?? "eof"}");
            status = WinFspLiveUpgrade.DeserializeStatus(stReply[3..]);
        }

        if (statusOnly)
        {
            Console.WriteLine(
                $"mount={status.MountPoint} pid={status.Pid} pipe={status.ControlPipe} live_upgrade={status.LiveUpgradeActive} " +
                $"open_handles={status.OpenHandles} winfsp=0x{status.WinFspServiceVersion:x8} devices={status.DeviceSpec}" +
                (string.IsNullOrEmpty(status.FallbackReason) ? string.Empty : $" fallback=\"{status.FallbackReason}\""));
            return 0;
        }

        if (!status.LiveUpgradeActive)
            throw new InvalidOperationException($"upgrade: live upgrade is not active on {status.MountPoint} (pid={status.Pid}): {status.FallbackReason}");

        string targetExe = string.IsNullOrWhiteSpace(exePath)
            ? (Environment.ProcessPath ?? throw new InvalidOperationException("upgrade: cannot determine current executable path; pass -exe <path>"))
            : Path.GetFullPath(exePath);
        if (!File.Exists(targetExe))
            throw new FileNotFoundException($"upgrade: target executable not found: {targetExe}", targetExe);

        // 2. Spawn fully detached standby process (bInheritHandles=false so caller stdout/stderr pipes never hang!)
        string takeoverPipe = $"btrfs-win-takeover-{Guid.NewGuid():N}";
        uint spawnedPid = WinFspLiveUpgrade.SpawnDetachedStandby(targetExe, $"mount --takeover-pipe {takeoverPipe}");

        // Always resolve and transmit the effective post_sb_sync policy in OVERRIDES (whether explicitly
        // overridden on CLI or inherited from the active mount's STATUS) for strict cross-language ACK verification.
        string effectivePostSbSync = WinFspLiveUpgrade.ResolveEffectivePostSbSync(status.PostSbSync, overridePostSbSync);

        var req = new WinFspLiveUpgradeHandoffRequest
        {
            TakeoverPipe = takeoverPipe,
            SimulateFailure = simulateFail,
            OverrideVolumeName = overrideVolName,
            OverrideCompression = overrideCompression,
            OverrideProfile = overrideProfile,
            OverridePostSbSync = effectivePostSbSync,
            OverrideMetricsFile = overrideMetricsFile,
            OverrideMetricsIntervalSec = overrideMetricsInterval,
            OverrideEventLog = overrideEventLog,
            OverrideFlushIntervalMs = overrideFlushIntervalMs,
            OverrideDirtyMb = overrideDirtyMb,
            OverrideBackpressureMb = overrideBackpressureMb,
            OverrideNodeCacheNodes = overrideNodeCacheNodes,
            OverrideCompCacheMb = overrideCompCacheMb,
            OverrideStagedMaxOps = overrideStagedMaxOps,
            OverrideStagedMaxDirtyNodes = overrideStagedMaxDirtyNodes,
            OverrideStagedMaxDelayedRefs = overrideStagedMaxDelayedRefs,
            OverrideFileInfoTimeoutMs = overrideFileInfoTimeoutMs,
            OverrideDirCaseCacheMaxDirs = overrideDirCaseCacheMaxDirs,
            OverrideDirCaseCacheMaxEntries = overrideDirCaseCacheMaxEntries,
            OverrideDefaultUid = overrideDefaultUid,
            OverrideDefaultGid = overrideDefaultGid,
            OverrideUidMapPath = overrideUidMapPath,
        };

        uint standbyPid;
        try
        {
            using var pingPipe = WinFspLiveUpgrade.ConnectControlPipeClient(takeoverPipe, timeoutMs);
            WinFspLiveUpgrade.WriteFrame(pingPipe, "PING");
            string? pingResp = WinFspLiveUpgrade.ReadFrame(pingPipe);
            if (pingResp is null || !pingResp.StartsWith("OK\t", StringComparison.Ordinal))
                throw new IOException($"upgrade: standby handshake failed: {pingResp ?? "eof"}");
            standbyPid = uint.Parse(pingResp[3..], CultureInfo.InvariantCulture);

            // Pre-deliver overrides directly to the new standby and verify exact-value post_sb_sync ACK
            // (OK\tpost_sb_sync=<always|on-flush>) before draining the active mount, while keeping PING pure-PID compatible.
            req.TargetPid = standbyPid;
            WinFspLiveUpgrade.WriteFrame(pingPipe, "OVERRIDES\t" + WinFspLiveUpgrade.SerializeHandoffRequest(req));
            string? ovReply = WinFspLiveUpgrade.ReadFrame(pingPipe);
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake(effectivePostSbSync, ovReply, targetExe);
        }
        catch
        {
            try
            {
                using var p = Process.GetProcessById(checked((int)spawnedPid));
                if (!p.HasExited) p.Kill(entireProcessTree: true);
            }
            catch { }
            throw;
        }

        // 3. Instruct active mount process to drain, flush+close VHDX, hand off VolumeHandle+MountHandle, and detach

        WinFspLiveUpgradeHandoffResponse handoffResp;
        using (var ctrlPipe = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, timeoutMs))
        {
            WinFspLiveUpgrade.WriteFrame(ctrlPipe, "HANDOFF\t" + WinFspLiveUpgrade.SerializeHandoffRequest(req));
            string? rawResp = WinFspLiveUpgrade.ReadFrame(ctrlPipe)
                ?? throw new IOException("upgrade: old mount process closed control pipe without handoff response");
            handoffResp = WinFspLiveUpgrade.DeserializeHandoffResponse(rawResp);
        }

        if (handoffResp.Succeeded)
        {
            // Confirm old process exits cleanly while new process serves the live mount.
            bool oldExited = false;
            try
            {
                using var oldProc = Process.GetProcessById(handoffResp.OldPid);
                oldExited = oldProc.WaitForExit(5000);
            }
            catch
            {
                oldExited = true;
            }

            // If upgrading from an older binary that did not populate standby sub-stage timings,
            // query the newly active control pipe once to retrieve standby's exact LastTakeover timings.
            if (!handoffResp.HasDetailedTimings)
            {
                try
                {
                    using var newStPipe = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, 5000);
                    WinFspLiveUpgrade.WriteFrame(newStPipe, "STATUS");
                    string? stReply = WinFspLiveUpgrade.ReadFrame(newStPipe);
                    if (stReply is not null && stReply.StartsWith("OK\t", StringComparison.Ordinal))
                    {
                        var newSt = WinFspLiveUpgrade.DeserializeStatus(stReply[3..]);
                        if (newSt.LastTakeover is { } lt)
                        {
                            handoffResp.StandbyRecvMs = lt.StandbyRecvMs;
                            handoffResp.StandbyDecodeMs = lt.StandbyDecodeMs;
                            handoffResp.StandbyVhdxOpenMs = lt.StandbyVhdxOpenMs;
                            handoffResp.StandbyFsOpenMs = lt.StandbyFsOpenMs;
                            handoffResp.StandbyImportHandlesMs = lt.StandbyImportHandlesMs;
                            handoffResp.StandbyStartThreadsMs = lt.StandbyStartThreadsMs;
                            handoffResp.PayloadBytes = lt.PayloadBytes;
                        }
                    }
                }
                catch { }
            }

            Console.WriteLine(
                $"upgrade: OK mount={status.MountPoint} pid={handoffResp.OldPid}->{handoffResp.NewPid} old_exited={oldExited} " +
                $"handles_transferred={handoffResp.HandlesTransferred} payload_bytes={handoffResp.PayloadBytes} " +
                $"drain_ms={handoffResp.DrainMs:F2} flush_close_ms={handoffResp.FlushCloseMs:F2} " +
                $"export_handles_ms={handoffResp.ExportHandlesMs:F2} serialize_ms={handoffResp.SerializeMs:F2} pipe_send_ms={handoffResp.PipeSendMs:F2} " +
                $"standby_recv_ms={handoffResp.StandbyRecvMs:F2} standby_decode_ms={handoffResp.StandbyDecodeMs:F2} " +
                $"standby_vhdx_open_ms={handoffResp.StandbyVhdxOpenMs:F2} standby_fs_open_ms={handoffResp.StandbyFsOpenMs:F2} " +
                $"standby_import_handles_ms={handoffResp.StandbyImportHandlesMs:F2} standby_start_threads_ms={handoffResp.StandbyStartThreadsMs:F2} " +
                $"takeover_ms={handoffResp.TakeoverMs:F2} detach_ms={handoffResp.DetachMs:F2} total_ms={handoffResp.TotalMs:F2} exe=\"{targetExe}\"");
            return 0;
        }

        // Ensure failed standby does not linger.
        try
        {
            using var sp = Process.GetProcessById(checked((int)spawnedPid));
            if (!sp.HasExited) sp.WaitForExit(3000);
            if (!sp.HasExited) sp.Kill(entireProcessTree: true);
        }
        catch { }

        Console.Error.WriteLine(
            $"upgrade: {(handoffResp.RolledBack ? "ROLLED_BACK" : "FAILED")} mount={status.MountPoint} pid={handoffResp.OldPid} " +
            $"handles_transferred={handoffResp.HandlesTransferred} payload_bytes={handoffResp.PayloadBytes} " +
            $"drain_ms={handoffResp.DrainMs:F2} flush_close_ms={handoffResp.FlushCloseMs:F2} " +
            $"export_handles_ms={handoffResp.ExportHandlesMs:F2} serialize_ms={handoffResp.SerializeMs:F2} pipe_send_ms={handoffResp.PipeSendMs:F2} " +
            $"takeover_ms={handoffResp.TakeoverMs:F2} total_ms={handoffResp.TotalMs:F2} reason=\"{handoffResp.Error}\"");
        return 1;
    }

    private static int CmdMkfs(string[] args)
    {
        var opts = MkfsOptions.Default();
        ulong sizeBytes = 0;
        bool useVhdx = false;
        bool vhdxFixed = false;
        bool vhdxLog = false;
        bool zonedEmu = false;
        ulong zoneSize = 16UL * 1024 * 1024;
        uint convZones = 0;
        uint maxOpenZones = 16;
        uint maxActiveZones = 0;
        bool force = false;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-label", "--label", out string lbl)) opts.Label = lbl;
            else if (TryFlagVal(args, ref i, "-csum", "--csum", out string cs)) opts.CsumType = BtrfsMkfs.ParseCsumType(cs);
            else if (TryFlagVal(args, ref i, "-data", "--data", out string dp) || TryFlagVal(args, ref i, "-d", "--d", out dp))
            {
                opts.DataProfile = BtrfsOptions.ParseProfile(dp);
                opts.HasDataProfile = true;
            }
            else if (TryFlagVal(args, ref i, "-metadata", "--metadata", out string mp) || TryFlagVal(args, ref i, "-m", "--m", out mp))
            {
                opts.MetadataProfile = BtrfsOptions.ParseProfile(mp);
                opts.HasMetadataProfile = true;
            }
            else if (TryFlagVal(args, ref i, "-features", "--features", out string feat) || TryFlagVal(args, ref i, "-O", "--O", out feat))
                BtrfsMkfs.ParseFeatures(feat, opts);
            else if (TryFlagVal(args, ref i, "-sectorsize", "--sectorsize", out string ss))
                opts.SectorSize = uint.Parse(ss, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-nodesize", "--nodesize", out string ns))
            {
                opts.NodeSize = uint.Parse(ns, CultureInfo.InvariantCulture);
                opts.HasNodeSize = true;
            }
            else if (TryFlagVal(args, ref i, "-size", "--size", out string sz))
                sizeBytes = BtrfsMkfs.ParseByteSize(sz);
            else if (a is "-zoned-emu" or "--zoned-emu") zonedEmu = true;
            else if (TryFlagVal(args, ref i, "-zone-size", "--zone-size", out string zs))
                zoneSize = BtrfsMkfs.ParseByteSize(zs);
            else if (TryFlagVal(args, ref i, "-conv-zones", "--conv-zones", out string cz))
                convZones = uint.Parse(cz, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-max-open-zones", "--max-open-zones", out string moz))
                maxOpenZones = uint.Parse(moz, CultureInfo.InvariantCulture);
            else if (TryFlagVal(args, ref i, "-max-active-zones", "--max-active-zones", out string maz))
                maxActiveZones = uint.Parse(maz, CultureInfo.InvariantCulture);
            else if (a is "-vhdx" or "--vhdx") useVhdx = true;
            else if (a is "-vhdx-fixed" or "--vhdx-fixed") vhdxFixed = true;
            else if (a is "-vhdx-log" or "--vhdx-log") vhdxLog = true;
            else if (a is "-force" or "--force" or "-f") force = true;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown mkfs flag: {a}");
            else
                pos.Add(a);
        }

        if (pos.Count != 1)
            throw new ArgumentException("usage: mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data P] [-metadata P] [-features f1,f2] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-zoned-emu] [-zone-size 16M] [-conv-zones 0] [-max-open-zones 16] [-max-active-zones 0] [-force] <devices>");

        string[] paths = BlockDeviceFactory.SplitDeviceSpec(pos[0]);
        MkfsReport rep;
        if (zonedEmu)
        {
            if (useVhdx || vhdxFixed)
                throw new ArgumentException("mkfs: -zoned-emu cannot be combined with -vhdx/-vhdx-fixed");
            rep = BtrfsMkfs.PrepareAndFormatZonedEmuPaths(paths, sizeBytes, new EmulatedZonedOptions
            {
                Model = ZonedModel.HostManaged,
                ZoneSize = zoneSize,
                SectorSize = (int)opts.SectorSize,
                ConvZones = convZones,
                MaxOpenZones = maxOpenZones,
                MaxActiveZones = maxActiveZones,
            }, force, opts);
        }
        else
        {
            var vhdxOpts = new VhdxOpenOptions { EnableWriteLog = vhdxLog };
            rep = BtrfsMkfs.PrepareAndFormatPaths(paths, sizeBytes, useVhdx, vhdxFixed, force, opts, vhdxOpts);
        }
        Console.WriteLine(
            $"mkfs: fsid={BtrfsFormatting.FormatUuid(rep.Fsid)} label=\"{rep.Label}\" devices={rep.NumDevices} " +
            $"total={rep.TotalBytes} used={rep.BytesUsed} csum={Checksums.CsumTypeName(rep.CsumType)} " +
            $"sector={rep.SectorSize} node={rep.NodeSize} data={rep.DataProfile} meta={rep.MetaProfile} sys={rep.SysProfile} " +
            $"compat_ro=0x{rep.CompatRoFlags:x} incompat=0x{rep.IncompatFlags:x}");
        return 0;
    }

    private static int CmdVhdx(string[] args)
    {
        if (args.Length < 1)
            throw new ArgumentException("usage: vhdx <diff [-force] <parent.vhdx> <child.avhdx> | compact [-vhdx-log] [-no-vhdx-log] <file.vhdx>>");

        string sub = args[0].Trim().ToLowerInvariant();
        string[] rest = args[1..];

        switch (sub)
        {
            case "diff":
            {
                bool force = false;
                var pos = new List<string>();
                for (int i = 0; i < rest.Length; i++)
                {
                    string a = rest[i];
                    if (a is "-force" or "--force" or "-f") force = true;
                    else if (a == "--")
                    {
                        for (int j = i + 1; j < rest.Length; j++) pos.Add(rest[j]);
                        break;
                    }
                    else if (a.StartsWith('-'))
                        throw new ArgumentException($"unknown vhdx diff flag: {a}");
                    else
                        pos.Add(a);
                }
                if (pos.Count != 2)
                    throw new ArgumentException("usage: vhdx diff [-force] <parent.vhdx> <child.avhdx>");

                VhdxNative.CreateDifferencing(pos[0], pos[1], overwrite: force);
                using var child = VhdxBlockDevice.Open(pos[1], readOnly: true);
                Console.WriteLine(
                    $"vhdx diff: created '{Path.GetFullPath(pos[1])}' -> parent '{child.ParentPath}' " +
                    $"(virtual_size={child.Size} block_size={child.BlockSize} sector_size={child.SectorSize})");
                return 0;
            }
            case "compact":
            {
                bool vhdxLog = true;
                var pos = new List<string>();
                for (int i = 0; i < rest.Length; i++)
                {
                    string a = rest[i];
                    if (a is "-vhdx-log" or "--vhdx-log") vhdxLog = true;
                    else if (a is "-no-vhdx-log" or "--no-vhdx-log") vhdxLog = false;
                    else if (a == "--")
                    {
                        for (int j = i + 1; j < rest.Length; j++) pos.Add(rest[j]);
                        break;
                    }
                    else if (a.StartsWith('-'))
                        throw new ArgumentException($"unknown vhdx compact flag: {a}");
                    else
                        pos.Add(a);
                }
                if (pos.Count != 1)
                    throw new ArgumentException("usage: vhdx compact [-vhdx-log] [-no-vhdx-log] <file.vhdx>");

                var rep = VhdxBlockDevice.Compact(pos[0], new VhdxOpenOptions { EnableWriteLog = vhdxLog });
                string sparseState = !rep.WasSparse ? "none" : (rep.SparseCleared ? "cleared" : "still_sparse");
                Console.WriteLine(
                    $"vhdx compact: old_bytes={rep.OldFileBytes} new_bytes={rep.NewFileBytes} " +
                    $"reclaimed={rep.BytesReclaimed} zero_blocks_freed={rep.ZeroBlocksFreed} blocks_relocated={rep.BlocksRelocated} sparse={sparseState}");
                if (rep.StillSparse)
                    Console.Error.WriteLine("warning: FILE_ATTRIBUTE_SPARSE_FILE could not be cleared; native Windows Mount-DiskImage may reject this VHDX");
                return 0;
            }
            case "resize":
            {
                bool vhdxLog = false;
                var pos = new List<string>();
                for (int i = 0; i < rest.Length; i++)
                {
                    string a = rest[i];
                    if (a is "-vhdx-log" or "--vhdx-log") vhdxLog = true;
                    else if (a == "--")
                    {
                        for (int j = i + 1; j < rest.Length; j++) pos.Add(rest[j]);
                        break;
                    }
                    else if (a.StartsWith('-'))
                        throw new ArgumentException($"unknown vhdx resize flag: {a}");
                    else
                        pos.Add(a);
                }
                if (pos.Count != 2)
                    throw new ArgumentException("usage: vhdx resize [-vhdx-log] <file.vhdx> <new_size>");

                ulong newSize = BtrfsFileSystem.ParseLifecycleByteSize(pos[1]);
                var rep = VhdxBlockDevice.Resize(pos[0], newSize, enableWriteLog: vhdxLog);
                Console.WriteLine($"vhdx resize: {pos[0]} {rep.OldVirtualSize} -> {rep.NewVirtualSize} (bat_relocated={rep.BatRelocated.ToString().ToLowerInvariant()})");
                return 0;
            }
            default:
                throw new ArgumentException($"unknown vhdx subcommand '{sub}' (expected diff|compact|resize)");
        }
    }

    private static int CmdResize(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        ulong devId = 0;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-devid", "--devid", out string idStr))
                devId = ulong.Parse(idStr, CultureInfo.InvariantCulture);
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-') && !(a.Length >= 2 && char.IsDigit(a[1])))
                throw new ArgumentException($"unknown resize flag: {a}");
            else
                pos.Add(a);
        }
        if (pos.Count != 2)
            throw new ArgumentException("usage: resize [-devid ID] [-part N] [-scan-dir DIR] <devices> <size|+delta|-delta|max>");

        string sizeSpec = pos[1];
        if (BtrfsFileSystem.TrySplitResizeSpec(sizeSpec, out ulong prefId, out string prefSpec))
        {
            if (devId == 0) devId = prefId;
            sizeSpec = prefSpec;
        }

        using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        var rep = fs.ResizeDevice(devId, sizeSpec);
        Console.WriteLine($"resize: devid={rep.DevId} {rep.OldBytes} -> {rep.NewBytes} (total_bytes={rep.TotalBytes}, chunks_relocated={rep.ChunksRelocated})");
        return 0;
    }

    private static int CmdDevice(string[] rawArgs)
    {
        if (rawArgs.Length < 1)
            throw new ArgumentException("usage: device <add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device> | remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>>");

        string sub = rawArgs[0].Trim().ToLowerInvariant();
        string[] args = ExtractCommonFlags(rawArgs[1..], out string? scanDir, out int part);

        switch (sub)
        {
            case "add":
            {
                bool force = false;
                var pos = new List<string>();
                for (int i = 0; i < args.Length; i++)
                {
                    string a = args[i];
                    if (a is "-force" or "--force" or "-f") force = true;
                    else if (a == "--")
                    {
                        for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                        break;
                    }
                    else if (a.StartsWith('-'))
                        throw new ArgumentException($"unknown device add flag: {a}");
                    else
                        pos.Add(a);
                }
                if (pos.Count != 2)
                    throw new ArgumentException("usage: device add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device>");

                using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part);
                using var newDev = BlockDeviceFactory.Open(pos[1], readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                var rep = fs.AddDevice(newDev, pos[1], force: force, takeOwnership: false);
                Console.WriteLine($"device add: devid={rep.DevId} uuid={BtrfsFormatting.FormatUuid(rep.Uuid)} size={rep.DevBytes} (num_devices={rep.NumDevices}, total_bytes={rep.TotalBytes})");
                return 0;
            }
            case "remove":
            {
                var pos = new List<string>();
                for (int i = 0; i < args.Length; i++)
                {
                    string a = args[i];
                    if (a == "--")
                    {
                        for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                        break;
                    }
                    else if (a.StartsWith('-'))
                        throw new ArgumentException($"unknown device remove flag: {a}");
                    else
                        pos.Add(a);
                }
                if (pos.Count != 2)
                    throw new ArgumentException("usage: device remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>");

                bool isMissingArg = pos[1].Trim().Equals("missing", StringComparison.OrdinalIgnoreCase);
                bool allowDeg = isMissingArg;
                if (!allowDeg && ulong.TryParse(pos[1].Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out _))
                    allowDeg = true;

                using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part, allowDegraded: allowDeg);
                bool needDegradedOpen = isMissingArg ||
                    ((ulong)devs.Count < devs.AuthoritativeSuperblock.NumDevices &&
                     ulong.TryParse(pos[1].Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out ulong numId) &&
                     !devs.HasDevice(numId));

                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions
                {
                    SyncMode = true,
                    Degraded = needDegradedOpen,
                    DegradedRW = needDegradedOpen,
                });
                var (targetId, isMissing) = fs.ResolveDeviceTarget(pos[1]);
                var rep = fs.RemoveDevice(targetId, isMissing);
                Console.WriteLine($"device remove: devid={rep.DevId} chunks_relocated={rep.ChunksRelocated} superblocks_wiped={rep.SuperblocksWiped.ToString().ToLowerInvariant()} (num_devices={rep.NumDevices}, total_bytes={rep.TotalBytes})");
                return 0;
            }
            default:
                throw new ArgumentException($"unknown device subcommand '{sub}' (expected add|remove)");
        }
    }

    private static int CmdRescue(string[] rawArgs)
    {
        if (rawArgs.Length < 1)
            throw new ArgumentException("usage: rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>");

        string sub = rawArgs[0].Trim().ToLowerInvariant();
        if (sub != "zero-log")
            throw new ArgumentException($"unknown rescue subcommand '{sub}' (expected zero-log)");

        string[] args = ExtractCommonFlags(rawArgs[1..], out string? scanDir, out int part);
        bool dryRun = false;
        bool confirm = false;
        bool understandDataLoss = false;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-dry-run" or "--dry-run") dryRun = true;
            else if (a is "-confirm" or "--confirm") confirm = true;
            else if (a is "-i-understand-data-loss" or "--i-understand-data-loss") understandDataLoss = true;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown rescue zero-log flag: {a}");
            else
                pos.Add(a);
        }

        if (pos.Count != 1)
            throw new ArgumentException("usage: rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>");

        string deviceSpec = pos[0];
        bool openRo = dryRun || !confirm || !understandDataLoss;
        using var devs = DeviceSet.Open(deviceSpec, readOnly: openRo, scanDir: scanDir, part: part);

        if (openRo && !dryRun)
        {
            var preview = BtrfsRescue.ZeroLog(devs, new ZeroLogOptions(DryRun: true));
            if (preview.AlreadyClean)
            {
                PrintZeroLogReport(preview);
                return 0;
            }
            Console.Error.WriteLine("HIGH-RISK RESCUE WARNING: clearing log_root permanently discards uncommitted Linux fsync tree log entries and may lose recently fsync'd data!");
            Console.Error.WriteLine($"Volume FSID:         {BtrfsFormatting.FormatUuid(preview.Fsid)}");
            Console.Error.WriteLine($"Volume Label:        \"{preview.Label}\"");
            Console.Error.WriteLine($"Generation:          {preview.Generation}");
            Console.Error.WriteLine($"CsumType:            {Checksums.CsumTypeName(preview.CsumType)}");
            Console.Error.WriteLine($"Detected log_root:   0x{preview.PreviousLogRoot:x} (transid={preview.PreviousLogRootTransId}, level={preview.PreviousLogRootLevel})");
            Console.Error.WriteLine($"Target Devices:      {preview.TargetDevices} ({preview.TargetSuperblocks} superblock mirror(s))");
            Console.Error.WriteLine("No bytes were written. Re-run with BOTH confirmation flags to proceed:");
            Console.Error.WriteLine($"  btrfs-win-csharp rescue zero-log -confirm -i-understand-data-loss {deviceSpec}");
            return 1;
        }

        var rep = BtrfsRescue.ZeroLog(devs, new ZeroLogOptions(
            DryRun: dryRun,
            Confirm: confirm,
            UnderstandDataLoss: understandDataLoss));
        PrintZeroLogReport(rep);
        return 0;
    }

    private static void PrintZeroLogReport(ZeroLogReport rep)
    {
        Console.WriteLine($"Volume FSID:         {BtrfsFormatting.FormatUuid(rep.Fsid)}");
        Console.WriteLine($"Volume Label:        \"{rep.Label}\"");
        Console.WriteLine($"Generation:          {rep.Generation}");
        Console.WriteLine($"CsumType:            {Checksums.CsumTypeName(rep.CsumType)}");
        Console.WriteLine($"Previous log_root:   0x{rep.PreviousLogRoot:x} (transid={rep.PreviousLogRootTransId}, level={rep.PreviousLogRootLevel})");
        if (rep.AlreadyClean)
        {
            Console.WriteLine("Status:              no-op (log_root is already 0; no bytes written)");
        }
        else if (rep.DryRun)
        {
            Console.WriteLine($"Status:              dry-run (would clear log_root across {rep.TargetDevices} device(s), {rep.TargetSuperblocks} superblock mirror(s); no bytes written)");
        }
        else
        {
            Console.WriteLine($"DevicesUpdated:      {rep.DevicesUpdated}");
            Console.WriteLine($"SuperblocksUpdated:  {rep.SuperblocksUpdated}");
            Console.WriteLine("Status:              cleared (log_root=0, log_root_transid=0, log_root_level=0)");
        }
    }

    private static int CmdDefender(string[] args)
    {
        if (args.Length < 1)
            throw new ArgumentException("usage: defender <status | add -confirm [-process] <target> | remove [-process] <target>>");

        string sub = args[0].Trim().ToLowerInvariant();
        string[] rest = args[1..];
        var mgr = WindowsDefenderManager.Default;

        switch (sub)
        {
            case "status":
            {
                if (rest.Length != 0)
                    throw new ArgumentException("usage: defender status");
                var st = mgr.GetStatus();
                Console.WriteLine($"Available:                  {st.Available}");
                Console.WriteLine($"IsAdmin:                    {st.IsAdmin}");
                Console.WriteLine($"CanManage:                  {st.CanManage}");
                Console.WriteLine($"AntivirusEnabled:           {st.AntivirusEnabled}");
                Console.WriteLine($"RealTimeProtectionEnabled:  {st.RealTimeProtectionEnabled}");
                Console.WriteLine($"TamperProtected:            {st.TamperProtected}");
                Console.WriteLine($"ExclusionPaths ({st.ExclusionPaths.Count}):" + (st.ExclusionPaths.Count == 0 ? " (none)" : ""));
                foreach (string p in st.ExclusionPaths)
                    Console.WriteLine($"  - {p}");
                Console.WriteLine($"ExclusionProcesses ({st.ExclusionProcesses.Count}):" + (st.ExclusionProcesses.Count == 0 ? " (none)" : ""));
                foreach (string p in st.ExclusionProcesses)
                    Console.WriteLine($"  - {p}");
                if (!string.IsNullOrEmpty(st.Error))
                    Console.WriteLine($"Error:                      {st.Error}");
                return 0;
            }
            case "add":
            case "remove":
            {
                bool confirm = false;
                bool isProcess = false;
                var pos = new List<string>();
                for (int i = 0; i < rest.Length; i++)
                {
                    string a = rest[i];
                    if (a is "-confirm" or "--confirm") confirm = true;
                    else if (a is "-process" or "--process") isProcess = true;
                    else if (a == "--")
                    {
                        for (int j = i + 1; j < rest.Length; j++) pos.Add(rest[j]);
                        break;
                    }
                    else if (a.StartsWith('-'))
                        throw new ArgumentException($"unknown defender {sub} flag: {a}");
                    else
                        pos.Add(a);
                }

                if (pos.Count != 1)
                    throw new ArgumentException(sub == "add"
                        ? "usage: defender add -confirm [-process] <target>"
                        : "usage: defender remove [-process] <target>");

                string kind = isProcess ? "process" : "path";
                var resp = mgr.ApplyExclusion(sub, kind, pos[0], confirmed: confirm);
                string verb = sub == "add" ? "Added" : "Removed";
                Console.WriteLine($"{verb} Windows Defender {resp.Kind} exclusion: {resp.Target}");
                return 0;
            }
            default:
                throw new ArgumentException($"unknown defender subcommand '{sub}' (expected status|add|remove)");
        }
    }

    private static int CmdUi(string[] args)
    {
        string listenAddr = "127.0.0.1:8787";
        string? stateFile = null;
        string? readyFile = null;
        string? stopFile = null;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-listen", "--listen", out string l)) listenAddr = l;
            else if (TryFlagVal(args, ref i, "-state-file", "--state-file", out string sf)) stateFile = sf;
            else if (TryFlagVal(args, ref i, "-ready-file", "--ready-file", out string rf)) readyFile = rf;
            else if (TryFlagVal(args, ref i, "-stop-file", "--stop-file", out string stf)) stopFile = stf;
            else if (TryFlagVal(args, ref i, "-web-dir", "--web-dir", out _)) { /* Static frontend is hosted externally via Caddy */ }
            else if (a is "-open" or "--open") { /* Browser launch handled externally */ }
            else
                throw new ArgumentException($"unknown ui flag: {a}");
        }

        using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = listenAddr,
            StateFilePath = stateFile,
        });
        cp.Start();

        if (!string.IsNullOrEmpty(readyFile))
        {
            string tmp = readyFile + ".tmp";
            File.WriteAllText(tmp, $"http://{cp.BoundAddress}\n");
            File.Move(tmp, readyFile, overwrite: true);
        }

        Console.WriteLine($"btrfs-win C# API control plane listening on http://{cp.BoundAddress} (state: {cp.Store.StateFilePath}). Press Ctrl+C to stop.");
        Console.Out.Flush();

        using var exitSignal = new ManualResetEventSlim(false);
        ConsoleCancelEventHandler cancelHandler = (_, e) =>
        {
            e.Cancel = true;
            Console.WriteLine("Shutting down API control plane and unmounting active mounts...");
            exitSignal.Set();
        };
        Console.CancelKeyPress += cancelHandler;

        using var cts = new CancellationTokenSource();
        Task? stopPollTask = null;
        if (!string.IsNullOrEmpty(stopFile))
        {
            stopPollTask = Task.Run(() =>
            {
                while (!cts.IsCancellationRequested)
                {
                    if (File.Exists(stopFile))
                    {
                        exitSignal.Set();
                        return;
                    }
                    Thread.Sleep(25);
                }
            });
        }

        try
        {
            exitSignal.Wait();
        }
        finally
        {
            cts.Cancel();
            Console.CancelKeyPress -= cancelHandler;
            try { stopPollTask?.Wait(TimeSpan.FromSeconds(2)); } catch { }
            cp.Mounts.StopAll();
        }
        return 0;
    }
}
