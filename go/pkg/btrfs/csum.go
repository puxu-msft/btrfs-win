package btrfs

import (
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"runtime"
	"sync"
	"sync/atomic"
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
		sum := fastCRC32C(data)
		binary.LittleEndian.PutUint32(out[:4], sum)
		return out, 4, nil
	case CsumTypeXXHash:
		sum := fastXXHash64(data)
		binary.LittleEndian.PutUint64(out[:8], sum)
		return out, 8, nil
	case CsumTypeSHA256:
		sum := fastSHA256(data)
		copy(out[:], sum[:])
		return out, 32, nil
	case CsumTypeBlake2:
		sum := fastBlake2b256(data)
		copy(out[:], sum[:])
		return out, 32, nil
	default:
		return out, 0, fmt.Errorf("btrfs: unsupported csum type %d", csumType)
	}
}

// ComputeSectorCsums computes checksums for all sectorSize sectors in padded into a packed slice.
// Uses multi-buffer AVX-512 batch hashing when csumType == CsumTypeSHA256 and >= 16 sectors.
func ComputeSectorCsums(csumType uint16, padded []byte, sectorSize uint64) ([]byte, error) {
	csumSz, err := CsumSize(csumType)
	if err != nil {
		return nil, err
	}
	numSectors := int(uint64(len(padded)) / sectorSize)
	csums := make([]byte, numSectors*csumSz)
	if err := computeSectorCsumsInto(csumType, padded, sectorSize, csums, csumSz); err != nil {
		return nil, err
	}
	return csums, nil
}

// ComputeSectorCsumsParallel computes sector checksums across multiple CPU cores for large buffers,
// falling back to inline single-threaded execution for small inputs to avoid goroutine dispatch overhead.
func ComputeSectorCsumsParallel(csumType uint16, padded []byte, sectorSize uint64) ([]byte, error) {
	csumSz, err := CsumSize(csumType)
	if err != nil {
		return nil, err
	}
	numSectors := int(uint64(len(padded)) / sectorSize)
	if numSectors <= 0 {
		return nil, nil
	}
	csums := make([]byte, numSectors*csumSz)

	minParallel := 512
	if csumType == CsumTypeBlake2 || csumType == CsumTypeSHA256 {
		minParallel = 64
	}
	workers := runtime.GOMAXPROCS(0)
	if workers > 16 {
		workers = 16
	}
	if workers <= 1 || numSectors < minParallel {
		if err := computeSectorCsumsInto(csumType, padded, sectorSize, csums, csumSz); err != nil {
			return nil, err
		}
		return csums, nil
	}

	const sectorsPerTask = 64
	numTasks := (numSectors + sectorsPerTask - 1) / sectorsPerTask
	if workers > numTasks {
		workers = numTasks
	}

	var wg sync.WaitGroup
	var firstErr error
	var errOnce sync.Once
	var taskCursor atomic.Int64

	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for {
				t := int(taskCursor.Add(1) - 1)
				if t >= numTasks {
					return
				}
				startSec := t * sectorsPerTask
				count := sectorsPerTask
				if startSec+count > numSectors {
					count = numSectors - startSec
				}
				src := padded[uint64(startSec)*sectorSize : uint64(startSec+count)*sectorSize]
				dst := csums[startSec*csumSz : (startSec+count)*csumSz]
				if err := computeSectorCsumsInto(csumType, src, sectorSize, dst, csumSz); err != nil {
					errOnce.Do(func() { firstErr = err })
					return
				}
			}
		}()
	}
	wg.Wait()
	if firstErr != nil {
		return nil, firstErr
	}
	return csums, nil
}

