package btrfs

import (
	"encoding/binary"
	"fmt"
	"strings"
	"sync"

	"github.com/klauspost/compress/zstd"
)

var zstdDecoderPool = sync.Pool{
	New: func() any {
		dec, err := zstd.NewReader(nil, zstd.WithDecoderConcurrency(1))
		if err != nil {
			return nil
		}
		return dec
	},
}

var zstdEncoderPool = sync.Pool{
	New: func() any {
		// When Btrfs CSUM_TREE protects every 4 KiB sector, skip redundant zstd frame CRC
		// (matching Linux fs/btrfs/zstd.c and C# ZstdSharp defaults) and cap window to 128 KiB.
		enc, err := zstd.NewWriter(nil,
			zstd.WithEncoderLevel(zstd.SpeedDefault),
			zstd.WithEncoderConcurrency(1),
			zstd.WithEncoderCRC(false),
			zstd.WithWindowSize(MaxCompressedExtentBytes),
		)
		if err != nil {
			return nil
		}
		return enc
	},
}

var zstdEncoderCRCPool = sync.Pool{
	New: func() any {
		// Preserve zstd frame checksum for NODATASUM compressed extents that lack CSUM_TREE coverage.
		enc, err := zstd.NewWriter(nil,
			zstd.WithEncoderLevel(zstd.SpeedDefault),
			zstd.WithEncoderConcurrency(1),
			zstd.WithEncoderCRC(true),
			zstd.WithWindowSize(MaxCompressedExtentBytes),
		)
		if err != nil {
			return nil
		}
		return enc
	},
}

// Tiered compression output pools (4 KiB..128 KiB) avoid heap churn and runtime memclr
// while preventing small compressed extents (e.g. 4 KiB) from pinning 128 KiB backing arrays.
var compressBufTierSizes = [...]int{
	4 * 1024,
	16 * 1024,
	32 * 1024,
	64 * 1024,
	MaxCompressedExtentBytes, // 128 KiB (also used as encoder scratch)
}

var compressBufPools [len(compressBufTierSizes)]sync.Pool

func init() {
	for i, sz := range compressBufTierSizes {
		size := sz
		compressBufPools[i] = sync.Pool{
			New: func() any {
				b := make([]byte, size)
				return &b
			},
		}
	}
}

func compressBufTierFor(need int) int {
	for i, sz := range compressBufTierSizes {
		if need <= sz {
			return i
		}
	}
	return -1
}

func compressBufTierExact(capacity int) int {
	for i, sz := range compressBufTierSizes {
		if capacity == sz {
			return i
		}
	}
	return -1
}

func getCompressBufFor(need int) *[]byte {
	idx := compressBufTierFor(need)
	if idx < 0 {
		return nil
	}
	return compressBufPools[idx].Get().(*[]byte)
}

func putCompressBuf(p *[]byte) {
	if p == nil {
		return
	}
	idx := compressBufTierExact(cap(*p))
	if idx < 0 {
		return
	}
	*p = (*p)[:cap(*p)]
	compressBufPools[idx].Put(p)
}

// ParseCompression parses a compression algorithm name ("none", "zlib", "zstd", "lzo").
func ParseCompression(name string) (uint8, error) {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "", "none", "no", "off":
		return CompressNone, nil
	case "zlib":
		return CompressZlib, nil
	case "lzo":
		return CompressLZO, nil
	case "zstd":
		return CompressZstd, nil
	default:
		return 0, fmt.Errorf("btrfs: unsupported compression algorithm %q (expected none|zlib|zstd|lzo)", name)
	}
}

// CompressionName returns the canonical name of a Btrfs compression algorithm constant.
func CompressionName(algo uint8) string {
	switch algo {
	case CompressNone:
		return "none"
	case CompressZlib:
		return "zlib"
	case CompressLZO:
		return "lzo"
	case CompressZstd:
		return "zstd"
	default:
		return fmt.Sprintf("unknown(%d)", algo)
	}
}

// MaxCompressedExtentBytes is the maximum uncompressed length of a single Btrfs compressed extent (128 KiB).
const MaxCompressedExtentBytes = 128 * 1024

