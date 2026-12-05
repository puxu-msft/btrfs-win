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
	case "chattr":
		err = cmdChattr(args)
	case "scrub":
		err = cmdScrub(args)
	case "balance":
		err = cmdBalance(args)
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
	case "ui", "api":
		err = cmdUI(args)
	case "mount":
		err = cmdMount(args)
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
	fmt.Fprintln(os.Stderr, "  inspect [-backends] [-scan-dir DIR] [devices]      Show backend/SIMD info, superblock, chunks, block groups, subvols")
	fmt.Fprintln(os.Stderr, "  ls [-subvol ID] <image> [path]                     List directory entries")
	fmt.Fprintln(os.Stderr, "  cat [-subvol ID] <image> <path>                    Print file contents to stdout")
	fmt.Fprintln(os.Stderr, "  verify <image>                                     Verify all tree blocks, checksums, and compressed extents")
	fmt.Fprintln(os.Stderr, "  write [-compress none|zlib|zstd|lzo] [-nocow] <image> <path> [srcfile]")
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
	fmt.Fprintln(os.Stderr, "  chattr <devices> <path> <+C|-C|+m|-m>              Set/clear NOCOW(+C) or NOCOMPRESS(+m)")
	fmt.Fprintln(os.Stderr, "  scrub [-repair] [-scan-dir DIR] <devices>          Verify all metadata/data replicas and optionally repair")
	fmt.Fprintln(os.Stderr, "  balance [-dconvert P] [-mconvert P] [-dusage PCT] [-scan-dir DIR] <devices>")
	fmt.Fprintln(os.Stderr, "  discard [-scan-dir DIR] <devices>                  Discard/TRIM unused device and block-group free space")
	fmt.Fprintln(os.Stderr, "  send [-p <parent>] [-proto 1|2] [-compressed] <devices> <subvol_path> <outfile|->")
	fmt.Fprintln(os.Stderr, "  receive <devices> <target_dir_path> <infile|->")
	fmt.Fprintln(os.Stderr, "  quota show <devices> | quota enable [-simple] <devices> | quota limit <devices> <subvol> <max_ref> [max_excl]")
	fmt.Fprintln(os.Stderr, "  verity enable <devices> <path> | verity measure <devices> <path>")
	fmt.Fprintln(os.Stderr, "  mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data P] [-metadata P] [-features F] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-force] <devices>")
	fmt.Fprintln(os.Stderr, "  vhdx diff [-force] <parent.vhdx> <child.avhdx> | vhdx compact <file.vhdx>")
	fmt.Fprintln(os.Stderr, "  defender status [-json] | defender add -confirm [-process] <target> | defender remove [-process] <target>")
	fmt.Fprintln(os.Stderr, "  ui|api [-listen 127.0.0.1:8787] [-state-file PATH] Start REST API v1 control plane (pair with Caddy + web/dist)")
	fmt.Fprintln(os.Stderr, "  mount [-ro] [-sync] [-discard] [-vhdx-log] [-compress none|zlib|zstd|lzo] [-volname NAME] [-scan-dir DIR] [-ready-file P] [-stop-file P] [-debug] <devices> <mountpoint>")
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
	return openRWWithScan(deviceSpec, "")
}

func openRWWithScan(deviceSpec, scanDir string) (*btrfs.FS, []blockdev.Device, error) {
	devs, err := btrfs.OpenDevices(deviceSpec, scanDir, false)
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
	return openROWithScan(deviceSpec, "")
}

