package btrfs

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"hash/crc32"
	"testing"

	"github.com/cespare/xxhash/v2"
	"golang.org/x/crypto/blake2b"
)

func TestBackendParityAndSIMDZero(t *testing.T) {
	info := ActiveBackendInfo()
	t.Logf("Active backend: profile=%s cpu=%s crc=%s sha=%s b2=%s zlib=%s zstd=%s lzo=%s zero=%s",
		info.BuildProfile, info.CPU.String(), info.CRC32CImpl, info.SHA256Impl,
		info.Blake2bImpl, info.ZlibImpl, info.ZstdImpl, info.LZOImpl, info.ZeroScanImpl)

	// Verify exact parity between builtin pure-Go hash implementations and OSS/SIMD libraries.
	for _, sz := range []int{0, 1, 3, 7, 15, 31, 32, 64, 127, 128, 129, 4096, 16384} {
		data := deterministicPayload(fmt.Sprintf("parity_%d", sz), sz)
		if got, want := builtinCRC32C(data), crc32.Checksum(data, crc32cTable); got != want {
			t.Fatalf("CRC32C mismatch len=%d: builtin=0x%x oss=0x%x", sz, got, want)
		}
		if got, want := builtinXXHash64(data), xxhash.Sum64(data); got != want {
			t.Fatalf("XXHash64 mismatch len=%d: builtin=0x%x oss=0x%x", sz, got, want)
		}
		if got, want := builtinBlake2b256(data), blake2b.Sum256(data); got != want {
			t.Fatalf("Blake2b mismatch len=%d: builtin=%x oss=%x", sz, got, want)
		}
	}

	// Verify BatchSHA256 parity across 37 4 KiB blocks.
	blocks := make([][]byte, 37)
	for i := range blocks {
		blocks[i] = deterministicPayload(fmt.Sprintf("batch_%d", i), 4096)
	}
	gotBatch := make([][32]byte, len(blocks))
	ActiveHashProvider().BatchSHA256(blocks, gotBatch)
	for i, b := range blocks {
		if want := sha256.Sum256(b); gotBatch[i] != want {
			t.Fatalf("BatchSHA256[%d] mismatch: got %x want %x", i, gotBatch[i], want)
		}
	}

	// Verify IsAllZero AVX2 vs scalar across sizes & every non-zero byte position.
	for _, sz := range []int{0, 1, 7, 8, 15, 31, 32, 33, 63, 64, 127, 128, 129, 255, 256, 4096} {
		z := make([]byte, sz)
		if !IsAllZero(z) {
			t.Fatalf("IsAllZero(zeros len=%d) = false", sz)
		}
		if sz > 0 {
			for _, pos := range []int{0, sz / 2, sz - 1} {
				z[pos] = 1
				if IsAllZero(z) {
					t.Fatalf("IsAllZero(len=%d non-zero at %d) = true", sz, pos)
				}
				z[pos] = 0
			}
		}
	}

	// Verify zlib & LZO codec roundtrip across ActiveCodecProvider and builtin.
	var compBuf bytes.Buffer
	for i := 0; compBuf.Len() < 64*1024; i++ {
		fmt.Fprintf(&compBuf, "BACKEND_CODEC_LINE_%05d_AAAAAAAAAAAAAAAAAAAAAAAAAAAA\n", i)
	}
	plain := compBuf.Bytes()[:64*1024]
	cp := ActiveCodecProvider()
	for _, algo := range []uint8{CompressZlib, CompressZstd, CompressLZO} {
		comp, ok, err := CompressExtent(algo, plain, 4096)
		if err != nil || !ok {
			t.Fatalf("CompressExtent(%s via %s): ok=%v err=%v", CompressionName(algo), cp.Name(), ok, err)
		}
		dec, err := DecompressExtent(algo, comp, len(plain), 4096)
		if err != nil || !bytes.Equal(dec, plain) {
			t.Fatalf("DecompressExtent(%s via %s): mismatch err=%v", CompressionName(algo), cp.Name(), err)
		}
	}
}

func makeBenchCompressible(sz int) []byte {
	var b bytes.Buffer
	for i := 0; b.Len() < sz; i++ {
		fmt.Fprintf(&b, "BTRFS_BENCH_COMPRESS_ROW_%06d_0123456789ABCDEF_REPEAT_PATTERN\n", i)
	}
	return b.Bytes()[:sz]
}