// IsLikelyCompressible is a fast ~1.5 us per 128 KiB micro-probe inspired by Linux btrfs_compress_heuristic.
// Samples 16 evenly spaced 256-byte windows (4 KiB total) to measure byte alphabet spread and 4-byte repetition.
// Returns false only when the data exhibits near-uniform high entropy (>= 244 distinct byte values)
// AND negligible 4-byte matches (< 16 hits out of 1024 probes), letting incompressible data (.vhd/.zst/.7z/encrypted)
// skip codec overhead and coalesce into large uncompressed extents without missing compressible regions.
func IsLikelyCompressible(src []byte) bool {
	n := len(src)
	if n < 8192 {
		return true
	}
	const (
		numSamples = 16
		sampleLen  = 256
	)
	stride := (n - sampleLen) / (numSamples - 1)

	var seen [256]byte
	var hashTable [256]uint32
	uniqueBytes := 0
	matchHits := 0

	for s := 0; s < numSamples; s++ {
		win := src[s*stride : s*stride+sampleLen]
		for i := 0; i < sampleLen; i++ {
			b := win[i]
			if seen[b] == 0 {
				seen[b] = 1
				uniqueBytes++
			}
		}
		for i := 0; i <= sampleLen-4; i += 4 {
			v := binary.LittleEndian.Uint32(win[i : i+4])
			if v == 0 {
				matchHits++
			} else {
				h := (v * 2654435761) >> 24
				if hashTable[h] == v {
					matchHits++
				} else {
					hashTable[h] = v
				}
			}
		}
	}
	return uniqueBytes < 244 || matchHits >= 16
}

// CompressExtent compresses plain (len <= 128 KiB) with algo.
// Returns (compressedBytes, true, nil) only when the sector-aligned compressed size is strictly
// smaller than the sector-aligned uncompressed size; otherwise returns (nil, false, nil) so the
// caller falls back to storing an uncompressed extent.
func CompressExtent(algo uint8, plain []byte, sectorSize int) ([]byte, bool, error) {
	if algo == CompressNone || len(plain) == 0 {
		return nil, false, nil
	}
	if sectorSize <= 0 {
		sectorSize = 4096
	}
	ss := uint64(sectorSize)
	uncompAligned := alignUp(uint64(len(plain)), ss)
	if uncompAligned <= ss {
		// Cannot save a whole sector on a 1-sector block.
		return nil, false, nil
	}

	var comp []byte
	var err error
	switch algo {
	case CompressZlib:
		comp, err = fastCompressZlib(plain)
	case CompressZstd:
		comp, err = fastCompressZstd(plain)
	case CompressLZO:
		comp, err = compressBtrfsLZO(plain, sectorSize)
	default:
		return nil, false, fmt.Errorf("btrfs: unsupported compression algorithm %d", algo)
	}
	if err != nil {
		return nil, false, err
	}
	if len(comp) == 0 {
		return nil, false, nil
	}
	compAligned := alignUp(uint64(len(comp)), ss)
	if compAligned >= uncompAligned {
		return nil, false, nil
	}
	return comp, true, nil
}

// CompressInline compresses a small single-sector inline file payload (len <= sectorSize).
// Returns (compressedBytes, true, nil) ONLY when len(compressedBytes) is strictly smaller than
// len(plain) AND fits within maxInline (ensuring 21 + len(comp) stays well within B-tree leaf limits).
func CompressInline(algo uint8, plain []byte, sectorSize int, maxInline int) ([]byte, bool, error) {
	if algo == CompressNone || len(plain) <= 1 || maxInline <= 0 {
		return nil, false, nil
	}
	if sectorSize <= 0 {
		sectorSize = 4096
	}
	if len(plain) > sectorSize {
		return nil, false, nil
	}
	maxAllowed := min(len(plain)-1, maxInline)
	if maxAllowed <= 0 {
		return nil, false, nil
	}

	var comp []byte
	var err error
	switch algo {
	case CompressZlib:
		comp, err = fastCompressZlib(plain)
	case CompressZstd:
		// Inline extents reside inside a checksummed B-tree leaf, so omit redundant frame CRC
		// (matching Linux fs/btrfs/zstd.c).
		comp, err = fastCompressZstdInto(plain, make([]byte, 0, len(plain)+64), false)
	case CompressLZO:
		comp, err = compressBtrfsLZO(plain, sectorSize)
	default:
		return nil, false, fmt.Errorf("btrfs: unsupported compression algorithm %d", algo)
	}
	if err != nil {
		return nil, false, err
	}
	if len(comp) == 0 || len(comp) > maxAllowed {
		return nil, false, nil
	}
	return comp, true, nil
}

