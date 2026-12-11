using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Launcher;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Cli;

internal static partial class Program
{
    private static int CmdAds(string[] rawArgs)
    {
        if (rawArgs.Length < 1)
            throw new ArgumentException("usage: ads <inspect|migrate> [flags] <devices>");

        string sub = rawArgs[0].Trim().ToLowerInvariant();
        string[] rest = rawArgs[1..];
        return sub switch
        {
            "inspect" => CmdAdsInspect(rest),
            "migrate" => CmdAdsMigrate(rest),
            _ => throw new ArgumentException($"unknown ads subcommand '{rawArgs[0]}' (expected inspect or migrate)"),
        };
    }

    private static int CmdAdsInspect(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        if (args.Length != 1 || args[0].StartsWith('-'))
            throw new ArgumentException("usage: ads inspect [-part N] [-scan-dir DIR] <devices>");

        using var devs = DeviceSet.Open(args[0], readOnly: true, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs);
        var rep = fs.InspectAdsLayout();

        Console.WriteLine("ADS Layout Inspection:");
        Console.WriteLine($"  subvolumes_scanned: {rep.SubvolumesScanned} (writable={rep.WritableSubvolumes}, readonly={rep.ReadOnlySubvolumes})");
        Console.WriteLine($"  inodes_with_ads: {rep.InodesWithAds}");
        Console.WriteLine($"  default_streams: {rep.DefaultStreams} (user.ads.<name>)");
        Console.WriteLine($"  winbtrfs_streams: {rep.WinBtrfsStreams} (user.<name>)");
        Console.WriteLine($"  reserved_user_xattrs: {rep.ReservedUserXattrs} (DOSATTRIB/EA/reparse/casesensitive)");
        Console.WriteLine($"  mixed_inodes: {rep.MixedInodes}");
        Console.WriteLine($"  conflicts: {rep.Conflicts}");
        Console.WriteLine($"  detected_layout: {rep.DetectedLayout}");

        foreach (var sv in rep.Subvols)
        {
            if (sv.DefaultStreams > 0 || sv.WinBtrfsStreams > 0 || sv.ReservedUserXattrs > 0 || sv.ReadOnly)
            {
                string mode = sv.ReadOnly ? "ro" : "rw";
                Console.WriteLine($"  subvol id={sv.SubvolId} path={sv.Path} mode={mode} inodes={sv.InodesWithAds} default={sv.DefaultStreams} winbtrfs={sv.WinBtrfsStreams} reserved={sv.ReservedUserXattrs} mixed={sv.MixedInodes} conflicts={sv.Conflicts}");
            }
        }
        const int maxShown = 32;
        for (int i = 0; i < rep.ConflictDetails.Count; i++)
        {
            if (i >= maxShown)
            {
                Console.WriteLine($"  ... and {rep.ConflictDetails.Count - maxShown} more conflict(s)");
                break;
            }
            var c = rep.ConflictDetails[i];
            Console.WriteLine($"  conflict: subvol={c.SubvolId} ({c.SubvolPath}) ino={c.Ino} {c.SourceKey} -> {c.TargetKey} ({c.Reason})");
        }
        return 0;
    }

    private static int CmdAdsMigrate(string[] rawArgs)
    {
        string[] args = ExtractCommonFlags(rawArgs, out string? scanDir, out int part);
        string toRaw = string.Empty;
        bool dryRun = false;
        string conflictRaw = "error";
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-dry-run" or "--dry-run") dryRun = true;
            else if (TryFlagVal(args, ref i, "-to", "--to", out string tv)) toRaw = tv;
            else if (TryFlagVal(args, ref i, "-conflict", "--conflict", out string cv)) conflictRaw = cv;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown ads migrate flag: {a}");
            else
                pos.Add(a);
        }

        if (string.IsNullOrWhiteSpace(toRaw) || pos.Count != 1)
            throw new ArgumentException("usage: ads migrate -to default|winbtrfs [-dry-run] [-conflict error|skip|overwrite] [-part N] [-scan-dir DIR] <devices>");

