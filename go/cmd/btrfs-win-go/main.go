package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
	"github.com/puxu/btrfs-win/go/pkg/defender"
	"github.com/puxu/btrfs-win/go/pkg/vhdx"
	"github.com/puxu/btrfs-win/go/pkg/webui"
	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	cmd := os.Args[1]
	args := os.Args[2:]

	var err error
	switch cmd {
	case "inspect":
		err = cmdInspect(args)
	case "ls":
		err = cmdLS(args)
	case "cat":
		err = cmdCat(args)
	case "verify":
		err = cmdVerify(args)
	case "check":
		err = cmdCheck(args)
	case "write":
		err = cmdWrite(args)
	case "mkdir":
		err = cmdMkdir(args)
	case "rm":
		err = cmdRm(args)
	case "mv":
		err = cmdMv(args)
	case "truncate":
		err = cmdTruncate(args)
	case "symlink":
		err = cmdSymlink(args)
	case "subvol":
		err = cmdSubvol(args)
	case "reflink":
		err = cmdReflink(args)
	case "ln":
		err = cmdLn(args)
	case "xattr":
		err = cmdXattr(args)
	case "ads":
		err = cmdAds(args)
	case "chattr":
		err = cmdChattr(args)
	case "scrub":
		err = cmdScrub(args)
	case "balance":
		err = cmdBalance(args)
	case "resize":
		err = cmdResize(args)
	case "device":
		err = cmdDevice(args)
	case "discard":
		err = cmdDiscard(args)
	case "send":
		err = cmdSend(args)
	case "receive":
		err = cmdReceive(args)
	case "quota":
		err = cmdQuota(args)
	case "verity":
		err = cmdVerity(args)
	case "mkfs":
		err = cmdMkfs(args)
	case "vhdx":
		err = cmdVHDX(args)
	case "defender":
		err = cmdDefender(args)
	case "rescue":
		err = cmdRescue(args)
	case "launcher":
		err = cmdLauncher(args)
	case "case-sensitive":
		err = cmdCaseSensitive(args)
	case "ui", "api":
		err = cmdUI(args)
	case "mount":
		err = cmdMount(args)
	case "upgrade":
		err = cmdUpgrade(args)
	default:
		usage()
		os.Exit(2)
	}

	if err != nil {
		fmt.Fprintf(os.Stderr, "error: %v\n", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "Usage: btrfs-win-go <command> [args...]")
	fmt.Fprintln(os.Stderr, "Commands:")
	fmt.Fprintln(os.Stderr, "  inspect [-backends] [-partitions] [-zones] [-degraded] [-part N] [-scan-dir DIR] [devices]")
	fmt.Fprintln(os.Stderr, "  ls [-degraded] [-part N] [-scan-dir DIR] [-subvol ID|PATH] <devices> [path]")
	fmt.Fprintln(os.Stderr, "  cat [-degraded] [-part N] [-scan-dir DIR] [-subvol ID|PATH] <devices> <path>")
	fmt.Fprintln(os.Stderr, "  verify [-degraded] [-part N] [-scan-dir DIR] <devices>         Verify all tree blocks, checksums, and compressed extents")
	fmt.Fprintln(os.Stderr, "  check [-repair] [-data] [-degraded] [-part N] [-scan-dir DIR] <devices>")
	fmt.Fprintln(os.Stderr, "  write [-part N] [-compress none|zlib|zstd|lzo] [-nocow] <image> <path> [srcfile]")
	fmt.Fprintln(os.Stderr, "  mkdir <image> <path>                               Create directory on image")
	fmt.Fprintln(os.Stderr, "  rm <image> <path>                                  Remove file, symlink, or empty directory")
	fmt.Fprintln(os.Stderr, "  mv <image> <oldpath> <newpath>                     Rename file or directory")
	fmt.Fprintln(os.Stderr, "  truncate <image> <path> <size>                     Truncate file to <size> bytes")
	fmt.Fprintln(os.Stderr, "  symlink <image> <target> <linkpath>                Create symbolic link")
	fmt.Fprintln(os.Stderr, "  subvol list <devices>                              List subvolumes and snapshots")
	fmt.Fprintln(os.Stderr, "  subvol create <devices> <path>                     Create a new subvolume")
	fmt.Fprintln(os.Stderr, "  subvol snapshot [-r] <devices> <src_path> <dst_path>")
	fmt.Fprintln(os.Stderr, "  subvol delete <devices> <path>                     Delete a subvolume or snapshot")
	fmt.Fprintln(os.Stderr, "  subvol set-ro <devices> <path> <true|false>        Toggle read-only flag on subvolume")
	fmt.Fprintln(os.Stderr, "  subvol get-default <devices>                       Show default subvolume ID")
	fmt.Fprintln(os.Stderr, "  subvol set-default <devices> <subvol_id_or_path>   Set default subvolume")
	fmt.Fprintln(os.Stderr, "  reflink <image> <src> <dst> [src_off dst_off len]  Zero-copy COW clone file or range")
	fmt.Fprintln(os.Stderr, "  ln <image> <existing_path> <new_link_path>         Create hard link")
	fmt.Fprintln(os.Stderr, "  xattr ls|get|set|rm <image> <path> [name] [value]  Manage extended attributes")
	fmt.Fprintln(os.Stderr, "  ads inspect [-part N] [-scan-dir DIR] <devices>    Inspect default vs WinBtrfs ADS xattr layouts")
	fmt.Fprintln(os.Stderr, "  ads migrate -to default|winbtrfs [-dry-run] [-conflict error|skip|overwrite] [-part N] [-scan-dir DIR] <devices>")
	fmt.Fprintln(os.Stderr, "  case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] <devices_or_mount> <dir> [on|off]")
	fmt.Fprintln(os.Stderr, "  chattr <devices> <path> <+C|-C|+m|-m>              Set/clear NOCOW(+C) or NOCOMPRESS(+m)")
	fmt.Fprintln(os.Stderr, "  scrub [-repair] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [-scan-dir DIR] [devices]")
	fmt.Fprintln(os.Stderr, "  balance [-dconvert P] [-mconvert P] [-dusage PCT] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [-scan-dir DIR] [devices]")
	fmt.Fprintln(os.Stderr, "  resize [-devid ID] [-part N] [-scan-dir DIR] <devices> <size|+delta|-delta|max>")
	fmt.Fprintln(os.Stderr, "  device add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device>")
	fmt.Fprintln(os.Stderr, "  device remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>")
	fmt.Fprintln(os.Stderr, "  discard [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-timeout-sec N] [-scan-dir DIR] [devices]")
	fmt.Fprintln(os.Stderr, "  send [-p <parent>] [-proto 1|2] [-compressed] <devices> <subvol_path> <outfile|->")
	fmt.Fprintln(os.Stderr, "  receive <devices> <target_dir_path> <infile|->")
	fmt.Fprintln(os.Stderr, "  quota show <devices> | quota enable [-simple] <devices> | quota limit <devices> <subvol> <max_ref> [max_excl]")
	fmt.Fprintln(os.Stderr, "  verity enable <devices> <path> | verity measure <devices> <path>")
	fmt.Fprintln(os.Stderr, "  mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data P] [-metadata P] [-features F] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-zoned-emu] [-zone-size 16M] [-conv-zones 0] [-max-open-zones 16] [-max-active-zones 0] [-force] <devices>")
	fmt.Fprintln(os.Stderr, "  vhdx diff [-force] <parent.vhdx> <child.avhdx> | vhdx compact [-no-vhdx-log] <file.vhdx> | vhdx resize [-vhdx-log] <file.vhdx> <new_size>")
	fmt.Fprintln(os.Stderr, "  defender status [-json] | defender add -confirm [-process] <target> | defender remove [-process] <target>")
	fmt.Fprintln(os.Stderr, "  rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>  [HIGH RISK] Clear superblock log_root offline")
	fmt.Fprintln(os.Stderr, "  launcher validate|export-reg|register|unregister|status|run ... Manage WinFsp.Launcher service & manifests")
	fmt.Fprintln(os.Stderr, "  ui|api [-listen 127.0.0.1:8787] [-state-file PATH] Start REST API v1 control plane (pair with Caddy + web/dist)")
	fmt.Fprintln(os.Stderr, "  mount [-ro] [-degraded] [-degraded-rw] [-sync] [-discard] [-vhdx-log] [-part N] [-unc \\\\btrfs\\\\share] [-subvol ID|PATH] [-hide-dot-files] [-case-sensitive] [-streams] [-no-streams] [-ads-layout default|winbtrfs] [-acl] [-uid N] [-gid N] [-uid-map PATH] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-volname NAME] [-scan-dir DIR] [-ready-file P] [-stop-file P] [-metrics-file P] [-metrics-interval-sec N] [-event-log P] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-control-pipe NAME] [-no-live-upgrade] [-debug] <devices> [mountpoint]")
	fmt.Fprintln(os.Stderr, "  upgrade [-mount X: | -pipe NAME] [-exe PATH] [-volname NAME] [-compress none|zlib|zstd|lzo] [-profile default|hdd|ssd|low-mem] [-post-sb-sync on-flush|always] [-uid N] [-gid N] [-uid-map PATH] [-metrics-file P] [-metrics-interval-sec N] [-event-log P] [-flush-interval-ms N] [-dirty-mb N] [-backpressure-mb N] [-node-cache-nodes N] [-comp-cache-mb N] [-staged-max-ops N] [-staged-max-dirty-nodes N] [-staged-max-delayed-refs N] [-file-info-timeout-ms N|infinite] [-case-cache-dirs N] [-case-cache-entries N] [-status] [-simulate-fail] [-timeout-sec N]")
	fmt.Fprintln(os.Stderr, "Note: <devices> accepts a single path or comma-separated multi-device list (e.g. d1.img,d2.img).")
}

