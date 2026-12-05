//go:build !amd64

package btrfs

import "encoding/binary"

// IsAllZero returns true if every byte in b is 0.
func IsAllZero(b []byte) bool {
	return isAllZeroScalar(b)
}

func isAllZeroScalar(b []byte) bool {
	i := 0
	n := len(b)
	for ; i+8 <= n; i += 8 {
		if binary.LittleEndian.Uint64(b[i:i+8]) != 0 {
			return false
		}
	}
	for ; i < n; i++ {
		if b[i] != 0 {
			return false
		}
	}
	return true
}
