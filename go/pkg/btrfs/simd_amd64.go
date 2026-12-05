//go:build amd64

package btrfs

import "encoding/binary"

//go:noescape
func isAllZeroAVX2(p *byte, n int) bool

// IsAllZero returns true if every byte in b is 0, using AVX2 VPOR+VPTEST when available.
func IsAllZero(b []byte) bool {
	n := len(b)
	if n == 0 {
		return true
	}
	if detectedCPU.AVX2 && n >= 32 {
		return isAllZeroAVX2(&b[0], n)
	}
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
