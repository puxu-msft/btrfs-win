package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"sort"
	"strings"
	"syscall"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
	"github.com/puxu/btrfs-win/go/pkg/btrfs"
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
	fmt.Fprintln(os.Stderr, "  inspect <image>                       Show superblock, chunks, block groups, and subvolumes")
	fmt.Fprintln(os.Stderr, "  ls [-subvol ID] <image> [path]        List directory entries")
	fmt.Fprintln(os.Stderr, "  cat [-subvol ID] <image> <path>       Print file contents to stdout")
	fmt.Fprintln(os.Stderr, "  verify <image>                        Verify all tree blocks, checksums, and compressed extents")
	fmt.Fprintln(os.Stderr, "  write <image> <path> [srcfile]        Write stdin or srcfile into <path> on image")
	fmt.Fprintln(os.Stderr, "  mkdir <image> <path>                  Create directory on image")
	fmt.Fprintln(os.Stderr, "  rm <image> <path>                     Remove file, symlink, or empty directory")
	fmt.Fprintln(os.Stderr, "  mv <image> <oldpath> <newpath>        Rename file or directory")
	fmt.Fprintln(os.Stderr, "  truncate <image> <path> <size>        Truncate file to <size> bytes")
	fmt.Fprintln(os.Stderr, "  symlink <image> <target> <linkpath>   Create symbolic link")
	fmt.Fprintln(os.Stderr, "  mount [-ro] [-sync] [-volname NAME] [-debug] <image-or-dev> <mountpoint>")
}

func openRW(imagePath string) (*btrfs.FS, blockdev.Device, error) {
	dev, err := blockdev.Open(imagePath, false)
	if err != nil {
		return nil, nil, err
	}
	fs, err := btrfs.Open(dev)
	if err != nil {
		_ = dev.Close()
		return nil, nil, err
	}
	return fs, dev, nil
}

func openRO(imagePath string) (*btrfs.FS, blockdev.Device, error) {
	dev, err := blockdev.Open(imagePath, true)
	if err != nil {
		return nil, nil, err
	}
	fs, err := btrfs.Open(dev)
	if err != nil {
		_ = dev.Close()
		return nil, nil, err
	}
	return fs, dev, nil
}

func cmdInspect(args []string) error {
	if len(args) != 1 {
		return fmt.Errorf("usage: inspect <image>")
	}
	fs, dev, err := openRO(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()

	sb := fs.Superblock()
	fmt.Printf("Label:           %q\n", sb.LabelString())
	fmt.Printf("FSID:            %s\n", btrfs.FormatUUID(sb.FSID))
	fmt.Printf("Generation:      %d\n", sb.Generation)
	fmt.Printf("CsumType:        %d (%s)\n", sb.CsumType, btrfs.CsumTypeName(sb.CsumType))
	fmt.Printf("SectorSize:      %d\n", sb.SectorSize)
	fmt.Printf("NodeSize:        %d\n", sb.NodeSize)
	fmt.Printf("TotalBytes:      %d\n", sb.TotalBytes)
	fmt.Printf("BytesUsed:       %d\n", sb.BytesUsed)
	fmt.Printf("CompatROFlags:   0x%x\n", sb.CompatROFlags)
	fmt.Printf("IncompatFlags:   0x%x\n", sb.IncompatFlags)
	fmt.Printf("DefaultSubvol:   %d\n", fs.DefaultSubvolID())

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

	fs, dev, err := openRO(rest[0])
	if err != nil {
		return err
	}
	defer dev.Close()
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

	fs, dev, err := openRO(rest[0])
	if err != nil {
		return err
	}
	defer dev.Close()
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
	if len(args) != 1 {
		return fmt.Errorf("usage: verify <image>")
	}
	fs, dev, err := openRO(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()

	rep, err := fs.Verify()
	if err != nil {
		return err
	}
	fmt.Printf("OK: roots=%d tree_blocks=%d files=%d data_sectors=%d\n",
		rep.RootsChecked, rep.TreeBlocksChecked, rep.FilesChecked, rep.DataSectorsChecked)
	return nil
}

func cmdWrite(args []string) error {
	if len(args) < 2 || len(args) > 3 {
		return fmt.Errorf("usage: write <image> <path> [srcfile]")
	}
	var data []byte
	var err error
	if len(args) == 3 {
		data, err = os.ReadFile(args[2])
	} else {
		data, err = io.ReadAll(os.Stdin)
	}
	if err != nil {
		return err
	}
	fs, dev, err := openRW(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()
	return fs.WriteFile(args[1], data, 0o644)
}

func cmdMkdir(args []string) error {
	if len(args) != 2 {
		return fmt.Errorf("usage: mkdir <image> <path>")
	}
	fs, dev, err := openRW(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()
	return fs.Mkdir(args[1], 0o755)
}

func cmdRm(args []string) error {
	if len(args) != 2 {
		return fmt.Errorf("usage: rm <image> <path>")
	}
	fs, dev, err := openRW(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()
	return fs.Remove(args[1])
}

func cmdMv(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: mv <image> <oldpath> <newpath>")
	}
	fs, dev, err := openRW(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()
	return fs.Rename(args[1], args[2])
}

func cmdTruncate(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: truncate <image> <path> <size>")
	}
	var sz uint64
	if _, err := fmt.Sscanf(args[2], "%d", &sz); err != nil {
		return fmt.Errorf("invalid size %q: %w", args[2], err)
	}
	fs, dev, err := openRW(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()
	return fs.Truncate(args[1], sz)
}

func cmdSymlink(args []string) error {
	if len(args) != 3 {
		return fmt.Errorf("usage: symlink <image> <target> <linkpath>")
	}
	fs, dev, err := openRW(args[0])
	if err != nil {
		return err
	}
	defer dev.Close()
	defer fs.Close()
	return fs.Symlink(args[1], args[2])
}

func cmdMount(args []string) error {
	fl := flag.NewFlagSet("mount", flag.ContinueOnError)
	ro := fl.Bool("ro", false, "mount read-only")
	syncMode := fl.Bool("sync", false, "commit every write synchronously (disables writeback coalescing)")
	volName := fl.String("volname", "", "override Windows volume label")
	debugLog := fl.Bool("debug", false, "enable WinFsp debug log")
	readyFile := fl.String("ready-file", "", "write effective mountpoint to this file once mounted")
	stopFile := fl.String("stop-file", "", "unmount cleanly and exit when this file appears")
	if err := fl.Parse(args); err != nil {
		return err
	}
	rest := fl.Args()
	if len(rest) < 1 || len(rest) > 2 {
		return fmt.Errorf("usage: mount [-ro] [-sync] [-volname NAME] [-debug] [-ready-file PATH] [-stop-file PATH] <image-or-dev> [mountpoint]")
	}
	src := rest[0]
	mountPoint := ""
	if len(rest) == 2 {
		mountPoint = rest[1]
	}

	dev, err := blockdev.Open(src, *ro)
	if err != nil {
		return err
	}
	defer dev.Close()

	fs, err := btrfs.Open(dev)
	if err != nil {
		return err
	}
	defer fs.Close()

	if !*ro && *syncMode {
		if err := fs.SetSyncMode(true); err != nil {
			return err
		}
	}

	host, err := winfsp.Mount(fs, dev, winfsp.MountOptions{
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
