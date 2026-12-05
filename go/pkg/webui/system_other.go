//go:build !windows

package webui

func detectWinFsp() (bool, string) {
	return false, ""
}

func enumerateFreeDriveLetters() []string {
	return []string{}
}

func queryPhysicalDisks() ([]PhysicalDisk, error) {
	return []PhysicalDisk{}, nil
}
