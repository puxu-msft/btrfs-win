package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

func round3f(v float64) float64 { return math.Round(v*1000) / 1000 }
func round2f(v float64) float64 { return math.Round(v*100) / 100 }

func randomHex16() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func configSummaryFields(fs *btrfs.FS, host *winfsp.Host) map[string]any {
	opts := fs.Options()
	sb := fs.Superblock()
	flushMs := int64(-1)
	if opts.BackgroundFlushInterval > 0 {
		flushMs = opts.BackgroundFlushInterval.Milliseconds()
	}
	var fit any
	if host.EffectiveFileInfoTimeoutMs() == btrfs.FileInfoTimeoutInfinite {
		fit = "infinite"
	} else {
		fit = host.EffectiveFileInfoTimeoutMs()
	}
	fields := map[string]any{
		"profile":              btrfs.TuningProfileName(opts.Profile),
		"post_sb_sync":         btrfs.PostSbSyncModeName(opts.PostSbSync),
		"compression":          btrfs.CompressionName(opts.Compression),
		"csum":                 btrfs.CsumTypeName(sb.CsumType),
		"dirty_mb":             round2f(float64(opts.DirtyFlushThresholdBytes) / (1024 * 1024)),
		"backpressure_mb":      round2f(float64(opts.EffectiveBackpressureBytes()) / (1024 * 1024)),
		"flush_interval_ms":    flushMs,
		"node_cache_capacity":  opts.NodeCacheCapacity,
		"file_info_timeout_ms": fit,
		"degraded":             fs.Degraded(),
		"degraded_rw":          fs.DegradedRW(),
		"ads_layout":           btrfs.AdsLayoutName(host.EffectiveAdsLayout()),
		"live_upgrade_active":  host.LiveUpgradeActive(),
	}
	for k, v := range host.UidMap().EventLogFields() {
		fields[k] = v
	}
	return fields
}

func openEngineFromConfig(cfg winfsp.LiveUpgradeMountConfig, evLog *btrfs.EventLog) (*btrfs.DeviceSet, *btrfs.FS, float64, float64, error) {
	openRO := cfg.ReadOnly || (cfg.Degraded && !cfg.DegradedRW)
	vhdxT0 := time.Now()
	ds, sb, err := btrfs.OpenDeviceSetFull(cfg.DeviceSpec, cfg.ScanDir, openRO, vhdx.OpenOptions{
		EnableWriteLog: !openRO && cfg.VhdxLog,
	}, cfg.Part)
	vhdxOpenMs := float64(time.Since(vhdxT0).Nanoseconds()) / 1e6
	if err != nil {
		return nil, nil, vhdxOpenMs, 0, err
	}

	fsT0 := time.Now()
	fs, err := btrfs.OpenDeviceSetWithFSOptions(ds, sb, cfg.BuildFSOptions(evLog))
	if err != nil {
		_ = ds.Close()
		return nil, nil, vhdxOpenMs, 0, err
	}
	if cfg.Subvol != "" {
		svID, err := fs.ResolveSubvolSpec(cfg.Subvol)
		if err != nil {
			_ = fs.Close()
			_ = ds.Close()
			return nil, nil, vhdxOpenMs, 0, err
		}
		if err := fs.SetMountRootSubvol(svID); err != nil {
			_ = fs.Close()
			_ = ds.Close()
			return nil, nil, vhdxOpenMs, 0, err
		}
	}
	fsOpenMs := float64(time.Since(fsT0).Nanoseconds()) / 1e6
	return ds, fs, vhdxOpenMs, fsOpenMs, nil
}