func closeDevices(devs []blockdev.Device) {
	for _, d := range devs {
		if d != nil {
			_ = d.Close()
		}
	}
}

func openRW(deviceSpec string) (*btrfs.FS, []blockdev.Device, error) {
	return openRWWithScanPart(deviceSpec, "", 0)
}

func openRWWithScan(deviceSpec, scanDir string) (*btrfs.FS, []blockdev.Device, error) {
	return openRWWithScanPart(deviceSpec, scanDir, 0)
}

func openRWWithScanPart(deviceSpec, scanDir string, part int) (*btrfs.FS, []blockdev.Device, error) {
	devs, err := btrfs.OpenDevicesFull(deviceSpec, scanDir, false, vhdx.OpenOptions{}, part)
	if err != nil {
		return nil, nil, err
	}
	fs, err := btrfs.OpenMulti(devs)
	if err != nil {
		closeDevices(devs)
		return nil, nil, err
	}
	return fs, devs, nil
}

func openRO(deviceSpec string) (*btrfs.FS, []blockdev.Device, error) {
	return openROWithScanPart(deviceSpec, "", 0)
}

func openROWithScan(deviceSpec, scanDir string) (*btrfs.FS, []blockdev.Device, error) {
	return openROWithScanPart(deviceSpec, scanDir, 0)
}

func openROWithScanPart(deviceSpec, scanDir string, part int) (*btrfs.FS, []blockdev.Device, error) {
	return openROWithScanPartDegraded(deviceSpec, scanDir, part, false)
}

func openROWithScanPartDegraded(deviceSpec, scanDir string, part int, degraded bool) (*btrfs.FS, []blockdev.Device, error) {
	devs, err := btrfs.OpenDevicesFull(deviceSpec, scanDir, true, vhdx.OpenOptions{}, part)
	if err != nil {
		return nil, nil, err
	}
	fs, err := btrfs.OpenMultiWithOptions(devs, btrfs.OpenOptions{Degraded: degraded})
	if err != nil {
		closeDevices(devs)
		return nil, nil, err
	}
	return fs, devs, nil
}

func cmdInspect(args []string) error {
	fl := flag.NewFlagSet("inspect", flag.ContinueOnError)
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	part := fl.Int("part", 0, "1-based partition index (0 = raw or auto-detect single Btrfs partition)")
	degraded := fl.Bool("degraded", false, "allow inspecting a degraded multi-device volume with missing members")
	showPartitions := fl.Bool("partitions", false, "scan and print MBR/GPT partition table and Btrfs markers")
	showZones := fl.Bool("zones", false, "report ZBC / virtual HM-SMR zone table (supports emulated images, \\\\.\\ScsiN:p:t:l, and \\\\.\\PhysicalDriveN)")
	showBackends := fl.Bool("backends", false, "print build codec/hash backends and detected CPU SIMD instructions")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if *showBackends {
		bi := btrfs.ActiveBackendInfo()
		fmt.Printf("BuildProfile:    %s\n", bi.BuildProfile)
		fmt.Printf("CodecBackend:    %s\n", bi.CodecBackend)
		fmt.Printf("HashBackend:     %s\n", bi.HashBackend)
		fmt.Printf("CPUFeatures:     %s\n", bi.CPU.String())
		fmt.Printf("CRC32C:          %s\n", bi.CRC32CImpl)
		fmt.Printf("XXHash64:        %s\n", bi.XXHash64Impl)
		fmt.Printf("SHA256:          %s\n", bi.SHA256Impl)
		fmt.Printf("Blake2b:         %s\n", bi.Blake2bImpl)
		fmt.Printf("Zlib:            %s\n", bi.ZlibImpl)
		fmt.Printf("Zstd:            %s\n", bi.ZstdImpl)
		fmt.Printf("LZO:             %s\n", bi.LZOImpl)
		fmt.Printf("ZeroScan:        %s\n", bi.ZeroScanImpl)
		if len(fl.Args()) == 0 {
			return nil
		}
		fmt.Println()
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: inspect [-backends] [-partitions] [-zones] [-part N] [-scan-dir DIR] [devices]")
	}
	if *showZones {
		zd, err := btrfs.OpenZonedBlockDevice(rest[0], true)
		if err != nil {
			return err
		}
		defer zd.Close()
		zi := zd.ZonedInfo()
		zones, err := zd.ReportZones(0, zi.NumZones)
		if err != nil {
			return err
		}
		fmt.Printf("Model:           %s\n", zi.Model)
		fmt.Printf("Emulated:        %v\n", zi.Emulated)
		fmt.Printf("DiskSize:        %d\n", zd.Size())
		fmt.Printf("SectorSize:      %d\n", zd.SectorSize())
		fmt.Printf("ZoneSize:        %d\n", zi.ZoneSize)
		fmt.Printf("NumZones:        %d\n", zi.NumZones)
		fmt.Printf("MaxOpenZones:    %d\n", zi.MaxOpenZones)
		fmt.Printf("MaxActiveZones:  %d\n", zi.MaxActiveZones)
		fmt.Printf("\nZones (%d):\n", len(zones))
		fmt.Printf("  %-5s %-14s %-12s %-12s %-12s %-10s %-14s %6s\n",
			"Zone", "Start", "Length", "Capacity", "Type", "Condition", "WritePointer", "Used%")
		for i, z := range zones {
			pct := 0.0
			if z.Capacity > 0 {
				pct = float64(z.UsedBytes()) * 100.0 / float64(z.Capacity)
			}
			fmt.Printf("  %-5d 0x%012x %-12d %-12d %-12s %-10s 0x%012x %5.1f%%\n",
				i, z.Start, z.Length, z.Capacity, z.Type, z.Condition, z.WritePointer, pct)
		}
		return nil
	}
	if *showPartitions {
		dev, err := btrfs.OpenRawBlockDevice(rest[0], true)
		if err != nil {
			return err
		}
		defer dev.Close()
		pt, err := blockdev.ScanPartitions(dev)
		if err != nil {
			return err
		}
		fmt.Printf("Scheme:          %s\n", pt.Scheme)
		fmt.Printf("DiskSize:        %d\n", dev.Size())
		fmt.Printf("SectorSize:      %d\n", pt.SectorSize)
		fmt.Printf("Partitions (%d):\n", len(pt.Partitions))
		for _, p := range pt.Partitions {
			btrfsTag := "no"
			if p.IsBtrfs {
				btrfsTag = "btrfs"
			}
			extra := ""
			if p.IsBtrfs {
				extra = fmt.Sprintf(" label=%q fsid=%s", p.Label, p.FSID)
			}
			if p.Name != "" {
				extra += fmt.Sprintf(" name=%q", p.Name)
			}
			fmt.Printf("  part=%d offset=%d length=%d fs=%s%s\n", p.Index, p.StartOffset, p.Length, btrfsTag, extra)
		}
		return nil
	}
	fs, devs, err := openROWithScanPartDegraded(rest[0], *scanDir, *part, *degraded)
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sb := fs.Superblock()
	fmt.Printf("Label:           %q\n", sb.LabelString())
	fmt.Printf("FSID:            %s\n", btrfs.FormatUUID(sb.FSID))
	fmt.Printf("Generation:      %d\n", sb.Generation)
	fmt.Printf("CsumType:        %d (%s)\n", sb.CsumType, btrfs.CsumTypeName(sb.CsumType))
	fmt.Printf("SectorSize:      %d\n", sb.SectorSize)
	fmt.Printf("NodeSize:        %d\n", sb.NodeSize)
	fmt.Printf("NumDevices:      %d\n", sb.NumDevices)
	fmt.Printf("TotalBytes:      %d\n", sb.TotalBytes)
	fmt.Printf("BytesUsed:       %d\n", sb.BytesUsed)
	fmt.Printf("CompatROFlags:   0x%x\n", sb.CompatROFlags)
	fmt.Printf("IncompatFlags:   0x%x\n", sb.IncompatFlags)
	if fs.IsZoned() {
		fmt.Printf("Zoned:           yes (zone_size=%d)\n", fs.ZoneSize())
	} else {
		fmt.Printf("Zoned:           no\n")
	}
	fmt.Printf("DefaultSubvol:   %d\n", fs.DefaultSubvolID())
	if fs.ReadOnlyForced() {
		fmt.Printf("ReadOnlyForced:  true (%s)\n", fs.ReadOnlyReason())
	} else {
		fmt.Printf("ReadOnlyForced:  false\n")
	}
	if fs.Degraded() {
		fmt.Printf("Degraded:        true (missing_dev_ids=%v)\n", fs.MissingDevIDs())
	}

	devItems := fs.AllDevices()
	if len(devItems) == 0 {
		devItems = fs.Devices()
	}
	fmt.Printf("\nDevices (%d):\n", len(devItems))
	for _, di := range devItems {
		tag := ""
		if !fs.DeviceSet().Has(di.DevID) {
			tag = " [MISSING]"
		}
		fmt.Printf("  devid=%d total=%d used=%d uuid=%s%s\n", di.DevID, di.TotalBytes, di.BytesUsed, btrfs.FormatUUID(di.UUID), tag)
	}

	chunks := fs.Chunks()
	fmt.Printf("\nChunks (%d):\n", len(chunks))
	for _, c := range chunks {
		fmt.Printf("  logical=0x%010x len=%10d stripes=%d flags=%s\n",
			c.Logical, c.Length, c.NumStripes, btrfs.BlockGroupFlagsString(c.Type))
	}

	bgs, err := fs.BlockGroups()
	if err != nil {
		return err
	}
	fmt.Printf("\nBlock Groups (%d):\n", len(bgs))
	for _, bg := range bgs {
		fmt.Printf("  start=0x%010x len=%10d used=%10d flags=%s\n",
			bg.Start, bg.Length, bg.Used, btrfs.BlockGroupFlagsString(bg.Flags))
	}

	svs, err := fs.ListSubvolumes()
	if err != nil {
		return err
	}
	fmt.Printf("\nSubvolumes (%d):\n", len(svs))
	for _, sv := range svs {
		ro := "rw"
		if sv.ReadOnly {
			ro = "ro"
		}
		fmt.Printf("  id=%d parent=%d gen=%d [%s] path=%s\n", sv.ID, sv.ParentID, sv.Generation, ro, sv.Path)
	}
	return nil
}