// CompressExtentPooled compresses plain (len <= 128 KiB) into a sector-aligned, zero-padded slice.
// When withCsum is false (NODATASUM), zstd retains its frame CRC so data integrity stays protected.
// When poolPtr != nil, diskData is backed by compressBufPools and the caller owns returning poolPtr
// via putCompressBuf ONLY after diskData is no longer referenced by pendingDataIO.
func CompressExtentPooled(algo uint8, plain []byte, sectorSize int, withCsum bool) (diskData []byte, poolPtr *[]byte, ok bool, err error) {
	if algo == CompressNone || len(plain) == 0 {
		return nil, nil, false, nil
	}
	if sectorSize <= 0 {
		sectorSize = 4096
	}
	ss := uint64(sectorSize)
	uncompAligned := alignUp(uint64(len(plain)), ss)
	if uncompAligned <= ss {
		return nil, nil, false, nil
	}

	if algo == CompressZstd && len(plain) <= MaxCompressedExtentBytes {
		scratchPtr := getCompressBufFor(MaxCompressedExtentBytes)
		comp, cerr := fastCompressZstdInto(plain, (*scratchPtr)[:0], !withCsum)
		if cerr != nil {
			putCompressBuf(scratchPtr)
			return nil, nil, false, cerr
		}
		origLen := len(comp)
		if origLen == 0 {
			putCompressBuf(scratchPtr)
			return nil, nil, false, nil
		}
		compAligned := alignUp(uint64(origLen), ss)
		if compAligned >= uncompAligned {
			putCompressBuf(scratchPtr)
			return nil, nil, false, nil
		}
		compAlignedInt := int(compAligned)
		// Retain the 128 KiB scratch zero-copy only when compressed size > 64 KiB;
		// move smaller outputs into a right-sized tiered pool buffer and return the 128 KiB scratch immediately.
		if compAlignedInt <= 64*1024 {
			smallPtr := getCompressBufFor(compAlignedInt)
			dst := (*smallPtr)[:compAlignedInt]
			copy(dst[:origLen], comp)
			clear(dst[origLen:compAlignedInt])
			putCompressBuf(scratchPtr)
			return dst, smallPtr, true, nil
		}
		if cap(comp) == MaxCompressedExtentBytes && &comp[:1][0] == &(*scratchPtr)[0] {
			padded := comp[:compAlignedInt]
			clear(padded[origLen:compAlignedInt])
			return padded, scratchPtr, true, nil
		}
		putCompressBuf(scratchPtr)
		padded := comp
		if len(padded) != compAlignedInt {
			padded = make([]byte, compAlignedInt)
			copy(padded, comp)
		}
		return padded, nil, true, nil
	}

	comp, okComp, cerr := CompressExtent(algo, plain, sectorSize)
	if cerr != nil || !okComp {
		return nil, nil, false, cerr
	}
	compAligned := alignUp(uint64(len(comp)), ss)
	if uint64(len(comp)) == compAligned {
		return comp, nil, true, nil
	}
	if uint64(cap(comp)) >= compAligned {
		origLen := len(comp)
		padded := comp[:compAligned]
		clear(padded[origLen:compAligned])
		return padded, nil, true, nil
	}
	padded := make([]byte, compAligned)
	copy(padded, comp)
	return padded, nil, true, nil
}

// compressBtrfsLZO encodes plain into Btrfs-framed LZO1X-1 matching Linux fs/btrfs/lzo.c.
func compressBtrfsLZO(plain []byte, sectorSize int) ([]byte, error) {
	if sectorSize <= 0 {
		sectorSize = 4096
	}
	out := make([]byte, 4, len(plain)+64)
	for off := 0; off < len(plain); off += sectorSize {
		end := off + sectorSize
		if end > len(plain) {
			end = len(plain)
		}
		seg := fastCompressLZOBlock(plain[off:end])

		// If fewer than 4 bytes remain before the next page boundary, pad to the boundary
		// so the 4-byte segment length header never straddles a page boundary.
		remInPage := sectorSize - (len(out) % sectorSize)
		if remInPage < 4 {
			for i := 0; i < remInPage; i++ {
				out = append(out, 0)
			}
		}
		var lenBuf [4]byte
		binary.LittleEndian.PutUint32(lenBuf[:], uint32(len(seg)))
		out = append(out, lenBuf[:]...)
		out = append(out, seg...)
	}
	binary.LittleEndian.PutUint32(out[0:4], uint32(len(out)))
	return out, nil
}