func cmdMount(args []string) error {
	fl := flag.NewFlagSet("mount", flag.ContinueOnError)
	ro := fl.Bool("ro", false, "mount read-only")
	degraded := fl.Bool("degraded", false, "allow mounting with missing RAID member devices (forces read-only unless -degraded-rw is also set)")
	degradedRW := fl.Bool("degraded-rw", false, "explicitly allow degraded read-write mount when all chunks satisfy RAID profile redundancy")
	syncMode := fl.Bool("sync", false, "commit every write synchronously (disables writeback coalescing)")
	discardMode := fl.Bool("discard", false, "enable online discard/TRIM of freed extents after commit")
	vhdxLog := fl.Bool("vhdx-log", false, "opt-in: enable [MS-VHDX] metadata log journaling on BAT updates (default off)")
	part := fl.Int("part", 0, "1-based partition index (0 = auto-detect)")
	uncPrefix := fl.String("unc", "", "mount as WinFsp.Net UNC share prefix (e.g. \\btrfs\\share; drive letter optional)")
	subvolSpec := fl.String("subvol", "", "mount specified subvolume ID or path as Windows root \\")
	hideDotFiles := fl.Bool("hide-dot-files", false, "set FILE_ATTRIBUTE_HIDDEN on dot-prefixed entries (excluding . and ..)")
	caseSensitive := fl.Bool("case-sensitive", false, "enable strict case-sensitive lookup (VolFlagCaseSensitiveSearch)")
	enableStreams := fl.Bool("streams", true, "enable NTFS Alternate Data Streams (default on; use -no-streams to disable)")
	noStreams := fl.Bool("no-streams", false, "disable NTFS Alternate Data Streams")
	adsLayoutStr := fl.String("ads-layout", "default", "ADS xattr layout: default (user.ads.<stream>) | winbtrfs (user.<stream>)")
	enableACL := fl.Bool("acl", false, "opt-in (default off): enable persistent NT ACLs backed by security.NTACL xattr")
	uidStr := fl.String("uid", "", "optional default Linux inode UID (uint32; overrides -uid-map default_uid)")
	gidStr := fl.String("gid", "", "optional default Linux inode GID (uint32; overrides -uid-map default_gid)")
	uidMapPath := fl.String("uid-map", "", "optional JSON/TOML file for bidirectional Windows SID <-> Linux UID/GID mapping")
	compressStr := fl.String("compress", "none", "transparent write compression: none|zlib|zstd|lzo")
	profileStr := fl.String("profile", "", "Layer 2 tuning profile: default|hdd|ssd|low-mem")
	postSbSyncStr := fl.String("post-sb-sync", "always", "post-superblock sync policy: always|on-flush")
	volName := fl.String("volname", "", "override Windows volume label")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	debugLog := fl.Bool("debug", false, "enable WinFsp debug log")
	readyFile := fl.String("ready-file", "", "write effective mountpoint to this file once mounted")
	stopFile := fl.String("stop-file", "", "unmount cleanly and exit when this file appears")

	// Layer 2 tuning & Layer 3 observability + Option D live upgrade flags
	metricsFile := fl.String("metrics-file", "", "periodically write atomic metrics.json snapshot to PATH")
	metricsIntervalSec := fl.Int("metrics-interval-sec", 5, "metrics snapshot write interval in seconds")
	eventLogPath := fl.String("event-log", "", "append low-frequency JSONL operational events to PATH")
	flushIntervalMs := fl.Int("flush-interval-ms", 0, "background writeback flush interval in ms (0 = profile default)")
	dirtyMB := fl.Int("dirty-mb", 0, "dirty writeback flush threshold in MiB (0 = profile default)")
	backpressureMB := fl.Int("backpressure-mb", 0, "writeback high-watermark backpressure in MiB (0 = profile default)")
	nodeCacheNodes := fl.Int("node-cache-nodes", 0, "B-tree LRU node cache capacity in nodes (0 = profile default)")
	compCacheMB := fl.Int("comp-cache-mb", 0, "decompressed extent cache capacity in MiB (0 = profile default)")
	stagedMaxOps := fl.Int("staged-max-ops", 0, "max staged metadata ops before auto-commit (0 = profile default)")
	stagedMaxDirtyNodes := fl.Int("staged-max-dirty-nodes", 0, "max staged dirty tree nodes before auto-commit (0 = profile default)")
	stagedMaxDelayedRefs := fl.Int("staged-max-delayed-refs", 0, "max staged delayed refs before auto-commit (0 = profile default)")
	fileInfoTimeoutStr := fl.String("file-info-timeout-ms", "", "WinFsp FileInfoTimeout in ms or 'infinite' (empty = profile default)")
	caseCacheDirs := fl.Int("case-cache-dirs", 0, "max directories in WinFspDirCaseCache (0 = profile default)")
	caseCacheEntries := fl.Int("case-cache-entries", 0, "max total entries in WinFspDirCaseCache (0 = profile default)")
	controlPipe := fl.String("control-pipe", "", "named pipe for Option D live upgrade control")
	upgradePipe := fl.String("upgrade-pipe", "", "alias for -control-pipe")
	takeoverPipe := fl.String("takeover-pipe", "", "internal: start prewarmed standby waiting on takeover pipe")
	noLiveUpgrade := fl.Bool("no-live-upgrade", false, "disable Option D custom OVERLAPPED dispatcher")

	if err := fl.Parse(args); err != nil {
		return err
	}

	if *takeoverPipe != "" {
		return runTakeoverStandby(*takeoverPipe)
	}

	rest := fl.Args()
	if len(rest) < 1 || len(rest) > 2 {
		return fmt.Errorf("usage: mount [-ro] [-sync] [-discard] [-vhdx-log] [-part N] [-unc \\btrfs\\share] [-subvol ID|PATH] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-ads-layout default|winbtrfs] [-acl] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-volname NAME] [-scan-dir DIR] [-ready-file PATH] [-stop-file PATH] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-control-pipe NAME] [-no-live-upgrade] [-debug] <devices> [mountpoint]")
	}

	compAlgo, err := btrfs.ParseCompression(*compressStr)
	if err != nil {
		return err
	}
	prof, err := btrfs.ParseTuningProfile(*profileStr)
	if err != nil {
		return err
	}
	postSbSyncMode, err := btrfs.ParsePostSbSyncMode(*postSbSyncStr)
	if err != nil {
		return err
	}
	adsLayout, err := btrfs.ParseAdsLayout(*adsLayoutStr)
	if err != nil {
		return err
	}
	var defaultUID, defaultGID *uint32
	if strings.TrimSpace(*uidStr) != "" {
		v, perr := strconv.ParseUint(strings.TrimSpace(*uidStr), 10, 32)
		if perr != nil {
			return fmt.Errorf("mount: invalid -uid %q (expected uint32)", *uidStr)
		}
		u := uint32(v)
		defaultUID = &u
	}
	if strings.TrimSpace(*gidStr) != "" {
		v, perr := strconv.ParseUint(strings.TrimSpace(*gidStr), 10, 32)
		if perr != nil {
			return fmt.Errorf("mount: invalid -gid %q (expected uint32)", *gidStr)
		}
		g := uint32(v)
		defaultGID = &g
	}
	// Fail-closed pre-validation of -uid-map before opening devices.
	if _, merr := winfsp.LoadUidMap(*uidMapPath, defaultUID, defaultGID); merr != nil {
		return merr
	}
	var fileInfoTimeout *uint32
	if strings.TrimSpace(*fileInfoTimeoutStr) != "" {
		v, err := winfsp.ParseFileInfoTimeoutMs(*fileInfoTimeoutStr)
		if err != nil {
			return err
		}
		fileInfoTimeout = &v
	}

	src := rest[0]
	mountPoint := ""
	if len(rest) == 2 {
		mountPoint = rest[1]
	}
	effCtrlPipe := strings.TrimSpace(*controlPipe)
	if effCtrlPipe == "" {
		effCtrlPipe = strings.TrimSpace(*upgradePipe)
	}
	mis := *metricsIntervalSec
	if mis < 1 {
		mis = 1
	}

	if *ro && *degradedRW {
		return fmt.Errorf("mount: -ro and -degraded-rw are mutually exclusive")
	}
	effectiveDegraded := *degraded || *degradedRW
	effectiveROCfg := *ro || (effectiveDegraded && !*degradedRW)

	cfg := winfsp.LiveUpgradeMountConfig{
		DeviceSpec:             src,
		ScanDir:                *scanDir,
		Part:                   *part,
		MountPoint:             mountPoint,
		VolumeName:             *volName,
		UncPrefix:              *uncPrefix,
		Subvol:                 *subvolSpec,
		ReadOnly:               effectiveROCfg,
		Degraded:               effectiveDegraded,
		DegradedRW:             *degradedRW,
		SyncMode:               *syncMode,
		Discard:                *discardMode,
		VhdxLog:                *vhdxLog,
		HideDotFiles:           *hideDotFiles,
		CaseSensitive:          *caseSensitive,
		EnableStreams:          *enableStreams && !*noStreams,
		AdsLayout:              btrfs.AdsLayoutName(adsLayout),
		EnableACL:              *enableACL,
		DefaultUid:             defaultUID,
		DefaultGid:             defaultGID,
		UidMapPath:             strings.TrimSpace(*uidMapPath),
		DebugLog:               *debugLog,
		Compression:            compAlgo,
		ControlPipe:            effCtrlPipe,
		ReadyFile:              *readyFile,
		StopFile:               *stopFile,
		MetricsFile:            *metricsFile,
		MetricsIntervalSec:     mis,
		FlushIntervalMs:        *flushIntervalMs,
		DirtyMB:                *dirtyMB,
		Profile:                btrfs.TuningProfileName(prof),
		PostSbSync:             btrfs.PostSbSyncModeName(postSbSyncMode),
		BackpressureMB:         *backpressureMB,
		NodeCacheNodes:         *nodeCacheNodes,
		CompCacheMB:            *compCacheMB,
		StagedMaxOps:           *stagedMaxOps,
		StagedMaxDirtyNodes:    *stagedMaxDirtyNodes,
		StagedMaxDelayedRefs:   *stagedMaxDelayedRefs,
		FileInfoTimeoutMs:      fileInfoTimeout,
		DirCaseCacheMaxDirs:    *caseCacheDirs,
		DirCaseCacheMaxEntries: *caseCacheEntries,
		EventLog:               *eventLogPath,
	}

	return runMountFromConfig(cfg, !*noLiveUpgrade)
}

