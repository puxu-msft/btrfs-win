package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"strings"
	"time"

	"github.com/puxu/btrfs-win/go/pkg/winfsp"
)

func parseCaseSensitiveToggle(raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "on", "enable", "enabled", "true", "1":
		return true, nil
	case "off", "disable", "disabled", "false", "0":
		return false, nil
	default:
		return false, fmt.Errorf("invalid case-sensitive state %q (expected on|off|enable|disable)", raw)
	}
}

func looksLikeDriveMount(s string) bool {
	s = strings.TrimSpace(s)
	if len(s) == 2 && ((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= 'A' && s[0] <= 'Z')) && s[1] == ':' {
		return true
	}
	if len(s) == 3 && ((s[0] >= 'a' && s[0] <= 'z') || (s[0] >= 'A' && s[0] <= 'Z')) && s[1] == ':' && (s[2] == '\\' || s[2] == '/') {
		return true
	}
	return false
}

func cmdCaseSensitive(args []string) error {
	if len(args) < 1 {
		return fmt.Errorf("usage: case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] [-scan-dir DIR] <devices_or_mount> <dir> [on|off]")
	}
	action := strings.ToLower(strings.TrimSpace(args[0]))
	if action != "get" && action != "set" {
		return fmt.Errorf("case-sensitive: unsupported action %q (expected get or set)", args[0])
	}

	fl := flag.NewFlagSet("case-sensitive "+action, flag.ContinueOnError)
	mountPoint := fl.String("mount", "", "online mount point (e.g. Z:) to route via control pipe")
	controlPipe := fl.String("control-pipe", "", "online control pipe name")
	pipeAlias := fl.String("pipe", "", "alias for -control-pipe")
	part := fl.Int("part", 0, "1-based partition index for offline image mode (0 = auto)")
	subvolSpec := fl.String("subvol", "", "subvolume ID or path for offline image mode")
	scanDir := fl.String("scan-dir", "", "optional directory to scan for multi-device members")
	timeoutSec := fl.Int("timeout-sec", 10, "online control pipe timeout in seconds")

	if err := fl.Parse(args[1:]); err != nil {
		return err
	}
	pos := fl.Args()

	effPipe := strings.TrimSpace(*controlPipe)
	if effPipe == "" {
		effPipe = strings.TrimSpace(*pipeAlias)
	}
	effMount := strings.TrimSpace(*mountPoint)

	// Online mode: either -mount / -control-pipe is specified, or first positional arg is a drive letter ("Z:").
	var devSpec, dirPath string
	var enable bool
	online := effPipe != "" || effMount != ""

	if online {
		if action == "get" {
			if len(pos) == 1 {
				dirPath = pos[0]
			} else if len(pos) == 2 && looksLikeDriveMount(pos[0]) {
				if effMount == "" {
					effMount = pos[0]
				}
				dirPath = pos[1]
			} else {
				return fmt.Errorf("usage: case-sensitive get -mount Z: <dir>")
			}
		} else {
			if len(pos) == 2 {
				dirPath = pos[0]
				var err error
				enable, err = parseCaseSensitiveToggle(pos[1])
				if err != nil {
					return err
				}
			} else if len(pos) == 3 && looksLikeDriveMount(pos[0]) {
				if effMount == "" {
					effMount = pos[0]
				}
				dirPath = pos[1]
				var err error
				enable, err = parseCaseSensitiveToggle(pos[2])
				if err != nil {
					return err
				}
			} else {
				return fmt.Errorf("usage: case-sensitive set -mount Z: <dir> <on|off>")
			}
		}
		if effPipe == "" {
			effPipe = winfsp.DefaultControlPipeName(effMount)
		}
		return runOnlineCaseSensitive(effPipe, action, dirPath, enable, *timeoutSec)
	}

	// Detect shorthand `case-sensitive get Z: \dir` / `case-sensitive set Z: \dir on`
	if len(pos) >= 2 && looksLikeDriveMount(pos[0]) {
		effMount = pos[0]
		effPipe = winfsp.DefaultControlPipeName(effMount)
		dirPath = pos[1]
		if action == "set" {
			if len(pos) != 3 {
				return fmt.Errorf("usage: case-sensitive set <mount_or_devices> <dir> <on|off>")
			}
			var err error
			enable, err = parseCaseSensitiveToggle(pos[2])
			if err != nil {
				return err
			}
		} else if len(pos) != 2 {
			return fmt.Errorf("usage: case-sensitive get <mount_or_devices> <dir>")
		}
		return runOnlineCaseSensitive(effPipe, action, dirPath, enable, *timeoutSec)
	}

	// Offline mode: <devices> <dir> [on|off]
	if action == "get" {
		if len(pos) != 2 {
			return fmt.Errorf("usage: case-sensitive get [-part N] [-subvol ID|PATH] <devices> <dir>")
		}
		devSpec, dirPath = pos[0], pos[1]
		fs, devs, err := openROWithScanPart(devSpec, *scanDir, *part)
		if err != nil {
			return err
		}
		defer closeDevices(devs)
		defer fs.Close()

		sv := fs.DefaultSubvolID()
		if *subvolSpec != "" {
			sv, err = fs.ResolveSubvolSpec(*subvolSpec)
			if err != nil {
				return err
			}
		}
		normPath := winfsp.WinPathToBtrfs(dirPath)
		cs, err := fs.GetDirCaseSensitiveInSubvol(sv, normPath)
		if err != nil {
			return err
		}
		state := "disabled"
		if cs {
			state = "enabled"
		}
		fmt.Printf("path=%s case_sensitive=%s\n", normPath, state)
		return nil
	}

	if len(pos) != 3 {
		return fmt.Errorf("usage: case-sensitive set [-part N] [-subvol ID|PATH] <devices> <dir> <on|off>")
	}
	devSpec, dirPath = pos[0], pos[1]
	var err error
	enable, err = parseCaseSensitiveToggle(pos[2])
	if err != nil {
		return err
	}

	fs, devs, err := openRWWithScanPart(devSpec, *scanDir, *part)
	if err != nil {
		return err
	}
	defer closeDevices(devs)
	defer fs.Close()

	sv := fs.DefaultSubvolID()
	if *subvolSpec != "" {
		sv, err = fs.ResolveSubvolSpec(*subvolSpec)
		if err != nil {
			return err
		}
	}
	normPath := winfsp.WinPathToBtrfs(dirPath)
	if err := fs.SetDirCaseSensitiveInSubvol(sv, normPath, enable); err != nil {
		return err
	}
	if err := fs.Sync(); err != nil {
		return err
	}
	state := "disabled"
	if enable {
		state = "enabled"
	}
	fmt.Printf("path=%s case_sensitive=%s\n", normPath, state)
	return nil
}