        AdsLayout targetLayout = AdsLayoutHelpers.ParseLayout(toRaw);
        AdsConflictPolicy conflictPolicy = AdsLayoutHelpers.ParseConflictPolicy(conflictRaw);

        using var devs = DeviceSet.Open(pos[0], readOnly: dryRun, scanDir: scanDir, part: part);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = !dryRun });
        var rep = fs.MigrateAdsLayout(new AdsMigrateOptions
        {
            TargetLayout = targetLayout,
            DryRun = dryRun,
            Conflict = conflictPolicy,
        });

        string modeTag = rep.DryRun ? "dry-run" : (rep.Committed ? "applied" : "no-op");
        Console.WriteLine($"ADS Layout Migration ({modeTag}):");
        Console.WriteLine($"  target_layout: {AdsLayoutHelpers.Format(rep.TargetLayout)}");
        Console.WriteLine($"  conflict_policy: {AdsLayoutHelpers.FormatConflictPolicy(rep.ConflictPolicy)}");
        Console.WriteLine($"  subvolumes_scanned: {rep.SubvolumesScanned} (writable={rep.WritableSubvolumes}, readonly_skipped={rep.ReadOnlySubvolsSkipped})");
        Console.WriteLine($"  inodes_modified: {rep.InodesModified}");
        Console.WriteLine($"  migrated: {rep.Migrated}");
        Console.WriteLine($"  deduplicated_identical: {rep.Deduplicated}");
        Console.WriteLine($"  overwritten_conflicts: {rep.Overwritten}");
        Console.WriteLine($"  skipped_conflicts: {rep.SkippedConflicts}");
        Console.WriteLine($"  reserved_preserved: {rep.ReservedPreserved}");
        Console.WriteLine($"  committed: {rep.Committed.ToString().ToLowerInvariant()}");

        foreach (var sv in rep.Subvols)
        {
            if (sv.SkippedReadOnly)
                Console.WriteLine($"  skipped readonly subvol id={sv.SubvolId} path={sv.Path} (untouched_streams={sv.UntouchedStreams}, reserved={sv.ReservedPreserved})");
            else if (sv.Migrated > 0 || sv.Deduplicated > 0 || sv.Overwritten > 0 || sv.SkippedConflicts > 0)
                Console.WriteLine($"  subvol id={sv.SubvolId} path={sv.Path} migrated={sv.Migrated} dedup={sv.Deduplicated} overwritten={sv.Overwritten} skipped_conflicts={sv.SkippedConflicts} reserved={sv.ReservedPreserved}");
        }
        const int maxShown = 32;
        for (int i = 0; i < rep.ConflictDetails.Count; i++)
        {
            if (i >= maxShown)
            {
                Console.WriteLine($"  ... and {rep.ConflictDetails.Count - maxShown} more conflict(s)");
                break;
            }
            var c = rep.ConflictDetails[i];
            Console.WriteLine($"  conflict: subvol={c.SubvolId} ({c.SubvolPath}) ino={c.Ino} {c.SourceKey} -> {c.TargetKey} ({c.Reason})");
        }
        return 0;
    }

    private static int CmdLauncher(string[] rawArgs)
    {
        if (rawArgs.Length < 1)
            throw new ArgumentException("usage: launcher <validate|export-reg|register|unregister|status|run> [flags] [args...]");

        string sub = rawArgs[0].Trim().ToLowerInvariant();
        string[] rest = rawArgs[1..];
        return sub switch
        {
            "validate" => CmdLauncherValidate(rest),
            "export-reg" => CmdLauncherExportReg(rest),
            "register" => CmdLauncherRegister(rest),
            "unregister" => CmdLauncherUnregister(rest),
            "status" => CmdLauncherStatus(rest),
            "run" => CmdLauncherRun(rest),
            _ => throw new ArgumentException($"unknown launcher subcommand '{rawArgs[0]}' (expected validate|export-reg|register|unregister|status|run)"),
        };
    }

    private static void PrintLauncherManifestSummary(NormalizedLauncherManifest m)
    {
        Console.WriteLine($"Launcher Manifest OK: version={m.Version} mounts={m.Mounts.Count}");
        foreach (var mt in m.Mounts)
        {
            string mp = string.IsNullOrEmpty(mt.MountPoint) ? "(auto)" : mt.MountPoint;
            string unc = string.IsNullOrEmpty(mt.Unc) ? "-" : mt.Unc;
            string line = $"  - name={mt.Name} devices=\"{mt.Devices}\" mountPoint={mp} unc={unc} " +
                $"readOnly={mt.ReadOnly.ToString().ToLowerInvariant()} degraded={mt.Degraded.ToString().ToLowerInvariant()} " +
                $"adsLayout={AdsLayoutHelpers.Format(mt.AdsLayout)} streams={mt.Streams.ToString().ToLowerInvariant()} " +
                $"acl={mt.Acl.ToString().ToLowerInvariant()} caseSensitive={mt.CaseSensitive.ToString().ToLowerInvariant()} " +
                $"compress={mt.Compress} profile={mt.Profile} postSbSync={mt.PostSbSync} " +
                $"vhdxLog={mt.VhdxLog.ToString().ToLowerInvariant()} part={mt.Part}";
            if (!string.IsNullOrEmpty(mt.Subvol)) line += $" subvol=\"{mt.Subvol}\"";
            if (mt.Uid.HasValue) line += $" uid={mt.Uid.Value}";
            if (mt.Gid.HasValue) line += $" gid={mt.Gid.Value}";
            if (!string.IsNullOrEmpty(mt.UidMap)) line += $" uidMap=\"{mt.UidMap}\"";
            if (!string.IsNullOrEmpty(mt.ScanDir)) line += $" scanDir=\"{mt.ScanDir}\"";
            if (!string.IsNullOrEmpty(mt.MetricsFile)) line += $" metricsFile=\"{mt.MetricsFile}\"";
            if (!string.IsNullOrEmpty(mt.EventLog)) line += $" eventLog=\"{mt.EventLog}\"";
            if (!string.IsNullOrEmpty(mt.ControlPipe)) line += $" controlPipe=\"{mt.ControlPipe}\"";
            Console.WriteLine(line);
        }
    }

    private static int CmdLauncherValidate(string[] args)
    {
        string configPath = string.Empty;
        for (int i = 0; i < args.Length; i++)
        {
            if (TryFlagVal(args, ref i, "-config", "--config", out string cp)) configPath = cp;
            else throw new ArgumentException($"unknown launcher validate argument: {args[i]}");
        }
        if (string.IsNullOrWhiteSpace(configPath))
            throw new ArgumentException("usage: launcher validate -config <manifest.json>");

        var m = LauncherManifestParser.LoadAndValidate(configPath);
        PrintLauncherManifestSummary(m);
        return 0;
    }

    private static int CmdLauncherExportReg(string[] args)
    {
        string serviceName = LauncherManifestParser.DefaultServiceName;
        string configPath = string.Empty;
        string exePath = string.Empty;
        string workDir = string.Empty;
        string security = string.Empty;
        string outPath = string.Empty;

        for (int i = 0; i < args.Length; i++)
        {
            if (TryFlagVal(args, ref i, "-service", "--service", out string sv)) serviceName = sv;
            else if (TryFlagVal(args, ref i, "-config", "--config", out string cp)) configPath = cp;
            else if (TryFlagVal(args, ref i, "-exe", "--exe", out string ep)) exePath = ep;
            else if (TryFlagVal(args, ref i, "-workdir", "--workdir", out string wd)) workDir = wd;
            else if (TryFlagVal(args, ref i, "-security", "--security", out string sec)) security = sec;
            else if (TryFlagVal(args, ref i, "-out", "--out", out string op)) outPath = op;
            else throw new ArgumentException($"unknown launcher export-reg argument: {args[i]}");
        }

        if (!string.IsNullOrWhiteSpace(configPath))
            _ = LauncherManifestParser.LoadAndValidate(configPath);

        var cfg = LauncherManager.PrepareRegConfig(serviceName, exePath, configPath, workDir, security);
        string secDesc = string.IsNullOrEmpty(cfg.Security)
            ? "(omitted: WinFsp default LocalSystem + Administrators only)"
            : cfg.Security;

        if (!string.IsNullOrWhiteSpace(outPath))
        {
            _ = LauncherManager.WriteRegFileAtomic(outPath, cfg);
            Console.WriteLine($"Exported WinFsp.Launcher registry file (UTF-16LE BOM): {outPath}");
            Console.WriteLine($"  key: {LauncherManager.WinFspServicesFullRegPath}\\{cfg.ServiceName}");
            Console.WriteLine($"  Executable: {cfg.Executable}");
            Console.WriteLine($"  CommandLine: {cfg.CommandLine}");
            Console.WriteLine($"  JobControl: {cfg.JobControl}");
            if (!string.IsNullOrEmpty(cfg.WorkDirectory))
                Console.WriteLine($"  WorkDirectory: {cfg.WorkDirectory}");
            Console.WriteLine($"  Security: {secDesc}");
            return 0;
        }

        Console.Write(LauncherManager.ExportRegText(cfg));
        Console.Error.WriteLine($"\n# Summary: key={LauncherManager.WinFspServicesFullRegPath}\\{cfg.ServiceName} JobControl={cfg.JobControl} Security={secDesc}");
        return 0;
    }

    private static int CmdLauncherRegister(string[] args)
    {
        string serviceName = LauncherManifestParser.DefaultServiceName;
        string configPath = string.Empty;
        string exePath = string.Empty;
        string workDir = string.Empty;
        string security = string.Empty;
        bool confirm = false;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-confirm" or "--confirm") confirm = true;
            else if (TryFlagVal(args, ref i, "-service", "--service", out string sv)) serviceName = sv;
            else if (TryFlagVal(args, ref i, "-config", "--config", out string cp)) configPath = cp;
            else if (TryFlagVal(args, ref i, "-exe", "--exe", out string ep)) exePath = ep;
            else if (TryFlagVal(args, ref i, "-workdir", "--workdir", out string wd)) workDir = wd;
            else if (TryFlagVal(args, ref i, "-security", "--security", out string sec)) security = sec;
            else throw new ArgumentException($"unknown launcher register argument: {a}");
        }

        var cfg = LauncherManager.PrepareRegConfig(serviceName, exePath, configPath, workDir, security);
        if (!File.Exists(cfg.Executable))
            throw new FileNotFoundException($"launcher: executable not found: {cfg.Executable}");
        if (!string.IsNullOrWhiteSpace(configPath))
            _ = LauncherManifestParser.LoadAndValidate(cfg.ConfigPath);

        var mgr = new LauncherManager();
        mgr.Register(cfg, confirm);
        Console.WriteLine($"Registered WinFsp.Launcher service: {LauncherManager.WinFspServicesFullRegPath}\\{cfg.ServiceName}");
        Console.WriteLine($"  Executable: {cfg.Executable}");
        Console.WriteLine($"  CommandLine: {cfg.CommandLine}");
        Console.WriteLine($"  JobControl: {cfg.JobControl}");
        return 0;
    }

    private static int CmdLauncherUnregister(string[] args)
    {
        string serviceName = LauncherManifestParser.DefaultServiceName;
        bool confirm = false;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-confirm" or "--confirm") confirm = true;
            else if (TryFlagVal(args, ref i, "-service", "--service", out string sv)) serviceName = sv;
            else throw new ArgumentException($"unknown launcher unregister argument: {a}");
        }

        var mgr = new LauncherManager();
        bool existed = mgr.Unregister(serviceName, confirm);
        if (existed)
            Console.WriteLine($"Unregistered WinFsp.Launcher service: {LauncherManager.WinFspServicesFullRegPath}\\{serviceName}");
        else
            Console.WriteLine($"WinFsp.Launcher service {LauncherManager.WinFspServicesFullRegPath}\\{serviceName} was not registered.");
        return 0;
    }

    private static int CmdLauncherStatus(string[] args)
    {
        string serviceName = LauncherManifestParser.DefaultServiceName;
        string configPath = string.Empty;

        for (int i = 0; i < args.Length; i++)
        {
            if (TryFlagVal(args, ref i, "-service", "--service", out string sv)) serviceName = sv;
            else if (TryFlagVal(args, ref i, "-config", "--config", out string cp)) configPath = cp;
            else throw new ArgumentException($"unknown launcher status argument: {args[i]}");
        }

        var mgr = new LauncherManager();
        var st = mgr.Status(serviceName);

        Console.WriteLine("WinFsp.Launcher Status:");
        Console.WriteLine($"  is_admin: {st.IsAdmin.ToString().ToLowerInvariant()}");
        string svcLine = $"  winfsp_launcher_service: installed={st.LauncherService.Installed.ToString().ToLowerInvariant()} state={st.LauncherService.State} start_type={st.LauncherService.StartType}";
        if (!string.IsNullOrEmpty(st.LauncherService.Error))
            svcLine += $" error=\"{st.LauncherService.Error}\"";
        Console.WriteLine(svcLine);
        Console.WriteLine($"  registry_key: {st.Registry.KeyPath}");
        Console.WriteLine($"  registered: {st.Registry.Registered.ToString().ToLowerInvariant()}");
        if (st.Registry.Registered)
        {
            Console.WriteLine($"  Executable: {st.Registry.Executable}");
            Console.WriteLine($"  CommandLine: {st.Registry.CommandLine}");
            Console.WriteLine(st.Registry.HasJobControl ? $"  JobControl: {st.Registry.JobControl}" : "  JobControl: (default 1)");
            if (!string.IsNullOrEmpty(st.Registry.WorkDirectory))
                Console.WriteLine($"  WorkDirectory: {st.Registry.WorkDirectory}");
            Console.WriteLine(!string.IsNullOrEmpty(st.Registry.Security)
                ? $"  Security: {st.Registry.Security}"
                : "  Security: (default: LocalSystem & Administrators only)");
        }

        if (!string.IsNullOrWhiteSpace(configPath))
        {
            var m = LauncherManifestParser.LoadAndValidate(configPath);
            PrintLauncherManifestSummary(m);
        }
        return 0;
    }

    private static int CmdLauncherRun(string[] args)
    {
        string configPath = string.Empty;
        string readyFile = string.Empty;
        string stopFile = string.Empty;
        bool enableLiveUpgrade = true;
        bool debug = false;
        var pos = new List<string>();

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a is "-no-live-upgrade" or "--no-live-upgrade") enableLiveUpgrade = false;
            else if (a is "-debug" or "--debug") debug = true;
            else if (TryFlagVal(args, ref i, "-config", "--config", out string cp)) configPath = cp;
            else if (TryFlagVal(args, ref i, "-ready-file", "--ready-file", out string rf)) readyFile = rf;
            else if (TryFlagVal(args, ref i, "-stop-file", "--stop-file", out string sf)) stopFile = sf;
            else if (a == "--")
            {
                for (int j = i + 1; j < args.Length; j++) pos.Add(args[j]);
                break;
            }
            else if (a.StartsWith('-'))
                throw new ArgumentException($"unknown launcher run flag: {a}");
            else
                pos.Add(a);
        }

        if (string.IsNullOrWhiteSpace(configPath) || pos.Count is < 1 or > 2)
            throw new ArgumentException("usage: launcher run -config <manifest.json> [-ready-file PATH] [-stop-file PATH] <profile_or_spec> [mountpoint]");

        var m = LauncherManifestParser.LoadAndValidate(configPath);
        string? mpArg = pos.Count == 2 ? pos[1] : null;
        var resolved = LauncherManifestParser.ResolveProfileSpec(m, pos[0], mpArg);
        var cfg = resolved.ToMountConfig();
        if (!string.IsNullOrWhiteSpace(readyFile)) cfg.ReadyFile = readyFile;
        if (!string.IsNullOrWhiteSpace(stopFile)) cfg.StopFile = stopFile;
        if (debug) cfg.DebugLog = true;

        return RunMountFromConfig(cfg, enableLiveUpgrade);
    }
}