func runMountFromConfig(cfg winfsp.LiveUpgradeMountConfig, enableLiveUpgrade bool) error {
	// Fail-closed validation of UID/GID mapping before opening disk images or creating WinFsp host.
	preloadedUidMap, err := winfsp.LoadUidMap(cfg.UidMapPath, cfg.DefaultUid, cfg.DefaultGid)
	if err != nil {
		return err
	}

	evLog := btrfs.TryCreateEventLog(cfg.EventLog)
	ds, fs, _, _, err := openEngineFromConfig(cfg, evLog)
	if err != nil {
		return err
	}

	effectiveRO := cfg.ReadOnly || fs.ReadOnly()
	if fs.ReadOnlyForced() {
		fmt.Fprintf(os.Stderr, "warning: forcing read-only mount (%s)\n", fs.ReadOnlyReason())
	}

	resolvedTimeout, maxDirs, maxEntries := cfg.ResolveWinFspTuning()

	host, err := winfsp.Mount(fs, ds.Primary(), winfsp.MountOptions{
		MountPoint:             cfg.MountPoint,
		UncPrefix:              cfg.UncPrefix,
		VolumeName:             cfg.VolumeName,
		ReadOnly:               effectiveRO,
		SyncMode:               cfg.SyncMode,
		HideDotFiles:           cfg.HideDotFiles,
		CaseSensitive:          cfg.CaseSensitive,
		DisableStreams:         !cfg.EnableStreams,
		AdsLayout:              cfg.EffectiveAdsLayout(),
		EnableACL:              cfg.EnableACL,
		DefaultUid:             cfg.DefaultUid,
		DefaultGid:             cfg.DefaultGid,
		UidMapPath:             cfg.UidMapPath,
		UidMap:                 preloadedUidMap,
		DebugLog:               cfg.DebugLog,
		FileInfoTimeoutMs:      resolvedTimeout,
		DirCaseCacheMaxDirs:    maxDirs,
		DirCaseCacheMaxEntries: maxEntries,
		EnableLiveUpgrade:      enableLiveUpgrade,
	})
	if err != nil {
		_ = fs.Close()
		_ = ds.Close()
		return err
	}

	effectiveMP := host.MountPoint()
	if effectiveMP == "" {
		effectiveMP = cfg.MountPoint
	}
	if enableLiveUpgrade && !host.LiveUpgradeActive() && host.LiveUpgradeFallbackReason() != "" {
		fmt.Fprintf(os.Stderr, "warning: live upgrade disabled (fallback to standard WinFsp dispatcher): %s\n", host.LiveUpgradeFallbackReason())
	}
	// Always keep the local control pipe active (even when live upgrade is disabled)
	// so online scrub/balance/discard RPC commands work on every mounted volume.
	if cfg.ControlPipe == "" {
		cfg.ControlPipe = winfsp.DefaultControlPipeName(effectiveMP)
	}
	cfg.MountPoint = effectiveMP

	return runMountedHostLoop(host, ds, fs, cfg, evLog, true, 0, nil)
}

func runTakeoverStandby(takeoverPipe string) error {
	// Prewarm WinFsp DLL, ABI gate, default SD, callback table, and JSON codecs outside freeze window.
	winfsp.PrewarmLiveUpgrade()

	var (
		payload          *winfsp.LiveUpgradeHandoffPayload
		standbyOverrides *winfsp.LiveUpgradeHandoffRequest
		ds               *btrfs.DeviceSet
		fs               *btrfs.FS
		host             *winfsp.Host
		evLog            *btrfs.EventLog
		standbyTimings   *winfsp.StandbyTakeoverTimings
	)

	for host == nil {
		pipe, err := winfsp.CreateControlPipeServer(takeoverPipe)
		if err != nil {
			return err
		}
		waitCtx, waitCancel := context.WithTimeout(context.Background(), 60*time.Second)
		err = pipe.WaitForConnection(waitCtx)
		waitCancel()
		if err != nil {
			_ = pipe.Close()
			return err
		}
		pipe.SetDeadline(time.Now().Add(30 * time.Second))

		for {
			recvT0 := time.Now()
			rawFrame, err := winfsp.ReadControlFrameBytes(pipe)
			recvMs := float64(time.Since(recvT0).Nanoseconds()) / 1e6
			if err != nil || rawFrame == nil {
				break
			}

			tab := bytes.IndexByte(rawFrame[:min(len(rawFrame), 32)], '\t')
			cmd := string(rawFrame)
			if tab >= 0 {
				cmd = string(rawFrame[:tab])
			}

			switch cmd {
			case "PING":
				_ = winfsp.WriteControlFrame(pipe, fmt.Sprintf("OK\t%d", os.Getpid()))
			case "OVERRIDES":
				var ovBytes []byte
				if tab >= 0 {
					ovBytes = rawFrame[tab+1:]
				}
				if ov, uerr := winfsp.UnmarshalHandoffRequest(ovBytes); uerr == nil {
					confirmedPostSbSync := btrfs.PostSbSyncModeName(btrfs.PostSbSyncAlways)
					if ov.OverridePostSbSync != nil && strings.TrimSpace(*ov.OverridePostSbSync) != "" {
						parsedMode, perr := btrfs.ParsePostSbSyncMode(*ov.OverridePostSbSync)
						if perr != nil {
							_ = winfsp.WriteControlFrame(pipe, "ERR\t"+strings.ReplaceAll(perr.Error(), "\n", " "))
							continue
						}
						confirmedPostSbSync = btrfs.PostSbSyncModeName(parsedMode)
						ov.OverridePostSbSync = &confirmedPostSbSync
					}
					standbyOverrides = ov
					_ = winfsp.WriteControlFrame(pipe, "OK\tpost_sb_sync="+confirmedPostSbSync)
				} else {
					_ = winfsp.WriteControlFrame(pipe, "ERR\t"+strings.ReplaceAll(uerr.Error(), "\n", " "))
				}
			case "QUIT":
				_ = winfsp.WriteControlFrame(pipe, "OK")
				_ = pipe.Close()
				return nil
			case "TAKEOVER":
				payloadBytes := int64(len(rawFrame))
				decT0 := time.Now()
				var body []byte
				if tab >= 0 {
					body = rawFrame[tab+1:]
				}
				p, derr := winfsp.UnmarshalHandoffPayload(body)
				decodeMs := float64(time.Since(decT0).Nanoseconds()) / 1e6
				rawFrame = nil

				var takeoverErr error
				if derr != nil {
					takeoverErr = derr
				} else {
					payload = p
					if payload.SimulateTakeoverFailure {
						takeoverErr = fmt.Errorf("Simulated takeover validation failure (-simulate-fail)")
					} else {
						cfg := payload.Config
						if standbyOverrides != nil {
							cfg = cfg.ApplyOverrides(standbyOverrides, payload.MountPoint)
							payload.Config = cfg
							if standbyOverrides.OverrideVolumeName != nil && *standbyOverrides.OverrideVolumeName != "" {
								payload.VolumeLabel = *standbyOverrides.OverrideVolumeName
							}
						}
						evLog = btrfs.TryCreateEventLog(cfg.EventLog)

						var vhdxMs, fsMs float64
						ds, fs, vhdxMs, fsMs, takeoverErr = openEngineFromConfig(cfg, evLog)
						if takeoverErr == nil {
							var impMs, thrMs float64
							host, impMs, thrMs, takeoverErr = winfsp.AttachForLiveTakeover(fs, ds.Primary(), payload)
							if takeoverErr == nil {
								standbyTimings = &winfsp.StandbyTakeoverTimings{
									StandbyRecvMs:          recvMs,
									StandbyDecodeMs:        decodeMs,
									StandbyVhdxOpenMs:      vhdxMs,
									StandbyFsOpenMs:        fsMs,
									StandbyImportHandlesMs: impMs,
									StandbyStartThreadsMs:  thrMs,
									PayloadBytes:           payloadBytes,
									HandlesTransferred:     len(payload.Handles),
								}
								okReply := fmt.Sprintf("OK\t%d", os.Getpid())
								if payload.RequestDetailedTiming {
									if tb, merr := winfsp.MarshalStandbyTimings(standbyTimings); merr == nil {
										okReply = fmt.Sprintf("OK\t%d\t%s", os.Getpid(), string(tb))
									}
								}
								if werr := winfsp.WriteControlFrame(pipe, okReply); werr != nil {
									// ACK delivery failed: immediately drain/detach our custom dispatcher
									// WITHOUT stopping the kernel volume, then close FS/VHDX so the active
									// process can safely roll back with zero split-brain dual-writer risk!
									_ = host.DrainForLiveHandoff()
									host.CompleteHandoffAndDetach()
									host = nil
									if fs != nil {
										_ = fs.Close()
										fs = nil
									}
									if ds != nil {
										_ = ds.Close()
										ds = nil
									}
									_ = pipe.Close()
									return fmt.Errorf("standby: failed to send takeover OK ACK (aborted takeover & released VHDX): %w", werr)
								}
								break
							}
						}
					}
				}

				if takeoverErr != nil {
					if host != nil {
						_ = host.DrainForLiveHandoff()
						host.CompleteHandoffAndDetach()
						host = nil
					}
					if fs != nil {
						_ = fs.Close()
						fs = nil
					}
					if ds != nil {
						_ = ds.Close()
						ds = nil
					}
					if payload != nil {
						winfsp.CloseDuplicatedTakeoverHandles(payload.VolumeHandle, payload.MountHandle)
					}
					msg := strings.NewReplacer("\r", " ", "\n", " ").Replace(takeoverErr.Error())
					_ = winfsp.WriteControlFrame(pipe, "ERR\t"+msg)
					_ = pipe.Close()
					return takeoverErr
				}
			default:
				_ = winfsp.WriteControlFrame(pipe, "ERR\tunknown takeover command")
			}

			if host != nil {
				break
			}
		}
		_ = pipe.Close()
	}

	finalCfg := payload.Config
	prevPid := payload.OldPid
	payload = nil
	return runMountedHostLoop(host, ds, fs, finalCfg, evLog, false, prevPid, standbyTimings)
}

