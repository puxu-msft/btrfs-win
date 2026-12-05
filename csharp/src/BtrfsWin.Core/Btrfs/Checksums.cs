using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.Intrinsics.X86;
using System.Security.Cryptography;

namespace BtrfsWin.Core.Btrfs;

public static class Checksums
{
    private static readonly uint[] Crc32cTable = BuildCrc32cTable();

    private static uint[] BuildCrc32cTable()
    {
        const uint poly = 0x82F63B78u;
        var table = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int k = 0; k < 8; k++)
                c = (c & 1) != 0 ? (poly ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
        return table;
    }

    public static int CsumSize(ushort csumType) => csumType switch
    {
        BtrfsConstants.CsumTypeCrc32c => 4,
        BtrfsConstants.CsumTypeXxHash => 8,
        BtrfsConstants.CsumTypeSha256 => 32,
        BtrfsConstants.CsumTypeBlake2 => 32,
        _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported csum type {csumType}"),
    };

    public static string CsumTypeName(ushort csumType) => csumType switch
    {
        BtrfsConstants.CsumTypeCrc32c => "crc32c",
        BtrfsConstants.CsumTypeXxHash => "xxhash64",
        BtrfsConstants.CsumTypeSha256 => "sha256",
        BtrfsConstants.CsumTypeBlake2 => "blake2b",
        _ => $"unknown({csumType})",
    };

