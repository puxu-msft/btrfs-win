package btrfs

import (
	"bytes"
	stdzlib "compress/zlib"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"io"
	"math/bits"
	"sync"
)

// CodecProvider defines the replaceable compression/decompression backend boundary.
type CodecProvider interface {
	Name() string
	CompressZlib(plain []byte) ([]byte, error)
	DecompressZlib(src []byte, expectedLen int) ([]byte, error)
	CompressZstd(plain []byte) ([]byte, error)
	DecompressZstd(src []byte, expectedLen int) ([]byte, error)
	CompressLZOBlock(src []byte) []byte
	DecompressLZOBlock(src []byte, maxOut int) ([]byte, error)
}

// HashProvider defines the replaceable checksum/hash backend boundary.
type HashProvider interface {
	Name() string
	CRC32C(data []byte) uint32
	XXHash64(data []byte) uint64
	SHA256(data []byte) [32]byte
	Blake2b256(data []byte) [32]byte
	BatchSHA256(blocks [][]byte, out [][32]byte)
}

// BackendInfo describes the active build-time codec/hash backend and runtime SIMD dispatch.
type BackendInfo struct {
	BuildProfile string
	CodecBackend string
	HashBackend  string
	CRC32CImpl   string
	XXHash64Impl string
	SHA256Impl   string
	Blake2bImpl  string
	ZlibImpl     string
	ZstdImpl     string
	LZOImpl      string
	ZeroScanImpl string
	CPU          CPUFeatures
}

// --- Built-in pure-Go reference implementations (always compiled, selectable via -tags builtin_codecs) ---

var builtinCRC32CTables = func() [8][256]uint32 {
	const poly = 0x82f63b78 // Castagnoli reversed
	var t [8][256]uint32
	for i := 0; i < 256; i++ {
		c := uint32(i)
		for j := 0; j < 8; j++ {
			if c&1 != 0 {
				c = (c >> 1) ^ poly
			} else {
				c >>= 1
			}
		}
		t[0][i] = c
	}
	for i := 0; i < 256; i++ {
		c := t[0][i]
		for k := 1; k < 8; k++ {
			c = t[0][c&0xff] ^ (c >> 8)
			t[k][i] = c
		}
	}
	return t
}()

// builtinCRC32C computes IEEE/iSCSI-inverted CRC32C using pure-Go slicing-by-8.
func builtinCRC32C(p []byte) uint32 {
	c := ^uint32(0)
	t := &builtinCRC32CTables
	for len(p) >= 8 {
		c ^= uint32(p[0]) | uint32(p[1])<<8 | uint32(p[2])<<16 | uint32(p[3])<<24
		c = t[7][c&0xff] ^
			t[6][(c>>8)&0xff] ^
			t[5][(c>>16)&0xff] ^
			t[4][c>>24] ^
			t[3][p[4]] ^
			t[2][p[5]] ^
			t[1][p[6]] ^
			t[0][p[7]]
		p = p[8:]
	}
	for _, b := range p {
		c = t[0][byte(c)^b] ^ (c >> 8)
	}
	return ^c
}

// builtinXXHash64 computes XXH64(seed=0) in pure Go.
func builtinXXHash64(b []byte) uint64 {
	const (
		prime1 uint64 = 11400714785074694791
		prime2 uint64 = 14029467366897019727
		prime3 uint64 = 1609587929392839161
		prime4 uint64 = 9650029242287828579
		prime5 uint64 = 2870177450012600261
	)
	round := func(acc, inp uint64) uint64 {
		acc += inp * prime2
		acc = bits.RotateLeft64(acc, 31)
		acc *= prime1
		return acc
	}
	mergeRound := func(acc, val uint64) uint64 {
		val = round(0, val)
		acc ^= val
		acc = acc*prime1 + prime4
		return acc
	}

	n := len(b)
	var h uint64
	i := 0
	if n >= 32 {
		p1 := prime1
		v1 := p1 + prime2
		v2 := prime2
		v3 := uint64(0)
		v4 := -p1
		for ; i+32 <= n; i += 32 {
			v1 = round(v1, binary.LittleEndian.Uint64(b[i:i+8]))
			v2 = round(v2, binary.LittleEndian.Uint64(b[i+8:i+16]))
			v3 = round(v3, binary.LittleEndian.Uint64(b[i+16:i+24]))
			v4 = round(v4, binary.LittleEndian.Uint64(b[i+24:i+32]))
		}
		h = bits.RotateLeft64(v1, 1) + bits.RotateLeft64(v2, 7) + bits.RotateLeft64(v3, 12) + bits.RotateLeft64(v4, 18)
		h = mergeRound(h, v1)
		h = mergeRound(h, v2)
		h = mergeRound(h, v3)
		h = mergeRound(h, v4)
	} else {
		h = prime5
	}
	h += uint64(n)
	for ; i+8 <= n; i += 8 {
		k1 := round(0, binary.LittleEndian.Uint64(b[i:i+8]))
		h ^= k1
		h = bits.RotateLeft64(h, 27)*prime1 + prime4
	}
	if i+4 <= n {
		h ^= uint64(binary.LittleEndian.Uint32(b[i:i+4])) * prime1
		h = bits.RotateLeft64(h, 23)*prime2 + prime3
		i += 4
	}
	for ; i < n; i++ {
		h ^= uint64(b[i]) * prime5
		h = bits.RotateLeft64(h, 11) * prime1
	}
	h ^= h >> 33
	h *= prime2
	h ^= h >> 29
	h *= prime3
	h ^= h >> 32
	return h
}