func runMountedHostLoop(
	host *winfsp.Host,
	initialDS *btrfs.DeviceSet,
	initialFS *btrfs.FS,
	cfg winfsp.LiveUpgradeMountConfig,
	evLog *btrfs.EventLog,
	writeReadyFile bool,
	waitPrevPid int,
	takeoverTimings *winfsp.StandbyTakeoverTimings,
) error {
	sess := newMountSession(host, initialDS, initialFS, cfg, evLog)
	if writeReadyFile {
		sess.WriteReadyFile()
	}
	sess.LogStartupEvent(waitPrevPid, takeoverTimings)

	modeStr := "read-write (writeback)"
	if sess.ReadOnly() {
		if initialFS.ReadOnlyForced() {
			modeStr = fmt.Sprintf("read-only forced: %s", initialFS.ReadOnlyReason())
		} else {
			modeStr = "read-only"
		}
	} else if cfg.SyncMode {
		modeStr = "read-write (sync)"
	}
	pipeSuffix := ""
	if cfg.ControlPipe != "" {
		pipeSuffix = fmt.Sprintf(" [upgrade-pipe=%s]", cfg.ControlPipe)
	}
	fmt.Printf("Mounted %s at %s (%s, pid=%d)%s. Press Ctrl+C to unmount.\n", cfg.DeviceSpec, sess.MountPoint(), modeStr, os.Getpid(), pipeSuffix)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	exitCh := make(chan struct{})
	var exitOnce sync.Once
	triggerExit := func() {
		exitOnce.Do(func() { close(exitCh) })
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	go func() {
		select {
		case <-sigCh:
			fmt.Println("Unmounting...")
			triggerExit()
		case <-ctx.Done():
		}
	}()

	go func() {
		host.Wait()
		// Never trigger main exit (which cancels ctx) on a live handoff detach: the control-pipe
		// goroutine must finish writing and flushing the HANDOFF response frame first, then call
		// triggerExit() explicitly.
		if !sess.WasHandedOff() {
			triggerExit()
		}
	}()

	if cfg.StopFile != "" {
		go func() {
			ticker := time.NewTicker(50 * time.Millisecond)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
					if _, err := os.Stat(cfg.StopFile); err == nil {
						fmt.Println("Stop signal received, unmounting...")
						triggerExit()
						return
					}
				}
			}
		}()
	}

	if cfg.MetricsFile != "" {
		sess.WriteMetricsSnapshot()
		intervalSec := cfg.MetricsIntervalSec
		if intervalSec < 1 {
			intervalSec = 5
		}
		go func() {
			ticker := time.NewTicker(time.Duration(intervalSec) * time.Second)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
					sess.WriteMetricsSnapshot()
				}
			}
		}()
	}

	// Control pipe server for Option D STATUS / HANDOFF requests
	var ctrlWG sync.WaitGroup
	if cfg.ControlPipe != "" {
		ctrlWG.Add(1)
		go func() {
			defer ctrlWG.Done()
			if waitPrevPid > 0 {
				waitForProcessExit(waitPrevPid, 5*time.Second)
			}
			for ctx.Err() == nil && !sess.WasHandedOff() {
				srv, err := winfsp.CreateControlPipeServer(cfg.ControlPipe)
				if err != nil {
					select {
					case <-ctx.Done():
						return
					case <-time.After(50 * time.Millisecond):
						continue
					}
				}
				if err := srv.WaitForConnection(ctx); err != nil {
					_ = srv.Close()
					if ctx.Err() != nil {
						return
					}
					continue
				}
				// Bind cancellation ctx & read/write timeout so a stalled peer can never hang unmount/shutdown.
				srv.SetContext(ctx)
				srv.SetDeadline(time.Now().Add(15 * time.Second))
				msg, ok, err := winfsp.ReadControlFrame(srv)
				if err != nil || !ok {
					_ = srv.Close()
					continue
				}
				// Reset deadline for response write (HANDOFF may take up to 30s on massive handle tables).
				srv.SetDeadline(time.Now().Add(45 * time.Second))
				tab := strings.IndexByte(msg, '\t')
				cmd := msg
				arg := ""
				if tab >= 0 {
					cmd = msg[:tab]
					arg = msg[tab+1:]
				}
				switch cmd {
				case "STATUS":
					st := sess.BuildStatus(takeoverTimings)
					if b, merr := winfsp.MarshalStatusResponse(st); merr == nil {
						_ = winfsp.WriteControlFrame(srv, "OK\t"+string(b))
					}
				case "MAINT_START", "MAINT_STATUS", "MAINT_CANCEL":
					if reply, handled := winfsp.HandleMaintenanceControlCommand(sess.ActiveFS(), cmd, arg); handled {
						_ = winfsp.WriteControlFrame(srv, reply)
					}
				case "CASE_GET", "CASE_SET":
					if reply, handled := winfsp.HandleCaseSensitiveControlCommand(sess.ActiveHost(), cmd, arg); handled {
						_ = winfsp.WriteControlFrame(srv, reply)
					}
				case "HANDOFF":
					req, uerr := winfsp.UnmarshalHandoffRequest([]byte(arg))
					if uerr != nil {
						_ = writeControlResponseDetached(srv, "ERR\t"+uerr.Error(), 5*time.Second)
					} else {
						resp := sess.ExecuteLiveHandoff(req)
						if b, merr := winfsp.MarshalHandoffResponse(resp); merr == nil {
							// Detach response write from main exit ctx so concurrent Ctrl+C/stop-file or
							// handoff shutdown can NEVER abort delivery of the HANDOFF ACK to cmdUpgrade.
							_ = writeControlResponseDetached(srv, string(b), 5*time.Second)
						}
						if resp.Succeeded || sess.State() == mountSessionClosed {
							_ = srv.Close()
							triggerExit()
							return
						}
					}
				default:
					_ = winfsp.WriteControlFrame(srv, "ERR\tunknown control command")
				}
				_ = srv.Close()
			}
		}()
	}

	<-exitCh
	cancel()

	return sess.ShutdownOnUnmount(ctrlWG.Wait)
}