// compressLZO1X compresses src (<= 1 page) into a valid LZO1X-1 stream compatible with Linux lib/lzo.
func compressLZO1X(src []byte) []byte {
	const (
		hashBits    = 12
		hashSize    = 1 << hashBits
		m2MaxOffset = 0x0800
		m3MaxOffset = 0x4000
		m4MaxOffset = 0xbfff
		m2MaxLen    = 8
		m3MaxLen    = 33
		m4MaxLen    = 9
	)
	inLen := len(src)
	out := make([]byte, 0, inLen+inLen/16+64)

	emitExtLen := func(n int) {
		for n > 255 {
			out = append(out, 0)
			n -= 255
		}
		out = append(out, byte(n))
	}

	emitInitialOrLongLiterals := func(lits []byte, isFirst bool) {
		t := len(lits)
		if t == 0 {
			return
		}
		if isFirst && t <= 238 {
			out = append(out, byte(17+t))
			out = append(out, lits...)
			return
		}
		if t <= 3 {
			// Patch low 2 bits of the 2-byte offset/control word of the preceding match.
			out[len(out)-2] |= byte(t)
			out = append(out, lits...)
			return
		}
		if t <= 18 {
			out = append(out, byte(t-3))
		} else {
			out = append(out, 0)
			emitExtLen(t - 18)
		}
		out = append(out, lits...)
	}

	if inLen <= 13 {
		emitInitialOrLongLiterals(src, true)
		out = append(out, 17, 0, 0)
		return out
	}

	var dict [hashSize]uint32
	ip := 4
	ii := 0
	inEnd := inLen
	ipEnd := inLen - 13
	firstLit := true

	for ip < ipEnd {
		dv := binary.LittleEndian.Uint32(src[ip : ip+4])
		h := ((dv * 0x1824429d) >> (32 - hashBits)) & (hashSize - 1)
		mPos := int(dict[h])
		dict[h] = uint32(ip)

		mOff := ip - mPos
		if mOff <= 0 || mOff > m4MaxOffset || mPos >= ip ||
			binary.LittleEndian.Uint32(src[mPos:mPos+4]) != dv {
			ip++
			continue
		}
		// M2 requires length >= 3 (we already matched 4 bytes); for offsets > m2MaxOffset
		// LZO1X M3/M4 works for any length >= 3, and we already have 4 matching bytes!
		mLen := 4
		for ip+mLen < inEnd && src[mPos+mLen] == src[ip+mLen] {
			mLen++
		}

		// Emit pending literals [ii..ip)
		litLen := ip - ii
		if firstLit {
			if litLen > 0 {
				emitInitialOrLongLiterals(src[ii:ip], true)
			}
			firstLit = false
		} else if litLen > 0 {
			emitInitialOrLongLiterals(src[ii:ip], false)
		}

		// Emit match (mOff, mLen)
		if mOff <= m2MaxOffset && mLen <= m2MaxLen {
			mOff--
			out = append(out, byte(((mLen-1)<<5)|((mOff&7)<<2)))
			out = append(out, byte(mOff>>3))
		} else if mOff <= m3MaxOffset {
			mOff--
			if mLen <= m3MaxLen {
				out = append(out, byte(32|(mLen-2)))
			} else {
				out = append(out, 32)
				emitExtLen(mLen - m3MaxLen)
			}
			out = append(out, byte(mOff<<2), byte(mOff>>6))
		} else {
			mOff -= 0x4000
			hdr := byte(16 | ((mOff & 0x4000) >> 11))
			if mLen <= m4MaxLen {
				out = append(out, hdr|byte(mLen-2))
			} else {
				out = append(out, hdr)
				emitExtLen(mLen - m4MaxLen)
			}
			out = append(out, byte(mOff<<2), byte(mOff>>6))
		}

		ip += mLen
		ii = ip
	}

	// Emit trailing literals
	if ii < inEnd {
		emitInitialOrLongLiterals(src[ii:inEnd], firstLit)
	}
	// EOF marker: M4 with dist == 0
	out = append(out, 17, 0, 0)
	return out
}

// DecompressExtent decompresses a Btrfs compressed extent (zlib, lzo, or zstd) to expectedLen bytes.
func DecompressExtent(algo uint8, src []byte, expectedLen int, sectorSize int) ([]byte, error) {
	switch algo {
	case CompressNone:
		out := make([]byte, expectedLen)
		copy(out, src)
		return out, nil
	case CompressZlib:
		return fastDecompressZlib(src, expectedLen)
	case CompressZstd:
		return fastDecompressZstd(src, expectedLen)
	case CompressLZO:
		return decompressBtrfsLZO(src, expectedLen, sectorSize)
	default:
		return nil, fmt.Errorf("btrfs: unsupported compression algorithm %d", algo)
	}
}