func cmdLS(args []string) error {
	fl := flag.NewFlagSet("ls", flag.ContinueOnError)
	subvol := fl.String("subvol", "", "subvolume ID or path (empty = default)")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	degraded := fl.Bool("degraded", false, "allow degraded read-only access with missing RAID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) < 1 || len(rest) > 2 {
		return fmt.Errorf("usage: ls [-degraded] [-part N] [-scan-dir DIR] [-subvol ID|PATH] <devices> [path]")
	}
	p := "/"
	if len(rest) == 2 {
		p = rest[1]
	}

	fs, devs, err := openROWithScanPartDegraded(rest[0], *scanDir, *part, *degraded)
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sv := fs.DefaultSubvolID()
	if *subvol != "" {
		sv, err = fs.ResolveSubvolSpec(*subvol)
		if err != nil {
			return err
		}
	}
	entries, err := fs.ReadDirInSubvol(sv, p)
	if err != nil {
		return err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })
	for _, e := range entries {
		childPath := strings.TrimRight(p, "/") + "/" + e.Name
		info, err := fs.StatInSubvol(sv, childPath)
		kind := fileTypeChar(e.FileType)
		if e.IsSubvol {
			kind = "S"
		}
		if err != nil {
			fmt.Printf("%s %10d %s\n", kind, 0, e.Name)
			continue
		}
		extra := ""
		if info.IsSymlink() {
			if target, err := fs.ReadLinkInSubvol(sv, childPath); err == nil {
				extra = " -> " + target
			}
		}
		fmt.Printf("%s %10d %s%s\n", kind, info.Size, e.Name, extra)
	}
	return nil
}

func fileTypeChar(ft uint8) string {
	switch ft {
	case btrfs.FTDir:
		return "d"
	case btrfs.FTRegFile:
		return "-"
	case btrfs.FTSymlink:
		return "l"
	default:
		return "?"
	}
}

func cmdCat(args []string) error {
	fl := flag.NewFlagSet("cat", flag.ContinueOnError)
	subvol := fl.String("subvol", "", "subvolume ID or path (empty = default)")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	degraded := fl.Bool("degraded", false, "allow degraded read-only access with missing RAID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 2 {
		return fmt.Errorf("usage: cat [-degraded] [-part N] [-scan-dir DIR] [-subvol ID|PATH] <devices> <path>")
	}

	fs, devs, err := openROWithScanPartDegraded(rest[0], *scanDir, *part, *degraded)
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sv := fs.DefaultSubvolID()
	if *subvol != "" {
		sv, err = fs.ResolveSubvolSpec(*subvol)
		if err != nil {
			return err
		}
	}
	data, err := fs.ReadFileInSubvol(sv, rest[1])
	if err != nil {
		return err
	}
	_, err = io.Writer(os.Stdout).Write(data)
	return err
}

func cmdVerify(args []string) error {
	fl := flag.NewFlagSet("verify", flag.ContinueOnError)
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	degraded := fl.Bool("degraded", false, "allow degraded read-only verification with missing RAID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: verify [-degraded] [-part N] [-scan-dir DIR] <devices>")
	}
	fs, devs, err := openROWithScanPartDegraded(rest[0], *scanDir, *part, *degraded)
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	rep, err := fs.Verify()
	if err != nil {
		return err
	}
	fmt.Printf("OK: roots=%d tree_blocks=%d files=%d data_sectors=%d\n",
		rep.RootsChecked, rep.TreeBlocksChecked, rep.FilesChecked, rep.DataSectorsChecked)
	return nil
}

func cmdCheck(args []string) error {
	fl := flag.NewFlagSet("check", flag.ContinueOnError)
	repair := fl.Bool("repair", false, "safely repair deterministically recomputable metadata and redundant replicas")
	checkData := fl.Bool("data", false, "verify all file data sectors against CSUM_TREE across all replicas")
	degraded := fl.Bool("degraded", false, "allow read-only check on a degraded RAID volume with missing members")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if *repair && *degraded {
		return fmt.Errorf("check: -repair cannot be used with -degraded; run 'device remove missing' first")
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: check [-repair] [-data] [-degraded] [-part N] [-scan-dir DIR] <devices>")
	}

	devs, err := btrfs.OpenDevicesFull(rest[0], *scanDir, !*repair, vhdx.OpenOptions{}, *part)
	if err != nil {
		return err
	}
	defer closeDevices(devs)

	fs, err := btrfs.OpenMultiWithOptions(devs, btrfs.OpenOptions{SuppressSelfHeal: true, Degraded: *degraded})
	if err != nil {
		return err
	}
	defer fs.Close()

	rep, err := fs.Check(btrfs.CheckOptions{
		Repair:    *repair,
		CheckData: *checkData,
	})
	if err != nil {
		return err
	}
	for _, iss := range rep.Issues {
		status := "UNREPAIRED"
		if iss.Repaired {
			status = "REPAIRED"
		}
		fmt.Printf("  [%s] (%s) %s\n", status, iss.Category, iss.Message)
	}
	fmt.Printf("check: errors=%d repaired=%d remaining=%d (sb=%d chunks=%d tree_blocks=%d tree_copies=%d extents=%d bgs=%d fst=%d csum_extents=%d data_sectors=%d subvols=%d inodes=%d)\n",
		rep.Errors, rep.Repaired, rep.Remaining,
		rep.SuperblocksChecked, rep.ChunksChecked, rep.TreeBlocksChecked, rep.TreeCopiesChecked,
		rep.ExtentsChecked, rep.BlockGroupsChecked, rep.FSTGroupsChecked,
		rep.CsumExtentsChecked, rep.DataSectorsChecked, rep.SubvolsChecked, rep.InodesChecked)
	if rep.Remaining > 0 {
		return fmt.Errorf("check found %d remaining errors", rep.Remaining)
	}
	return nil
}

func withRW(deviceSpec string, fn func(*btrfs.FS) error) error {
	return withRWScanPart(deviceSpec, "", 0, fn)
}

func withRWScan(deviceSpec, scanDir string, fn func(*btrfs.FS) error) error {
	return withRWScanPart(deviceSpec, scanDir, 0, fn)
}

func withRWScanPart(deviceSpec, scanDir string, part int, fn func(*btrfs.FS) error) error {
	fs, devs, err := openRWWithScanPart(deviceSpec, scanDir, part)
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	if err := fn(fs); err != nil {
		_ = fs.Close()
		return err
	}
	return fs.Close()
}

func cmdWrite(args []string) error {
	fl := flag.NewFlagSet("write", flag.ContinueOnError)
	compressStr := fl.String("compress", "", "compression algorithm: none|zlib|zstd|lzo")
	nocow := fl.Bool("nocow", false, "set INODE_NODATACOW|INODE_NODATASUM on file")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) < 2 || len(rest) > 3 {
		return fmt.Errorf("usage: write [-part N] [-compress none|zlib|zstd|lzo] [-nocow] <image> <path> [srcfile]")
	}
	var opts btrfs.WriteOptions
	opts.NoCOW = *nocow
	if *compressStr != "" {
		algo, err := btrfs.ParseCompression(*compressStr)
		if err != nil {
			return err
		}
		opts.HasCompress = true
		opts.Compress = algo
	}
	var data []byte
	var err error
	if len(rest) == 3 {
		data, err = os.ReadFile(rest[2])
	} else {
		data, err = io.ReadAll(os.Stdin)
	}
	if err != nil {
		return err
	}
	return withRWScanPart(rest[0], "", *part, func(fs *btrfs.FS) error {
		return fs.WriteFileWithOptions(rest[1], data, 0o644, opts)
	})
}

func cmdMkdir(args []string) error {
	fl := flag.NewFlagSet("mkdir", flag.ContinueOnError)
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 2 {
		return fmt.Errorf("usage: mkdir [-part N] <image> <path>")
	}
	return withRWScanPart(rest[0], "", *part, func(fs *btrfs.FS) error {
		return fs.Mkdir(rest[1], 0o755)
	})
}

func cmdRm(args []string) error {
	fl := flag.NewFlagSet("rm", flag.ContinueOnError)
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 2 {
		return fmt.Errorf("usage: rm [-part N] <image> <path>")
	}
	return withRWScanPart(rest[0], "", *part, func(fs *btrfs.FS) error {
		return fs.Remove(rest[1])
	})
}

func cmdMv(args []string) error {
	fl := flag.NewFlagSet("mv", flag.ContinueOnError)
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 3 {
		return fmt.Errorf("usage: mv [-part N] <image> <oldpath> <newpath>")
	}
	return withRWScanPart(rest[0], "", *part, func(fs *btrfs.FS) error {
		return fs.Rename(rest[1], rest[2])
	})
}

func cmdTruncate(args []string) error {
	fl := flag.NewFlagSet("truncate", flag.ContinueOnError)
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 3 {
		return fmt.Errorf("usage: truncate [-part N] <image> <path> <size>")
	}
	sz, err := strconv.ParseUint(rest[2], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid size %q: %w", rest[2], err)
	}
	return withRWScanPart(rest[0], "", *part, func(fs *btrfs.FS) error {
		return fs.Truncate(rest[1], sz)
	})
}

func cmdSymlink(args []string) error {
	fl := flag.NewFlagSet("symlink", flag.ContinueOnError)
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 3 {
		return fmt.Errorf("usage: symlink [-part N] <image> <target> <linkpath>")
	}
	return withRWScanPart(rest[0], "", *part, func(fs *btrfs.FS) error {
		return fs.Symlink(rest[1], rest[2])
	})
}

