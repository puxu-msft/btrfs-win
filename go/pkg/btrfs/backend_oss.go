//go:build !builtin_codecs

package btrfs

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"hash/crc32"
	"io"
	"runtime"
	"sync"

	"github.com/cespare/xxhash/v2"
	kpzlib "github.com/klauspost/compress/zlib"
	"github.com/klauspost/compress/zstd"
	"golang.org/x/crypto/blake2b"
)

var kpZlibReaderPool sync.Pool
var kpZlibWriterPool sync.Pool

// Zero-overhead compile-time selected hot-path helpers (default oss backend).
func fastCRC32C(data []byte) uint32 {
	return crc32.Checksum(data, crc32cTable)
}

func fastXXHash64(data []byte) uint64 {
	return xxhash.Sum64(data)
}

func fastSHA256(data []byte) [32]byte {
	return sha256.Sum256(data)
}

func fastBlake2b256(data []byte) [32]byte {
	return blake2b.Sum256(data)
}

func fastBatchSHA256(blocks [][]byte, out [][32]byte) {
	n := len(blocks)
	if n < 16 {
		for i, b := range blocks {
			out[i] = sha256.Sum256(b)
		}
		return
	}
	workers := runtime.GOMAXPROCS(0)
	if maxW := n / 8; maxW < workers {
		workers = maxW
	}
	if workers <= 1 {
		for i, b := range blocks {
			out[i] = sha256.Sum256(b)
		}
		return
	}
	var wg sync.WaitGroup
	wg.Add(workers)
	chunk := (n + workers - 1) / workers
	for w := 0; w < workers; w++ {
		start := w * chunk
		end := min(start+chunk, n)
		if start >= end {
			wg.Done()
			continue
		}
		go func(s, e int) {
			defer wg.Done()
			for i := s; i < e; i++ {
				out[i] = sha256.Sum256(blocks[i])
			}
		}(start, end)
	}
	wg.Wait()
}

func fastCompressZlib(plain []byte) ([]byte, error) {
	var buf bytes.Buffer
	buf.Grow(len(plain) / 2)
	var w *kpzlib.Writer
	if pooled := kpZlibWriterPool.Get(); pooled != nil {
		w = pooled.(*kpzlib.Writer)
		w.Reset(&buf)
	} else {
		var err error
		w, err = kpzlib.NewWriterLevel(&buf, 3)
		if err != nil {
			return nil, fmt.Errorf("btrfs: klauspost zlib writer: %w", err)
		}
	}
	_, werr := w.Write(plain)
	cerr := w.Close()
	kpZlibWriterPool.Put(w)
	if werr != nil {
		return nil, fmt.Errorf("btrfs: klauspost zlib write: %w", werr)
	}
	if cerr != nil {
		return nil, fmt.Errorf("btrfs: klauspost zlib close: %w", cerr)
	}
	return buf.Bytes(), nil
}

func fastDecompressZlib(src []byte, expectedLen int) ([]byte, error) {
	br := bytes.NewReader(src)
	var r io.ReadCloser
	var err error
	if pooled := kpZlibReaderPool.Get(); pooled != nil {
		rc := pooled.(io.ReadCloser)
		if resetter, ok := rc.(kpzlib.Resetter); ok && resetter.Reset(br, nil) == nil {
			r = rc
		}
	}
	if r == nil {
		r, err = kpzlib.NewReader(br)
		if err != nil {
			return nil, fmt.Errorf("btrfs: klauspost zlib init: %w", err)
		}
	}
	out := make([]byte, expectedLen)
	n, err := io.ReadFull(r, out)
	_ = r.Close()
	kpZlibReaderPool.Put(r)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return nil, fmt.Errorf("btrfs: klauspost zlib read: %w", err)
	}
	return out[:n], nil
}

func fastCompressZstdInto(plain []byte, dst []byte, withCRC bool) ([]byte, error) {
	pool := &zstdEncoderPool
	if withCRC {
		pool = &zstdEncoderCRCPool
	}
	enc, _ := pool.Get().(*zstd.Encoder)
	if enc == nil {
		var err error
		enc, err = zstd.NewWriter(nil,
			zstd.WithEncoderLevel(zstd.SpeedDefault),
			zstd.WithEncoderConcurrency(1),
			zstd.WithEncoderCRC(withCRC),
			zstd.WithWindowSize(MaxCompressedExtentBytes),
		)
		if err != nil {
			return nil, fmt.Errorf("btrfs: zstd writer: %w", err)
		}
	}
	defer pool.Put(enc)
	return enc.EncodeAll(plain, dst), nil
}

func fastCompressZstd(plain []byte) ([]byte, error) {
	return fastCompressZstdInto(plain, make([]byte, 0, len(plain)/2+64), true)
}