func cmdUpgrade(args []string) error {
	fl := flag.NewFlagSet("upgrade", flag.ContinueOnError)
	pipeName := fl.String("pipe", "", "control pipe name of the active mount")
	controlPipeAlias := fl.String("control-pipe", "", "alias for -pipe")
	mountPoint := fl.String("mount", "", "mount point (e.g. U:) to discover default control pipe")
	exePath := fl.String("exe", "", "target executable path (defaults to current executable)")
	volName := fl.String("volname", "", "override volume label")
	compressStr := fl.String("compress", "", "override compression: none|zlib|zstd|lzo")
	profileStr := fl.String("profile", "", "override Layer 2 tuning profile: default|hdd|ssd|low-mem")
	postSbSyncStr := fl.String("post-sb-sync", "", "override post-superblock sync policy: on-flush|always")
	metricsFile := fl.String("metrics-file", "", "override metrics.json output path")
	metricsInterval := fl.Int("metrics-interval-sec", 0, "override metrics interval in seconds")
	eventLogPath := fl.String("event-log", "", "override JSONL event log path")
	flushIntervalMs := fl.Int("flush-interval-ms", 0, "override background flush interval in ms")
	dirtyMB := fl.Int("dirty-mb", 0, "override dirty threshold in MiB")
	backpressureMB := fl.Int("backpressure-mb", 0, "override backpressure high watermark in MiB")
	nodeCacheNodes := fl.Int("node-cache-nodes", 0, "override node cache capacity in nodes")
	compCacheMB := fl.Int("comp-cache-mb", 0, "override compressed extent cache in MiB")
	stagedMaxOps := fl.Int("staged-max-ops", 0, "override max staged metadata ops")
	stagedMaxDirtyNodes := fl.Int("staged-max-dirty-nodes", 0, "override max staged dirty tree nodes")
	stagedMaxDelayedRefs := fl.Int("staged-max-delayed-refs", 0, "override max staged delayed refs")
	fileInfoTimeoutStr := fl.String("file-info-timeout-ms", "", "override FileInfoTimeout in ms or 'infinite'")
	caseCacheDirs := fl.Int("case-cache-dirs", 0, "override DirCaseCache max dirs")
	caseCacheEntries := fl.Int("case-cache-entries", 0, "override DirCaseCache max entries")
	uidStr := fl.String("uid", "", "override default Linux inode UID (uint32)")
	gidStr := fl.String("gid", "", "override default Linux inode GID (uint32)")
	uidMapPath := fl.String("uid-map", "", "override JSON/TOML SID <-> UID/GID mapping file path")
	statusOnly := fl.Bool("status", false, "query active mount status without upgrading")
	simulateFail := fl.Bool("simulate-fail", false, "inject takeover failure to test automatic rollback")
	timeoutSec := fl.Int("timeout-sec", 15, "handoff timeout in seconds")

	if err := fl.Parse(args); err != nil {
		return err
	}
	explicit := make(map[string]bool)
	fl.Visit(func(f *flag.Flag) { explicit[f.Name] = true })

	pos := fl.Args()
	mp := strings.TrimSpace(*mountPoint)
	if len(pos) == 1 && mp == "" {
		mp = pos[0]
	} else if len(pos) > 1 {
		return fmt.Errorf("upgrade: unexpected positional arguments: %v", pos)
	}

	effPipe := strings.TrimSpace(*pipeName)
	if effPipe == "" {
		effPipe = strings.TrimSpace(*controlPipeAlias)
	}
	if effPipe == "" {
		if mp == "" {
			return fmt.Errorf("usage: upgrade [-mount X: | -pipe NAME] [-exe PATH] [-volname NAME] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-status] [-simulate-fail] [-timeout-sec N]")
		}
		effPipe = winfsp.DefaultControlPipeName(mp)
	}

	ts := *timeoutSec
	if ts < 3 {
		ts = 3
	}
	timeout := time.Duration(ts) * time.Second

	// 1. Query active mount status
	stPipe, err := winfsp.ConnectControlPipeClient(effPipe, timeout)
	if err != nil {
		return fmt.Errorf("upgrade: connect control pipe %q: %w", effPipe, err)
	}
	stPipe.SetDeadline(time.Now().Add(timeout))
	if err := winfsp.WriteControlFrame(stPipe, "STATUS"); err != nil {
		_ = stPipe.Close()
		return err
	}
	stReply, ok, err := winfsp.ReadControlFrame(stPipe)
	_ = stPipe.Close()
	if err != nil || !ok || !strings.HasPrefix(stReply, "OK\t") {
		return fmt.Errorf("upgrade: STATUS failed on pipe %q: %q (%v)", effPipe, stReply, err)
	}
	status, err := winfsp.UnmarshalStatusResponse([]byte(stReply[3:]))
	if err != nil {
		return err
	}

	if *statusOnly {
		fb := ""
		if status.FallbackReason != "" {
			fb = fmt.Sprintf(` fallback=%q`, status.FallbackReason)
		}
		fmt.Printf("mount=%s pid=%d pipe=%s live_upgrade=%v open_handles=%d winfsp=0x%08x devices=%s%s\n",
			status.MountPoint, status.Pid, status.ControlPipe, status.LiveUpgradeActive,
			status.OpenHandles, status.WinFspServiceVersion, status.DeviceSpec, fb)
		return nil
	}

	if !status.LiveUpgradeActive {
		return fmt.Errorf("upgrade: live upgrade is not active on %s (pid=%d): %s", status.MountPoint, status.Pid, status.FallbackReason)
	}

	req := &winfsp.LiveUpgradeHandoffRequest{
		SimulateFailure: *simulateFail,
	}
	if explicit["volname"] {
		v := *volName
		req.OverrideVolumeName = &v
	}
	if explicit["compress"] {
		c, err := btrfs.ParseCompression(*compressStr)
		if err != nil {
			return err
		}
		req.OverrideCompression = &c
	}
	if explicit["profile"] {
		p, err := btrfs.ParseTuningProfile(*profileStr)
		if err != nil {
			return err
		}
		s := btrfs.TuningProfileName(p)
		req.OverrideProfile = &s
	}
	if explicit["post-sb-sync"] {
		m, err := btrfs.ParsePostSbSyncMode(*postSbSyncStr)
		if err != nil {
			return err
		}
		s := btrfs.PostSbSyncModeName(m)
		req.OverridePostSbSync = &s
	}
	if explicit["metrics-file"] {
		v := *metricsFile
		req.OverrideMetricsFile = &v
	}
	if explicit["metrics-interval-sec"] {
		v := max(1, *metricsInterval)
		req.OverrideMetricsIntervalSec = &v
	}
	if explicit["event-log"] {
		v := *eventLogPath
		req.OverrideEventLog = &v
	}
	if explicit["flush-interval-ms"] {
		v := max(100, *flushIntervalMs)
		req.OverrideFlushIntervalMs = &v
	}
	if explicit["dirty-mb"] {
		v := max(1, *dirtyMB)
		req.OverrideDirtyMB = &v
	}
	if explicit["backpressure-mb"] {
		v := max(1, *backpressureMB)
		req.OverrideBackpressureMB = &v
	}
	if explicit["node-cache-nodes"] {
		v := max(64, *nodeCacheNodes)
		req.OverrideNodeCacheNodes = &v
	}
	if explicit["comp-cache-mb"] {
		v := max(1, *compCacheMB)
		req.OverrideCompCacheMB = &v
	}
	if explicit["staged-max-ops"] {
		v := max(64, *stagedMaxOps)
		req.OverrideStagedMaxOps = &v
	}
	if explicit["staged-max-dirty-nodes"] {
		v := max(16, *stagedMaxDirtyNodes)
		req.OverrideStagedMaxDirtyNodes = &v
	}
	if explicit["staged-max-delayed-refs"] {
		v := max(64, *stagedMaxDelayedRefs)
		req.OverrideStagedMaxDelayedRefs = &v
	}
	if explicit["file-info-timeout-ms"] {
		v, err := winfsp.ParseFileInfoTimeoutMs(*fileInfoTimeoutStr)
		if err != nil {
			return err
		}
		req.OverrideFileInfoTimeoutMs = &v
	}
	if explicit["case-cache-dirs"] {
		v := max(1, *caseCacheDirs)
		req.OverrideDirCaseCacheMaxDirs = &v
	}
	if explicit["case-cache-entries"] {
		v := max(1, *caseCacheEntries)
		req.OverrideDirCaseCacheMaxEntries = &v
	}
	if explicit["uid"] {
		v, perr := strconv.ParseUint(strings.TrimSpace(*uidStr), 10, 32)
		if perr != nil {
			return fmt.Errorf("upgrade: invalid -uid %q (expected uint32)", *uidStr)
		}
		u := uint32(v)
		req.OverrideDefaultUid = &u
	}
	if explicit["gid"] {
		v, perr := strconv.ParseUint(strings.TrimSpace(*gidStr), 10, 32)
		if perr != nil {
			return fmt.Errorf("upgrade: invalid -gid %q (expected uint32)", *gidStr)
		}
		g := uint32(v)
		req.OverrideDefaultGid = &g
	}
	if explicit["uid-map"] {
		p := strings.TrimSpace(*uidMapPath)
		if p != "" {
			if _, merr := winfsp.LoadUidMap(p, req.OverrideDefaultUid, req.OverrideDefaultGid); merr != nil {
				return merr
			}
		}
		req.OverrideUidMapPath = &p
	}

	targetExe := strings.TrimSpace(*exePath)
	if targetExe == "" {
		self, err := os.Executable()
		if err != nil {
			return fmt.Errorf("upgrade: cannot determine current executable path: %w", err)
		}
		targetExe = self
	} else {
		if abs, err := filepath.Abs(targetExe); err == nil {
			targetExe = abs
		}
	}
	if _, err := os.Stat(targetExe); err != nil {
		return fmt.Errorf("upgrade: target executable not found: %s (%w)", targetExe, err)
	}

	// 2. Spawn detached standby process with bInheritHandles=false
	takeoverPipe := "btrfs-win-takeover-" + randomHex16()
	spawnedPid, err := winfsp.SpawnDetachedStandby(targetExe, "mount --takeover-pipe "+takeoverPipe)
	if err != nil {
		return err
	}
	req.TakeoverPipe = takeoverPipe

	pingPipe, err := winfsp.ConnectControlPipeClient(takeoverPipe, timeout)
	if err != nil {
		killProcessByPID(int(spawnedPid))
		return fmt.Errorf("upgrade: standby handshake connect failed: %w", err)
	}
	pingPipe.SetDeadline(time.Now().Add(timeout))
	if err := winfsp.WriteControlFrame(pingPipe, "PING"); err != nil {
		_ = pingPipe.Close()
		killProcessByPID(int(spawnedPid))
		return err
	}
	pingResp, ok, err := winfsp.ReadControlFrame(pingPipe)
	if err != nil || !ok || !strings.HasPrefix(pingResp, "OK\t") {
		_ = pingPipe.Close()
		killProcessByPID(int(spawnedPid))
		return fmt.Errorf("upgrade: standby PING failed: %q (%v)", pingResp, err)
	}
	standbyPid64, err := strconv.ParseUint(pingResp[3:], 10, 32)
	if err != nil {
		_ = pingPipe.Close()
		killProcessByPID(int(spawnedPid))
		return fmt.Errorf("upgrade: invalid standby pid %q: %w", pingResp[3:], err)
	}
	req.TargetPid = uint32(standbyPid64)

	expectedPostSbSync := resolveExpectedUpgradePostSbSync(req, status)
	if req.OverridePostSbSync == nil && expectedPostSbSync != "" {
		v := expectedPostSbSync
		req.OverridePostSbSync = &v
	}

	if err := sendAndValidateStandbyOverrides(pingPipe, req, expectedPostSbSync); err != nil {
		_ = pingPipe.Close()
		killProcessByPID(int(spawnedPid))
		return err
	}
	_ = pingPipe.Close()

	// 3. Instruct active mount process to drain, flush+close, handoff, and detach
	ctrlPipe, err := winfsp.ConnectControlPipeClient(effPipe, timeout)
	if err != nil {
		killProcessByPID(int(spawnedPid))
		return err
	}
	ctrlPipe.SetDeadline(time.Now().Add(timeout + 15*time.Second))
	reqBytes, err := winfsp.MarshalHandoffRequest(req)
	if err != nil {
		_ = ctrlPipe.Close()
		killProcessByPID(int(spawnedPid))
		return err
	}
	if err := winfsp.WriteControlFrame(ctrlPipe, "HANDOFF\t"+string(reqBytes)); err != nil {
		_ = ctrlPipe.Close()
		killProcessByPID(int(spawnedPid))
		return err
	}
	rawResp, ok, err := winfsp.ReadControlFrame(ctrlPipe)
	_ = ctrlPipe.Close()
	if err != nil || !ok {
		// HANDOFF was already sent to the old process: NEVER blindly kill spawnedPid because the
		// standby may have already taken over the live mount while the old process closed its pipe!
		if st, tookOver, activeOld := probeControlPipeOwnerAfterHandoffError(effPipe, int(standbyPid64), status.Pid, 4*time.Second); tookOver {
			oldExited := waitForProcessExit(status.Pid, 5*time.Second)
			var lt winfsp.StandbyTakeoverTimings
			if st.LastTakeover != nil {
				lt = *st.LastTakeover
			}
			fmt.Fprintf(os.Stderr, "warning: old mount process closed control pipe before HANDOFF response (%v), but verified standby pid=%d took over %s\n",
				err, st.Pid, st.MountPoint)
			fmt.Printf(
				"upgrade: OK mount=%s pid=%d->%d old_exited=%v handles_transferred=%d payload_bytes=%d "+
					"standby_recv_ms=%.2f standby_decode_ms=%.2f standby_vhdx_open_ms=%.2f standby_fs_open_ms=%.2f "+
					"standby_import_handles_ms=%.2f standby_start_threads_ms=%.2f recovered_after_pipe_eof=true exe=%q\n",
				status.MountPoint, status.Pid, st.Pid, oldExited, lt.HandlesTransferred, lt.PayloadBytes,
				lt.StandbyRecvMs, lt.StandbyDecodeMs, lt.StandbyVhdxOpenMs, lt.StandbyFsOpenMs,
				lt.StandbyImportHandlesMs, lt.StandbyStartThreadsMs, targetExe,
			)
			return nil
		} else if activeOld {
			// Confirmed old process rolled back and still owns the mount; safe to clean up failed standby.
			if !waitForProcessExit(int(spawnedPid), 2*time.Second) {
				killProcessByPID(int(spawnedPid))
			}
		}
		return fmt.Errorf("upgrade: old mount process closed control pipe without response (%v)", err)
	}
	resp, err := winfsp.UnmarshalHandoffResponse([]byte(rawResp))
	if err != nil {
		if st, tookOver, _ := probeControlPipeOwnerAfterHandoffError(effPipe, int(standbyPid64), status.Pid, 4*time.Second); tookOver {
			fmt.Fprintf(os.Stderr, "warning: malformed HANDOFF response (%v), but verified standby pid=%d took over %s\n",
				err, st.Pid, st.MountPoint)
			return nil
		}
		return err
	}

	if resp.Succeeded {
		oldExited := waitForProcessExit(resp.OldPid, 5*time.Second)
		if !resp.HasDetailedTimings {
			if newStPipe, cerr := winfsp.ConnectControlPipeClient(effPipe, 5*time.Second); cerr == nil {
				newStPipe.SetDeadline(time.Now().Add(5 * time.Second))
				if winfsp.WriteControlFrame(newStPipe, "STATUS") == nil {
					if r, ok, _ := winfsp.ReadControlFrame(newStPipe); ok && strings.HasPrefix(r, "OK\t") {
						if ns, uerr := winfsp.UnmarshalStatusResponse([]byte(r[3:])); uerr == nil && ns.LastTakeover != nil {
							lt := ns.LastTakeover
							resp.StandbyRecvMs = lt.StandbyRecvMs
							resp.StandbyDecodeMs = lt.StandbyDecodeMs
							resp.StandbyVhdxOpenMs = lt.StandbyVhdxOpenMs
							resp.StandbyFsOpenMs = lt.StandbyFsOpenMs
							resp.StandbyImportHandlesMs = lt.StandbyImportHandlesMs
							resp.StandbyStartThreadsMs = lt.StandbyStartThreadsMs
							resp.PayloadBytes = lt.PayloadBytes
						}
					}
				}
				_ = newStPipe.Close()
			}
		}

		fmt.Printf(
			"upgrade: OK mount=%s pid=%d->%d old_exited=%v handles_transferred=%d payload_bytes=%d "+
				"drain_ms=%.2f flush_close_ms=%.2f export_handles_ms=%.2f serialize_ms=%.2f pipe_send_ms=%.2f "+
				"standby_recv_ms=%.2f standby_decode_ms=%.2f standby_vhdx_open_ms=%.2f standby_fs_open_ms=%.2f "+
				"standby_import_handles_ms=%.2f standby_start_threads_ms=%.2f takeover_ms=%.2f detach_ms=%.2f total_ms=%.2f exe=%q\n",
			status.MountPoint, resp.OldPid, resp.NewPid, oldExited, resp.HandlesTransferred, resp.PayloadBytes,
			resp.DrainMs, resp.FlushCloseMs, resp.ExportHandlesMs, resp.SerializeMs, resp.PipeSendMs,
			resp.StandbyRecvMs, resp.StandbyDecodeMs, resp.StandbyVhdxOpenMs, resp.StandbyFsOpenMs,
			resp.StandbyImportHandlesMs, resp.StandbyStartThreadsMs, resp.TakeoverMs, resp.DetachMs, resp.TotalMs, targetExe,
		)
		return nil
	}

	if !waitForProcessExit(int(spawnedPid), 3*time.Second) {
		killProcessByPID(int(spawnedPid))
	}
	outcome := "FAILED"
	if resp.RolledBack {
		outcome = "ROLLED_BACK"
	}
	return fmt.Errorf(
		"upgrade: %s mount=%s pid=%d handles_transferred=%d payload_bytes=%d "+
			"drain_ms=%.2f flush_close_ms=%.2f export_handles_ms=%.2f serialize_ms=%.2f pipe_send_ms=%.2f "+
			"takeover_ms=%.2f total_ms=%.2f reason=%q",
		outcome, status.MountPoint, resp.OldPid, resp.HandlesTransferred, resp.PayloadBytes,
		resp.DrainMs, resp.FlushCloseMs, resp.ExportHandlesMs, resp.SerializeMs, resp.PipeSendMs,
		resp.TakeoverMs, resp.TotalMs, resp.Error,
	)
}