func cmdSubvol(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: subvol <list|create|snapshot|delete|set-ro> ...")
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "list":
		if len(rest) != 1 {
			return fmt.Errorf("usage: subvol list <devices>")
		}
		fs, devs, err := openRO(rest[0])
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()
		svs, err := fs.ListSubvolumes()
		if err != nil {
			return err
		}
		for _, sv := range svs {
			ro := "rw"
			if sv.ReadOnly {
				ro = "ro"
			}
			fmt.Printf("ID %d gen %d parent %d [%s] path %s\n", sv.ID, sv.Generation, sv.ParentID, ro, sv.Path)
		}
		return nil

	case "create":
		if len(rest) != 2 {
			return fmt.Errorf("usage: subvol create <image> <path>")
		}
		var newID uint64
		if err := withRW(rest[0], func(fs *btrfs.FS) error {
			var err error
			newID, err = fs.SubvolCreate(rest[1])
			return err
		}); err != nil {
			return err
		}
		fmt.Printf("Created subvolume id=%d path=%s\n", newID, rest[1])
		return nil

	case "snapshot":
		fl := flag.NewFlagSet("subvol snapshot", flag.ContinueOnError)
		ro := fl.Bool("r", false, "create read-only snapshot")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 3 {
			return fmt.Errorf("usage: subvol snapshot [-r] <image> <src_path> <dst_path>")
		}
		var newID uint64
		if err := withRW(pos[0], func(fs *btrfs.FS) error {
			var err error
			newID, err = fs.SubvolSnapshot(pos[1], pos[2], *ro)
			return err
		}); err != nil {
			return err
		}
		fmt.Printf("Created snapshot id=%d path=%s ro=%v\n", newID, pos[2], *ro)
		return nil

	case "delete":
		if len(rest) != 2 {
			return fmt.Errorf("usage: subvol delete <image> <path>")
		}
		return withRW(rest[0], func(fs *btrfs.FS) error {
			return fs.SubvolDelete(rest[1])
		})

	case "set-ro":
		if len(rest) != 3 {
			return fmt.Errorf("usage: subvol set-ro <devices> <path> <true|false>")
		}
		ro, err := strconv.ParseBool(rest[2])
		if err != nil {
			return fmt.Errorf("invalid boolean %q: %w", rest[2], err)
		}
		return withRW(rest[0], func(fs *btrfs.FS) error {
			return fs.SubvolSetRO(rest[1], ro)
		})

	case "get-default":
		if len(rest) != 1 {
			return fmt.Errorf("usage: subvol get-default <devices>")
		}
		fs, devs, err := openRO(rest[0])
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()
		defID := fs.DefaultSubvolID()
		defPath := "<toplevel>"
		if defID != btrfs.FSTreeObjectID {
			if svs, err := fs.ListSubvolumes(); err == nil {
				for _, sv := range svs {
					if sv.ID == defID {
						defPath = sv.Path
						break
					}
				}
			}
		}
		fmt.Printf("ID %d path %s\n", defID, defPath)
		return nil

	case "set-default":
		if len(rest) != 2 {
			return fmt.Errorf("usage: subvol set-default <devices> <subvol_id_or_path>")
		}
		var newDef uint64
		if err := withRW(rest[0], func(fs *btrfs.FS) error {
			var err error
			newDef, err = fs.SetDefaultSubvol(rest[1])
			return err
		}); err != nil {
			return err
		}
		fmt.Printf("Default subvolume set to ID %d\n", newDef)
		return nil

	default:
		return fmt.Errorf("unknown subvol subcommand %q (expected list|create|snapshot|delete|set-ro|get-default|set-default)", sub)
	}
}

func cmdReflink(args []string) error {
	if len(args) != 3 && len(args) != 6 {
		return fmt.Errorf("usage: reflink <image> <src_path> <dst_path> [src_off dst_off length]")
	}
	if len(args) == 3 {
		return withRW(args[0], func(fs *btrfs.FS) error {
			return fs.CloneFile(args[1], args[2])
		})
	}
	srcOff, err := strconv.ParseUint(args[3], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid src_off %q: %w", args[3], err)
	}
	dstOff, err := strconv.ParseUint(args[4], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid dst_off %q: %w", args[4], err)
	}
	length, err := strconv.ParseUint(args[5], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid length %q: %w", args[5], err)
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.CloneRange(args[1], args[2], srcOff, dstOff, length)
	})
}

func cmdLn(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: ln <image> <existing_path> <new_link_path>")
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.Link(args[1], args[2])
	})
}

func cmdXattr(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: xattr <ls|get|set|rm> ...")
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "ls":
		if len(rest) != 2 {
			return fmt.Errorf("usage: xattr ls <devices> <path>")
		}
		fs, devs, err := openRO(rest[0])
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()
		names, err := fs.ListXattrs(rest[1])
		if err != nil {
			return err
		}
		for _, n := range names {
			fmt.Println(n)
		}
		return nil

	case "get":
		if len(rest) != 3 {
			return fmt.Errorf("usage: xattr get <devices> <path> <name>")
		}
		fs, devs, err := openRO(rest[0])
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()
		val, err := fs.GetXattr(rest[1], rest[2])
		if err != nil {
			return err
		}
		_, err = os.Stdout.Write(val)
		return err

	case "set":
		if len(rest) != 4 {
			return fmt.Errorf("usage: xattr set <image> <path> <name> <value>")
		}
		return withRW(rest[0], func(fs *btrfs.FS) error {
			return fs.SetXattr(rest[1], rest[2], []byte(rest[3]))
		})

	case "rm":
		if len(rest) != 3 {
			return fmt.Errorf("usage: xattr rm <image> <path> <name>")
		}
		return withRW(rest[0], func(fs *btrfs.FS) error {
			return fs.RemoveXattr(rest[1], rest[2])
		})

	default:
		return fmt.Errorf("unknown xattr subcommand %q (expected ls|get|set|rm)", sub)
	}
}

func cmdChattr(args []string) error {
	if len(args) < 3 {
		return fmt.Errorf("usage: chattr <image> <path> <+C|-C|+m|-m>...")
	}
	var addFlags, clearFlags uint64
	for _, tok := range args[2:] {
		switch tok {
		case "+C":
			addFlags |= btrfs.InodeNoDataCow | btrfs.InodeNoDataSum
		case "-C":
			clearFlags |= btrfs.InodeNoDataCow | btrfs.InodeNoDataSum
		case "+m":
			addFlags |= btrfs.InodeNoCompress
		case "-m":
			clearFlags |= btrfs.InodeNoCompress
		default:
			return fmt.Errorf("unsupported chattr flag %q (expected +C|-C|+m|-m)", tok)
		}
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.SetInodeFlags(args[1], addFlags, clearFlags)
	})
}

func resolveOnlineMaintPipe(mountPoint, controlPipe string) string {
	if p := strings.TrimSpace(controlPipe); p != "" {
		return p
	}
	if mp := strings.TrimSpace(mountPoint); mp != "" {
		return winfsp.DefaultControlPipeName(mp)
	}
	return ""
}

func runOnlineMaintCLI(pipeName, taskType string, req btrfs.MaintenanceStartRequest, statusOnly, cancelOnly, asyncMode bool, timeoutSec int) error {
	if timeoutSec <= 0 {
		timeoutSec = 600
	}
	waitTimeout := time.Duration(timeoutSec) * time.Second
	if statusOnly {
		st, err := winfsp.SendMaintenanceStatus(pipeName, taskType, 15*time.Second)
		if err != nil {
			return err
		}
		fmt.Println(winfsp.FormatMaintenanceStatusLine(st))
		return nil
	}
	if cancelOnly {
		st, err := winfsp.SendMaintenanceCancel(pipeName, taskType, 15*time.Second)
		if err != nil {
			return err
		}
		fmt.Println(winfsp.FormatMaintenanceStatusLine(st))
		return nil
	}
	if asyncMode {
		st, err := winfsp.SendMaintenanceStart(pipeName, req, 15*time.Second)
		if err != nil {
			return err
		}
		fmt.Println(winfsp.FormatMaintenanceStatusLine(st))
		return nil
	}
	st, err := winfsp.RunMaintenanceViaPipe(pipeName, req, waitTimeout)
	if err != nil {
		return err
	}
	if st.Summary != "" {
		fmt.Println(st.Summary)
	} else {
		fmt.Println(winfsp.FormatMaintenanceStatusLine(st))
	}
	if st.State == btrfs.MaintStateCancelled {
		return fmt.Errorf("online %s cancelled", taskType)
	}
	if st.State == btrfs.MaintStateFailed {
		if st.Error != "" {
			return fmt.Errorf("online %s failed: %s", taskType, st.Error)
		}
		return fmt.Errorf("online %s failed", taskType)
	}
	if taskType == btrfs.MaintTypeScrub && st.Scrub != nil {
		if req.Repair {
			if st.Scrub.Unrepairable > 0 {
				return fmt.Errorf("scrub -repair finished with %d unrepairable errors", st.Scrub.Unrepairable)
			}
		} else if st.Scrub.MetadataErrors+st.Scrub.DataErrors+st.Scrub.ParityErrors+st.Scrub.Unrepairable > 0 {
			return fmt.Errorf("scrub found %d errors (run with -repair to fix)", st.Scrub.MetadataErrors+st.Scrub.DataErrors+st.Scrub.ParityErrors+st.Scrub.Unrepairable)
		}
	}
	return nil
}