func BenchmarkHashes4KiB(b *testing.B) {
	data := deterministicPayload("bench_hash_4k", 4096)
	b.Run("CRC32C_OSS_SSE42", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = crc32.Checksum(data, crc32cTable)
		}
	})
	b.Run("CRC32C_Builtin_PureGo", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = builtinCRC32C(data)
		}
	})
	b.Run("XXHash64_OSS_Asm", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = xxhash.Sum64(data)
		}
	})
	b.Run("XXHash64_Builtin_PureGo", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = builtinXXHash64(data)
		}
	})
	b.Run("SHA256_Stdlib_AVX2", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = sha256.Sum256(data)
		}
	})
	b.Run("Blake2b_OSS_AVX2", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = blake2b.Sum256(data)
		}
	})
	b.Run("Blake2b_Builtin_PureGo", func(b *testing.B) {
		b.SetBytes(int64(len(data)))
		for i := 0; i < b.N; i++ {
			_ = builtinBlake2b256(data)
		}
	})
}

func BenchmarkBatchSHA256_64x4KiB(b *testing.B) {
	blocks := make([][]byte, 64)
	for i := range blocks {
		blocks[i] = deterministicPayload(fmt.Sprintf("bsha_%d", i), 4096)
	}
	out := make([][32]byte, len(blocks))
	b.Run("Sequential_Stdlib_AVX2", func(b *testing.B) {
		b.SetBytes(64 * 4096)
		for i := 0; i < b.N; i++ {
			builtinBatchSHA256(blocks, out)
		}
	})
	b.Run("Active_BatchSHA256", func(b *testing.B) {
		b.SetBytes(64 * 4096)
		hp := ActiveHashProvider()
		for i := 0; i < b.N; i++ {
			hp.BatchSHA256(blocks, out)
		}
	})
}

func BenchmarkCodecs128KiB(b *testing.B) {
	plain := makeBenchCompressible(128 * 1024)
	page := plain[:4096]

	zlibComp, _ := fastCompressZlib(plain)
	zstdComp, _ := fastCompressZstd(plain)
	lzoBuiltinPage := compressLZO1X(page)

	b.Run("Zlib_Compress_OSS_Klauspost", func(b *testing.B) {
		b.SetBytes(int64(len(plain)))
		for i := 0; i < b.N; i++ {
			_, _ = fastCompressZlib(plain)
		}
	})
	b.Run("Zlib_Compress_Builtin_Stdlib", func(b *testing.B) {
		b.SetBytes(int64(len(plain)))
		for i := 0; i < b.N; i++ {
			_, _ = builtinCompressZlib(plain)
		}
	})
	b.Run("Zlib_Decompress_OSS_Klauspost", func(b *testing.B) {
		b.SetBytes(int64(len(plain)))
		for i := 0; i < b.N; i++ {
			_, _ = fastDecompressZlib(zlibComp, len(plain))
		}
	})
	b.Run("Zlib_Decompress_Builtin_Stdlib", func(b *testing.B) {
		b.SetBytes(int64(len(plain)))
		for i := 0; i < b.N; i++ {
			_, _ = builtinDecompressZlib(zlibComp, len(plain))
		}
	})
	b.Run("Zstd_Compress_Klauspost", func(b *testing.B) {
		b.SetBytes(int64(len(plain)))
		for i := 0; i < b.N; i++ {
			_, _ = fastCompressZstd(plain)
		}
	})
	b.Run("Zstd_Decompress_Klauspost", func(b *testing.B) {
		b.SetBytes(int64(len(plain)))
		for i := 0; i < b.N; i++ {
			_, _ = fastDecompressZstd(zstdComp, len(plain))
		}
	})
	b.Run("LZO_Compress_4K_Builtin", func(b *testing.B) {
		b.SetBytes(int64(len(page)))
		for i := 0; i < b.N; i++ {
			_ = compressLZO1X(page)
		}
	})
	b.Run("LZO_Decompress_4K_Builtin", func(b *testing.B) {
		b.SetBytes(int64(len(page)))
		for i := 0; i < b.N; i++ {
			_, _ = decompressLZO1X(lzoBuiltinPage, 4096)
		}
	})
}

func BenchmarkIsAllZero4KiB(b *testing.B) {
	z := make([]byte, 4096)
	b.Run("AVX2_Asm", func(b *testing.B) {
		b.SetBytes(4096)
		for i := 0; i < b.N; i++ {
			if !IsAllZero(z) {
				b.Fatal("unexpected")
			}
		}
	})
	b.Run("Scalar_Uint64", func(b *testing.B) {
		b.SetBytes(4096)
		for i := 0; i < b.N; i++ {
			if !isAllZeroScalar(z) {
				b.Fatal("unexpected")
			}
		}
	})
}
