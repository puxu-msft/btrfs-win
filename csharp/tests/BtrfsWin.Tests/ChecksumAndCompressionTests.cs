using System.Runtime.Intrinsics.X86;
using System.Text;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class ChecksumAndCompressionTests
{
    [Fact]
    public void Checksums_KnownVectors()
    {
        // Standard Castagnoli CRC32C of "123456789" == 0xE3069283
        Assert.Equal(0xE3069283u, Checksums.Crc32c("123456789"u8));

        // Standard XXHash64 (seed 0) of "" == 0xEF46DB3751D8E999
        Assert.Equal(0xEF46DB3751D8E999UL, Checksums.XxHash64(ReadOnlySpan<byte>.Empty));
        // XXHash64 (seed 0) of "abc" == 0x44BC2CF5AD770999
        Assert.Equal(0x44BC2CF5AD770999UL, Checksums.XxHash64("abc"u8));

        // RFC 7693 BLAKE2b-256 of "" == 0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8
        Span<byte> b2Empty = stackalloc byte[32];
        Checksums.Blake2b256(ReadOnlySpan<byte>.Empty, b2Empty);
        Assert.Equal("0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8", Convert.ToHexStringLower(b2Empty));

        // RFC 7693 BLAKE2b-256 of "abc" == bddd813c634239723171ef3fee98579b94964e3bb1cb3e427262c8c068d52319
        Span<byte> b2Abc = stackalloc byte[32];
        Checksums.Blake2b256("abc"u8, b2Abc);
        Assert.Equal("bddd813c634239723171ef3fee98579b94964e3bb1cb3e427262c8c068d52319", Convert.ToHexStringLower(b2Abc));

        // SHA256 via ComputeCsum of "abc"
        Span<byte> sha = stackalloc byte[32];
        Assert.Equal(32, Checksums.ComputeCsum(BtrfsConstants.CsumTypeSha256, "abc"u8, sha));
        Assert.Equal("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", Convert.ToHexStringLower(sha));
    }

    [Fact]
    public void Checksums_VerifyDetectsCorruption()
    {
        var sum = new byte[32];
        byte[] data = Encoding.UTF8.GetBytes("btrfs checksum verification payload");
        Checksums.ComputeCsum(BtrfsConstants.CsumTypeCrc32c, data, sum);
        Checksums.VerifyCsum(BtrfsConstants.CsumTypeCrc32c, data, sum);

        data[0] ^= 0xFF;
        Assert.Throws<BtrfsException>(() => Checksums.VerifyCsum(BtrfsConstants.CsumTypeCrc32c, data, sum));
    }

    [Theory]
    [InlineData(1)]
    [InlineData(3)]
    [InlineData(4)]
    [InlineData(5)]
    [InlineData(7)]
    [InlineData(8)]
    [InlineData(16)]
    [InlineData(64)]
    public void SimdBlake2b_Batch4K_MatchesScalarAndActiveBackend_AcrossCountsAndAlignment(int numSectors)
    {
        // Deliberately use an unaligned (+7 byte) input offset and (+5 byte) output offset to validate unaligned loads/stores.
        const int srcPad = 7;
        const int dstPad = 5;
        byte[] rawIn = new byte[srcPad + numSectors * 4096 + 13];
        new Random(9001 + numSectors).NextBytes(rawIn);
        ReadOnlySpan<byte> blocks = rawIn.AsSpan(srcPad, numSectors * 4096);

        byte[] expectedScalar = new byte[numSectors * 32];
        byte[] expectedActive = new byte[numSectors * 32];
        for (int i = 0; i < numSectors; i++)
        {
            ReadOnlySpan<byte> sec = blocks.Slice(i * 4096, 4096);
            Checksums.Blake2b256Scalar(sec, expectedScalar.AsSpan(i * 32, 32));
            Checksums.Blake2b256(sec, expectedActive.AsSpan(i * 32, 32));
        }
        Assert.True(expectedScalar.AsSpan().SequenceEqual(expectedActive));

        // 1. Verify Checksums.Blake2b256Batch4K (dispatched through ActiveHashBackend OSS/Builtin)
        byte[] gotBatchRaw = new byte[dstPad + numSectors * 32 + 11];
        Span<byte> gotBatch = gotBatchRaw.AsSpan(dstPad, numSectors * 32);
        Checksums.Blake2b256Batch4K(blocks, numSectors, gotBatch);
        Assert.True(gotBatch.SequenceEqual(expectedScalar), $"Blake2b256Batch4K mismatch for {numSectors} sectors");

        // 2. Verify Checksums.ComputeSectorCsums & VerifySectorsFirstBad
        byte[] gotSector = new byte[numSectors * 32];
        Checksums.ComputeSectorCsums(BtrfsConstants.CsumTypeBlake2, blocks, 4096, gotSector);
        Assert.True(gotSector.AsSpan().SequenceEqual(expectedScalar));
        Assert.Equal(-1, Checksums.VerifySectorsFirstBad(BtrfsConstants.CsumTypeBlake2, blocks, gotSector, 4096, 32));

        // Flip 1 bit in the last sector -> VerifySectorsFirstBad must report numSectors - 1
        byte[] corrupted = blocks.ToArray();
        corrupted[^1] ^= 0x01;
        Assert.Equal(numSectors - 1, Checksums.VerifySectorsFirstBad(BtrfsConstants.CsumTypeBlake2, corrupted, gotSector, 4096, 32));

        // 3. Directly verify 4-lane AVX2 and 8-lane AVX-512F kernels when hardware supports them
        if (Avx2.IsSupported && numSectors >= 4)
        {
            byte[] gotAvx2 = new byte[numSectors * 32];
            int done4 = SimdBlake2b.HashBatch4K_Avx2(blocks, numSectors, gotAvx2);
            Assert.Equal((numSectors / 4) * 4, done4);
            Assert.True(gotAvx2.AsSpan(0, done4 * 32).SequenceEqual(expectedScalar.AsSpan(0, done4 * 32)));
        }

        if (Avx512F.IsSupported && numSectors >= 8)
        {
            byte[] gotAvx512 = new byte[numSectors * 32];
            int done8 = SimdBlake2b.HashBatch4K_Avx512(blocks, numSectors, gotAvx512);
            Assert.Equal((numSectors / 8) * 8, done8);
            Assert.True(gotAvx512.AsSpan(0, done8 * 32).SequenceEqual(expectedScalar.AsSpan(0, done8 * 32)));
        }

        // 4. Verify non-32-byte checksum stride (e.g. 33-byte padded slots) does not falsely fail batch verification,
        //    and overflow / short-buffer batch calls reject invalid arguments cleanly.
        if (numSectors == 4)
        {
            byte[] paddedExpected = new byte[numSectors * 33];
            for (int i = 0; i < numSectors; i++)
                expectedScalar.AsSpan(i * 32, 32).CopyTo(paddedExpected.AsSpan(i * 33, 32));
            Assert.Equal(-1, Checksums.VerifySectorsFirstBad(BtrfsConstants.CsumTypeBlake2, blocks, paddedExpected, 4096, 33));

            Assert.Throws<ArgumentException>(() => SimdBlake2b.HashBatch4KCore(rawIn.AsSpan(srcPad, numSectors * 4096), 524_289, gotBatchRaw)); // 524289 * 4096 overflows int32!
            Assert.Throws<ArgumentException>(() => SimdBlake2b.HashBatch4K_Avx2(rawIn.AsSpan(srcPad, 4096), 4, new byte[128]));
            Assert.Throws<ArgumentException>(() => SimdBlake2b.HashBatch4K_Avx512(rawIn.AsSpan(srcPad, 4096), 8, new byte[256]));
        }
    }

    [Fact]
    public void ComputeSectorCsumsSegmentsParallel_8MiBWindow_MatchesScalarByteForByte()
    {
        const int segCount = 8;
        const int segLen = 1024 * 1024;
        var segs = new List<DirtySegment>(segCount);
        var rng = new Random(9099);
        byte[] expected = new byte[(segCount * segLen / 4096) * 32];

        try
        {
            int secCursor = 0;
            for (int i = 0; i < segCount; i++)
            {
                byte[] buf = System.Buffers.ArrayPool<byte>.Shared.Rent(segLen);
                rng.NextBytes(buf.AsSpan(0, segLen));
                segs.Add(new DirtySegment((ulong)i * segLen, buf, segLen));
                for (int s = 0; s < segLen / 4096; s++)
                    Checksums.Blake2b256Scalar(buf.AsSpan(s * 4096, 4096), expected.AsSpan((secCursor++) * 32, 32));
            }

            byte[] got = new byte[expected.Length];
            Checksums.ComputeSectorCsumsSegmentsParallel(BtrfsConstants.CsumTypeBlake2, segs, 0, segCount, 4096, got, 0);
            Assert.True(got.AsSpan().SequenceEqual(expected));
        }
        finally
        {
            foreach (var seg in segs)
                System.Buffers.ArrayPool<byte>.Shared.Return(seg.Buffer);
        }
    }
}