func cmdScrub(args []string) error {
	fl := flag.NewFlagSet("scrub", flag.ContinueOnError)
	repair := fl.Bool("repair", false, "repair corrupted replicas from healthy mirrors")
	mountPoint := fl.String("mount", "", "mounted drive/path (e.g. U:) for online scrub via control pipe")
	controlPipe := fl.String("control-pipe", "", "explicit control pipe name for online scrub")
	statusOnly := fl.Bool("status", false, "query online scrub status")
	cancelOnly := fl.Bool("cancel", false, "cancel running online scrub")
	asyncMode := fl.Bool("async", false, "start online scrub and return immediately")
	timeoutSec := fl.Int("timeout-sec", 600, "wait timeout in seconds for online scrub")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if pipe := resolveOnlineMaintPipe(*mountPoint, *controlPipe); pipe != "" {
		if len(fl.Args()) > 0 {
			return fmt.Errorf("scrub: unexpected positional arguments when using -mount/-control-pipe")
		}
		return runOnlineMaintCLI(pipe, btrfs.MaintTypeScrub, btrfs.MaintenanceStartRequest{
			Type:   btrfs.MaintTypeScrub,
			Repair: *repair,
		}, *statusOnly, *cancelOnly, *asyncMode, *timeoutSec)
	}
	if *statusOnly || *cancelOnly || *asyncMode {
		return fmt.Errorf("scrub: -status/-cancel/-async require -mount <mountpoint> or -control-pipe <name>")
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: scrub [-repair] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-part N] [-scan-dir DIR] [devices]")
	}

	devs, err := btrfs.OpenDevicesFull(rest[0], *scanDir, !*repair, vhdx.OpenOptions{}, *part)
	if err != nil {
		return err
	}
	defer closeDevices(devs)

	fs, err := btrfs.OpenMultiWithOptions(devs, btrfs.OpenOptions{SuppressSelfHeal: true})
	if err != nil {
		return err
	}
	defer fs.Close()

	rep, err := fs.Scrub(*repair)
	if err != nil {
		return err
	}
	fmt.Printf("scrub: tree_blocks=%d tree_copies=%d tree_errors=%d tree_repaired=%d data_extents=%d data_sectors=%d data_errors=%d data_repaired=%d parity_errors=%d parity_repaired=%d unrepairable=%d\n",
		rep.TreeBlocksScanned, rep.TreeCopiesChecked, rep.TreeErrorsFound, rep.TreeErrorsRepaired,
		rep.DataExtentsScanned, rep.DataSectorsChecked, rep.DataErrorsFound, rep.DataErrorsRepaired,
		rep.ParityErrorsFound, rep.ParityErrorsRepaired,
		rep.TotalUnrepairable())

	if *repair {
		if rep.TotalUnrepairable() > 0 {
			return fmt.Errorf("scrub -repair finished with %d unrepairable errors", rep.TotalUnrepairable())
		}
		return nil
	}
	if rep.TotalErrors() > 0 {
		return fmt.Errorf("scrub found %d errors (run with -repair to fix)", rep.TotalErrors())
	}
	return nil
}

func cmdBalance(args []string) error {
	fl := flag.NewFlagSet("balance", flag.ContinueOnError)
	dconvert := fl.String("dconvert", "", "convert DATA profile: single|dup|raid0|raid1|raid10|raid1c3|raid1c4|raid5|raid6")
	mconvert := fl.String("mconvert", "", "convert METADATA profile: single|dup|raid0|raid1|raid10|raid1c3|raid1c4|raid5|raid6")
	dusage := fl.Int("dusage", -1, "only balance DATA block groups with usage <= PCT (0..100)")
	mountPoint := fl.String("mount", "", "mounted drive/path (e.g. U:) for online balance via control pipe")
	controlPipe := fl.String("control-pipe", "", "explicit control pipe name for online balance")
	statusOnly := fl.Bool("status", false, "query online balance status")
	cancelOnly := fl.Bool("cancel", false, "cancel running online balance")
	asyncMode := fl.Bool("async", false, "start online balance and return immediately")
	timeoutSec := fl.Int("timeout-sec", 600, "wait timeout in seconds for online balance")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if pipe := resolveOnlineMaintPipe(*mountPoint, *controlPipe); pipe != "" {
		if len(fl.Args()) > 0 {
			return fmt.Errorf("balance: unexpected positional arguments when using -mount/-control-pipe")
		}
		req := btrfs.MaintenanceStartRequest{
			Type:     btrfs.MaintTypeBalance,
			DConvert: *dconvert,
			MConvert: *mconvert,
		}
		if *dusage >= 0 {
			du := *dusage
			req.DUsage = &du
		}
		return runOnlineMaintCLI(pipe, btrfs.MaintTypeBalance, req, *statusOnly, *cancelOnly, *asyncMode, *timeoutSec)
	}
	if *statusOnly || *cancelOnly || *asyncMode {
		return fmt.Errorf("balance: -status/-cancel/-async require -mount <mountpoint> or -control-pipe <name>")
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: balance [-part N] [-dconvert P] [-mconvert P] [-dusage PCT] [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-scan-dir DIR] [devices]")
	}
	var opts btrfs.BalanceOptions
	if *dconvert != "" {
		p, err := btrfs.ParseBlockGroupProfile(*dconvert)
		if err != nil {
			return err
		}
		opts.HasDataConvert = true
		opts.DataProfile = p
	}
	if *mconvert != "" {
		p, err := btrfs.ParseBlockGroupProfile(*mconvert)
		if err != nil {
			return err
		}
		opts.HasMetaConvert = true
		opts.MetaProfile = p
	}
	if *dusage >= 0 {
		opts.HasDataUsage = true
		opts.DataUsageMax = *dusage
	}
	var rep btrfs.BalanceReport
	if err := withRWScanPart(rest[0], *scanDir, *part, func(fs *btrfs.FS) error {
		var err error
		rep, err = fs.Balance(opts)
		return err
	}); err != nil {
		return err
	}
	fmt.Printf("balance: data_chunks=%d meta_chunks=%d extents_moved=%d chunks_removed=%d\n",
		rep.DataChunksRelocated, rep.MetaChunksRelocated, rep.ExtentsMoved, rep.ChunksRemoved)
	return nil
}

func cmdDiscard(args []string) error {
	fl := flag.NewFlagSet("discard", flag.ContinueOnError)
	mountPoint := fl.String("mount", "", "mounted drive/path (e.g. U:) for online discard via control pipe")
	controlPipe := fl.String("control-pipe", "", "explicit control pipe name for online discard")
	statusOnly := fl.Bool("status", false, "query online discard status")
	cancelOnly := fl.Bool("cancel", false, "cancel running online discard")
	asyncMode := fl.Bool("async", false, "start online discard and return immediately")
	timeoutSec := fl.Int("timeout-sec", 600, "wait timeout in seconds for online discard")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	if pipe := resolveOnlineMaintPipe(*mountPoint, *controlPipe); pipe != "" {
		if len(fl.Args()) > 0 {
			return fmt.Errorf("discard: unexpected positional arguments when using -mount/-control-pipe")
		}
		return runOnlineMaintCLI(pipe, btrfs.MaintTypeDiscard, btrfs.MaintenanceStartRequest{
			Type: btrfs.MaintTypeDiscard,
		}, *statusOnly, *cancelOnly, *asyncMode, *timeoutSec)
	}
	if *statusOnly || *cancelOnly || *asyncMode {
		return fmt.Errorf("discard: -status/-cancel/-async require -mount <mountpoint> or -control-pipe <name>")
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: discard [-mount X: | -control-pipe NAME] [-status] [-cancel] [-async] [-part N] [-scan-dir DIR] [devices]")
	}
	var rep btrfs.DiscardReport
	if err := withRWScanPart(rest[0], *scanDir, *part, func(fs *btrfs.FS) error {
		var err error
		rep, err = fs.Discard()
		return err
	}); err != nil {
		return err
	}
	fmt.Printf("discard: devices=%d ranges=%d bytes=%d\n", rep.DevicesProcessed, rep.RangesDiscarded, rep.BytesDiscarded)
	return nil
}

func cmdSend(args []string) error {
	fl := flag.NewFlagSet("send", flag.ContinueOnError)
	parent := fl.String("p", "", "parent subvolume path for incremental send")
	proto := fl.Uint("proto", 0, "btrfs-stream protocol version (1 or 2)")
	compressed := fl.Bool("compressed", false, "emit protocol v2 ENCODED_WRITE for compressed extents")
	force := fl.Bool("force", false, "overwrite existing output file (still refuses overwriting any source device/parent)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 3 {
		return fmt.Errorf("usage: send [-p <parent_subvol>] [-proto 1|2] [-compressed] [-force] <devices> <subvol_path> <outfile|->")
	}
	fs, devs, err := openRO(rest[0])
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sendOpts := btrfs.SendOptions{
		ParentPath: *parent,
		Proto:      uint32(*proto),
		Compressed: *compressed,
	}
	if rest[2] == "-" {
		return fs.Send(rest[1], os.Stdout, sendOpts)
	}
	srcPaths := btrfs.SplitDevicePaths(rest[0])
	return btrfs.WriteSendToFileAtomically(rest[2], srcPaths, devs, *force, func(w io.Writer) error {
		return fs.Send(rest[1], w, sendOpts)
	})
}

func cmdReceive(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: receive <devices> <target_dir_path> <infile|->")
	}
	var in io.Reader = os.Stdin
	if args[2] != "-" {
		f, err := os.Open(args[2])
		if err != nil {
			return err
		}
		defer f.Close()
		in = f
	}
	var rep btrfs.ReceiveReport
	if err := withRW(args[0], func(fs *btrfs.FS) error {
		var err error
		rep, err = fs.Receive(args[1], in)
		return err
	}); err != nil {
		return err
	}
	fmt.Printf("Received subvolume id=%d path=%s proto=%d cmds=%d\n",
		rep.SubvolID, rep.SubvolPath, rep.Proto, rep.CommandsCount)
	return nil
}

