using System.Globalization;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Cli;

internal static class Program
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
                "chattr" => CmdChattr(rest),
                "scrub" => CmdScrub(rest),
                "balance" => CmdBalance(rest),
                "discard" => CmdDiscard(rest),
                "mount" => CmdMount(rest),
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
        Console.Error.WriteLine("      and any command accepts [-scan-dir DIR] to discover peer member devices by FSID.");
        Console.Error.WriteLine("Commands:");
        Console.Error.WriteLine("  inspect <devices>                     Show superblock, devices, chunks, block groups, and subvolumes");
        Console.Error.WriteLine("  ls [-subvol ID] <devices> [path]      List directory entries");
        Console.Error.WriteLine("  cat [-subvol ID] <devices> <path>     Print file contents to stdout");
        Console.Error.WriteLine("  verify <devices>                      Verify all tree blocks, checksums, and compressed extents");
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
        Console.Error.WriteLine("  reflink <devices> <src> <dst> [src_off dst_off length]  Zero-copy clone file or range");
        Console.Error.WriteLine("  ln <devices> <existing> <new_link>    Create a hard link");
        Console.Error.WriteLine("  xattr ls|get|set|rm <devices> <path> [name [value]]     Manage extended attributes");
        Console.Error.WriteLine("  chattr <devices> <path> <+C|-C|+m|-m> Change inode flags (NOCOW/NODATASUM/NOCOMPRESS)");
        Console.Error.WriteLine("  scrub [-repair] <devices>             Verify all replicas and optionally repair corrupt blocks");
        Console.Error.WriteLine("  balance [-dconvert PROF] [-mconvert PROF] [-dusage PCT] <devices>  Online COW profile balance");
        Console.Error.WriteLine("  discard <devices>                     Discard/TRIM free physical space and block-group gaps");
        Console.Error.WriteLine("  mount [-ro] [-sync] [-discard] [-compress none|zlib|zstd|lzo] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-debug] <devices> [mountpoint]");
    }

    private static string[] ExtractScanDir(string[] args, out string? scanDir)
    {
        scanDir = null;
        var kept = new List<string>(args.Length);
        for (int i = 0; i < args.Length; i++)
        {
            if (TryFlagVal(args, ref i, "-scan-dir", "--scan-dir", out string sd))
                scanDir = sd;
            else
                kept.Add(args[i]);
        }
        return kept.ToArray();
    }

    private static int CmdInspect(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 1) throw new ArgumentException("usage: inspect <devices>");
        using var devs = DeviceSet.Open(args[0], readOnly: true, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);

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
        if ((sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0)
            Console.WriteLine("RaidStripeTree:  enabled");
        if (sb.LogRoot != 0)
            Console.WriteLine($"LogRoot:         0x{sb.LogRoot:x} (transid={sb.LogRootTransId}, dirty)");
        Console.WriteLine($"DefaultSubvol:   {fs.DefaultSubvolId}");

        Console.WriteLine($"\nDevices ({devs.Count}):");
        foreach (var m in devs.Members)
        {
            var di = m.InitialSuperblock.DevItem;
            Console.WriteLine($"  devid={m.DevId} total={di.TotalBytes} used={di.BytesUsed} uuid={BtrfsFormatting.FormatUuid(di.Uuid)} path={m.Path}");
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

    private static (ulong Subvol, List<string> Positional) ParseSubvolArgs(string[] args)
    {
        ulong subvol = 0;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-subvol" or "--subvol")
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
        return (subvol, pos);
    }

    private static int CmdLs(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        var (subvol, pos) = ParseSubvolArgs(args);
        if (pos.Count is < 1 or > 2) throw new ArgumentException("usage: ls [-subvol ID] <devices> [path]");
        string p = pos.Count == 2 ? pos[1] : "/";

        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);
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
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        var (subvol, pos) = ParseSubvolArgs(args);
        if (pos.Count != 2) throw new ArgumentException("usage: cat [-subvol ID] <devices> <path>");

        using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);
        ulong sv = subvol == 0 ? fs.DefaultSubvolId : subvol;

        byte[] data = fs.ReadFileInSubvol(sv, pos[1]);
        using var stdout = Console.OpenStandardOutput();
        stdout.Write(data, 0, data.Length);
        stdout.Flush();
        return 0;
    }

    private static int CmdVerify(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 1) throw new ArgumentException("usage: verify <devices>");
        using var devs = DeviceSet.Open(args[0], readOnly: true, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);
        var rep = fs.Verify();
        Console.WriteLine($"OK: roots={rep.RootsChecked} tree_blocks={rep.TreeBlocksChecked} files={rep.FilesChecked} data_sectors={rep.DataSectorsChecked}");
        return 0;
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
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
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
            throw new ArgumentException("usage: write [-compress none|zlib|zstd|lzo] [-nocow] <devices> <path> [srcfile]");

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
        using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true, Compression = compression });
        fs.WriteFile(pos[1], data, 0x1A4, compression: compression, noCow: noCow);
        return 0;
    }

    private static int CmdMkdir(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 2) throw new ArgumentException("usage: mkdir <devices> <path>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Mkdir(args[1], 0x1ED);
        return 0;
    }

    private static int CmdRm(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 2) throw new ArgumentException("usage: rm <devices> <path>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Remove(args[1]);
        return 0;
    }

    private static int CmdMv(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3) throw new ArgumentException("usage: mv <devices> <oldpath> <newpath>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Rename(args[1], args[2]);
        return 0;
    }

    private static int CmdTruncate(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3) throw new ArgumentException("usage: truncate <devices> <path> <size>");
        ulong size = ulong.Parse(args[2], CultureInfo.InvariantCulture);
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.Truncate(args[1], size);
        return 0;
    }

    private static int CmdSymlink(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 3) throw new ArgumentException("usage: symlink <devices> <target> <linkpath>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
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
            default:
                throw new ArgumentException($"unknown subvol subcommand '{sub}' (expected list|create|snapshot|delete|set-ro)");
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

    private static int CmdScrub(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        bool repair = false;
        var pos = new List<string>();
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-repair" or "--repair") repair = true;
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
        if (pos.Count != 1)
            throw new ArgumentException("usage: scrub [-repair] <devices>");

        using var devs = DeviceSet.Open(pos[0], readOnly: !repair, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);
        var rep = fs.Scrub(repair: repair);
        Console.WriteLine(
            $"Scrub {(repair ? "(repair)" : "(readonly)")}: tree_blocks={rep.TreeBlocksChecked} tree_replicas={rep.TreeReplicasChecked} " +
            $"data_extents={rep.DataExtentsChecked} data_sectors={rep.DataSectorsChecked} " +
            $"meta_errors={rep.MetadataErrors} data_errors={rep.DataErrors} repaired={rep.RepairedCount} unrepairable={rep.UnrepairableCount}");

        if (repair)
            return rep.UnrepairableCount == 0 ? 0 : 1;
        return rep.TotalErrors == 0 ? 0 : 1;
    }

    private static int CmdBalance(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        ulong? dConvert = null;
        ulong? mConvert = null;
        int dUsage = 100;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (TryFlagVal(args, ref i, "-dconvert", "--dconvert", out string dc))
                dConvert = BtrfsOptions.ParseProfile(dc);
            else if (TryFlagVal(args, ref i, "-mconvert", "--mconvert", out string mc))
                mConvert = BtrfsOptions.ParseProfile(mc);
            else if (TryFlagVal(args, ref i, "-dusage", "--dusage", out string du))
                dUsage = int.Parse(du, CultureInfo.InvariantCulture);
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
        if (pos.Count != 1)
            throw new ArgumentException("usage: balance [-dconvert PROFILE] [-mconvert PROFILE] [-dusage PCT] <devices>");

        using var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir);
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
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        if (args.Length != 1) throw new ArgumentException("usage: discard <devices>");
        using var devs = DeviceSet.Open(args[0], readOnly: false, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        var rep = fs.DiscardFreeSpace();
        Console.WriteLine($"Discard OK: ranges_discarded={rep.RangesDiscarded} bytes_discarded={rep.BytesDiscarded} ranges_skipped={rep.RangesSkipped}");
        return 0;
    }

    private static int CmdMount(string[] rawArgs)
    {
        string[] args = ExtractScanDir(rawArgs, out string? scanDir);
        bool ro = false;
        bool syncMode = false;
        bool discard = false;
        bool debug = false;
        byte compression = BtrfsConstants.CompressNone;
        string volName = string.Empty;
        string readyFile = string.Empty;
        string stopFile = string.Empty;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-ro" or "--ro") ro = true;
            else if (a is "-sync" or "--sync") syncMode = true;
            else if (a is "-discard" or "--discard") discard = true;
            else if (a is "-debug" or "--debug") debug = true;
            else if (TryFlagVal(args, ref i, "-compress", "--compress", out string comp)) compression = BtrfsOptions.ParseCompression(comp);
            else if (TryFlagVal(args, ref i, "-volname", "--volname", out string v)) volName = v;
            else if (TryFlagVal(args, ref i, "-ready-file", "--ready-file", out string rf)) readyFile = rf;
            else if (TryFlagVal(args, ref i, "-stop-file", "--stop-file", out string sf)) stopFile = sf;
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

        if (pos.Count is < 1 or > 2)
            throw new ArgumentException("usage: mount [-ro] [-sync] [-discard] [-compress none|zlib|zstd|lzo] [-volname NAME] [-ready-file PATH] [-stop-file PATH] [-debug] <devices> [mountpoint]");

        string src = pos[0];
        string mountPoint = pos.Count == 2 ? pos[1] : string.Empty;

        using var devs = DeviceSet.Open(src, readOnly: ro, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions
        {
            SyncMode = syncMode,
            Compression = compression,
            DiscardOnFree = !ro && discard,
        });
        using var host = WinFspHost.Mount(fs, devs, new WinFspMountOptions
        {
            MountPoint = mountPoint,
            VolumeName = volName,
            ReadOnly = ro,
            SyncMode = syncMode,
            DebugLog = debug,
        });

        string effectiveMp = string.IsNullOrEmpty(host.MountPoint) ? mountPoint : host.MountPoint;
        if (!string.IsNullOrEmpty(readyFile))
        {
            string tmpReady = readyFile + ".tmp";
            File.WriteAllText(tmpReady, effectiveMp + "\n");
            File.Move(tmpReady, readyFile, overwrite: true);
        }

        string modeLabel = ro ? "read-only" : (syncMode ? "read-write, sync" : "read-write, writeback");
        Console.WriteLine($"Mounted {src} at {effectiveMp} ({modeLabel}). Press Ctrl+C to unmount.");
        Console.Out.Flush();

        using var exitSignal = new ManualResetEventSlim(false);
        ConsoleCancelEventHandler cancelHandler = (_, e) =>
        {
            e.Cancel = true;
            Console.WriteLine("Unmounting...");
            host.Stop();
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
        if (!string.IsNullOrEmpty(stopFile))
        {
            stopPollTask = Task.Run(() =>
            {
                while (!cts.IsCancellationRequested)
                {
                    if (File.Exists(stopFile))
                    {
                        Console.WriteLine("Stop signal received, unmounting...");
                        host.Stop();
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
            host.Stop();
        }
        finally
        {
            cts.Cancel();
            Console.CancelKeyPress -= cancelHandler;
            try { waitTask.Wait(TimeSpan.FromSeconds(5)); } catch { }
            try { stopPollTask?.Wait(TimeSpan.FromSeconds(2)); } catch { }
        }
        return 0;
    }
}
