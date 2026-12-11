package main

import (
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/puxu/btrfs-win/go/pkg/launcher"
)

func cmdLauncher(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: launcher <validate|export-reg|register|unregister|status|run> [flags] [args...]")
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]
	switch sub {
	case "validate":
		return cmdLauncherValidate(rest)
	case "export-reg":
		return cmdLauncherExportReg(rest)
	case "register":
		return cmdLauncherRegister(rest)
	case "unregister":
		return cmdLauncherUnregister(rest)
	case "status":
		return cmdLauncherStatus(rest)
	case "run":
		return cmdLauncherRun(rest)
	default:
		return fmt.Errorf("unknown launcher subcommand %q (expected validate|export-reg|register|unregister|status|run)", args[0])
	}
}

func printManifestSummary(m *launcher.NormalizedManifest) {
	fmt.Printf("Launcher Manifest OK: version=%d mounts=%d\n", m.Version, len(m.Mounts))
	for _, mt := range m.Mounts {
		mp := mt.MountPoint
		if mp == "" {
			mp = "(auto)"
		}
		unc := mt.Unc
		if unc == "" {
			unc = "-"
		}
		fmt.Printf("  - name=%s devices=%q mountPoint=%s unc=%s readOnly=%v degraded=%v adsLayout=%s streams=%v acl=%v caseSensitive=%v compress=%s profile=%s postSbSync=%s vhdxLog=%v part=%d",
			mt.Name, mt.Devices, mp, unc, mt.ReadOnly, mt.Degraded, mt.AdsLayout, mt.Streams, mt.ACL, mt.CaseSensitive, mt.Compress, mt.Profile, mt.PostSbSync, mt.VhdxLog, mt.Part)
		if mt.Subvol != "" {
			fmt.Printf(" subvol=%q", mt.Subvol)
		}
		if mt.Uid != nil {
			fmt.Printf(" uid=%d", *mt.Uid)
		}
		if mt.Gid != nil {
			fmt.Printf(" gid=%d", *mt.Gid)
		}
		if mt.UidMap != "" {
			fmt.Printf(" uidMap=%q", mt.UidMap)
		}
		if mt.ScanDir != "" {
			fmt.Printf(" scanDir=%q", mt.ScanDir)
		}
		if mt.MetricsFile != "" {
			fmt.Printf(" metricsFile=%q", mt.MetricsFile)
		}
		if mt.EventLog != "" {
			fmt.Printf(" eventLog=%q", mt.EventLog)
		}
		if mt.ControlPipe != "" {
			fmt.Printf(" controlPipe=%q", mt.ControlPipe)
		}
		fmt.Println()
	}
}

func cmdLauncherValidate(args []string) error {
	fl := flag.NewFlagSet("launcher validate", flag.ContinueOnError)
	configPath := fl.String("config", "", "path to JSON mount manifest (required)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if len(fl.Args()) != 0 || strings.TrimSpace(*configPath) == "" {
		return fmt.Errorf("usage: launcher validate -config <manifest.json>")
	}
	m, err := launcher.LoadAndValidateManifest(*configPath)
	if err != nil {
		return err
	}
	printManifestSummary(m)
	return nil
}

