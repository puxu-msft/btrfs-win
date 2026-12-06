//go:build !windows

package webui

import "fmt"

func detectWinFsp() (bool, string) {
	return false, ""
}

func enumerateFreeDriveLetters() []string {
	return []string{}
}

func queryPhysicalDisks() ([]PhysicalDisk, error) {
	return []PhysicalDisk{}, nil
}

func queryPhysicalDisksAuthoritative() ([]PhysicalDisk, error) {
	return nil, fmt.Errorf("authoritative physical disk classification is not supported on this OS")
}