func cmdQuota(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: quota <show|enable|limit> ...")
	}
	sub := args[0]
	rest := args[1:]
	switch sub {
	case "show":
		if len(rest) != 1 {
			return fmt.Errorf("usage: quota show <devices>")
		}
		fs, devs, err := openRO(rest[0])
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()
		rep, err := fs.QuotaShow()
		if err != nil {
			return err
		}
		mode := "disabled"
		if rep.Enabled {
			if rep.SimpleMode {
				mode = "simple"
			} else {
				mode = "full"
			}
		}
		fmt.Printf("mode=%s enable_gen=%d generation=%d\n", mode, rep.Status.EnableGen, rep.Status.Generation)
		for _, g := range rep.Groups {
			fmt.Printf("qgroupid=%s referenced=%d exclusive=%d referenced_compressed=%d exclusive_compressed=%d max_referenced=%d max_exclusive=%d\n",
				btrfs.FormatQgroupID(g.QgroupID),
				g.Info.Referenced, g.Info.Exclusive,
				g.Info.ReferencedCompressed, g.Info.ExclusiveCompressed,
				g.Limit.MaxReferenced, g.Limit.MaxExclusive)
		}
		return nil

	case "enable":
		fl := flag.NewFlagSet("quota enable", flag.ContinueOnError)
		simple := fl.Bool("simple", true, "enable simple quota (squota)")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 1 {
			return fmt.Errorf("usage: quota enable [-simple] <devices>")
		}
		if err := withRW(pos[0], func(fs *btrfs.FS) error {
			return fs.QuotaEnable(*simple)
		}); err != nil {
			return err
		}
		fmt.Printf("Quota enabled (simple=%v)\n", *simple)
		return nil

	case "limit":
		if len(rest) != 3 && len(rest) != 4 {
			return fmt.Errorf("usage: quota limit <devices> <subvol_path> <max_ref_bytes> [max_excl_bytes]")
		}
		maxRef, err := strconv.ParseUint(rest[2], 10, 64)
		if err != nil {
			return fmt.Errorf("invalid max_ref_bytes %q: %w", rest[2], err)
		}
		hasExcl := false
		var maxExcl uint64
		if len(rest) == 4 {
			hasExcl = true
			maxExcl, err = strconv.ParseUint(rest[3], 10, 64)
			if err != nil {
				return fmt.Errorf("invalid max_excl_bytes %q: %w", rest[3], err)
			}
		}
		var qid uint64
		if err := withRW(rest[0], func(fs *btrfs.FS) error {
			var err error
			qid, err = fs.QuotaSetLimit(rest[1], maxRef, hasExcl, maxExcl)
			return err
		}); err != nil {
			return err
		}
		fmt.Printf("Quota limit set on qgroup %s max_referenced=%d max_exclusive=%d\n",
			btrfs.FormatQgroupID(qid), maxRef, maxExcl)
		return nil

	default:
		return fmt.Errorf("unknown quota subcommand %q (expected show|enable|limit)", sub)
	}
}

func cmdVerity(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: verity <enable|measure> <devices> <path>")
	}
	sub := args[0]
	rest := args[1:]
	if len(rest) != 2 {
		return fmt.Errorf("usage: verity %s <devices> <path>", sub)
	}
	switch sub {
	case "enable":
		var digest string
		if err := withRW(rest[0], func(fs *btrfs.FS) error {
			var err error
			digest, err = fs.EnableVerity(rest[1])
			return err
		}); err != nil {
			return err
		}
		fmt.Println(digest)
		return nil

	case "measure":
		fs, devs, err := openRO(rest[0])
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()
		digest, err := fs.MeasureVerity(rest[1])
		if err != nil {
			return err
		}
		fmt.Println(digest)
		return nil

	default:
		return fmt.Errorf("unknown verity subcommand %q (expected enable|measure)", sub)
	}
}

func cmdMkfs(args []string) error {
	fl := flag.NewFlagSet("mkfs", flag.ContinueOnError)
	label := fl.String("label", "", "filesystem volume label (max 255 bytes)")
	csumStr := fl.String("csum", "crc32c", "checksum algorithm: crc32c|xxhash|sha256|blake2")
	dataStr := fl.String("data", "", "data RAID profile: single|dup|raid0|raid1|raid10|raid1c3|raid1c4|raid5|raid6")
	metaStr := fl.String("metadata", "", "metadata RAID profile: dup|single|raid0|raid1|raid10|raid1c3|raid1c4|raid5|raid6")
	features := fl.String("features", "", "comma-separated features (default: free-space-tree,no-holes,skinny-metadata; optional: block-group-tree,squota,mixed-bg,raid-stripe-tree, or ^feature)")
	sectorSize := fl.Uint("sectorsize", 4096, "sector size in bytes (4096|16384|65536)")
	nodeSize := fl.Uint("nodesize", 0, "B-tree node size in bytes (power of 2 in 4096..65536; default max(16384, sectorsize))")
	sizeStr := fl.String("size", "", "size per new image/VHDX file (e.g. 128M, 1G, or bytes)")
	useVHDX := fl.Bool("vhdx", false, "create and format Windows-native dynamic VHDX container(s)")
	vhdxFixed := fl.Bool("vhdx-fixed", false, "create and format Windows-native fixed-size VHDX container(s)")
	vhdxLog := fl.Bool("vhdx-log", false, "opt-in: enable [MS-VHDX] metadata log journaling on BAT updates (slower writes; default off)")
	zonedEmu := fl.Bool("zoned-emu", false, "create and format strict virtual HM-SMR zoned image(s) (<path> + <path>.zoned.json)")
	zoneSizeStr := fl.String("zone-size", "16M", "zone size for -zoned-emu (power of 2 in 4M..8G)")
	convZones := fl.Uint("conv-zones", 0, "number of leading conventional zones for -zoned-emu (0 = full SWR, 2 = Conv SB + SWR data/meta)")
	maxOpenZones := fl.Uint("max-open-zones", 16, "max simultaneously open SWR zones for -zoned-emu (0 = unlimited)")
	maxActiveZones := fl.Uint("max-active-zones", 0, "max simultaneously active SWR zones for -zoned-emu (0 = unlimited)")
	force := fl.Bool("force", false, "overwrite existing filesystem or image/VHDX file")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data P] [-metadata P] [-features f1,f2] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-zoned-emu] [-zone-size 16M] [-conv-zones 0] [-max-open-zones 16] [-max-active-zones 0] [-force] <devices>")
	}

	paths := btrfs.SplitDevicePaths(rest[0])
	if len(paths) == 0 {
		return fmt.Errorf("mkfs: empty device list")
	}

	opts := btrfs.DefaultMkfsOptions()
	opts.Label = *label
	opts.SectorSize = uint32(*sectorSize)
	opts.NodeSize = uint32(*nodeSize)

	csumType, err := btrfs.ParseCsumType(*csumStr)
	if err != nil {
		return err
	}
	opts.CsumType = csumType

	if *dataStr != "" {
		dp, err := btrfs.ParseBlockGroupProfile(*dataStr)
		if err != nil {
			return err
		}
		opts.DataProfile = dp
		opts.HasDataProfile = true
	}
	if *metaStr != "" {
		mp, err := btrfs.ParseBlockGroupProfile(*metaStr)
		if err != nil {
			return err
		}
		opts.MetadataProfile = mp
		opts.HasMetadataProfile = true
	}
	if err := btrfs.ParseMkfsFeatures(*features, &opts); err != nil {
		return err
	}

	var sizeBytes uint64
	if *sizeStr != "" {
		sizeBytes, err = btrfs.ParseByteSize(*sizeStr)
		if err != nil {
			return err
		}
	}

	var rep btrfs.MkfsReport
	if *zonedEmu {
		if *useVHDX || *vhdxFixed {
			return fmt.Errorf("mkfs: -zoned-emu cannot be combined with -vhdx/-vhdx-fixed")
		}
		zoneSz, zerr := btrfs.ParseByteSize(*zoneSizeStr)
		if zerr != nil {
			return fmt.Errorf("mkfs: invalid -zone-size %q: %w", *zoneSizeStr, zerr)
		}
		rep, err = btrfs.PrepareAndFormatZonedEmuPaths(paths, sizeBytes, blockdev.EmulatedZonedOptions{
			Model:          blockdev.ZonedModelHostManaged,
			ZoneSize:       zoneSz,
			SectorSize:     int(opts.SectorSize),
			ConvZones:      uint32(*convZones),
			MaxOpenZones:   uint32(*maxOpenZones),
			MaxActiveZones: uint32(*maxActiveZones),
		}, *force, opts)
	} else {
		rep, err = btrfs.PrepareAndFormatPathsWithOptions(paths, sizeBytes, *useVHDX, *vhdxFixed, *force, opts, vhdx.OpenOptions{
			EnableWriteLog: *vhdxLog,
		})
	}
	if err != nil {
		return err
	}
	fmt.Printf("mkfs: fsid=%s label=%q devices=%d total=%d used=%d csum=%s sector=%d node=%d data=%s meta=%s sys=%s compat_ro=0x%x incompat=0x%x\n",
		btrfs.FormatUUID(rep.FSID), rep.Label, rep.NumDevices, rep.TotalBytes, rep.BytesUsed,
		btrfs.CsumTypeName(rep.CsumType), rep.SectorSize, rep.NodeSize,
		rep.DataProfile, rep.MetaProfile, rep.SysProfile, rep.CompatROFlags, rep.IncompatFlags)
	return nil
}