// decompressBtrfsLZO decodes Btrfs-framed LZO1X-1 streams.
// Framing:
//   [0..4): totalLen (uint32 LE, including this 4-byte header)
//   Followed by segments: [segLen uint32 LE][LZO1X-1 payload of segLen bytes].
//   If remaining bytes before the next page/sector boundary are < 4, padding skips to the next boundary.
func decompressBtrfsLZO(src []byte, expectedLen int, sectorSize int) ([]byte, error) {
	if len(src) < 4 {
		return nil, fmt.Errorf("btrfs: lzo stream too short (%d bytes)", len(src))
	}
	if sectorSize <= 0 {
		sectorSize = 4096
	}
	totalLen := int(binary.LittleEndian.Uint32(src[0:4]))
	if totalLen < 4 || totalLen > len(src) {
		return nil, fmt.Errorf("btrfs: invalid lzo total length %d (src=%d)", totalLen, len(src))
	}

	out := make([]byte, 0, expectedLen)
	pos := 4
	for pos < totalLen {
		remInPage := sectorSize - (pos % sectorSize)
		if remInPage < 4 {
			pos += remInPage
		}
		if pos >= totalLen {
			break
		}
		if pos+4 > totalLen {
			return nil, fmt.Errorf("btrfs: truncated lzo segment header at %d (total=%d)", pos, totalLen)
		}
		segLen := int(binary.LittleEndian.Uint32(src[pos : pos+4]))
		pos += 4
		if segLen <= 0 || pos+segLen > totalLen {
			return nil, fmt.Errorf("btrfs: invalid lzo segment length %d at %d (total=%d)", segLen, pos, totalLen)
		}
		segOut, err := fastDecompressLZOBlock(src[pos:pos+segLen], sectorSize)
		if err != nil {
			return nil, fmt.Errorf("btrfs: lzo segment at %d: %w", pos, err)
		}
		out = append(out, segOut...)
		pos += segLen
		if len(out) >= expectedLen {
			break
		}
	}
	if len(out) > expectedLen {
		out = out[:expectedLen]
	}
	return out, nil
}