func cmdLauncherExportReg(args []string) error {
	fl := flag.NewFlagSet("launcher export-reg", flag.ContinueOnError)
	serviceName := fl.String("service", launcher.DefaultServiceName, "WinFsp.Launcher service name")
	configPath := fl.String("config", "", "path to JSON mount manifest (validated if provided)")
	exePath := fl.String("exe", "", "path to btrfs-win executable (defaults to current binary)")
	workDir := fl.String("workdir", "", "optional WorkDirectory registry value")
	security := fl.String("security", "", "optional WinFsp SDDL Security value (default omitted = LocalSystem & Administrators only)")
	outPath := fl.String("out", "", "optional output .reg file path (written as UTF-16LE with BOM)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if len(fl.Args()) != 0 {
		return fmt.Errorf("usage: launcher export-reg [-service btrfs-win] [-config <manifest.json>] [-exe <path>] [-workdir <dir>] [-security <sddl>] [-out <file>]")
	}

	if strings.TrimSpace(*configPath) != "" {
		if _, err := launcher.LoadAndValidateManifest(*configPath); err != nil {
			return err
		}
	}

	cfg, err := launcher.PrepareServiceRegConfig(*serviceName, *exePath, *configPath, *workDir, *security)
	if err != nil {
		return err
	}

	secDesc := "(omitted: WinFsp default LocalSystem + Administrators only)"
	if cfg.Security != "" {
		secDesc = cfg.Security
	}

	if strings.TrimSpace(*outPath) != "" {
		if _, err := launcher.WriteRegFileAtomic(*outPath, cfg); err != nil {
			return err
		}
		fmt.Printf("Exported WinFsp.Launcher registry file (UTF-16LE BOM): %s\n", *outPath)
		fmt.Printf("  key: %s\\%s\n", launcher.WinFspServicesFullRegPath, cfg.ServiceName)
		fmt.Printf("  Executable: %s\n", cfg.Executable)
		fmt.Printf("  CommandLine: %s\n", cfg.CommandLine)
		fmt.Printf("  JobControl: %d\n", cfg.JobControl)
		if cfg.WorkDirectory != "" {
			fmt.Printf("  WorkDirectory: %s\n", cfg.WorkDirectory)
		}
		fmt.Printf("  Security: %s\n", secDesc)
		return nil
	}

	text, err := launcher.ExportRegUTF8(cfg)
	if err != nil {
		return err
	}
	fmt.Print(text)
	fmt.Fprintf(os.Stderr, "\n# Summary: key=%s\\%s JobControl=%d Security=%s\n",
		launcher.WinFspServicesFullRegPath, cfg.ServiceName, cfg.JobControl, secDesc)
	return nil
}

func cmdLauncherRegister(args []string) error {
	fl := flag.NewFlagSet("launcher register", flag.ContinueOnError)
	serviceName := fl.String("service", launcher.DefaultServiceName, "WinFsp.Launcher service name")
	configPath := fl.String("config", "", "path to JSON mount manifest (required and validated)")
	exePath := fl.String("exe", "", "path to btrfs-win executable (defaults to current binary)")
	workDir := fl.String("workdir", "", "optional WorkDirectory registry value")
	security := fl.String("security", "", "optional WinFsp SDDL Security value (default omitted = LocalSystem & Administrators only)")
	confirm := fl.Bool("confirm", false, "explicitly confirm writing HKLM WinFsp.Launcher registry service entry")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if len(fl.Args()) != 0 {
		return fmt.Errorf("usage: launcher register [-service btrfs-win] [-config <manifest.json>] [-exe <path>] [-workdir <dir>] [-security <sddl>] [-confirm]")
	}

	cfg, err := launcher.PrepareServiceRegConfig(*serviceName, *exePath, *configPath, *workDir, *security)
	if err != nil {
		return err
	}
	if info, statErr := os.Stat(cfg.Executable); statErr != nil || info.IsDir() {
		return fmt.Errorf("launcher: executable not found: %s", cfg.Executable)
	}
	if strings.TrimSpace(*configPath) != "" {
		if _, err := launcher.LoadAndValidateManifest(cfg.ConfigPath); err != nil {
			return err
		}
	}

	mgr := launcher.DefaultManager()
	if err := mgr.Register(cfg, *confirm); err != nil {
		return err
	}
	fmt.Printf("Registered WinFsp.Launcher service: %s\\%s\n", launcher.WinFspServicesFullRegPath, cfg.ServiceName)
	fmt.Printf("  Executable: %s\n", cfg.Executable)
	fmt.Printf("  CommandLine: %s\n", cfg.CommandLine)
	fmt.Printf("  JobControl: %d\n", cfg.JobControl)
	return nil
}

func cmdLauncherUnregister(args []string) error {
	fl := flag.NewFlagSet("launcher unregister", flag.ContinueOnError)
	serviceName := fl.String("service", launcher.DefaultServiceName, "WinFsp.Launcher service name")
	confirm := fl.Bool("confirm", false, "explicitly confirm deleting HKLM WinFsp.Launcher registry service entry")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if len(fl.Args()) != 0 {
		return fmt.Errorf("usage: launcher unregister [-service btrfs-win] [-confirm]")
	}

	mgr := launcher.DefaultManager()
	existed, err := mgr.Unregister(*serviceName, *confirm)
	if err != nil {
		return err
	}
	if existed {
		fmt.Printf("Unregistered WinFsp.Launcher service: %s\\%s\n", launcher.WinFspServicesFullRegPath, *serviceName)
	} else {
		fmt.Printf("WinFsp.Launcher service %s\\%s was not registered.\n", launcher.WinFspServicesFullRegPath, *serviceName)
	}
	return nil
}

