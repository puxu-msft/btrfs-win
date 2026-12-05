using System.Buffers;
using System.IO.Compression;
using System.Runtime.CompilerServices;
using ZstdSharp;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Zero-overhead compile-time pluggable compression codec backend boundary.
/// Selected via MSBuild -p:CodecBackend=oss|builtin (default: oss).
/// </summary>
public interface IBtrfsCodecBackend
{
    static abstract string Name { get; }
    static abstract string DescribeAlgorithms();
    static abstract byte[] DecompressZlib(ReadOnlySpan<byte> src, int expectedLen);
    static abstract int TryCompressZlib(ReadOnlySpan<byte> src, Span<byte> dest);
    static abstract byte[] DecompressZstd(ReadOnlySpan<byte> src, int expectedLen);
    static abstract int TryCompressZstd(ReadOnlySpan<byte> src, Span<byte> dest);
    static abstract byte[] DecompressLzo(ReadOnlySpan<byte> src, int expectedLen, int sectorSize);
    static abstract int TryCompressLzo(ReadOnlySpan<byte> src, Span<byte> dest, int sectorSize);
}

/// <summary>
/// Mature OSS codec backend (default -p:CodecBackend=oss):
/// - Zlib: .NET 11 BCL ZLibStream (native zlib-ng)
/// - Zstd: ZstdSharp.Port 0.9.1 (pure-managed port of libzstd, AOT-zero-warning)
/// - LZO: managed Btrfs-framed LZO1X-1 (no standalone AOT-safe LZO1X NuGet available on proxy)
/// </summary>
[SkipLocalsInit]
public readonly struct OssCodecBackend : IBtrfsCodecBackend
{
    [ThreadStatic]
    private static Decompressor? t_zstdDecompressor;

    [ThreadStatic]
    private static Compressor? t_zstdCompressor;

    public static string Name => "oss";

    public static string DescribeAlgorithms() =>
        "zlib=BCL-ZLibStream(zlib-ng); zstd=ZstdSharp.Port(0.9.1); lzo=builtin-LZO1X-1(no AOT-safe OSS NuGet on proxy)";

    public static byte[] DecompressZlib(ReadOnlySpan<byte> src, int expectedLen)
    {
        byte[] rented = ArrayPool<byte>.Shared.Rent(src.Length);
        try
        {
            src.CopyTo(rented);
            using var ms = new MemoryStream(rented, 0, src.Length, writable: false);
            using var zs = new ZLibStream(ms, CompressionMode.Decompress);
            var outBuf = new byte[expectedLen];
            int total = 0;
            while (total < expectedLen)
            {
                int n = zs.Read(outBuf, total, expectedLen - total);
                if (n == 0) break;
                total += n;
            }
            if (total == expectedLen) return outBuf;
            var trimmed = new byte[total];
            Buffer.BlockCopy(outBuf, 0, trimmed, 0, total);
            return trimmed;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    public static int TryCompressZlib(ReadOnlySpan<byte> src, Span<byte> dest)
    {
        byte[] rented = ArrayPool<byte>.Shared.Rent(dest.Length + 64);
        try
        {
            using var ms = new MemoryStream(rented, 0, dest.Length + 64, writable: true, publiclyVisible: true);
            using (var zs = new ZLibStream(ms, CompressionLevel.Optimal, leaveOpen: true))
            {
                zs.Write(src);
            }
            int written = (int)ms.Position;
            if (written <= 0 || written > dest.Length)
                return -1;
            rented.AsSpan(0, written).CopyTo(dest);
            return written;
        }
        catch (NotSupportedException)
        {
            return -1;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented);
        }
    }

    public static byte[] DecompressZstd(ReadOnlySpan<byte> src, int expectedLen)
    {
        var dec = t_zstdDecompressor ??= new Decompressor();
        dec.ResetStream();

        var outBuf = new byte[expectedLen];
        int srcPos = 0;
        int dstPos = 0;

        while (srcPos < src.Length && dstPos < expectedLen)
        {
            var status = dec.UnwrapStream(src[srcPos..], outBuf.AsSpan(dstPos), out int consumed, out int written);
            srcPos += consumed;
            dstPos += written;

            if (status == OperationStatus.Done || status == OperationStatus.DestinationTooSmall)
                break;
            if (consumed == 0 && written == 0)
                break;
        }

        if (dstPos == expectedLen)
            return outBuf;
        var trimmed = new byte[dstPos];
        Buffer.BlockCopy(outBuf, 0, trimmed, 0, dstPos);
        return trimmed;
    }

    public static int TryCompressZstd(ReadOnlySpan<byte> src, Span<byte> dest)
    {
        var comp = t_zstdCompressor ??= new Compressor(3);
        return comp.TryWrap(src, dest, out int written) ? written : -1;
    }

    public static byte[] DecompressLzo(ReadOnlySpan<byte> src, int expectedLen, int sectorSize) =>
        Compression.DecompressBtrfsLzoBuiltin(src, expectedLen, sectorSize);

    public static int TryCompressLzo(ReadOnlySpan<byte> src, Span<byte> dest, int sectorSize) =>
        Compression.TryCompressBtrfsLzoBuiltin(src, dest, sectorSize);
}

/// <summary>
/// Built-in pure-managed codec backend (-p:CodecBackend=builtin):
/// - Zlib: BuiltinZlib (pure-managed RFC 1950 + RFC 1951 DEFLATE, zero native zlib dependency)
/// - LZO: Builtin Btrfs-framed LZO1X-1 (pure-managed)
/// - Zstd: ZstdSharp.Port (pure-managed Zstd port kept for full RFC 8878 golden fixture compatibility)
/// </summary>
[SkipLocalsInit]
public readonly struct BuiltinCodecBackend : IBtrfsCodecBackend
{
    public static string Name => "builtin";

    public static string DescribeAlgorithms() =>
        "zlib=BuiltinZlib(pure-managed RFC1950/1951); lzo=Builtin-LZO1X-1; zstd=ZstdSharp.Port(managed port)";

    public static byte[] DecompressZlib(ReadOnlySpan<byte> src, int expectedLen) =>
        BuiltinZlib.Decompress(src, expectedLen);

    public static int TryCompressZlib(ReadOnlySpan<byte> src, Span<byte> dest) =>
        BuiltinZlib.TryCompress(src, dest);

    public static byte[] DecompressZstd(ReadOnlySpan<byte> src, int expectedLen) =>
        OssCodecBackend.DecompressZstd(src, expectedLen);

    public static int TryCompressZstd(ReadOnlySpan<byte> src, Span<byte> dest) =>
        OssCodecBackend.TryCompressZstd(src, dest);

    public static byte[] DecompressLzo(ReadOnlySpan<byte> src, int expectedLen, int sectorSize) =>
        Compression.DecompressBtrfsLzoBuiltin(src, expectedLen, sectorSize);

    public static int TryCompressLzo(ReadOnlySpan<byte> src, Span<byte> dest, int sectorSize) =>
        Compression.TryCompressBtrfsLzoBuiltin(src, dest, sectorSize);
}