func cmdVHDX(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: vhdx diff [-force] <parent.vhdx> <child.avhdx> | vhdx compact <file.vhdx>")
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]
	switch sub {
	case "diff":
		fl := flag.NewFlagSet("vhdx diff", flag.ContinueOnError)
		force := fl.Bool("force", false, "overwrite existing child file")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 2 {
			return fmt.Errorf("usage: vhdx diff [-force] <parent.vhdx> <child.avhdx>")
		}
		if err := vhdx.CreateDifferencing(pos[0], pos[1], *force); err != nil {
			return err
		}
		fmt.Printf("vhdx diff: created %q (parent=%q)\n", pos[1], pos[0])
		return nil

	case "compact":
		fl := flag.NewFlagSet("vhdx compact", flag.ContinueOnError)
		noVhdxLog := fl.Bool("no-vhdx-log", false, "disable VHDX metadata write-log BAT protection during compact")
		vhdxLog := fl.Bool("vhdx-log", true, "enable VHDX metadata write-log BAT protection during compact (default true)")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 1 {
			return fmt.Errorf("usage: vhdx compact [-no-vhdx-log] <file.vhdx>")
		}
		rep, err := vhdx.CompactWithOptions(pos[0], vhdx.CompactOptions{
			DisableWriteLog: *noVhdxLog || !*vhdxLog,
		})
		if err != nil {
			return err
		}
		fmt.Printf("vhdx compact: before=%d after=%d saved=%d blocks_reclaimed=%d blocks_moved=%d\n",
			rep.BeforeBytes, rep.AfterBytes, rep.BeforeBytes-rep.AfterBytes, rep.BlocksReclaimed, rep.BlocksMoved)
		return nil

	case "resize":
		fl := flag.NewFlagSet("vhdx resize", flag.ContinueOnError)
		vhdxLog := fl.Bool("vhdx-log", false, "journal metadata/BAT updates via [MS-VHDX] circular log")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 2 {
			return fmt.Errorf("usage: vhdx resize [-vhdx-log] <file.vhdx> <new_size>")
		}
		newSize, err := btrfs.ParseByteSize(pos[1])
		if err != nil {
			return fmt.Errorf("vhdx resize: %w", err)
		}
		rep, err := vhdx.Resize(pos[0], newSize, vhdx.ResizeOptions{EnableWriteLog: *vhdxLog})
		if err != nil {
			return err
		}
		fmt.Printf("vhdx resize: %s %d -> %d (bat_relocated=%v)\n",
			pos[0], rep.OldVirtualSize, rep.NewVirtualSize, rep.BatRelocated)
		return nil

	default:
		return fmt.Errorf("unknown vhdx subcommand %q (expected diff|compact|resize)", sub)
	}
}

func cmdResize(args []string) error {
	fl := flag.NewFlagSet("resize", flag.ContinueOnError)
	devID := fl.Uint64("devid", 0, "target member devid (0 = sole device or devid=1)")
	part := fl.Int("part", 0, "1-based partition index (0 = auto)")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 2 {
		return fmt.Errorf("usage: resize [-devid ID] [-part N] [-scan-dir DIR] <devices> <size|+delta|-delta|max>")
	}
	targetID := *devID
	sizeSpec := rest[1]
	if prefID, prefSpec, hasPref, err := btrfs.SplitResizeSpec(sizeSpec); err == nil && hasPref {
		if targetID == 0 {
			targetID = prefID
		}
		sizeSpec = prefSpec
	}

	ds, sb, err := btrfs.OpenDeviceSetFull(rest[0], *scanDir, false, vhdx.OpenOptions{}, *part)
	if err != nil {
		return err
	}
	defer ds.Close()

	fs, err := btrfs.OpenDeviceSetWithFSOptions(ds, sb, btrfs.DefaultFSOptions())
	if err != nil {
		return err
	}
	rep, rerr := fs.ResizeDevice(targetID, sizeSpec)
	cerr := fs.Close()
	if rerr != nil {
		return rerr
	}
	if cerr != nil {
		return cerr
	}
	fmt.Printf("resize: devid=%d %d -> %d (total_bytes=%d, chunks_relocated=%d)\n",
		rep.DevID, rep.OldBytes, rep.NewBytes, rep.TotalBytes, rep.ChunksRelocated)
	return nil
}

func cmdDevice(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: device add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device> | device remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>")
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]
	switch sub {
	case "add":
		fl := flag.NewFlagSet("device add", flag.ContinueOnError)
		force := fl.Bool("force", false, "overwrite existing filesystem/Btrfs signature on new device")
		part := fl.Int("part", 0, "1-based partition index for existing devices (0 = auto)")
		scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 2 {
			return fmt.Errorf("usage: device add [-force] [-part N] [-scan-dir DIR] <existing_devices> <new_device>")
		}
		ds, sb, err := btrfs.OpenDeviceSetFull(pos[0], *scanDir, false, vhdx.OpenOptions{}, *part)
		if err != nil {
			return err
		}
		origMembers := ds.Members()
		newDev, err := btrfs.OpenNewBlockDevice(pos[1], vhdx.OpenOptions{}, 0)
		if err != nil {
			_ = ds.Close()
			return err
		}
		defer func() {
			closed := make(map[blockdev.Device]struct{})
			for _, m := range origMembers {
				if m.Dev != nil {
					_ = m.Dev.Close()
					closed[m.Dev] = struct{}{}
				}
			}
			if _, ok := closed[newDev]; !ok {
				_ = newDev.Close()
			}
		}()

		fs, err := btrfs.OpenDeviceSetWithFSOptions(ds, sb, btrfs.DefaultFSOptions())
		if err != nil {
			return err
		}
		rep, aerr := fs.AddDevice(newDev, pos[1], *force)
		cerr := fs.Close()
		if aerr != nil {
			return aerr
		}
		if cerr != nil {
			return cerr
		}
		fmt.Printf("device add: devid=%d uuid=%s size=%d (num_devices=%d, total_bytes=%d)\n",
			rep.DevID, btrfs.FormatUUID(rep.UUID), rep.DevBytes, rep.NumDevices, rep.TotalBytes)
		return nil

	case "remove":
		fl := flag.NewFlagSet("device remove", flag.ContinueOnError)
		part := fl.Int("part", 0, "1-based partition index (0 = auto)")
		scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 2 {
			return fmt.Errorf("usage: device remove [-part N] [-scan-dir DIR] <devices> <dev_path_or_devid|missing>")
		}
		isMissingArg := strings.EqualFold(strings.TrimSpace(pos[1]), "missing")
		ds, sb, err := btrfs.OpenDeviceSetFull(pos[0], *scanDir, false, vhdx.OpenOptions{}, *part)
		if err != nil {
			return err
		}
		// Keep references to all opened devices so removed devices are still cleanly closed after superblock wipe.
		origMembers := ds.Members()
		defer func() {
			for _, m := range origMembers {
				if m.Dev != nil {
					_ = m.Dev.Close()
				}
			}
		}()

		openOpts := btrfs.DefaultFSOptions()
		if isMissingArg {
			openOpts.Degraded = true
			openOpts.DegradedRW = true
		} else if uint64(ds.Count()) < sb.NumDevices {
			if id, perr := strconv.ParseUint(strings.TrimSpace(pos[1]), 10, 64); perr == nil && id > 0 && !ds.Has(id) {
				openOpts.Degraded = true
				openOpts.DegradedRW = true
			}
		}
		fs, err := btrfs.OpenDeviceSetWithFSOptions(ds, sb, openOpts)
		if err != nil {
			return err
		}
		targetID, isMissing, err := fs.ResolveDeviceTarget(pos[1])
		if err != nil {
			_ = fs.Close()
			return err
		}
		rep, rerr := fs.RemoveDevice(targetID, isMissing)
		cerr := fs.Close()
		if rerr != nil {
			return rerr
		}
		if cerr != nil {
			return cerr
		}
		fmt.Printf("device remove: devid=%d chunks_relocated=%d superblocks_wiped=%v (num_devices=%d, total_bytes=%d)\n",
			rep.DevID, rep.ChunksRelocated, rep.SuperblocksWiped, rep.NumDevices, rep.TotalBytes)
		return nil

	default:
		return fmt.Errorf("unknown device subcommand %q (expected add|remove)", sub)
	}
}

func cmdDefender(args []string) error {
	return runDefenderCLI(defender.DefaultManager(), args, os.Stdout)
}

func runDefenderCLI(mgr *defender.Manager, args []string, out io.Writer) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: defender status [-json] | defender add -confirm [-process] <target> | defender remove [-process] <target>")
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]

	switch sub {
	case "status":
		fl := flag.NewFlagSet("defender status", flag.ContinueOnError)
		asJSON := fl.Bool("json", false, "output JSON")
		if err := fl.Parse(rest); err != nil {
			return err
		}
		if len(fl.Args()) != 0 {
			return fmt.Errorf("usage: defender status [-json]")
		}
		st := mgr.Status(context.Background())
		if *asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(st)
		}
		printDefenderStatus(out, st)
		return nil

	case "add", "remove":
		confirm, isProcess, asJSON, positional, err := parseDefenderMutationArgs(sub, rest)
		if err != nil {
			return err
		}
		if len(positional) != 1 {
			if sub == "add" {
				return fmt.Errorf("usage: defender add -confirm [-process] [-json] <target>")
			}
			return fmt.Errorf("usage: defender remove [-process] [-json] <target>")
		}
		kind := "path"
		if isProcess {
			kind = "process"
		}
		res, err := mgr.ApplyExclusion(context.Background(), defender.ExclusionRequest{
			Action:    sub,
			Kind:      kind,
			Target:    positional[0],
			Confirmed: confirm,
		})
		if err != nil {
			return err
		}
		if asJSON {
			enc := json.NewEncoder(out)
			enc.SetIndent("", "  ")
			return enc.Encode(res)
		}
		fmt.Fprintf(out, "defender %s: kind=%s target=%q ok=%v\n", res.Action, res.Kind, res.Target, res.OK)
		printDefenderStatus(out, res.Status)
		return nil

	default:
		return fmt.Errorf("unknown defender subcommand %q (expected status|add|remove)", sub)
	}
}