// resolveExpectedUpgradePostSbSync determines the effective post_sb_sync policy that the target
// standby MUST confirm during OVERRIDES handshake (covering both explicit -post-sb-sync and
// inherited policy from the active mount, defaulting to "always").
func resolveExpectedUpgradePostSbSync(req *winfsp.LiveUpgradeHandoffRequest, status *winfsp.LiveUpgradeStatusResponse) string {
	if req != nil && req.OverridePostSbSync != nil && strings.TrimSpace(*req.OverridePostSbSync) != "" {
		if m, err := btrfs.ParsePostSbSyncMode(*req.OverridePostSbSync); err == nil {
			return btrfs.PostSbSyncModeName(m)
		}
		return strings.ToLower(strings.TrimSpace(*req.OverridePostSbSync))
	}
	if status != nil && strings.TrimSpace(status.PostSbSync) != "" {
		if m, err := btrfs.ParsePostSbSyncMode(status.PostSbSync); err == nil {
			return btrfs.PostSbSyncModeName(m)
		}
		return strings.ToLower(strings.TrimSpace(status.PostSbSync))
	}
	return btrfs.PostSbSyncModeName(btrfs.PostSbSyncAlways)
}

// validateStandbyOverridesAck checks that the standby process accepted OVERRIDES and replied
// with exact wire format "OK\tpost_sb_sync=<expected>" (byte-for-byte aligned across C#/Go/Zig),
// preventing silent downgrade to an older standby or mismatched post_sb_sync policy.
func validateStandbyOverridesAck(ack string, expectedPostSbSync string) error {
	if ack == "" {
		return fmt.Errorf("upgrade: standby returned empty OVERRIDES response")
	}
	if strings.HasPrefix(ack, "ERR\t") {
		return fmt.Errorf("upgrade: standby rejected OVERRIDES: %s", ack[4:])
	}
	if expectedPostSbSync != "always" && expectedPostSbSync != "on-flush" {
		return fmt.Errorf("upgrade: invalid expected post_sb_sync policy %q", expectedPostSbSync)
	}
	wantAck := "OK\tpost_sb_sync=" + expectedPostSbSync
	if ack != wantAck {
		return fmt.Errorf("upgrade: standby OVERRIDES ACK %q did not match required %q (target binary may be outdated or policy mismatched)", ack, wantAck)
	}
	return nil
}