func fastDecompressZstd(src []byte, expectedLen int) ([]byte, error) {
	dec, _ := zstdDecoderPool.Get().(*zstd.Decoder)
	if dec == nil {
		var err error
		dec, err = zstd.NewReader(nil, zstd.WithDecoderConcurrency(1))
		if err != nil {
			return nil, fmt.Errorf("btrfs: zstd init: %w", err)
		}
	}
	if err := dec.Reset(bytes.NewReader(src)); err != nil {
		zstdDecoderPool.Put(dec)
		return nil, fmt.Errorf("btrfs: zstd reset: %w", err)
	}
	out := make([]byte, expectedLen)
	n, err := io.ReadFull(dec, out)
	_ = dec.Reset(nil)
	zstdDecoderPool.Put(dec)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return nil, fmt.Errorf("btrfs: zstd read: %w", err)
	}
	return out[:n], nil
}

func fastCompressLZOBlock(src []byte) []byte {
	return compressLZO1X(src)
}

func fastDecompressLZOBlock(src []byte, maxOut int) ([]byte, error) {
	return decompressLZO1X(src, maxOut)
}

type ossCodecProvider struct{}

func (ossCodecProvider) Name() string                                             { return "oss" }
func (ossCodecProvider) CompressZlib(plain []byte) ([]byte, error)                { return fastCompressZlib(plain) }
func (ossCodecProvider) DecompressZlib(src []byte, expectedLen int) ([]byte, error) { return fastDecompressZlib(src, expectedLen) }
func (ossCodecProvider) CompressZstd(plain []byte) ([]byte, error)                { return fastCompressZstd(plain) }
func (ossCodecProvider) DecompressZstd(src []byte, expectedLen int) ([]byte, error) { return fastDecompressZstd(src, expectedLen) }
func (ossCodecProvider) CompressLZOBlock(src []byte) []byte                       { return fastCompressLZOBlock(src) }
func (ossCodecProvider) DecompressLZOBlock(src []byte, maxOut int) ([]byte, error) { return fastDecompressLZOBlock(src, maxOut) }

type ossHashProvider struct{}

func (ossHashProvider) Name() string                             { return "oss" }
func (ossHashProvider) CRC32C(data []byte) uint32                { return fastCRC32C(data) }
func (ossHashProvider) XXHash64(data []byte) uint64              { return fastXXHash64(data) }
func (ossHashProvider) SHA256(data []byte) [32]byte              { return fastSHA256(data) }
func (ossHashProvider) Blake2b256(data []byte) [32]byte          { return fastBlake2b256(data) }
func (ossHashProvider) BatchSHA256(blocks [][]byte, out [][32]byte) { fastBatchSHA256(blocks, out) }

// ActiveCodecProvider returns the build-selected CodecProvider.
func ActiveCodecProvider() CodecProvider { return ossCodecProvider{} }

// ActiveHashProvider returns the build-selected HashProvider.
func ActiveHashProvider() HashProvider { return ossHashProvider{} }

// ActiveBackendInfo reports active codec/hash implementations and detected CPU hardware paths.
func ActiveBackendInfo() BackendInfo {
	f := detectedCPU
	crcImpl := "stdlib hash/crc32 (software)"
	if f.SSE42 && f.PCLMULQDQ {
		crcImpl = "stdlib hash/crc32 (SSE4.2+PCLMULQDQ)"
	} else if f.SSE42 {
		crcImpl = "stdlib hash/crc32 (SSE4.2)"
	} else if f.ARM64CRC32 {
		crcImpl = "stdlib hash/crc32 (ARM64-CRC32)"
	}
	shaImpl := "stdlib crypto/sha256 (generic + parallel batch)"
	if f.AVX2 {
		shaImpl = "stdlib crypto/sha256 (AVX2 + parallel multi-core batch)"
	} else if f.ARM64SHA2 {
		shaImpl = "stdlib crypto/sha256 (ARM64-SHA2 + parallel batch)"
	}
	b2Impl := "x/crypto/blake2b (generic)"
	if f.AVX2 {
		b2Impl = "x/crypto/blake2b (AVX2 asm)"
	}
	zstdImpl := "klauspost/compress/zstd (pure Go)"
	if f.BMI2 && f.AVX2 {
		zstdImpl = "klauspost/compress/zstd (BMI2+AVX2 asm)"
	}
	zeroImpl := "scalar uint64"
	if f.AVX2 {
		zeroImpl = "simd_amd64.s (AVX2 VPOR+VPTEST 128B/iter)"
	}
	return BackendInfo{
		BuildProfile: "oss",
		CodecBackend: "oss",
		HashBackend:  "oss",
		CRC32CImpl:   crcImpl,
		XXHash64Impl: "cespare/xxhash/v2 (amd64 asm)",
		SHA256Impl:   shaImpl,
		Blake2bImpl:  b2Impl,
		ZlibImpl:     "klauspost/compress/zlib (pooled)",
		ZstdImpl:     zstdImpl,
		LZOImpl:      "builtin LZO1X-1 (fast-copy memmove)",
		ZeroScanImpl: zeroImpl,
		CPU:          f,
	}
}