func runOnlineCaseSensitive(pipeName, action, dirPath string, enable bool, timeoutSec int) error {
	if timeoutSec < 2 {
		timeoutSec = 2
	}
	timeout := time.Duration(timeoutSec) * time.Second
	pipe, err := winfsp.ConnectControlPipeClient(pipeName, timeout)
	if err != nil {
		return fmt.Errorf("case-sensitive: connect control pipe %q: %w", pipeName, err)
	}
	defer pipe.Close()
	pipe.SetDeadline(time.Now().Add(timeout))

	cmd := "CASE_GET"
	if action == "set" {
		cmd = "CASE_SET"
	}
	reqBytes, err := json.Marshal(winfsp.CaseSensitiveControlRequest{
		Path:   winfsp.WinPathToBtrfs(dirPath),
		Enable: enable,
	})
	if err != nil {
		return err
	}
	if err := winfsp.WriteControlFrame(pipe, cmd+"\t"+string(reqBytes)); err != nil {
		return err
	}
	reply, ok, err := winfsp.ReadControlFrame(pipe)
	if err != nil || !ok {
		return fmt.Errorf("case-sensitive: read control pipe %q: %v", pipeName, err)
	}
	if strings.HasPrefix(reply, "ERR\t") {
		return fmt.Errorf("case-sensitive: %s", reply[4:])
	}
	if !strings.HasPrefix(reply, "OK\t") {
		return fmt.Errorf("case-sensitive: unexpected reply %q", reply)
	}
	var resp winfsp.CaseSensitiveControlResponse
	if err := json.Unmarshal([]byte(reply[3:]), &resp); err != nil {
		return err
	}
	state := "disabled"
	if resp.CaseSensitive {
		state = "enabled"
	}
	fmt.Printf("path=%s case_sensitive=%s volume_case_sensitive=%v\n", resp.Path, state, resp.VolumeCaseSensitive)
	return nil
}