func parseDefenderMutationArgs(sub string, args []string) (confirm, isProcess, asJSON bool, positional []string, err error) {
	endOfFlags := false
	for _, a := range args {
		if endOfFlags {
			positional = append(positional, a)
			continue
		}
		switch a {
		case "--":
			endOfFlags = true
		case "-confirm", "--confirm":
			confirm = true
		case "-process", "--process":
			isProcess = true
		case "-json", "--json":
			asJSON = true
		default:
			if strings.HasPrefix(a, "-") && a != "-" {
				return false, false, false, nil, fmt.Errorf("unknown flag %q for defender %s", a, sub)
			}
			positional = append(positional, a)
		}
	}
	return confirm, isProcess, asJSON, positional, nil
}

func printDefenderStatus(out io.Writer, st defender.Status) {
	fmt.Fprintf(out, "Available:          %v\n", st.Available)
	fmt.Fprintf(out, "IsAdmin:            %v\n", st.IsAdmin)
	fmt.Fprintf(out, "AntivirusEnabled:   %v\n", st.AntivirusEnabled)
	fmt.Fprintf(out, "RealTimeProtection: %v\n", st.RealTimeProtectionEnabled)
	fmt.Fprintf(out, "TamperProtected:    %v\n", st.TamperProtected)
	fmt.Fprintf(out, "CanManage:          %v\n", st.CanManage)
	if len(st.ExclusionPaths) == 0 {
		fmt.Fprintln(out, "ExclusionPaths:     (none)")
	} else {
		fmt.Fprintf(out, "ExclusionPaths:     %s\n", strings.Join(st.ExclusionPaths, ", "))
	}
	if len(st.ExclusionProcesses) == 0 {
		fmt.Fprintln(out, "ExclusionProcesses: (none)")
	} else {
		fmt.Fprintf(out, "ExclusionProcesses: %s\n", strings.Join(st.ExclusionProcesses, ", "))
	}
	if st.Error != "" {
		fmt.Fprintf(out, "Error:              %s\n", st.Error)
	}
}

func cmdRescue(args []string) error {
	return cmdRescueWithStreams(args, os.Stdout, os.Stderr)
}

func cmdRescueWithStreams(args []string, out io.Writer, errOut io.Writer) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>")
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	switch sub {
	case "zero-log":
		return cmdRescueZeroLog(args[1:], out, errOut)
	default:
		return fmt.Errorf("unknown rescue subcommand %q (expected zero-log)", sub)
	}
}

func cmdRescueZeroLog(args []string, out io.Writer, errOut io.Writer) error {
	var (
		scanDir            string
		part               int
		dryRun             bool
		confirm            bool
		understandDataLoss bool
		positional         []string
	)
	endOfFlags := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if endOfFlags {
			positional = append(positional, a)
			continue
		}
		switch {
		case a == "--":
			endOfFlags = true
		case a == "-dry-run" || a == "--dry-run":
			dryRun = true
		case a == "-confirm" || a == "--confirm":
			confirm = true
		case a == "-i-understand-data-loss" || a == "--i-understand-data-loss":
			understandDataLoss = true
		case a == "-scan-dir" || a == "--scan-dir":
			if i+1 >= len(args) {
				return fmt.Errorf("missing value for %s", a)
			}
			i++
			scanDir = args[i]
		case strings.HasPrefix(a, "-scan-dir=") || strings.HasPrefix(a, "--scan-dir="):
			scanDir = a[strings.IndexByte(a, '=')+1:]
		case a == "-part" || a == "--part":
			if i+1 >= len(args) {
				return fmt.Errorf("missing value for %s", a)
			}
			i++
			n, err := strconv.Atoi(args[i])
			if err != nil || n < 0 {
				return fmt.Errorf("invalid -part value %q", args[i])
			}
			part = n
		case strings.HasPrefix(a, "-part=") || strings.HasPrefix(a, "--part="):
			v := a[strings.IndexByte(a, '=')+1:]
			n, err := strconv.Atoi(v)
			if err != nil || n < 0 {
				return fmt.Errorf("invalid -part value %q", v)
			}
			part = n
		case strings.HasPrefix(a, "-") && a != "-":
			return fmt.Errorf("unknown flag %q for rescue zero-log", a)
		default:
			positional = append(positional, a)
		}
	}
	if len(positional) != 1 {
		return fmt.Errorf("usage: rescue zero-log [-part N] [-scan-dir DIR] [-dry-run] [-confirm] [-i-understand-data-loss] <devices>")
	}

	deviceSpec := positional[0]
	// Fail-closed: open devices READ-ONLY unless BOTH explicit confirmation flags are set and not -dry-run.
	openRO := dryRun || !confirm || !understandDataLoss
	ds, sb, err := btrfs.OpenDeviceSetFull(deviceSpec, scanDir, openRO, vhdx.OpenOptions{}, part)
	if err != nil {
		return err
	}
	defer ds.Close()

	rep, err := btrfs.ZeroLogDeviceSet(ds, sb, btrfs.ZeroLogOptions{
		DryRun:             dryRun,
		Confirm:            confirm,
		UnderstandDataLoss: understandDataLoss,
	})
	if err != nil {
		if err == btrfs.ErrConfirmationRequired {
			fmt.Fprintf(errOut, "HIGH-RISK RESCUE WARNING: clearing log_root permanently discards uncommitted Linux fsync tree log entries and may lose recently fsync'd data!\n")
			fmt.Fprintf(errOut, "Volume FSID:         %s\n", btrfs.FormatUUID(rep.FSID))
			fmt.Fprintf(errOut, "Volume Label:        %q\n", rep.Label)
			fmt.Fprintf(errOut, "Generation:          %d\n", rep.Generation)
			fmt.Fprintf(errOut, "CsumType:            %s\n", btrfs.CsumTypeName(rep.CsumType))
			fmt.Fprintf(errOut, "Detected log_root:   0x%x (transid=%d, level=%d)\n", rep.PreviousLogRoot, rep.PreviousLogRootTransID, rep.PreviousLogRootLevel)
			fmt.Fprintf(errOut, "Target Devices:      %d (%d superblock mirror(s))\n", rep.TargetDevices, rep.TargetSuperblocks)
			fmt.Fprintf(errOut, "No bytes were written. Re-run with BOTH confirmation flags to proceed:\n")
			fmt.Fprintf(errOut, "  btrfs-win-go rescue zero-log -confirm -i-understand-data-loss %s\n", deviceSpec)
		}
		return err
	}

	fmt.Fprintf(out, "Volume FSID:         %s\n", btrfs.FormatUUID(rep.FSID))
	fmt.Fprintf(out, "Volume Label:        %q\n", rep.Label)
	fmt.Fprintf(out, "Generation:          %d\n", rep.Generation)
	fmt.Fprintf(out, "CsumType:            %s\n", btrfs.CsumTypeName(rep.CsumType))
	fmt.Fprintf(out, "Previous log_root:   0x%x (transid=%d, level=%d)\n", rep.PreviousLogRoot, rep.PreviousLogRootTransID, rep.PreviousLogRootLevel)
	switch {
	case rep.AlreadyClean:
		fmt.Fprintln(out, "Status:              no-op (log_root is already 0; no bytes written)")
	case rep.DryRun:
		fmt.Fprintf(out, "Status:              dry-run (would clear log_root across %d device(s), %d superblock mirror(s); no bytes written)\n",
			rep.TargetDevices, rep.TargetSuperblocks)
	default:
		fmt.Fprintf(out, "DevicesUpdated:      %d\n", rep.DevicesUpdated)
		fmt.Fprintf(out, "SuperblocksUpdated:  %d\n", rep.SuperblocksUpdated)
		fmt.Fprintln(out, "Status:              cleared (log_root=0, log_root_transid=0, log_root_level=0)")
	}
	return nil
}

func defaultWebUIStateFile() string {
	// Prefer <repo-root>/var/webui-volumes.json if running from repo checkout.
	cwd, err := os.Getwd()
	if err == nil {
		cur := cwd
		for i := 0; i < 4; i++ {
			if st, serr := os.Stat(filepath.Join(cur, "var")); serr == nil && st.IsDir() {
				return filepath.Join(cur, "var", "webui-volumes.json")
			}
			parent := filepath.Dir(cur)
			if parent == cur {
				break
			}
			cur = parent
		}
		return filepath.Join(cwd, "var", "webui-volumes.json")
	}
	return filepath.Join(os.TempDir(), "btrfs-win-webui-volumes.json")
}

func cmdUI(args []string) error {
	fl := flag.NewFlagSet("ui", flag.ContinueOnError)
	listen := fl.String("listen", "127.0.0.1:8787", "HTTP listen address (default 127.0.0.1:8787; use 0.0.0.0:8787 for LAN)")
	stateFile := fl.String("state-file", "", "path to persisted volume registry JSON (default var/webui-volumes.json)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	sf := *stateFile
	if sf == "" {
		sf = defaultWebUIStateFile()
	}

	srv, err := webui.NewServer(webui.Config{
		ListenAddr: *listen,
		StateFile:  sf,
	})
	if err != nil {
		return err
	}
	defer srv.Close()

	httpSrv := &http.Server{
		Addr:    *listen,
		Handler: srv.Handler(),
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)

	errCh := make(chan error, 1)
	go func() {
		fmt.Printf("btrfs-win Go REST API v1 control plane listening on http://%s (state=%s)\n", *listen, sf)
		fmt.Printf("Serve web/dist separately with Caddy and proxy /api/* -> http://%s. Press Ctrl+C to stop.\n", *listen)
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			errCh <- err
		}
		close(errCh)
	}()

	select {
	case err := <-errCh:
		return err
	case <-sigCh:
		fmt.Println("\nShutting down control plane and unmounting active volumes...")
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(ctx)
		srv.Close()
		return nil
	}
}
