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
}
