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
        Console.Error.WriteLine("Commands:");
        Console.Error.WriteLine("  inspect <image>                       Show superblock, chunks, block groups, and subvolumes");
        Console.Error.WriteLine("  ls [-subvol ID] <image> [path]        List directory entries");
        Console.Error.WriteLine("  cat [-subvol ID] <image> <path>       Print file contents to stdout");
        Console.Error.WriteLine("  verify <image>                        Verify all tree blocks, checksums, and compressed extents");
        Console.Error.WriteLine("  write <image> <path> [srcfile]        Write stdin or srcfile into <path> on image");
        Console.Error.WriteLine("  mkdir <image> <path>                  Create directory on image");
        Console.Error.WriteLine("  rm <image> <path>                     Remove file, symlink, or empty directory");
        Console.Error.WriteLine("  mv <image> <oldpath> <newpath>        Rename file or directory");
        Console.Error.WriteLine("  truncate <image> <path> <size>        Truncate file to <size> bytes");
        Console.Error.WriteLine("  symlink <image> <target> <linkpath>   Create symbolic link");
        Console.Error.WriteLine("  mount [-ro] [-sync] [-ready-file PATH] [-stop-file PATH] [-volname NAME] [-debug] <image-or-dev> [mountpoint]");
    }

    private static int CmdInspect(string[] args)
    {
        if (args.Length != 1) throw new ArgumentException("usage: inspect <image>");
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);

        var sb = fs.Superblock;
        Console.WriteLine($"Label:           \"{sb.LabelString}\"");
        Console.WriteLine($"FSID:            {BtrfsFormatting.FormatUuid(sb.Fsid)}");
        Console.WriteLine($"Generation:      {sb.Generation}");
        Console.WriteLine($"CsumType:        {sb.CsumType} ({Checksums.CsumTypeName(sb.CsumType)})");
        Console.WriteLine($"SectorSize:      {sb.SectorSize}");
        Console.WriteLine($"NodeSize:        {sb.NodeSize}");
        Console.WriteLine($"TotalBytes:      {sb.TotalBytes}");
        Console.WriteLine($"BytesUsed:       {sb.BytesUsed}");
        Console.WriteLine($"CompatROFlags:   0x{sb.CompatRoFlags:x}");
        Console.WriteLine($"IncompatFlags:   0x{sb.IncompatFlags:x}");
        Console.WriteLine($"DefaultSubvol:   {fs.DefaultSubvolId}");

        var chunks = fs.Chunks;
        Console.WriteLine($"\nChunks ({chunks.Length}):");
        foreach (var c in chunks)
            Console.WriteLine($"  logical=0x{c.Logical:x10} len={c.Length,10} stripes={c.NumStripes} flags={BtrfsFormatting.BlockGroupFlagsString(c.Type)}");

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

    private static int CmdLs(string[] args)
    {
        var (subvol, pos) = ParseSubvolArgs(args);
        if (pos.Count is < 1 or > 2) throw new ArgumentException("usage: ls [-subvol ID] <image> [path]");
        string p = pos.Count == 2 ? pos[1] : "/";

        using var dev = BlockDeviceFactory.Open(pos[0], readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);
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

    private static int CmdCat(string[] args)
    {
        var (subvol, pos) = ParseSubvolArgs(args);
        if (pos.Count != 2) throw new ArgumentException("usage: cat [-subvol ID] <image> <path>");

        using var dev = BlockDeviceFactory.Open(pos[0], readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);
        ulong sv = subvol == 0 ? fs.DefaultSubvolId : subvol;

        byte[] data = fs.ReadFileInSubvol(sv, pos[1]);
        using var stdout = Console.OpenStandardOutput();
        stdout.Write(data, 0, data.Length);
        stdout.Flush();
        return 0;
    }

    private static int CmdVerify(string[] args)
    {
        if (args.Length != 1) throw new ArgumentException("usage: verify <image>");
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);
        var rep = fs.Verify();
        Console.WriteLine($"OK: roots={rep.RootsChecked} tree_blocks={rep.TreeBlocksChecked} files={rep.FilesChecked} data_sectors={rep.DataSectorsChecked}");
        return 0;
    }

    private static int CmdWrite(string[] args)
    {
        if (args.Length is < 2 or > 3) throw new ArgumentException("usage: write <image> <path> [srcfile]");
        byte[] data;
        if (args.Length == 3)
        {
            data = File.ReadAllBytes(args[2]);
        }
        else
        {
            using var ms = new MemoryStream();
            using var stdin = Console.OpenStandardInput();
            stdin.CopyTo(ms);
            data = ms.ToArray();
        }
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.WriteFile(args[1], data, 0x1A4);
        return 0;
    }

    private static int CmdMkdir(string[] args)
    {
        if (args.Length != 2) throw new ArgumentException("usage: mkdir <image> <path>");
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.Mkdir(args[1], 0x1ED);
        return 0;
    }

    private static int CmdRm(string[] args)
    {
        if (args.Length != 2) throw new ArgumentException("usage: rm <image> <path>");
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.Remove(args[1]);
        return 0;
    }

    private static int CmdMv(string[] args)
    {
        if (args.Length != 3) throw new ArgumentException("usage: mv <image> <oldpath> <newpath>");
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.Rename(args[1], args[2]);
        return 0;
    }

    private static int CmdTruncate(string[] args)
    {
        if (args.Length != 3) throw new ArgumentException("usage: truncate <image> <path> <size>");
        ulong size = ulong.Parse(args[2], CultureInfo.InvariantCulture);
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.Truncate(args[1], size);
        return 0;
    }

    private static int CmdSymlink(string[] args)
    {
        if (args.Length != 3) throw new ArgumentException("usage: symlink <image> <target> <linkpath>");
        using var dev = BlockDeviceFactory.Open(args[0], readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.Symlink(args[1], args[2]);
        return 0;
    }

    private static int CmdMount(string[] args)
    {
        bool ro = false;
        bool syncMode = false;
        bool debug = false;
        string volName = string.Empty;
        string readyFile = string.Empty;
        string stopFile = string.Empty;
        var pos = new List<string>();

        static bool TryFlagVal(string[] a, ref int i, string shortName, string longName, out string value)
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

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-ro" or "--ro") ro = true;
            else if (a is "-sync" or "--sync") syncMode = true;
            else if (a is "-debug" or "--debug") debug = true;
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
            throw new ArgumentException("usage: mount [-ro] [-sync] [-ready-file PATH] [-stop-file PATH] [-volname NAME] [-debug] <image-or-dev> [mountpoint]");

        string src = pos[0];
        string mountPoint = pos.Count == 2 ? pos[1] : string.Empty;

        using var dev = BlockDeviceFactory.Open(src, readOnly: ro);
        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = syncMode });
        using var host = WinFspHost.Mount(fs, dev, new WinFspMountOptions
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