var blake2bIV = [8]uint64{
	0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
	0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
}

var blake2bSigma = [12][16]uint8{
	{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15},
	{14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
	{11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4},
	{7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8},
	{9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13},
	{2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9},
	{12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11},
	{13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10},
	{6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5},
	{10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0},
	{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15},
	{14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3},
}

// builtinBlake2b256 computes unkeyed BLAKE2b-256 in pure Go.
func builtinBlake2b256(data []byte) [32]byte {
	h := blake2bIV
	h[0] ^= 0x01010020 // fanout=1, depth=1, outlen=32

	compress := func(block *[128]byte, tLo, tHi uint64, last bool) {
		var m [16]uint64
		for i := 0; i < 16; i++ {
			m[i] = binary.LittleEndian.Uint64(block[i*8 : i*8+8])
		}
		var v [16]uint64
		copy(v[:8], h[:])
		copy(v[8:], blake2bIV[:])
		v[12] ^= tLo
		v[13] ^= tHi
		if last {
			v[14] = ^v[14]
		}
		for r := 0; r < 12; r++ {
			s := &blake2bSigma[r]
			g := func(a, b, c, d int, x, y uint64) {
				v[a] = v[a] + v[b] + x
				v[d] = bits.RotateLeft64(v[d]^v[a], -32)
				v[c] = v[c] + v[d]
				v[b] = bits.RotateLeft64(v[b]^v[c], -24)
				v[a] = v[a] + v[b] + y
				v[d] = bits.RotateLeft64(v[d]^v[a], -16)
				v[c] = v[c] + v[d]
				v[b] = bits.RotateLeft64(v[b]^v[c], -63)
			}
			g(0, 4, 8, 12, m[s[0]], m[s[1]])
			g(1, 5, 9, 13, m[s[2]], m[s[3]])
			g(2, 6, 10, 14, m[s[4]], m[s[5]])
			g(3, 7, 11, 15, m[s[6]], m[s[7]])
			g(0, 5, 10, 15, m[s[8]], m[s[9]])
			g(1, 6, 11, 12, m[s[10]], m[s[11]])
			g(2, 7, 8, 13, m[s[12]], m[s[13]])
			g(3, 4, 9, 14, m[s[14]], m[s[15]])
		}
		for i := 0; i < 8; i++ {
			h[i] ^= v[i] ^ v[i+8]
		}
	}

	var t uint64
	var blk [128]byte
	for len(data) > 128 {
		copy(blk[:], data[:128])
		t += 128
		compress(&blk, t, 0, false)
		data = data[128:]
	}
	clear(blk[:])
	copy(blk[:], data)
	t += uint64(len(data))
	compress(&blk, t, 0, true)

	var out [32]byte
	for i := 0; i < 4; i++ {
		binary.LittleEndian.PutUint64(out[i*8:i*8+8], h[i])
	}
	return out
}

var stdZlibReaderPool sync.Pool
var stdZlibWriterPool sync.Pool

func builtinCompressZlib(plain []byte) ([]byte, error) {
	var buf bytes.Buffer
	buf.Grow(len(plain) / 2)
	var w *stdzlib.Writer
	if pooled := stdZlibWriterPool.Get(); pooled != nil {
		w = pooled.(*stdzlib.Writer)
		w.Reset(&buf)
	} else {
		var err error
		w, err = stdzlib.NewWriterLevel(&buf, 3)
		if err != nil {
			return nil, fmt.Errorf("btrfs: std zlib writer: %w", err)
		}
	}
	_, werr := w.Write(plain)
	cerr := w.Close()
	stdZlibWriterPool.Put(w)
	if werr != nil {
		return nil, fmt.Errorf("btrfs: std zlib write: %w", werr)
	}
	if cerr != nil {
		return nil, fmt.Errorf("btrfs: std zlib close: %w", cerr)
	}
	return buf.Bytes(), nil
}

func builtinDecompressZlib(src []byte, expectedLen int) ([]byte, error) {
	br := bytes.NewReader(src)
	var r io.ReadCloser
	var err error
	if pooled := stdZlibReaderPool.Get(); pooled != nil {
		rc := pooled.(io.ReadCloser)
		if resetter, ok := rc.(stdzlib.Resetter); ok && resetter.Reset(br, nil) == nil {
			r = rc
		}
	}
	if r == nil {
		r, err = stdzlib.NewReader(br)
		if err != nil {
			return nil, fmt.Errorf("btrfs: std zlib init: %w", err)
		}
	}
	out := make([]byte, expectedLen)
	n, err := io.ReadFull(r, out)
	_ = r.Close()
	stdZlibReaderPool.Put(r)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return nil, fmt.Errorf("btrfs: std zlib read: %w", err)
	}
	return out[:n], nil
}

func builtinSHA256(data []byte) [32]byte {
	return sha256.Sum256(data)
}

func builtinBatchSHA256(blocks [][]byte, out [][32]byte) {
	for i, blk := range blocks {
		out[i] = sha256.Sum256(blk)
	}
}