func cmdLauncherStatus(args []string) error {
	fl := flag.NewFlagSet("launcher status", flag.ContinueOnError)
	serviceName := fl.String("service", launcher.DefaultServiceName, "WinFsp.Launcher service name")
	configPath := fl.String("config", "", "optional path to JSON mount manifest to validate and summarize")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if len(fl.Args()) != 0 {
		return fmt.Errorf("usage: launcher status [-service btrfs-win] [-config <manifest.json>]")
	}

	mgr := launcher.DefaultManager()
	st, err := mgr.Status(*serviceName)
	if err != nil {
		return err
	}

	fmt.Println("WinFsp.Launcher Status:")
	fmt.Printf("  is_admin: %v\n", st.IsAdmin)
	fmt.Printf("  winfsp_launcher_service: installed=%v state=%s start_type=%s", st.LauncherService.Installed, st.LauncherService.State, st.LauncherService.StartType)
	if st.LauncherService.Error != "" {
		fmt.Printf(" error=%q", st.LauncherService.Error)
	}
	fmt.Println()
	fmt.Printf("  registry_key: %s\n", st.Registry.KeyPath)
	fmt.Printf("  registered: %v\n", st.Registry.Registered)
	if st.Registry.Registered {
		fmt.Printf("  Executable: %s\n", st.Registry.Executable)
		fmt.Printf("  CommandLine: %s\n", st.Registry.CommandLine)
		if st.Registry.HasJobControl {
			fmt.Printf("  JobControl: %d\n", st.Registry.JobControl)
		} else {
			fmt.Println("  JobControl: (default 1)")
		}
		if st.Registry.WorkDirectory != "" {
			fmt.Printf("  WorkDirectory: %s\n", st.Registry.WorkDirectory)
		}
		if st.Registry.Security != "" {
			fmt.Printf("  Security: %s\n", st.Registry.Security)
		} else {
			fmt.Println("  Security: (default: LocalSystem & Administrators only)")
		}
	}

	if strings.TrimSpace(*configPath) != "" {
		m, merr := launcher.LoadAndValidateManifest(*configPath)
		if merr != nil {
			return merr
		}
		printManifestSummary(m)
	}
	return nil
}

func cmdLauncherRun(args []string) error {
	fl := flag.NewFlagSet("launcher run", flag.ContinueOnError)
	configPath := fl.String("config", "", "path to JSON mount manifest (required)")
	readyFile := fl.String("ready-file", "", "override ready-file path")
	stopFile := fl.String("stop-file", "", "override stop-file path")
	noLiveUpgrade := fl.Bool("no-live-upgrade", false, "disable Option D live upgrade dispatcher")
	debugLog := fl.Bool("debug", false, "enable WinFsp debug log")
	if err := fl.Parse(args); err != nil {
		return err
	}
	pos := fl.Args()
	if strings.TrimSpace(*configPath) == "" || len(pos) < 1 || len(pos) > 2 {
		return fmt.Errorf("usage: launcher run -config <manifest.json> [-ready-file PATH] [-stop-file PATH] <profile_or_spec> [mountpoint]")
	}

	m, err := launcher.LoadAndValidateManifest(*configPath)
	if err != nil {
		return err
	}
	mpArg := ""
	if len(pos) == 2 {
		mpArg = pos[1]
	}
	resolved, err := launcher.ResolveProfileSpec(m, pos[0], mpArg)
	if err != nil {
		return err
	}

	cfg := resolved.ToLiveUpgradeMountConfig()
	if strings.TrimSpace(*readyFile) != "" {
		cfg.ReadyFile = *readyFile
	}
	if strings.TrimSpace(*stopFile) != "" {
		cfg.StopFile = *stopFile
	}
	if *debugLog {
		cfg.DebugLog = true
	}
	return runMountFromConfig(cfg, !*noLiveUpgrade)
}
