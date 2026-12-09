//go:build !windows

package main

import (
	"os"
	"time"
)

func waitForProcessExit(_ int, _ time.Duration) bool { return true }

func killProcessByPID(pid int) {
	if pid <= 0 {
		return
	}
	if p, err := os.FindProcess(pid); err == nil {
		_ = p.Kill()
	}
}
