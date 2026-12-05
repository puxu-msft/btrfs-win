package btrfs

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"hash/crc32"

	"github.com/cespare/xxhash/v2"
	"golang.org/x/crypto/blake2b"
)

var crc32cTable = crc32.MakeTable(crc32.Castagnoli)

// CsumSize returns the byte length of the given Btrfs checksum algorithm.
func CsumSize(csumType uint16) (int, error) {
	switch csumType {
	case CsumTypeCRC32C:
		return 4, nil
	case CsumTypeXXHash:
		return 8, nil
	case CsumTypeSHA256:
		return 32, nil
	case CsumTypeBlake2:
		return 32, nil
	default:
		return 0, fmt.Errorf("btrfs: unsupported csum type %d", csumType)
	}
}

// CsumTypeName returns a human-readable algorithm name.
func CsumTypeName(csumType uint16) string {
	switch csumType {
	case CsumTypeCRC32C:
		return "crc32c"
	case CsumTypeXXHash:
		return "xxhash64"
	case CsumTypeSHA256:
		return "sha256"
	case CsumTypeBlake2:
		return "blake2b"
	default:
		return fmt.Sprintf("unknown(%d)", csumType)
	}
}

// ComputeCsum calculates the Btrfs checksum of data into a 32-byte padded buffer
// and returns the active slice of length CsumSize(csumType).
func ComputeCsum(csumType uint16, data []byte) ([32]byte, int, error) {
	var out [32]byte
	switch csumType {
	case CsumTypeCRC32C:
		// Btrfs CRC32C starts from ~0 and final-inverts (~crc), matching IEEE/iSCSI CRC32C.
		sum := crc32.Checksum(data, crc32cTable)
		binary.LittleEndian.PutUint32(out[:4], sum)
		return out, 4, nil
	case CsumTypeXXHash:
		sum := xxhash.Sum64(data)
		binary.LittleEndian.PutUint64(out[:8], sum)
		return out, 8, nil
	case CsumTypeSHA256:
		sum := sha256.Sum256(data)
		copy(out[:], sum[:])
		return out, 32, nil
	case CsumTypeBlake2:
		sum := blake2b.Sum256(data)
		copy(out[:], sum[:])
		return out, 32, nil
	default:
		return out, 0, fmt.Errorf("btrfs: unsupported csum type %d", csumType)
	}
}

// VerifyCsum checks whether expected matches the computed checksum of data.
func VerifyCsum(csumType uint16, data []byte, expected []byte) error {
	got, sz, err := ComputeCsum(csumType, data)
	if err != nil {
		return err
	}
	if len(expected) < sz {
		return fmt.Errorf("btrfs: expected csum slice too short (%d < %d)", len(expected), sz)
	}
	for i := 0; i < sz; i++ {
		if got[i] != expected[i] {
			return fmt.Errorf("btrfs: %s checksum mismatch: got %x want %x", CsumTypeName(csumType), got[:sz], expected[:sz])
		}
	}
	return nil
}

// NameHash computes the Btrfs DIR_ITEM/XATTR/INODE_EXTREF name hash: raw crc32c(~1, name) without final invert.
func NameHash(name []byte) uint64 {
	// crc32.Update(crc, tab, p) computes ^raw_crc32c(^crc, p).
	// Passing crc=1 means ^crc = ^1 = 0xfffffffe, so inverting the return yields raw_crc32c(~1, name).
	return uint64(^crc32.Update(1, crc32cTable, name))
}

// ExtRefHash computes the Btrfs INODE_EXTREF_KEY offset hash: raw crc32c((u32)parentObjectID, name) without final invert.
func ExtRefHash(parentObjectID uint64, name []byte) uint64 {
	return uint64(^crc32.Update(^uint32(parentObjectID), crc32cTable, name))
}
