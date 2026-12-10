//go:build builtin_codecs

package btrfs

import (
	"bytes"
	"fmt"
	"io"

	"github.com/klauspost/compress/zstd"
)

// Zero-overhead compile-time selected hot-path helpers (builtin_codecs backend).
func fastCRC32C(data []byte) uint32 {
	return builtinCRC32C(data)
}

func fastXXHash64(data []byte) uint64 {
	return builtinXXHash64(data)
}

func fastSHA256(data []byte) [32]byte {
	return builtinSHA256(data)
}

func fastBlake2b256(data []byte) [32]byte {
	return builtinBlake2b256(data)
}

func fastBatchSHA256(blocks [][]byte, out [][32]byte) {
	builtinBatchSHA256(blocks, out)
}

func fastCompressZlib(plain []byte) ([]byte, error) {
	return builtinCompressZlib(plain)
}

func fastDecompressZlib(src []byte, expectedLen int) ([]byte, error) {
	return builtinDecompressZlib(src, expectedLen)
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

type builtinCodecProvider struct{}

func (builtinCodecProvider) Name() string                                             { return "builtin" }
func (builtinCodecProvider) CompressZlib(plain []byte) ([]byte, error)                { return fastCompressZlib(plain) }
func (builtinCodecProvider) DecompressZlib(src []byte, expectedLen int) ([]byte, error) { return fastDecompressZlib(src, expectedLen) }
func (builtinCodecProvider) CompressZstd(plain []byte) ([]byte, error)                { return fastCompressZstd(plain) }
func (builtinCodecProvider) DecompressZstd(src []byte, expectedLen int) ([]byte, error) { return fastDecompressZstd(src, expectedLen) }
func (builtinCodecProvider) CompressLZOBlock(src []byte) []byte                       { return fastCompressLZOBlock(src) }
func (builtinCodecProvider) DecompressLZOBlock(src []byte, maxOut int) ([]byte, error) { return fastDecompressLZOBlock(src, maxOut) }

type builtinHashProvider struct{}

func (builtinHashProvider) Name() string                             { return "builtin" }
func (builtinHashProvider) CRC32C(data []byte) uint32                { return fastCRC32C(data) }
func (builtinHashProvider) XXHash64(data []byte) uint64              { return fastXXHash64(data) }
func (builtinHashProvider) SHA256(data []byte) [32]byte              { return fastSHA256(data) }
func (builtinHashProvider) Blake2b256(data []byte) [32]byte          { return fastBlake2b256(data) }
func (builtinHashProvider) BatchSHA256(blocks [][]byte, out [][32]byte) { fastBatchSHA256(blocks, out) }

// ActiveCodecProvider returns the build-selected CodecProvider.
func ActiveCodecProvider() CodecProvider { return builtinCodecProvider{} }

// ActiveHashProvider returns the build-selected HashProvider.
func ActiveHashProvider() HashProvider { return builtinHashProvider{} }

// ActiveBackendInfo reports active codec/hash implementations and detected CPU hardware paths.
func ActiveBackendInfo() BackendInfo {
	f := detectedCPU
	zeroImpl := "scalar uint64"
	if f.AVX2 {
		zeroImpl = "simd_amd64.s (AVX2 VPOR+VPTEST 128B/iter)"
	}
	return BackendInfo{
		BuildProfile: "builtin_codecs",
		CodecBackend: "builtin",
		HashBackend:  "builtin",
		CRC32CImpl:   "builtin pure-Go slicing-by-8",
		XXHash64Impl: "builtin pure-Go XXH64",
		SHA256Impl:   "stdlib crypto/sha256",
		Blake2bImpl:  "builtin pure-Go BLAKE2b-256",
		ZlibImpl:     "stdlib compress/zlib (pooled)",
		ZstdImpl:     "klauspost/compress/zstd (pure Go fallback)",
		LZOImpl:      "builtin pure-Go LZO1X-1",
		ZeroScanImpl: zeroImpl,
		CPU:          f,
	}
}