func openROWithScan(deviceSpec, scanDir string) (*btrfs.FS, []blockdev.Device, error) {
	devs, err := btrfs.OpenDevices(deviceSpec, scanDir, true)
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

func cmdInspect(args []string) error {
	fl := flag.NewFlagSet("inspect", flag.ContinueOnError)
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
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
		return fmt.Errorf("usage: inspect [-backends] [-scan-dir DIR] [devices]")
	}
	fs, devs, err := openROWithScan(rest[0], *scanDir)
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
	fmt.Printf("DefaultSubvol:   %d\n", fs.DefaultSubvolID())

	devItems := fs.Devices()
	fmt.Printf("\nDevices (%d):\n", len(devItems))
	for _, di := range devItems {
		fmt.Printf("  devid=%d total=%d used=%d uuid=%s\n", di.DevID, di.TotalBytes, di.BytesUsed, btrfs.FormatUUID(di.UUID))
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
	subvol := fl.Uint64("subvol", 0, "subvolume ID (0 = default)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) < 1 || len(rest) > 2 {
		return fmt.Errorf("usage: ls [-subvol ID] <image> [path]")
	}
	p := "/"
	if len(rest) == 2 {
		p = rest[1]
	}

	fs, devs, err := openRO(rest[0])
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sv := *subvol
	if sv == 0 {
		sv = fs.DefaultSubvolID()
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
	subvol := fl.Uint64("subvol", 0, "subvolume ID (0 = default)")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 2 {
		return fmt.Errorf("usage: cat [-subvol ID] <image> <path>")
	}

	fs, devs, err := openRO(rest[0])
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sv := *subvol
	if sv == 0 {
		sv = fs.DefaultSubvolID()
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
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: verify [-scan-dir DIR] <devices>")
	}
	fs, devs, err := openROWithScan(rest[0], *scanDir)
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

func withRW(deviceSpec string, fn func(*btrfs.FS) error) error {
	return withRWScan(deviceSpec, "", fn)
}

func withRWScan(deviceSpec, scanDir string, fn func(*btrfs.FS) error) error {
	fs, devs, err := openRWWithScan(deviceSpec, scanDir)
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
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) < 2 || len(rest) > 3 {
		return fmt.Errorf("usage: write [-compress none|zlib|zstd|lzo] [-nocow] <image> <path> [srcfile]")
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
	return withRW(rest[0], func(fs *btrfs.FS) error {
		return fs.WriteFileWithOptions(rest[1], data, 0o644, opts)
	})
}

func cmdMkdir(args []string) error {
	if len(args) != 2 {
		return fmt.Errorf("usage: mkdir <image> <path>")
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.Mkdir(args[1], 0o755)
	})
}

func cmdRm(args []string) error {
	if len(args) != 2 {
		return fmt.Errorf("usage: rm <image> <path>")
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.Remove(args[1])
	})
}

func cmdMv(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: mv <image> <oldpath> <newpath>")
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.Rename(args[1], args[2])
	})
}

func cmdTruncate(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: truncate <image> <path> <size>")
	}
	sz, err := strconv.ParseUint(args[2], 10, 64)
	if err != nil {
		return fmt.Errorf("invalid size %q: %w", args[2], err)
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.Truncate(args[1], sz)
	})
}

