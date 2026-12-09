package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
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
	"sync/atomic"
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
	return map[string]any{
		"profile":              btrfs.TuningProfileName(opts.Profile),
		"post_sb_sync":         btrfs.PostSbSyncModeName(opts.PostSbSync),
		"compression":          btrfs.CompressionName(opts.Compression),
		"csum":                 btrfs.CsumTypeName(sb.CsumType),
		"dirty_mb":             round2f(float64(opts.DirtyFlushThresholdBytes) / (1024 * 1024)),
		"backpressure_mb":      round2f(float64(opts.EffectiveBackpressureBytes()) / (1024 * 1024)),
		"flush_interval_ms":    flushMs,
		"node_cache_capacity":  opts.NodeCacheCapacity,
		"file_info_timeout_ms": fit,
		"live_upgrade_active":  host.LiveUpgradeActive(),
	}
}

func openEngineFromConfig(cfg winfsp.LiveUpgradeMountConfig, evLog *btrfs.EventLog) (*btrfs.DeviceSet, *btrfs.FS, float64, float64, error) {
	vhdxT0 := time.Now()
	ds, sb, err := btrfs.OpenDeviceSetFull(cfg.DeviceSpec, cfg.ScanDir, cfg.ReadOnly, vhdx.OpenOptions{
		EnableWriteLog: !cfg.ReadOnly && cfg.VhdxLog,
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
	syncMode := fl.Bool("sync", false, "commit every write synchronously (disables writeback coalescing)")
	discardMode := fl.Bool("discard", false, "enable online discard/TRIM of freed extents after commit")
	vhdxLog := fl.Bool("vhdx-log", false, "opt-in: enable [MS-VHDX] metadata log journaling on BAT updates (default off)")
	part := fl.Int("part", 0, "1-based partition index (0 = auto-detect)")
	uncPrefix := fl.String("unc", "", "mount as WinFsp.Net UNC share prefix (e.g. \\btrfs\\share; drive letter optional)")
	subvolSpec := fl.String("subvol", "", "mount specified subvolume ID or path as Windows root \\")
	hideDotFiles := fl.Bool("hide-dot-files", false, "set FILE_ATTRIBUTE_HIDDEN on dot-prefixed entries (excluding . and ..)")
	caseSensitive := fl.Bool("case-sensitive", false, "enable strict case-sensitive lookup (VolFlagCaseSensitiveSearch)")
	enableStreams := fl.Bool("streams", true, "enable NTFS Alternate Data Streams backed by user.ads.* xattrs (default on; use -no-streams to disable)")
	noStreams := fl.Bool("no-streams", false, "disable NTFS Alternate Data Streams backed by user.ads.* xattrs")
	enableACL := fl.Bool("acl", false, "opt-in (default off): enable persistent NT ACLs backed by security.NTACL xattr")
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
		return fmt.Errorf("usage: mount [-ro] [-sync] [-discard] [-vhdx-log] [-part N] [-unc \\btrfs\\share] [-subvol ID|PATH] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-acl] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-volname NAME] [-scan-dir DIR] [-ready-file PATH] [-stop-file PATH] [-metrics-file PATH] [-metrics-interval-sec N] [-event-log PATH] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-control-pipe NAME] [-no-live-upgrade] [-debug] <devices> [mountpoint]")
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

	cfg := winfsp.LiveUpgradeMountConfig{
		DeviceSpec:             src,
		ScanDir:                *scanDir,
		Part:                   *part,
		MountPoint:             mountPoint,
		VolumeName:             *volName,
		UncPrefix:              *uncPrefix,
		Subvol:                 *subvolSpec,
		ReadOnly:               *ro,
		SyncMode:               *syncMode,
		Discard:                *discardMode,
		VhdxLog:                *vhdxLog,
		HideDotFiles:           *hideDotFiles,
		CaseSensitive:          *caseSensitive,
		EnableStreams:          *enableStreams && !*noStreams,
		EnableACL:              *enableACL,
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

	evLog := btrfs.TryCreateEventLog(cfg.EventLog)
	ds, fs, _, _, err := openEngineFromConfig(cfg, evLog)
	if err != nil {
		return err
	}

	effectiveRO := *ro || fs.ReadOnly()
	if fs.ReadOnlyForced() {
		fmt.Fprintf(os.Stderr, "warning: forcing read-only mount (%s)\n", fs.ReadOnlyReason())
	}

	resolvedTimeout, maxDirs, maxEntries := cfg.ResolveWinFspTuning()
	enableLiveUpgrade := !*noLiveUpgrade

	host, err := winfsp.Mount(fs, ds.Primary(), winfsp.MountOptions{
		MountPoint:             mountPoint,
		UncPrefix:              *uncPrefix,
		VolumeName:             *volName,
		ReadOnly:               effectiveRO,
		SyncMode:               *syncMode,
		HideDotFiles:           *hideDotFiles,
		CaseSensitive:          *caseSensitive,
		DisableStreams:         !cfg.EnableStreams,
		EnableACL:              *enableACL,
		DebugLog:               *debugLog,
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
		effectiveMP = mountPoint
	}
	if enableLiveUpgrade && !host.LiveUpgradeActive() && host.LiveUpgradeFallbackReason() != "" {
		fmt.Fprintf(os.Stderr, "warning: live upgrade disabled (fallback to standard WinFsp dispatcher): %s\n", host.LiveUpgradeFallbackReason())
	}
	if enableLiveUpgrade && host.LiveUpgradeActive() {
		if cfg.ControlPipe == "" {
			cfg.ControlPipe = winfsp.DefaultControlPipeName(effectiveMP)
		}
	} else {
		cfg.ControlPipe = ""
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
	var engineMu sync.Mutex
	activeDS := initialDS
	activeFS := initialFS

	effectiveMP := host.MountPoint()
	if effectiveMP == "" {
		effectiveMP = cfg.MountPoint
	}
	effectiveRO := cfg.ReadOnly || initialFS.ReadOnly()

	if writeReadyFile && cfg.ReadyFile != "" {
		metaBytes, _ := json.Marshal(struct {
			MountPoint     string `json:"mountPoint"`
			ReadOnly       bool   `json:"readOnly"`
			ReadOnlyForced bool   `json:"readOnlyForced"`
			ReadOnlyReason string `json:"readOnlyReason,omitempty"`
		}{
			MountPoint:     effectiveMP,
			ReadOnly:       effectiveRO,
			ReadOnlyForced: initialFS.ReadOnlyForced(),
			ReadOnlyReason: initialFS.ReadOnlyReason(),
		})
		content := effectiveMP + "\nMETA=" + string(metaBytes) + "\n"
		tmpReady := cfg.ReadyFile + ".tmp"
		if err := os.WriteFile(tmpReady, []byte(content), 0o600); err == nil {
			_ = os.Rename(tmpReady, cfg.ReadyFile)
		}
	}

	if evLog != nil {
		if takeoverTimings != nil {
			fields := configSummaryFields(initialFS, host)
			fields["mount_point"] = effectiveMP
			fields["device_spec"] = cfg.DeviceSpec
			fields["old_pid"] = waitPrevPid
			fields["handles_transferred"] = takeoverTimings.HandlesTransferred
			fields["payload_bytes"] = takeoverTimings.PayloadBytes
			fields["standby_recv_ms"] = round3f(takeoverTimings.StandbyRecvMs)
			fields["standby_decode_ms"] = round3f(takeoverTimings.StandbyDecodeMs)
			fields["standby_vhdx_open_ms"] = round3f(takeoverTimings.StandbyVhdxOpenMs)
			fields["standby_fs_open_ms"] = round3f(takeoverTimings.StandbyFsOpenMs)
			fields["standby_import_handles_ms"] = round3f(takeoverTimings.StandbyImportHandlesMs)
			fields["standby_start_threads_ms"] = round3f(takeoverTimings.StandbyStartThreadsMs)
			evLog.WriteEvent("takeover_completed", fields)
		} else {
			fields := configSummaryFields(initialFS, host)
			fields["mount_point"] = effectiveMP
			fields["device_spec"] = cfg.DeviceSpec
			fields["read_only"] = effectiveRO
			fields["vhdx_open_us"] = initialFS.Metrics().VhdxOpenNs.Load() / 1000
			fields["chunk_tree_load_us"] = initialFS.Metrics().ChunkTreeLoadNs.Load() / 1000
			fields["root_tree_load_us"] = initialFS.Metrics().RootTreeLoadNs.Load() / 1000
			evLog.WriteEvent("mount_started", fields)
		}
	}

	modeStr := "read-write (writeback)"
	if effectiveRO {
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
	fmt.Printf("Mounted %s at %s (%s, pid=%d)%s. Press Ctrl+C to unmount.\n", cfg.DeviceSpec, effectiveMP, modeStr, os.Getpid(), pipeSuffix)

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
		if !host.WasHandedOff() {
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

	// Periodic metrics.json writer
	var metricsPaused atomic.Bool
	var metricsWriting atomic.Bool
	writeMetricsSafe := func() {
		if cfg.MetricsFile == "" || metricsPaused.Load() {
			return
		}
		if !metricsWriting.CompareAndSwap(false, true) {
			return
		}
		defer metricsWriting.Store(false)
		engineMu.Lock()
		fSnap := activeFS
		dSnap := activeDS
		engineMu.Unlock()
		if metricsPaused.Load() || fSnap == nil || dSnap == nil {
			return
		}
		_ = btrfs.WriteMetricsSnapshotAtomic(cfg.MetricsFile, fSnap, dSnap, host.Metrics(), host.BuildMetricsConfigSnapshot())
	}

	if cfg.MetricsFile != "" {
		writeMetricsSafe()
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
					writeMetricsSafe()
				}
			}
		}()
	}

	executeLiveHandoff := func(req *winfsp.LiveUpgradeHandoffRequest) *winfsp.LiveUpgradeHandoffResponse {
		totalT0 := time.Now()
		if !host.LiveUpgradeActive() {
			return &winfsp.LiveUpgradeHandoffResponse{
				Succeeded: false,
				OldPid:    os.Getpid(),
				Error:     fmt.Sprintf("live upgrade not active (%s)", host.LiveUpgradeFallbackReason()),
			}
		}

		dupVol, dupMount, err := host.DuplicateKernelHandlesToProcess(req.TargetPid)
		if err != nil {
			return &winfsp.LiveUpgradeHandoffResponse{
				Succeeded: false,
				OldPid:    os.Getpid(),
				Error:     err.Error(),
			}
		}

		// Pause metrics writer while draining and closing VHDX.
		metricsPaused.Store(true)
		for metricsWriting.Load() {
			time.Sleep(time.Millisecond)
		}

		drainT0 := time.Now()
		if derr := host.DrainForLiveHandoff(); derr != nil {
			metricsPaused.Store(false)
			return &winfsp.LiveUpgradeHandoffResponse{
				Succeeded: false,
				OldPid:    os.Getpid(),
				Error:     fmt.Sprintf("drain failed: %v", derr),
			}
		}
		drainMs := float64(time.Since(drainT0).Nanoseconds()) / 1e6

		flushT0 := time.Now()
		var flushCloseErr error
		engineMu.Lock()
		if !effectiveRO && activeFS != nil {
			if serr := activeFS.Sync(); serr != nil {
				flushCloseErr = fmt.Errorf("fs.Sync: %w", serr)
			}
		}
		if flushCloseErr == nil && activeFS != nil {
			if cerr := activeFS.Close(); cerr != nil {
				flushCloseErr = fmt.Errorf("fs.Close: %w", cerr)
			}
			activeFS = nil
		}
		if flushCloseErr == nil && activeDS != nil {
			if cerr := activeDS.Close(); cerr != nil {
				flushCloseErr = fmt.Errorf("devices.Close: %w", cerr)
			}
			activeDS = nil
		}
		engineMu.Unlock()
		flushCloseMs := float64(time.Since(flushT0).Nanoseconds()) / 1e6

		if flushCloseErr != nil {
			// Abort handoff immediately without transferring ownership: preserve write-halted/sticky error
			// semantics on the still-live engine if activeFS remains open, and tell standby to quit so its
			// duplicated handles are released cleanly.
			if qPipe, qerr := winfsp.ConnectControlPipeClient(req.TakeoverPipe, 2*time.Second); qerr == nil {
				qPipe.SetDeadline(time.Now().Add(2 * time.Second))
				_ = winfsp.WriteControlFrame(qPipe, "QUIT")
				_, _, _ = winfsp.ReadControlFrame(qPipe)
				_ = qPipe.Close()
			}
			engineMu.Lock()
			fsStillOpen := activeFS
			engineMu.Unlock()
			rolledBack := false
			if fsStillOpen != nil {
				if resErr := host.ResumeAfterHandoffRollback(fsStillOpen); resErr == nil {
					rolledBack = true
				}
			}
			metricsPaused.Store(false)
			totalMs := float64(time.Since(totalT0).Nanoseconds()) / 1e6
			rbResp := &winfsp.LiveUpgradeHandoffResponse{
				Succeeded:          false,
				RolledBack:         rolledBack,
				OldPid:             os.Getpid(),
				NewPid:             int(req.TargetPid),
				HasDetailedTimings: true,
				DrainMs:            drainMs,
				FlushCloseMs:       flushCloseMs,
				TotalMs:            totalMs,
				Error:              fmt.Sprintf("handoff aborted due to flush/close failure: %v", flushCloseErr),
			}
			evLog.WriteEvent("live_upgrade_rollback", map[string]any{
				"mount_point":    effectiveMP,
				"old_pid":        rbResp.OldPid,
				"target_pid":     rbResp.NewPid,
				"drain_ms":       round3f(rbResp.DrainMs),
				"flush_close_ms": round3f(rbResp.FlushCloseMs),
				"total_ms":       round3f(rbResp.TotalMs),
				"error":          rbResp.Error,
			})
			return rbResp
		}

		takeoverT0 := time.Now()
		expT0 := time.Now()
		handles, nextHandleID := host.ExportOpenHandles()
		exportMs := float64(time.Since(expT0).Nanoseconds()) / 1e6

		nextCfg := cfg.ApplyOverrides(req, effectiveMP)
		volLabel := host.CurrentVolumeLabel()
		if req.OverrideVolumeName != nil && *req.OverrideVolumeName != "" {
			volLabel = *req.OverrideVolumeName
		}
		payload := &winfsp.LiveUpgradeHandoffPayload{
			ProtocolVersion:         winfsp.LiveUpgradeProtocolVersion,
			OldPid:                  os.Getpid(),
			VolumeHandle:            dupVol,
			MountHandle:             dupMount,
			VolumeName:              host.KernelVolumeName(),
			MountPoint:              effectiveMP,
			VolumeLabel:             volLabel,
			NextHandleID:            nextHandleID,
			Handles:                 handles,
			Config:                  nextCfg,
			SimulateTakeoverFailure: req.SimulateFailure,
			RequestDetailedTiming:   true,
		}

		serT0 := time.Now()
		payloadUTF8, serErr := winfsp.MarshalHandoffPayload(payload)
		serializeMs := float64(time.Since(serT0).Nanoseconds()) / 1e6
		payloadBytes := int64(len(payloadUTF8) + 9)

		var pipeSendMs float64
		var takeoverReply string
		var takeoverErr error
		if serErr != nil {
			takeoverErr = serErr
		} else {
			sPipe, cerr := winfsp.ConnectControlPipeClient(req.TakeoverPipe, 15*time.Second)
			if cerr != nil {
				takeoverErr = cerr
			} else {
				// Use an independent deadline (not the main exit ctx) while waiting for standby TAKEOVER
				// completion so an incidental exit signal cannot abort an in-flight handoff mid-transfer.
				sPipe.SetContext(context.Background())
				sPipe.SetDeadline(time.Now().Add(30 * time.Second))
				psT0 := time.Now()
				werr := winfsp.WriteTakeoverRawFrame(sPipe, payloadUTF8)
				pipeSendMs = float64(time.Since(psT0).Nanoseconds()) / 1e6
				if werr != nil {
					takeoverErr = werr
				} else {
					reply, ok, rerr := winfsp.ReadControlFrame(sPipe)
					if rerr != nil {
						takeoverErr = rerr
					} else if ok {
						takeoverReply = reply
					}
				}
				_ = sPipe.Close()
			}
		}
		takeoverMs := float64(time.Since(takeoverT0).Nanoseconds()) / 1e6

		if takeoverErr == nil && strings.HasPrefix(takeoverReply, "OK\t") {
			rest := takeoverReply[3:]
			secondTab := strings.IndexByte(rest, '\t')
			pidPart := rest
			if secondTab >= 0 {
				pidPart = rest[:secondTab]
			}
			newPid, perr := strconv.Atoi(pidPart)
			if perr != nil {
				newPid = int(req.TargetPid)
			}
			var stTimings *winfsp.StandbyTakeoverTimings
			if secondTab >= 0 && secondTab+1 < len(rest) {
				if parsed, uerr := winfsp.UnmarshalStandbyTimings([]byte(rest[secondTab+1:])); uerr == nil {
					stTimings = parsed
				}
			}

			detachT0 := time.Now()
			host.CompleteHandoffAndDetach()
			detachMs := float64(time.Since(detachT0).Nanoseconds()) / 1e6
			totalMs := float64(time.Since(totalT0).Nanoseconds()) / 1e6

			resp := &winfsp.LiveUpgradeHandoffResponse{
				Succeeded:          true,
				RolledBack:         false,
				OldPid:             os.Getpid(),
				NewPid:             newPid,
				HandlesTransferred: len(handles),
				PayloadBytes:       payloadBytes,
				HasDetailedTimings: true,
				DrainMs:            drainMs,
				FlushCloseMs:       flushCloseMs,
				ExportHandlesMs:    exportMs,
				SerializeMs:        serializeMs,
				PipeSendMs:         pipeSendMs,
				TakeoverMs:         takeoverMs,
				DetachMs:           detachMs,
				TotalMs:            totalMs,
			}
			if stTimings != nil {
				if stTimings.PayloadBytes > 0 {
					resp.PayloadBytes = stTimings.PayloadBytes
				}
				resp.StandbyRecvMs = stTimings.StandbyRecvMs
				resp.StandbyDecodeMs = stTimings.StandbyDecodeMs
				resp.StandbyVhdxOpenMs = stTimings.StandbyVhdxOpenMs
				resp.StandbyFsOpenMs = stTimings.StandbyFsOpenMs
				resp.StandbyImportHandlesMs = stTimings.StandbyImportHandlesMs
				resp.StandbyStartThreadsMs = stTimings.StandbyStartThreadsMs
			}

			evLog.WriteEvent("live_upgrade_handoff", map[string]any{
				"mount_point":               effectiveMP,
				"old_pid":                   resp.OldPid,
				"new_pid":                   resp.NewPid,
				"handles_transferred":       resp.HandlesTransferred,
				"payload_bytes":             resp.PayloadBytes,
				"drain_ms":                  round3f(resp.DrainMs),
				"flush_close_ms":            round3f(resp.FlushCloseMs),
				"export_handles_ms":         round3f(resp.ExportHandlesMs),
				"serialize_ms":              round3f(resp.SerializeMs),
				"pipe_send_ms":              round3f(resp.PipeSendMs),
				"standby_recv_ms":           round3f(resp.StandbyRecvMs),
				"standby_decode_ms":         round3f(resp.StandbyDecodeMs),
				"standby_vhdx_open_ms":      round3f(resp.StandbyVhdxOpenMs),
				"standby_fs_open_ms":        round3f(resp.StandbyFsOpenMs),
				"standby_import_handles_ms": round3f(resp.StandbyImportHandlesMs),
				"standby_start_threads_ms":  round3f(resp.StandbyStartThreadsMs),
				"takeover_ms":               round3f(resp.TakeoverMs),
				"detach_ms":                 round3f(resp.DetachMs),
				"total_ms":                  round3f(resp.TotalMs),
			})
			return resp
		}

		// Rollback! Reopen VHDX + Btrfs engine and resume our own OVERLAPPED dispatcher.
		reason := takeoverReply
		if takeoverErr != nil {
			reason = takeoverErr.Error()
		} else if reason == "" {
			reason = "standby process closed without reply"
		}
		if reopenedDS, reopenedFS, _, _, rerr := openEngineFromConfig(cfg, evLog); rerr != nil {
			reason += fmt.Sprintf(" | rollback reopen failed: %v", rerr)
		} else {
			engineMu.Lock()
			activeDS = reopenedDS
			activeFS = reopenedFS
			engineMu.Unlock()
			if resErr := host.ResumeAfterHandoffRollback(reopenedFS); resErr != nil {
				reason += fmt.Sprintf(" | rollback resume failed: %v", resErr)
			}
			metricsPaused.Store(false)
		}

		totalMs := float64(time.Since(totalT0).Nanoseconds()) / 1e6
		rbResp := &winfsp.LiveUpgradeHandoffResponse{
			Succeeded:          false,
			RolledBack:         true,
			OldPid:             os.Getpid(),
			NewPid:             int(req.TargetPid),
			HandlesTransferred: len(handles),
			PayloadBytes:       payloadBytes,
			HasDetailedTimings: true,
			DrainMs:            drainMs,
			FlushCloseMs:       flushCloseMs,
			ExportHandlesMs:    exportMs,
			SerializeMs:        serializeMs,
			PipeSendMs:         pipeSendMs,
			TakeoverMs:         takeoverMs,
			TotalMs:            totalMs,
			Error:              reason,
		}
		evLog.WriteEvent("live_upgrade_rollback", map[string]any{
			"mount_point":         effectiveMP,
			"old_pid":             rbResp.OldPid,
			"target_pid":          rbResp.NewPid,
			"handles_transferred": rbResp.HandlesTransferred,
			"payload_bytes":       rbResp.PayloadBytes,
			"drain_ms":            round3f(rbResp.DrainMs),
			"flush_close_ms":      round3f(rbResp.FlushCloseMs),
			"export_handles_ms":   round3f(rbResp.ExportHandlesMs),
			"serialize_ms":        round3f(rbResp.SerializeMs),
			"pipe_send_ms":        round3f(rbResp.PipeSendMs),
			"takeover_ms":         round3f(rbResp.TakeoverMs),
			"total_ms":            round3f(rbResp.TotalMs),
			"error":               rbResp.Error,
		})
		return rbResp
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
			for ctx.Err() == nil && !host.WasHandedOff() {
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
					st := &winfsp.LiveUpgradeStatusResponse{
						Pid:                  os.Getpid(),
						MountPoint:           effectiveMP,
						ControlPipe:          cfg.ControlPipe,
						LiveUpgradeActive:    host.LiveUpgradeActive(),
						FallbackReason:       host.LiveUpgradeFallbackReason(),
						OpenHandles:          host.OpenHandleCount(),
						WinFspServiceVersion: host.WinFspServiceVersion(),
						DeviceSpec:           cfg.DeviceSpec,
						PostSbSync:           btrfs.PostSbSyncModeName(cfg.EffectivePostSbSync()),
						LastTakeover:         takeoverTimings,
					}
					if b, merr := winfsp.MarshalStatusResponse(st); merr == nil {
						_ = winfsp.WriteControlFrame(srv, "OK\t"+string(b))
					}
				case "HANDOFF":
					req, uerr := winfsp.UnmarshalHandoffRequest([]byte(arg))
					if uerr != nil {
						_ = writeControlResponseDetached(srv, "ERR\t"+uerr.Error(), 5*time.Second)
					} else {
						resp := executeLiveHandoff(req)
						if b, merr := winfsp.MarshalHandoffResponse(resp); merr == nil {
							// Detach response write from main exit ctx so concurrent Ctrl+C/stop-file or
							// handoff shutdown can NEVER abort delivery of the HANDOFF ACK to cmdUpgrade.
							_ = writeControlResponseDetached(srv, string(b), 5*time.Second)
						}
						if resp.Succeeded {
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

	var stopErr error
	if !host.WasHandedOff() {
		stopErr = host.Stop()
		writeMetricsSafe()
	}
	ctrlWG.Wait()

	if !host.WasHandedOff() {
		engineMu.Lock()
		finalFS := activeFS
		finalDS := activeDS
		activeFS = nil
		activeDS = nil
		engineMu.Unlock()

		if evLog != nil && finalFS != nil {
			fields := map[string]any{
				"mount_point":       effectiveMP,
				"uptime_sec":        round3f(time.Since(finalFS.Metrics().StartTime).Seconds()),
				"commits_total":     finalFS.Metrics().CommitsTotal.Load(),
				"batch_bytes_total": finalFS.Metrics().BatchBytesTotal.Load(),
				"open_handles_peak": host.Metrics().OpenHandlesPeak.Load(),
			}
			if stopErr != nil {
				fields["error"] = stopErr.Error()
			}
			evLog.WriteEvent("unmount_completed", fields)
		}
		if finalFS != nil {
			if closeErr := finalFS.Close(); closeErr != nil && stopErr == nil {
				stopErr = closeErr
			}
		}
		if finalDS != nil {
			if closeErr := finalDS.Close(); closeErr != nil && stopErr == nil {
				stopErr = closeErr
			}
		}
	}
	return stopErr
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