    /// <summary>
    /// Raw Castagnoli CRC32C update without pre- or post-inversion.
    /// </summary>
    public static uint Crc32cUpdateRaw(uint crc, ReadOnlySpan<byte> data)
    {
        int i = 0;
        if (Sse42.X64.IsSupported)
        {
            ulong c64 = crc;
            while (i + 8 <= data.Length)
            {
                c64 = Sse42.X64.Crc32(c64, BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(i, 8)));
                i += 8;
            }
            crc = (uint)c64;
        }
        if (Sse42.IsSupported)
        {
            while (i + 4 <= data.Length)
            {
                crc = Sse42.Crc32(crc, BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(i, 4)));
                i += 4;
            }
            while (i < data.Length)
            {
                crc = Sse42.Crc32(crc, data[i++]);
            }
            return crc;
        }

        uint[] tab = Crc32cTable;
        for (; i < data.Length; i++)
        {
            crc = tab[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
        }
        return crc;
    }

    /// <summary>
    /// Standard CRC32C (initial 0xFFFFFFFF, final invert).
    /// </summary>
    public static uint Crc32c(ReadOnlySpan<byte> data) => ~Crc32cUpdateRaw(0xFFFFFFFFu, data);

    /// <summary>
    /// Btrfs DIR_ITEM / XATTR / INODE_EXTREF name hash: raw crc32c(~1, name) without final invert.
    /// </summary>
    public static ulong NameHash(ReadOnlySpan<byte> name) => Crc32cUpdateRaw(0xFFFFFFFEu, name);

    /// <summary>
    /// Btrfs keyed EXTENT_DATA_REF_KEY offset hash: raw crc32c(~1, root || objectid || offset).
    /// </summary>
    public static ulong ExtentDataRefHash(ulong root, ulong objectId, ulong offset)
    {
        Span<byte> buf = stackalloc byte[24];
        BinaryPrimitives.WriteUInt64LittleEndian(buf[0..8], root);
        BinaryPrimitives.WriteUInt64LittleEndian(buf[8..16], objectId);
        BinaryPrimitives.WriteUInt64LittleEndian(buf[16..24], offset);
        return Crc32cUpdateRaw(0xFFFFFFFEu, buf);
    }

    public static int ComputeCsum(ushort csumType, ReadOnlySpan<byte> data, Span<byte> dest32)
    {
        if (dest32.Length < 32)
            throw new ArgumentException("Destination buffer must be at least 32 bytes.", nameof(dest32));
        dest32[..32].Clear();

        switch (csumType)
        {
            case BtrfsConstants.CsumTypeCrc32c:
                BinaryPrimitives.WriteUInt32LittleEndian(dest32[..4], Crc32c(data));
                return 4;
            case BtrfsConstants.CsumTypeXxHash:
                BinaryPrimitives.WriteUInt64LittleEndian(dest32[..8], XxHash64(data));
                return 8;
            case BtrfsConstants.CsumTypeSha256:
                SHA256.HashData(data, dest32[..32]);
                return 32;
            case BtrfsConstants.CsumTypeBlake2:
                Blake2b256(data, dest32[..32]);
                return 32;
            default:
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported csum type {csumType}");
        }
    }

    public static void VerifyCsum(ushort csumType, ReadOnlySpan<byte> data, ReadOnlySpan<byte> expected, string? context = null)
    {
        Span<byte> got = stackalloc byte[32];
        int sz = ComputeCsum(csumType, data, got);
        if (expected.Length < sz)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: expected csum slice too short ({expected.Length} < {sz})");
        if (!got[..sz].SequenceEqual(expected[..sz]))
        {
            string prefix = string.IsNullOrEmpty(context) ? "" : $"{context}: ";
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: {prefix}{CsumTypeName(csumType)} checksum mismatch: got {Convert.ToHexStringLower(got[..sz])} want {Convert.ToHexStringLower(expected[..sz])}");
        }
    }

    /// <summary>
    /// XXHash64 with seed = 0 (standard XXH64 specification).
    /// </summary>
    public static ulong XxHash64(ReadOnlySpan<byte> data, ulong seed = 0)
    {
        const ulong p1 = 11400714785074694791UL;
        const ulong p2 = 14029467366897019727UL;
        const ulong p3 = 1609587929392839161UL;
        const ulong p4 = 9650029242287828579UL;
        const ulong p5 = 2870177450012600261UL;

        int len = data.Length;
        int pos = 0;
        ulong h64;

        if (len >= 32)
        {
            ulong v1 = unchecked(seed + p1 + p2);
            ulong v2 = unchecked(seed + p2);
            ulong v3 = seed;
            ulong v4 = unchecked(seed - p1);

            int limit = len - 32;
            while (pos <= limit)
            {
                v1 = XxhRound(v1, BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(pos, 8))); pos += 8;
                v2 = XxhRound(v2, BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(pos, 8))); pos += 8;
                v3 = XxhRound(v3, BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(pos, 8))); pos += 8;
                v4 = XxhRound(v4, BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(pos, 8))); pos += 8;
            }

            h64 = unchecked(BitOperations.RotateLeft(v1, 1)
                + BitOperations.RotateLeft(v2, 7)
                + BitOperations.RotateLeft(v3, 12)
                + BitOperations.RotateLeft(v4, 18));

            h64 = XxhMergeRound(h64, v1);
            h64 = XxhMergeRound(h64, v2);
            h64 = XxhMergeRound(h64, v3);
            h64 = XxhMergeRound(h64, v4);
        }
        else
        {
            h64 = unchecked(seed + p5);
        }

        h64 = unchecked(h64 + (ulong)len);

        while (pos + 8 <= len)
        {
            ulong k1 = XxhRound(0, BinaryPrimitives.ReadUInt64LittleEndian(data.Slice(pos, 8)));
            h64 ^= k1;
            h64 = unchecked(BitOperations.RotateLeft(h64, 27) * p1 + p4);
            pos += 8;
        }

        if (pos + 4 <= len)
        {
            h64 ^= unchecked(BinaryPrimitives.ReadUInt32LittleEndian(data.Slice(pos, 4)) * p1);
            h64 = unchecked(BitOperations.RotateLeft(h64, 23) * p2 + p3);
            pos += 4;
        }

        while (pos < len)
        {
            h64 ^= unchecked(data[pos++] * p5);
            h64 = unchecked(BitOperations.RotateLeft(h64, 11) * p1);
        }

        h64 ^= h64 >> 33;
        h64 = unchecked(h64 * p2);
        h64 ^= h64 >> 29;
        h64 = unchecked(h64 * p3);
        h64 ^= h64 >> 32;
        return h64;

        static ulong XxhRound(ulong acc, ulong input)
        {
            acc = unchecked(acc + input * p2);
            acc = BitOperations.RotateLeft(acc, 31);
            return unchecked(acc * p1);
        }

        static ulong XxhMergeRound(ulong acc, ulong val)
        {
            val = XxhRound(0, val);
            acc ^= val;
            return unchecked(acc * p1 + p4);
        }
    }

    private static readonly ulong[] Blake2bIV =
    [
        0x6a09e667f3bcc908UL, 0xbb67ae8584caa73bUL,
        0x3c6ef372fe94f82bUL, 0xa54ff53a5f1d36f1UL,
        0x510e527fade682d1UL, 0x9b05688c2b3e6c1fUL,
        0x1f83d9abfb41bd6bUL, 0x5be0cd19137e2179UL,
    ];

    private static ReadOnlySpan<byte> Blake2bSigma =>
    [
        0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15,
        14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3,
        11,  8, 12,  0,  5,  2, 15, 13, 10, 14,  3,  6,  7,  1,  9,  4,
        7,  9,  3,  1, 13, 12, 11, 14,  2,  6,  5, 10,  4,  0, 15,  8,
        9,  0,  5,  7,  2,  4, 10, 15, 14,  1, 11, 12,  6,  8,  3, 13,
        2, 12,  6, 10,  0, 11,  8,  3,  4, 13,  7,  5, 15, 14,  1,  9,
        12,  5,  1, 15, 14, 13,  4, 10,  0,  7,  6,  3,  9,  2,  8, 11,
        13, 11,  7, 14, 12,  1,  3,  9,  5,  0, 15,  4,  8,  6,  2, 10,
        6, 15, 14,  9, 11,  3,  0,  8, 12,  2, 13,  7,  1,  4, 10,  5,
        10,  2,  8,  4,  7,  6,  1,  5, 15, 11,  9, 14,  3, 12, 13,  0,
    ];

    /// <summary>
    /// RFC 7693 BLAKE2b-256 (unkeyed, 32-byte digest).
    /// </summary>
    public static void Blake2b256(ReadOnlySpan<byte> data, Span<byte> dest32)
    {
        if (dest32.Length < 32)
            throw new ArgumentException("Destination buffer must be at least 32 bytes.", nameof(dest32));

        Span<ulong> h = stackalloc ulong[8];
        Blake2bIV.CopyTo(h);
        // Parameter block word 0: digest_length=32, key_length=0, fanout=1, depth=1
        h[0] ^= 0x01010020UL;

        Span<ulong> m = stackalloc ulong[16];
        Span<ulong> v = stackalloc ulong[16];
        Span<byte> lastBlock = stackalloc byte[128];

        ulong t0 = 0;
        ulong t1 = 0;
        int offset = 0;

        while (data.Length - offset > 128)
        {
            t0 += 128;
            if (t0 < 128) t1++;
            LoadWords(data.Slice(offset, 128), m);
            Compress(h, m, v, t0, t1, false);
            offset += 128;
        }

        int rem = data.Length - offset;
        lastBlock.Clear();
        data.Slice(offset, rem).CopyTo(lastBlock);
        t0 += (ulong)rem;
        if (t0 < (ulong)rem) t1++;
        LoadWords(lastBlock, m);
        Compress(h, m, v, t0, t1, true);

        for (int i = 0; i < 4; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(dest32.Slice(i * 8, 8), h[i]);

        static void LoadWords(ReadOnlySpan<byte> block, Span<ulong> words)
        {
            for (int i = 0; i < 16; i++)
                words[i] = BinaryPrimitives.ReadUInt64LittleEndian(block.Slice(i * 8, 8));
        }

        static void Compress(Span<ulong> state, ReadOnlySpan<ulong> msg, Span<ulong> work, ulong ctr0, ulong ctr1, bool isLast)
        {
            for (int i = 0; i < 8; i++)
            {
                work[i] = state[i];
                work[i + 8] = Blake2bIV[i];
            }
            work[12] ^= ctr0;
            work[13] ^= ctr1;
            if (isLast)
                work[14] = ~work[14];

            ReadOnlySpan<byte> sigma = Blake2bSigma;
            for (int round = 0; round < 12; round++)
            {
                int s = (round % 10) * 16;
                G(work, 0, 4, 8, 12, msg[sigma[s + 0]], msg[sigma[s + 1]]);
                G(work, 1, 5, 9, 13, msg[sigma[s + 2]], msg[sigma[s + 3]]);
                G(work, 2, 6, 10, 14, msg[sigma[s + 4]], msg[sigma[s + 5]]);
                G(work, 3, 7, 11, 15, msg[sigma[s + 6]], msg[sigma[s + 7]]);
                G(work, 0, 5, 10, 15, msg[sigma[s + 8]], msg[sigma[s + 9]]);
                G(work, 1, 6, 11, 12, msg[sigma[s + 10]], msg[sigma[s + 11]]);
                G(work, 2, 7, 8, 13, msg[sigma[s + 12]], msg[sigma[s + 13]]);
                G(work, 3, 4, 9, 14, msg[sigma[s + 14]], msg[sigma[s + 15]]);
            }

            for (int i = 0; i < 8; i++)
                state[i] ^= work[i] ^ work[i + 8];
        }

        static void G(Span<ulong> w, int a, int b, int c, int d, ulong x, ulong y)
        {
            w[a] = unchecked(w[a] + w[b] + x);
            w[d] = BitOperations.RotateRight(w[d] ^ w[a], 32);
            w[c] = unchecked(w[c] + w[d]);
            w[b] = BitOperations.RotateRight(w[b] ^ w[c], 24);
            w[a] = unchecked(w[a] + w[b] + y);
            w[d] = BitOperations.RotateRight(w[d] ^ w[a], 16);
            w[c] = unchecked(w[c] + w[d]);
            w[b] = BitOperations.RotateRight(w[b] ^ w[c], 63);
        }
    }
}