// sendAndValidateStandbyOverrides always sends the resolved effective post_sb_sync policy
// ("always" or "on-flush", whether explicit or inherited from active STATUS) in OVERRIDES and
// strictly verifies standby replies exact "OK\tpost_sb_sync=<expected>" before HANDOFF.
func sendAndValidateStandbyOverrides(rw io.ReadWriter, req *winfsp.LiveUpgradeHandoffRequest, expectedPostSbSync string) error {
	if expectedPostSbSync != "always" && expectedPostSbSync != "on-flush" {
		return fmt.Errorf("upgrade: invalid expected post_sb_sync policy %q", expectedPostSbSync)
	}
	sendReq := *req
	v := expectedPostSbSync
	sendReq.OverridePostSbSync = &v
	ovBytes, err := winfsp.MarshalHandoffRequest(&sendReq)
	if err != nil {
		return fmt.Errorf("upgrade: marshal OVERRIDES: %w", err)
	}
	if err := winfsp.WriteControlFrame(rw, "OVERRIDES\t"+string(ovBytes)); err != nil {
		return fmt.Errorf("upgrade: send OVERRIDES failed: %w", err)
	}
	ack, ok, err := winfsp.ReadControlFrame(rw)
	if err != nil || !ok {
		return fmt.Errorf("upgrade: read OVERRIDES ACK failed (ok=%v): %w", ok, err)
	}
	return validateStandbyOverridesAck(ack, expectedPostSbSync)
}