func computeSectorCsumsInto(csumType uint16, padded []byte, sectorSize uint64, dst []byte, csumSz int) error {
	numSectors := int(uint64(len(padded)) / sectorSize)
	if csumType == CsumTypeSHA256 && numSectors >= 16 {
		blocks := make([][]byte, numSectors)
		for i := 0; i < numSectors; i++ {
			blocks[i] = padded[uint64(i)*sectorSize : uint64(i+1)*sectorSize]
		}
		digests := make([][32]byte, numSectors)
		fastBatchSHA256(blocks, digests)
		for i := 0; i < numSectors; i++ {
			copy(dst[i*32:(i+1)*32], digests[i][:])
		}
		return nil
	}
	for i := 0; i < numSectors; i++ {
		sum, _, err := ComputeCsum(csumType, padded[uint64(i)*sectorSize:uint64(i+1)*sectorSize])
		if err != nil {
			return err
		}
		copy(dst[i*csumSz:(i+1)*csumSz], sum[:csumSz])
	}
	return nil
}

// VerifyCsum checks whether expected matches the computed checksum of data.
func VerifyCsum(csumType uint16, data []byte, expected []byte) error {
	got, sz, err := ComputeCsum(csumType, data)
	if err != nil {
		return err
	}
	if len(expected) < sz {
		return csumShortExpectedError(len(expected), sz)
	}
	for i := 0; i < sz; i++ {
		if got[i] != expected[i] {
			return csumMismatchError(csumType, got, sz, expected)
		}
	}
	return nil
}

//go:noinline
func csumShortExpectedError(gotLen, wantLen int) error {
	return fmt.Errorf("btrfs: expected csum slice too short (%d < %d)", gotLen, wantLen)
}

//go:noinline
func csumMismatchError(csumType uint16, got [32]byte, sz int, expected []byte) error {
	return fmt.Errorf("btrfs: %s checksum mismatch: got %x want %x", CsumTypeName(csumType), got[:sz], expected[:sz])
}

// verifySectorCsums verifies every sectorSize slice in cand against expectedCsums starting at bufOff.
// For large BLAKE2b / SHA256 segments (>= 64 sectors), fans out across up to min(GOMAXPROCS, 16) workers
// with early-exit on first mismatch so multi-replica self-heal fallback runs immediately.
func verifySectorCsums(csumType uint16, cand []byte, bufOff uint64, expectedCsums []byte, csumSz int, sectorSize uint64) error {
	candLen := uint64(len(cand))
	if candLen == 0 {
		return nil
	}
	numSectors := int((candLen + sectorSize - 1) / sectorSize)
	baseSecIdx := int(bufOff / sectorSize)

	verifyRange := func(startSec, endSec int, stopFlag *atomic.Bool) error {
		for s := startSec; s < endSec; s++ {
			if stopFlag != nil && stopFlag.Load() {
				return nil
			}
			off := uint64(s) * sectorSize
			end := off + sectorSize
			if end > candLen {
				end = candLen
			}
			secIdx := baseSecIdx + s
			exp := expectedCsums[secIdx*csumSz : (secIdx+1)*csumSz]
			if err := VerifyCsum(csumType, cand[off:end], exp); err != nil {
				return fmt.Errorf("data sector at +0x%x: %w", bufOff+off, err)
			}
		}
		return nil
	}

	if (csumType != CsumTypeBlake2 && csumType != CsumTypeSHA256) || numSectors < 64 {
		return verifyRange(0, numSectors, nil)
	}
	workers := runtime.GOMAXPROCS(0)
	if workers > 16 {
		workers = 16
	}
	if workers <= 1 {
		return verifyRange(0, numSectors, nil)
	}

	const sectorsPerTask = 64
	numTasks := (numSectors + sectorsPerTask - 1) / sectorsPerTask
	if workers > numTasks {
		workers = numTasks
	}

	var (
		wg         sync.WaitGroup
		taskCursor atomic.Int64
		failed     atomic.Bool
		errOnce    sync.Once
		firstErr   error
	)
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for !failed.Load() {
				t := int(taskCursor.Add(1) - 1)
				if t >= numTasks {
					return
				}
				startSec := t * sectorsPerTask
				endSec := startSec + sectorsPerTask
				if endSec > numSectors {
					endSec = numSectors
				}
				if err := verifyRange(startSec, endSec, &failed); err != nil {
					failed.Store(true)
					errOnce.Do(func() { firstErr = err })
					return
				}
			}
		}()
	}
	wg.Wait()
	return firstErr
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