// decompressLZO1X implements safe LZO1X-1 decompression matching the Linux kernel bitstream format.
func decompressLZO1X(src []byte, maxOut int) ([]byte, error) {
	if len(src) == 0 {
		return nil, fmt.Errorf("empty lzo1x input")
	}
	const m2MaxOffset = 0x0800

	out := make([]byte, 0, maxOut)
	ip := 0
	inLen := len(src)

	readExtLen := func(base int) (int, error) {
		n := 0
		for ip < inLen && src[ip] == 0 {
			n += 255
			ip++
		}
		if ip >= inLen {
			return 0, fmt.Errorf("lzo1x: truncated extended length")
		}
		n += base + int(src[ip])
		ip++
		return n, nil
	}

	copyLiterals := func(n int) error {
		if ip+n > inLen {
			return fmt.Errorf("lzo1x: literal overrun (ip=%d n=%d inLen=%d)", ip, n, inLen)
		}
		if len(out)+n > maxOut {
			return fmt.Errorf("lzo1x: output overflow on literals (%d+%d > %d)", len(out), n, maxOut)
		}
		out = append(out, src[ip:ip+n]...)
		ip += n
		return nil
	}

	copyMatch := func(dist, length int) error {
		curLen := len(out)
		if dist <= 0 || dist > curLen {
			return fmt.Errorf("lzo1x: invalid match distance %d (outLen=%d)", dist, curLen)
		}
		if curLen+length > maxOut {
			return fmt.Errorf("lzo1x: output overflow on match (%d+%d > %d)", curLen, length, maxOut)
		}
		out = out[:curLen+length]
		srcOff := curLen - dist
		if dist >= length {
			// Non-overlapping: Go runtime memmove uses AVX2/ERMS.
			copy(out[curLen:curLen+length], out[srcOff:srcOff+length])
			return nil
		}
		// Overlapping RLE/short-distance match: doubling copy uses AVX2/ERMS after first step.
		copied := copy(out[curLen:curLen+dist], out[srcOff:curLen])
		for copied < length {
			n := copy(out[curLen+copied:curLen+length], out[curLen:curLen+copied])
			copied += n
		}
		return nil
	}

	var t int
	skipToMatch := false
	skipToFirstLiteral := false

	if src[ip] > 17 {
		t = int(src[ip]) - 17
		ip++
		if t < 4 {
			if err := copyLiterals(t); err != nil {
				return nil, err
			}
			if ip >= inLen {
				return nil, fmt.Errorf("lzo1x: unexpected EOF after initial short literal")
			}
			t = int(src[ip])
			ip++
			skipToMatch = true
		} else {
			if err := copyLiterals(t); err != nil {
				return nil, err
			}
			skipToFirstLiteral = true
		}
	}

	for {
		if !skipToMatch && !skipToFirstLiteral {
			if ip >= inLen {
				return nil, fmt.Errorf("lzo1x: unexpected EOF in main loop")
			}
			t = int(src[ip])
			ip++
			if t >= 16 {
				skipToMatch = true
			} else {
				if t == 0 {
					ext, err := readExtLen(15)
					if err != nil {
						return nil, err
					}
					t = ext
				}
				if err := copyLiterals(t + 3); err != nil {
					return nil, err
				}
				skipToFirstLiteral = true
			}
		}

		if skipToFirstLiteral {
			skipToFirstLiteral = false
			if ip >= inLen {
				return nil, fmt.Errorf("lzo1x: unexpected EOF at first_literal_run")
			}
			t = int(src[ip])
			ip++
			if t >= 16 {
				skipToMatch = true
			} else {
				if ip >= inLen {
					return nil, fmt.Errorf("lzo1x: truncated M1/first match")
				}
				dist := 1 + m2MaxOffset + (t >> 2) + (int(src[ip]) << 2)
				ip++
				if err := copyMatch(dist, 3); err != nil {
					return nil, err
				}
				state := int(src[ip-2]) & 3
				if state == 0 {
					continue
				}
				if err := copyLiterals(state); err != nil {
					return nil, err
				}
				if ip >= inLen {
					return nil, fmt.Errorf("lzo1x: unexpected EOF after first match trailing literals")
				}
				t = int(src[ip])
				ip++
				skipToMatch = true
			}
		}

		// Match decoding loop (may chain multiple matches without returning to long-literal prefix)
		for skipToMatch {
			skipToMatch = false
			var dist, length int

			switch {
			case t >= 64:
				// M2 match
				if ip >= inLen {
					return nil, fmt.Errorf("lzo1x: truncated M2 match")
				}
				dist = 1 + ((t >> 2) & 7) + (int(src[ip]) << 3)
				ip++
				length = (t >> 5) - 1 + 2

			case t >= 32:
				// M3 match
				length = t & 31
				if length == 0 {
					ext, err := readExtLen(31)
					if err != nil {
						return nil, err
					}
					length = ext
				}
				length += 2
				if ip+2 > inLen {
					return nil, fmt.Errorf("lzo1x: truncated M3 offset")
				}
				next2 := int(binary.LittleEndian.Uint16(src[ip : ip+2]))
				ip += 2
				dist = 1 + (next2 >> 2)

			case t >= 16:
				// M4 match or EOF
				dist = (t & 8) << 11
				length = t & 7
				if length == 0 {
					ext, err := readExtLen(7)
					if err != nil {
						return nil, err
					}
					length = ext
				}
				length += 2
				if ip+2 > inLen {
					return nil, fmt.Errorf("lzo1x: truncated M4 offset")
				}
				next2 := int(binary.LittleEndian.Uint16(src[ip : ip+2]))
				ip += 2
				dist += next2 >> 2
				if dist == 0 {
					// End of stream marker
					return out, nil
				}
				dist += 0x4000

			default:
				// M1 match
				if ip >= inLen {
					return nil, fmt.Errorf("lzo1x: truncated M1 match")
				}
				dist = 1 + (t >> 2) + (int(src[ip]) << 2)
				ip++
				length = 2
			}

			if err := copyMatch(dist, length); err != nil {
				return nil, err
			}

			// Trailing literals indicated by low 2 bits of byte at ip-2
			state := int(src[ip-2]) & 3
			if state == 0 {
				break
			}
			if err := copyLiterals(state); err != nil {
				return nil, err
			}
			if ip >= inLen {
				return nil, fmt.Errorf("lzo1x: unexpected EOF after trailing literals")
			}
			t = int(src[ip])
			ip++
			skipToMatch = true
		}
	}
}