// writeControlResponseDetached detaches the pipe connection from any parent cancellation context
// and writes msg with a bounded standalone deadline so HANDOFF replies are never aborted by
// concurrent main-loop shutdown.
func writeControlResponseDetached(srv *winfsp.ControlPipeConn, msg string, timeout time.Duration) error {
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	srv.SetContext(context.Background())
	srv.SetDeadline(time.Now().Add(timeout))
	return winfsp.WriteControlFrame(srv, msg)
}

// probeControlPipeOwnerAfterHandoffError polls STATUS on pipeName briefly after a HANDOFF response
// read failure to determine whether the standby already took over (tookOver=true) or the old process
// rolled back and still owns the mount (activeOld=true). Prevents cmdUpgrade from killing a live standby.
func probeControlPipeOwnerAfterHandoffError(
	pipeName string,
	standbyPid int,
	oldPid int,
	waitTimeout time.Duration,
) (st *winfsp.LiveUpgradeStatusResponse, tookOver bool, activeOld bool) {
	if waitTimeout <= 0 {
		waitTimeout = 4 * time.Second
	}
	deadline := time.Now().Add(waitTimeout)
	for time.Now().Before(deadline) {
		rem := time.Until(deadline)
		if rem <= 0 {
			break
		}
		connTimeout := min(rem, 500*time.Millisecond)
		p, err := winfsp.ConnectControlPipeClient(pipeName, connTimeout)
		if err != nil {
			time.Sleep(50 * time.Millisecond)
			continue
		}
		p.SetDeadline(time.Now().Add(min(time.Until(deadline), 1*time.Second)))
		werr := winfsp.WriteControlFrame(p, "STATUS")
		var reply string
		var ok bool
		var rerr error
		if werr == nil {
			reply, ok, rerr = winfsp.ReadControlFrame(p)
		}
		_ = p.Close()
		if werr == nil && rerr == nil && ok && strings.HasPrefix(reply, "OK\t") {
			if parsed, uerr := winfsp.UnmarshalStatusResponse([]byte(reply[3:])); uerr == nil {
				if parsed.Pid == standbyPid {
					return parsed, true, false
				}
				if parsed.Pid == oldPid {
					return parsed, false, true
				}
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	return nil, false, false
}