func cmdSymlink(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: symlink <image> <target> <linkpath>")
	}
	return withRW(args[0], func(fs *btrfs.FS) error {
		return fs.Symlink(args[1], args[2])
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

func cmdScrub(args []string) error {
	fl := flag.NewFlagSet("scrub", flag.ContinueOnError)
	repair := fl.Bool("repair", false, "repair corrupted replicas from healthy mirrors")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: scrub [-repair] [-scan-dir DIR] <devices>")
	}

	devs, err := btrfs.OpenDevices(rest[0], *scanDir, !*repair)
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
	fmt.Printf("scrub: tree_blocks=%d tree_copies=%d tree_errors=%d tree_repaired=%d data_extents=%d data_sectors=%d data_errors=%d data_repaired=%d unrepairable=%d\n",
		rep.TreeBlocksScanned, rep.TreeCopiesChecked, rep.TreeErrorsFound, rep.TreeErrorsRepaired,
		rep.DataExtentsScanned, rep.DataSectorsChecked, rep.DataErrorsFound, rep.DataErrorsRepaired,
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
	dconvert := fl.String("dconvert", "", "convert DATA profile: single|dup|raid0|raid1|raid10|raid1c3|raid1c4")
	mconvert := fl.String("mconvert", "", "convert METADATA profile: single|dup|raid0|raid1|raid10|raid1c3|raid1c4")
	dusage := fl.Int("dusage", -1, "only balance DATA block groups with usage <= PCT (0..100)")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: balance [-dconvert P] [-mconvert P] [-dusage PCT] [-scan-dir DIR] <devices>")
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
	if err := withRWScan(rest[0], *scanDir, func(fs *btrfs.FS) error {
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
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: discard [-scan-dir DIR] <devices>")
	}
	var rep btrfs.DiscardReport
	if err := withRWScan(rest[0], *scanDir, func(fs *btrfs.FS) error {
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
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 3 {
		return fmt.Errorf("usage: send [-p <parent_subvol>] [-proto 1|2] [-compressed] <devices> <subvol_path> <outfile|->")
	}
	fs, devs, err := openRO(rest[0])
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	var out io.Writer = os.Stdout
	var f *os.File
	if rest[2] != "-" {
		f, err = os.Create(rest[2])
		if err != nil {
			return err
		}
		defer f.Close()
		out = f
	}
	err = fs.Send(rest[1], out, btrfs.SendOptions{
		ParentPath: *parent,
		Proto:      uint32(*proto),
		Compressed: *compressed,
	})
	if err != nil {
		return err
	}
	if f != nil {
		return f.Close()
	}
	return nil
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
	dataStr := fl.String("data", "", "data RAID profile: single|dup|raid0|raid1|raid10|raid1c3|raid1c4")
	metaStr := fl.String("metadata", "", "metadata RAID profile: dup|single|raid0|raid1|raid10|raid1c3|raid1c4")
	features := fl.String("features", "", "comma-separated features (default: free-space-tree,no-holes,skinny-metadata; optional: block-group-tree,squota,mixed-bg,raid-stripe-tree, or ^feature)")
	sectorSize := fl.Uint("sectorsize", 4096, "sector size in bytes (4096)")
	nodeSize := fl.Uint("nodesize", 16384, "B-tree node size in bytes (4096..65536)")
	sizeStr := fl.String("size", "", "size per new image/VHDX file (e.g. 128M, 1G, or bytes)")
	useVHDX := fl.Bool("vhdx", false, "create and format Windows-native dynamic VHDX container(s)")
	vhdxFixed := fl.Bool("vhdx-fixed", false, "create and format Windows-native fixed-size VHDX container(s)")
	vhdxLog := fl.Bool("vhdx-log", false, "opt-in: enable [MS-VHDX] metadata log journaling on BAT updates (slower writes; default off)")
	force := fl.Bool("force", false, "overwrite existing filesystem or image/VHDX file")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) != 1 {
		return fmt.Errorf("usage: mkfs [-label NAME] [-csum crc32c|xxhash|sha256|blake2] [-data P] [-metadata P] [-features f1,f2] [-sectorsize 4096] [-nodesize 16384] [-size BYTES] [-vhdx] [-vhdx-fixed] [-vhdx-log] [-force] <devices>")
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

	rep, err := btrfs.PrepareAndFormatPathsWithOptions(paths, sizeBytes, *useVHDX, *vhdxFixed, *force, opts, vhdx.OpenOptions{
		EnableWriteLog: *vhdxLog,
	})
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
		if err := fl.Parse(rest); err != nil {
			return err
		}
		pos := fl.Args()
		if len(pos) != 1 {
			return fmt.Errorf("usage: vhdx compact <file.vhdx>")
		}
		rep, err := vhdx.Compact(pos[0])
		if err != nil {
			return err
		}
		fmt.Printf("vhdx compact: before=%d after=%d saved=%d blocks_reclaimed=%d blocks_moved=%d\n",
			rep.BeforeBytes, rep.AfterBytes, rep.BeforeBytes-rep.AfterBytes, rep.BlocksReclaimed, rep.BlocksMoved)
		return nil

	default:
		return fmt.Errorf("unknown vhdx subcommand %q (expected diff|compact)", sub)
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

func cmdMount(args []string) error {
	fl := flag.NewFlagSet("mount", flag.ContinueOnError)
	ro := fl.Bool("ro", false, "mount read-only")
	syncMode := fl.Bool("sync", false, "commit every write synchronously (disables writeback coalescing)")
	discardMode := fl.Bool("discard", false, "enable online discard/TRIM of freed extents after commit")
	vhdxLog := fl.Bool("vhdx-log", false, "opt-in: enable [MS-VHDX] metadata log journaling on BAT updates (default off)")
	compressStr := fl.String("compress", "none", "transparent write compression: none|zlib|zstd|lzo")
	volName := fl.String("volname", "", "override Windows volume label")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for additional FSID members")
	debugLog := fl.Bool("debug", false, "enable WinFsp debug log")
	readyFile := fl.String("ready-file", "", "write effective mountpoint to this file once mounted")
	stopFile := fl.String("stop-file", "", "unmount cleanly and exit when this file appears")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) < 1 || len(rest) > 2 {
		return fmt.Errorf("usage: mount [-ro] [-sync] [-discard] [-vhdx-log] [-compress none|zlib|zstd|lzo] [-volname NAME] [-scan-dir DIR] [-debug] [-ready-file PATH] [-stop-file PATH] <devices> [mountpoint]")
	}
	compAlgo, err := btrfs.ParseCompression(*compressStr)
	if err != nil {
		return err
	}
	src := rest[0]
	mountPoint := ""
	if len(rest) == 2 {
		mountPoint = rest[1]
	}

	devs, err := btrfs.OpenDevicesWithOptions(src, *scanDir, *ro, vhdx.OpenOptions{
		EnableWriteLog: *vhdxLog,
	})
	if err != nil {
		return err
	}
	defer closeDevices(devs)

	fs, err := btrfs.OpenMulti(devs)
	if err != nil {
		return err
	}
	defer fs.Close()

	if !*ro {
		if *syncMode {
			if err := fs.SetSyncMode(true); err != nil {
				return err
			}
		}
		if *discardMode {
			fs.SetDiscard(true)
		}
		if compAlgo != btrfs.CompressNone {
			if err := fs.SetCompression(compAlgo); err != nil {
				return err
			}
		}
	}

	host, err := winfsp.Mount(fs, devs[0], winfsp.MountOptions{
		MountPoint: mountPoint,
		VolumeName: *volName,
		ReadOnly:   *ro,
		SyncMode:   *syncMode,
		DebugLog:   *debugLog,
	})
	if err != nil {
		return err
	}
	defer host.Stop()

	effectiveMP := host.MountPoint()
	if effectiveMP == "" {
		effectiveMP = mountPoint
	}
	if *readyFile != "" {
		tmpReady := *readyFile + ".tmp"
		if err := os.WriteFile(tmpReady, []byte(effectiveMP+"\n"), 0o600); err == nil {
			_ = os.Rename(tmpReady, *readyFile)
		}
	}

	modeStr := "read-write (writeback)"
	if *ro {
		modeStr = "read-only"
	} else if *syncMode {
		modeStr = "read-write (sync)"
	}
	fmt.Printf("Mounted %s at %s (%s). Press Ctrl+C to unmount.\n", src, effectiveMP, modeStr)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)

	doneCh := make(chan struct{})
	go func() {
		host.Wait()
		close(doneCh)
	}()

	stopFileCh := make(chan struct{})
	if *stopFile != "" {
		go func() {
			ticker := time.NewTicker(50 * time.Millisecond)
			defer ticker.Stop()
			for {
				select {
				case <-doneCh:
					return
				case <-ticker.C:
					if _, err := os.Stat(*stopFile); err == nil {
						close(stopFileCh)
						return
					}
				}
			}
		}()
	}

	select {
	case <-sigCh:
		fmt.Println("Unmounting...")
		host.Stop()
	case <-stopFileCh:
		fmt.Println("Stop signal received, unmounting...")
		host.Stop()
	case <-doneCh:
		fmt.Println("Dispatcher stopped.")
	}
	return nil
}
