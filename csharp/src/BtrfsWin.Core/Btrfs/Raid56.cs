using System.Buffers;
using System.Buffers.Binary;
using System.Runtime.CompilerServices;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

// ============================================================================
// Layer 1: Independent RAID5 / RAID6 Math, Erasure Coding, and Stripe Geometry
//
// Verified byte-for-byte against WSL2 Linux 6.18 (btrfs.ko + lib/raid6):
//   - Galois Field GF(2^8) primitive polynomial: x^8 + x^4 + x^3 + x^2 + 1 (0x11D), g = 0x02.
//   - Full-stripe rotation: rot = stripe_nr % N
//       Data slot j (0..nrData-1) -> chunk.Stripes[(rot + j) % N]
//       P slot                    -> chunk.Stripes[(rot + nrData) % N]
//       Q slot (RAID6)            -> chunk.Stripes[(rot + nrData + 1) % N]
//       Physical offset           -> stripe.Offset + stripe_nr * stripe_len
//   - Parity equations (ordered by logical data slot j = 0..nrData-1):
//       P = D_0 ^ D_1 ^ ... ^ D_{nrData-1}
//       Q = D_0*g^0 ^ D_1*g^1 ^ ... ^ D_{nrData-1}*g^{nrData-1}
// ============================================================================

public readonly record struct Raid56StripeLoc(int Slot, int StripeIdx, ulong DevId, long PhysOff);

public sealed class Raid56FullStripe
{
    public required ChunkItem Chunk { get; init; }
    public required ulong StripeNr { get; init; }
    public required ulong LogicalBase { get; init; }
    public required ulong StripeLen { get; init; }
    public required int NrData { get; init; }
    public required int NrParity { get; init; }
    public required ulong FullLen { get; init; }
    public required Raid56StripeLoc[] Data { get; init; }
    public required Raid56StripeLoc P { get; init; }
    public Raid56StripeLoc Q { get; init; }

    public Raid56StripeLoc[] AllSlots()
    {
        var arr = new Raid56StripeLoc[NrData + NrParity];
        Array.Copy(Data, arr, NrData);
        arr[NrData] = P;
        if (NrParity == 2)
            arr[NrData + 1] = Q;
        return arr;
    }
}

public readonly record struct Raid56Slice(
    ulong StripeNr,
    int DataSlot,
    ulong InStripeOff,
    ulong Logical,
    ulong BufOff,
    ulong Length,
    PhysicalLocation Target);

public readonly record struct Raid56WriteItem(ulong Logical, byte[] Buffer, int Offset, int Length);

public readonly record struct Raid56WriteOptions(bool FullZeroInit = false, BtrfsMetrics? Metrics = null);

[SkipLocalsInit]
public static class Raid56
{
    private const int GfPoly = 0x11d;
    private const ulong GfReduceByte = 0x1dUL;
    public const int Raid6MaxData = 255;
    public const ulong DefaultStripeLen = 65536UL;

    private static readonly byte[] GfExpTable = new byte[512];
    private static readonly byte[] GfLogTable = new byte[256];
    private static readonly byte[] GfInvTable = new byte[256];
    private static readonly byte[][] GfMulTable = new byte[256][];

    static Raid56()
    {
        int x = 1;
        for (int i = 0; i < 255; i++)
        {
            GfExpTable[i] = (byte)x;
            GfExpTable[i + 255] = (byte)x;
            GfLogTable[x] = (byte)i;
            x <<= 1;
            if ((x & 0x100) != 0)
                x ^= GfPoly;
        }
        GfExpTable[510] = GfExpTable[0];
        GfExpTable[511] = GfExpTable[1];
        GfInvTable[0] = 0;
        for (int a = 1; a < 256; a++)
            GfInvTable[a] = GfExpTable[255 - GfLogTable[a]];

        for (int a = 0; a < 256; a++)
        {
            var row = new byte[256];
            for (int b = 0; b < 256; b++)
                row[b] = (a == 0 || b == 0) ? (byte)0 : GfExpTable[GfLogTable[a] + GfLogTable[b]];
            GfMulTable[a] = row;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static byte GfMul(byte a, byte b) => GfMulTable[a][b];

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static byte GfInv(byte a) => GfInvTable[a];

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static byte GfExp(int p)
    {
        int m = p % 255;
        if (m < 0) m += 255;
        return GfExpTable[m];
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static ulong SwarMul2(ulong w)
    {
        ulong hi = w & 0x8080808080808080UL;
        ulong lo = (w & 0x7f7f7f7f7f7f7f7fUL) << 1;
        return lo ^ ((hi >> 7) * GfReduceByte);
    }

    public static void XorBytes(Span<byte> dst, ReadOnlySpan<byte> src)
    {
        int n = Math.Min(dst.Length, src.Length);
        int i = 0;
        for (; i + 8 <= n; i += 8)
        {
            ulong a = BinaryPrimitives.ReadUInt64LittleEndian(dst.Slice(i, 8));
            ulong b = BinaryPrimitives.ReadUInt64LittleEndian(src.Slice(i, 8));
            BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(i, 8), a ^ b);
        }
        for (; i < n; i++)
            dst[i] ^= src[i];
    }

    public static void GenRaid5Parity(byte[][] data, int length, Span<byte> p)
    {
        if (data.Length < 1)
            throw new ArgumentException("btrfs raid56: need at least 1 data stripe", nameof(data));
        if (p.Length < length)
            throw new ArgumentException("btrfs raid56: parity buffer too small", nameof(p));
        data[0].AsSpan(0, length).CopyTo(p);
        for (int j = 1; j < data.Length; j++)
            XorBytes(p[..length], data[j].AsSpan(0, length));
    }

    public static void GenRaid6Parity(byte[][] data, int length, Span<byte> p, Span<byte> q)
    {
        int nrData = data.Length;
        if (nrData < 1 || nrData > Raid6MaxData)
            throw new ArgumentException($"btrfs raid56: invalid RAID6 data stripe count {nrData}", nameof(data));
        if (p.Length < length || q.Length < length)
            throw new ArgumentException("btrfs raid56: parity buffer too small");
        if (length == 0)
            return;
        if (nrData == 1)
        {
            data[0].AsSpan(0, length).CopyTo(p);
            data[0].AsSpan(0, length).CopyTo(q);
            return;
        }

        byte[] mul2 = GfMulTable[2];
        byte[] last = data[nrData - 1];
        int i = 0;
        for (; i + 8 <= length; i += 8)
        {
            ulong wp = BinaryPrimitives.ReadUInt64LittleEndian(last.AsSpan(i, 8));
            ulong wq = wp;
            for (int j = nrData - 2; j >= 0; j--)
            {
                ulong d = BinaryPrimitives.ReadUInt64LittleEndian(data[j].AsSpan(i, 8));
                wp ^= d;
                wq = SwarMul2(wq) ^ d;
            }
            BinaryPrimitives.WriteUInt64LittleEndian(p.Slice(i, 8), wp);
            BinaryPrimitives.WriteUInt64LittleEndian(q.Slice(i, 8), wq);
        }
        for (; i < length; i++)
        {
            byte bp = last[i];
            byte bq = bp;
            for (int j = nrData - 2; j >= 0; j--)
            {
                byte d = data[j][i];
                bp ^= d;
                bq = (byte)(mul2[bq] ^ d);
            }
            p[i] = bp;
            q[i] = bq;
        }
    }

    private static void GenRaid6PartialSyndrome(byte[]?[] data, int length, int skipA, int skipB, Span<byte> pxy, Span<byte> qxy)
    {
        int nrData = data.Length;
        byte[] mul2 = GfMulTable[2];
        int i = 0;
        for (; i + 8 <= length; i += 8)
        {
            ulong wp = 0, wq = 0;
            for (int j = nrData - 1; j >= 0; j--)
            {
                wq = SwarMul2(wq);
                if (j == skipA || j == skipB)
                    continue;
                ulong d = BinaryPrimitives.ReadUInt64LittleEndian(data[j]!.AsSpan(i, 8));
                wp ^= d;
                wq ^= d;
            }
            BinaryPrimitives.WriteUInt64LittleEndian(pxy.Slice(i, 8), wp);
            BinaryPrimitives.WriteUInt64LittleEndian(qxy.Slice(i, 8), wq);
        }
        for (; i < length; i++)
        {
            byte bp = 0, bq = 0;
            for (int j = nrData - 1; j >= 0; j--)
            {
                bq = mul2[bq];
                if (j == skipA || j == skipB)
                    continue;
                byte d = data[j]![i];
                bp ^= d;
                bq ^= d;
            }
            pxy[i] = bp;
            qxy[i] = bq;
        }
    }

    public static void RecoverRaid5Single(byte[]?[] data, ReadOnlySpan<byte> p, int length, int failSlot, Span<byte> output)
    {
        int nrData = data.Length;
        if (nrData < 1 || failSlot < 0 || failSlot > nrData)
            throw new ArgumentException($"btrfs raid56: invalid RAID5 failSlot {failSlot} (nrData={nrData})");
        if (failSlot == nrData)
        {
            var nonNull = new byte[nrData][];
            for (int j = 0; j < nrData; j++) nonNull[j] = data[j]!;
            GenRaid5Parity(nonNull, length, output);
            return;
        }
        p[..length].CopyTo(output);
        for (int j = 0; j < nrData; j++)
        {
            if (j == failSlot) continue;
            XorBytes(output[..length], data[j]!.AsSpan(0, length));
        }
    }

    public static void RecoverRaid6DataFromQ(byte[]?[] data, ReadOnlySpan<byte> q, int length, int failSlot, Span<byte> output)
    {
        int nrData = data.Length;
        if (nrData < 1 || nrData > Raid6MaxData || failSlot < 0 || failSlot >= nrData)
            throw new ArgumentException($"btrfs raid56: invalid RAID6 failSlot {failSlot} (nrData={nrData})");

        byte[] tbl = GfMulTable[GfExp(-failSlot)];
        byte[] mul2 = GfMulTable[2];
        int i = 0;
        for (; i + 8 <= length; i += 8)
        {
            ulong wq = 0;
            for (int j = nrData - 1; j >= 0; j--)
            {
                wq = SwarMul2(wq);
                if (j == failSlot) continue;
                wq ^= BinaryPrimitives.ReadUInt64LittleEndian(data[j]!.AsSpan(i, 8));
            }
            ulong diff = wq ^ BinaryPrimitives.ReadUInt64LittleEndian(q.Slice(i, 8));
            output[i + 0] = tbl[(byte)(diff >> 0)];
            output[i + 1] = tbl[(byte)(diff >> 8)];
            output[i + 2] = tbl[(byte)(diff >> 16)];
            output[i + 3] = tbl[(byte)(diff >> 24)];
            output[i + 4] = tbl[(byte)(diff >> 32)];
            output[i + 5] = tbl[(byte)(diff >> 40)];
            output[i + 6] = tbl[(byte)(diff >> 48)];
            output[i + 7] = tbl[(byte)(diff >> 56)];
        }
        for (; i < length; i++)
        {
            byte bq = 0;
            for (int j = nrData - 1; j >= 0; j--)
            {
                bq = mul2[bq];
                if (j == failSlot) continue;
                bq ^= data[j]![i];
            }
            output[i] = tbl[bq ^ q[i]];
        }
    }

    public static void RecoverRaid6Single(byte[]?[] data, ReadOnlySpan<byte> p, bool hasP, ReadOnlySpan<byte> q, int length, int failSlot, Span<byte> output)
    {
        int nrData = data.Length;
        if (nrData < 1 || nrData > Raid6MaxData || failSlot < 0 || failSlot > nrData + 1)
            throw new ArgumentException($"btrfs raid56: invalid RAID6 failSlot {failSlot} (nrData={nrData})");
        if (failSlot == nrData)
        {
            var nonNull = new byte[nrData][];
            for (int j = 0; j < nrData; j++) nonNull[j] = data[j]!;
            GenRaid5Parity(nonNull, length, output);
            return;
        }
        if (failSlot == nrData + 1)
        {
            var nonNull = new byte[nrData][];
            for (int j = 0; j < nrData; j++) nonNull[j] = data[j]!;
            byte[] tmpP = ArrayPool<byte>.Shared.Rent(length);
            try { GenRaid6Parity(nonNull, length, tmpP.AsSpan(0, length), output); }
            finally { ArrayPool<byte>.Shared.Return(tmpP); }
            return;
        }
        if (hasP)
            RecoverRaid5Single(data, p, length, failSlot, output);
        else
            RecoverRaid6DataFromQ(data, q, length, failSlot, output);
    }

    public static void RecoverRaid6Dual(
        byte[]?[] data,
        ReadOnlySpan<byte> p,
        ReadOnlySpan<byte> q,
        int length,
        int failA,
        int failB,
        Span<byte> outA,
        Span<byte> outB)
    {
        int nrData = data.Length;
        int slotP = nrData;
        int slotQ = nrData + 1;
        if (nrData < 1 || nrData > Raid6MaxData ||
            failA < 0 || failA > slotQ || failB < 0 || failB > slotQ || failA == failB)
            throw new ArgumentException($"btrfs raid56: invalid RAID6 dual fail slots ({failA},{failB}) for nrData={nrData}");

        if (failA > failB)
        {
            RecoverRaid6Dual(data, p, q, length, failB, failA, outB, outA);
            return;
        }

        // Case 1: P + Q failed.
        if (failA == slotP && failB == slotQ)
        {
            var nonNull = new byte[nrData][];
            for (int j = 0; j < nrData; j++) nonNull[j] = data[j]!;
            GenRaid6Parity(nonNull, length, outA, outB);
            return;
        }

        // Case 2: Data(x) + Q failed.
        if (failA < nrData && failB == slotQ)
        {
            RecoverRaid5Single(data, p, length, failA, outA);
            byte[] recA = ArrayPool<byte>.Shared.Rent(length);
            byte[] tmpP = ArrayPool<byte>.Shared.Rent(length);
            try
            {
                outA[..length].CopyTo(recA);
                var merged = new byte[nrData][];
                for (int j = 0; j < nrData; j++) merged[j] = j == failA ? recA : data[j]!;
                GenRaid6Parity(merged, length, tmpP.AsSpan(0, length), outB);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(recA);
                ArrayPool<byte>.Shared.Return(tmpP);
            }
            return;
        }

        // Case 3: Data(x) + P failed.
        if (failA < nrData && failB == slotP)
        {
            RecoverRaid6DataFromQ(data, q, length, failA, outA);
            byte[] recA = ArrayPool<byte>.Shared.Rent(length);
            try
            {
                outA[..length].CopyTo(recA);
                var merged = new byte[nrData][];
                for (int j = 0; j < nrData; j++) merged[j] = j == failA ? recA : data[j]!;
                GenRaid5Parity(merged, length, outB);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(recA);
            }
            return;
        }

        // Case 4: Data(x) + Data(y) failed (0 <= x < y < nrData).
        byte[] pxy = ArrayPool<byte>.Shared.Rent(length);
        byte[] qxy = ArrayPool<byte>.Shared.Rent(length);
        try
        {
            GenRaid6PartialSyndrome(data, length, failA, failB, pxy.AsSpan(0, length), qxy.AsSpan(0, length));
            byte gx = GfExpTable[failA];
            byte gy = GfExpTable[failB];
            byte inv = GfInvTable[gx ^ gy];
            byte[] tblA = GfMulTable[GfMulTable[inv][gx]];
            byte[] tblB = GfMulTable[inv];

            for (int i = 0; i < length; i++)
            {
                byte dp = (byte)(p[i] ^ pxy[i]);
                byte dq = (byte)(q[i] ^ qxy[i]);
                byte dy = (byte)(tblA[dp] ^ tblB[dq]);
                outB[i] = dy;
                outA[i] = (byte)(dp ^ dy);
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(pxy);
            ArrayPool<byte>.Shared.Return(qxy);
        }
    }

    // ========================================================================
    // Full-Stripe Geometry & Rotation Mapping
    // ========================================================================

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static bool IsRaid56Profile(ulong chunkType)
    {
        ulong p = chunkType & BtrfsConstants.BlockGroupProfileMask;
        return p is BtrfsConstants.BlockGroupRaid5 or BtrfsConstants.BlockGroupRaid6;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static int ParityCount(ulong chunkType) => (chunkType & BtrfsConstants.BlockGroupProfileMask) switch
    {
        BtrfsConstants.BlockGroupRaid5 => 1,
        BtrfsConstants.BlockGroupRaid6 => 2,
        _ => 0,
    };

    public static int DataStripes(ChunkItem c)
    {
        int nrParity = ParityCount(c.Type);
        if (nrParity == 0)
            throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs raid56: chunk 0x{c.Logical:x} is not RAID5/6");
        int n = c.Stripes.Length;
        if (n < nrParity + 1)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs raid56: invalid chunk 0x{c.Logical:x} stripes={n} < min {nrParity + 1}");
        int nrData = n - nrParity;
        if (nrParity == 2 && nrData > Raid6MaxData)
            throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs raid56: RAID6 chunk 0x{c.Logical:x} exceeds {Raid6MaxData} data stripes");
        return nrData;
    }

    public static Raid56FullStripe MapFullStripe(ChunkItem c, ulong stripeNr)
    {
        int nrData = DataStripes(c);
        int nrParity = ParityCount(c.Type);
        ulong n = (ulong)c.Stripes.Length;
        ulong sl = c.StripeLen > 0 ? c.StripeLen : DefaultStripeLen;
        ulong fullLen = (ulong)nrData * sl;
        ulong rot = stripeNr % n;

        var dataLocs = new Raid56StripeLoc[nrData];
        for (int j = 0; j < nrData; j++)
        {
            int sIdx = (int)((rot + (ulong)j) % n);
            var st = c.Stripes[sIdx];
            dataLocs[j] = new Raid56StripeLoc(j, sIdx, st.DevId, checked((long)(st.Offset + stripeNr * sl)));
        }
        int pIdx = (int)((rot + (ulong)nrData) % n);
        var pSt = c.Stripes[pIdx];
        var pLoc = new Raid56StripeLoc(nrData, pIdx, pSt.DevId, checked((long)(pSt.Offset + stripeNr * sl)));

        Raid56StripeLoc qLoc = default;
        if (nrParity == 2)
        {
            int qIdx = (int)((rot + (ulong)nrData + 1UL) % n);
            var qSt = c.Stripes[qIdx];
            qLoc = new Raid56StripeLoc(nrData + 1, qIdx, qSt.DevId, checked((long)(qSt.Offset + stripeNr * sl)));
        }

        return new Raid56FullStripe
        {
            Chunk = c,
            StripeNr = stripeNr,
            LogicalBase = c.Logical + stripeNr * fullLen,
            StripeLen = sl,
            NrData = nrData,
            NrParity = nrParity,
            FullLen = fullLen,
            Data = dataLocs,
            P = pLoc,
            Q = qLoc,
        };
    }

    public static List<Raid56Slice> SplitSlices(ChunkItem c, ulong logical, ulong length)
    {
        var result = new List<Raid56Slice>();
        if (length == 0)
            return result;
        if (logical < c.Logical || logical + length > c.Logical + c.Length)
            throw new BtrfsException(BtrfsErrorKind.UnmappedLogical, $"btrfs raid56: [0x{logical:x}, +0x{length:x}) outside chunk 0x{c.Logical:x}");

        int nrData = DataStripes(c);
        ulong n = (ulong)c.Stripes.Length;
        ulong sl = c.StripeLen > 0 ? c.StripeLen : DefaultStripeLen;
        ulong fullLen = (ulong)nrData * sl;

        ulong rel = logical - c.Logical;
        ulong bufOff = 0;
        ulong rem = length;
        while (rem > 0)
        {
            ulong stripeNr = rel / fullLen;
            ulong inFull = rel % fullLen;
            int dataSlot = (int)(inFull / sl);
            ulong inStripeOff = inFull % sl;
            ulong segLen = Math.Min(rem, sl - inStripeOff);
            ulong rot = stripeNr % n;
            int sIdx = (int)((rot + (ulong)dataSlot) % n);
            var st = c.Stripes[sIdx];
            result.Add(new Raid56Slice(
                stripeNr,
                dataSlot,
                inStripeOff,
                c.Logical + rel,
                bufOff,
                segLen,
                new PhysicalLocation(st.DevId, checked((long)(st.Offset + stripeNr * sl + inStripeOff)))));
            rel += segLen;
            bufOff += segLen;
            rem -= segLen;
        }
        return result;
    }

    public static bool FullStripeOverlapsSuperblock(ChunkItem c, ulong logical, ulong length)
    {
        if (length == 0) return false;
        if (logical < c.Logical || logical + length > c.Logical + c.Length) return true;
        int nrData;
        try { nrData = DataStripes(c); }
        catch { return true; }
        ulong sl = c.StripeLen > 0 ? c.StripeLen : DefaultStripeLen;
        ulong fullLen = (ulong)nrData * sl;
        ulong firstFs = (logical - c.Logical) / fullLen;
        ulong lastFs = (logical + length - 1 - c.Logical) / fullLen;
        for (ulong sn = firstFs; sn <= lastFs; sn++)
        {
            var fs = MapFullStripe(c, sn);
            foreach (var loc in fs.AllSlots())
            {
                long pStart = loc.PhysOff;
                long pEnd = pStart + (long)sl;
                foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
                {
                    if (pStart < sbOff + BtrfsConstants.SuperblockSize && pEnd > sbOff)
                        return true;
                }
            }
        }
        return false;
    }

    // ========================================================================
    // High-Level Parity Write (Full Stripe Coalescing + Controlled RMW)
    // and Parity Read Reconstruction Engine
    // ========================================================================

    private readonly record struct SlotPatch(ulong Off, byte[] Buffer, int BufOffset, int Length);

    private sealed class FullStripeGroup(ChunkItem chunk, ulong stripeNr, int nrData)
    {
        public readonly ChunkItem Chunk = chunk;
        public readonly ulong StripeNr = stripeNr;
        public readonly List<SlotPatch>[] Patches = CreatePatchLists(nrData);

        private static List<SlotPatch>[] CreatePatchLists(int n)
        {
            var arr = new List<SlotPatch>[n];
            for (int i = 0; i < n; i++) arr[i] = [];
            return arr;
        }
    }

    public static void WriteBatch(DeviceSet ds, ChunkMap chunks, IReadOnlyList<Raid56WriteItem> items, Raid56WriteOptions opts = default)
    {
        if (items.Count == 0)
            return;

        var groups = new Dictionary<(ulong ChunkLogical, ulong StripeNr), FullStripeGroup>();
        var keys = new List<(ulong ChunkLogical, ulong StripeNr)>();

        for (int idx = 0; idx < items.Count; idx++)
        {
            var it = items[idx];
            if (it.Length == 0) continue;
            var c = chunks.FindChunk(it.Logical, (ulong)it.Length);
            int nrData = DataStripes(c);
            var slices = SplitSlices(c, it.Logical, (ulong)it.Length);
            foreach (var sl in slices)
            {
                var k = (c.Logical, sl.StripeNr);
                if (!groups.TryGetValue(k, out var g))
                {
                    g = new FullStripeGroup(c, sl.StripeNr, nrData);
                    groups[k] = g;
                    keys.Add(k);
                }
                g.Patches[sl.DataSlot].Add(new SlotPatch(
                    sl.InStripeOff,
                    it.Buffer,
                    it.Offset + checked((int)sl.BufOff),
                    checked((int)sl.Length)));
            }
        }

        keys.Sort((a, b) =>
        {
            int c = a.ChunkLogical.CompareTo(b.ChunkLogical);
            return c != 0 ? c : a.StripeNr.CompareTo(b.StripeNr);
        });

        foreach (var k in keys)
            WriteOneFullStripe(ds, groups[k], opts);
    }

    private static bool IsRangeCovered(List<SlotPatch> patches, ulong lo, ulong hi)
    {
        if (patches.Count == 0 || hi <= lo) return false;
        if (patches.Count == 1)
            return patches[0].Off <= lo && patches[0].Off + (ulong)patches[0].Length >= hi;

        var ivs = new List<(ulong Start, ulong End)>(patches.Count);
        foreach (var p in patches)
            ivs.Add((p.Off, p.Off + (ulong)p.Length));
        ivs.Sort((a, b) => a.Start.CompareTo(b.Start));
        ulong cur = lo;
        foreach (var (s, e) in ivs)
        {
            if (e <= cur) continue;
            if (s > cur) return false;
            cur = e;
            if (cur >= hi) return true;
        }
        return cur >= hi;
    }

    private static void WriteOneFullStripe(DeviceSet ds, FullStripeGroup g, Raid56WriteOptions opts)
    {
        var fs = MapFullStripe(g.Chunk, g.StripeNr);
        int nrData = fs.NrData;
        int nrParity = fs.NrParity;
        int totalSlots = nrData + nrParity;

        ulong lo = fs.StripeLen;
        ulong hi = 0;
        if (opts.FullZeroInit)
        {
            lo = 0;
            hi = fs.StripeLen;
        }
        else
        {
            for (int j = 0; j < nrData; j++)
            {
                foreach (var p in g.Patches[j])
                {
                    if (p.Off < lo) lo = p.Off;
                    ulong end = p.Off + (ulong)p.Length;
                    if (end > hi) hi = end;
                }
            }
        }
        if (hi <= lo) return;
        int span = checked((int)(hi - lo));

        var slotCovered = new bool[nrData];
        bool allCovered = true;
        for (int j = 0; j < nrData; j++)
        {
            if (IsRangeCovered(g.Patches[j], lo, hi))
                slotCovered[j] = true;
            else
                allCovered = false;
        }

        var allLocs = fs.AllSlots();
        var slotMissing = new bool[totalSlots];
        var missingSlots = new List<int>();
        for (int s = 0; s < totalSlots; s++)
        {
            if (!ds.HasDevice(allLocs[s].DevId))
            {
                slotMissing[s] = true;
                missingSlots.Add(s);
            }
        }
        if (missingSlots.Count > 0)
        {
            if (!ds.AllowDegradedWrite)
                throw new BtrfsException(BtrfsErrorKind.CorruptData,
                    $"btrfs raid56: missing device devid={allLocs[missingSlots[0]].DevId} for chunk 0x{fs.Chunk.Logical:x} stripe {fs.StripeNr}");
            if (missingSlots.Count > nrParity)
                throw new BtrfsException(BtrfsErrorKind.CorruptData,
                    $"btrfs raid56: chunk 0x{fs.Chunk.Logical:x} stripe {fs.StripeNr} has {missingSlots.Count} missing slots (max={nrParity})");
        }

        var dataBufs = new byte[nrData][];
        byte[] pBuf = ArrayPool<byte>.Shared.Rent(span);
        byte[]? qBuf = nrParity == 2 ? ArrayPool<byte>.Shared.Rent(span) : null;
        for (int j = 0; j < nrData; j++)
            dataBufs[j] = ArrayPool<byte>.Shared.Rent(span);

        try
        {
            if (allCovered)
            {
                if (opts.Metrics is not null)
                    Interlocked.Increment(ref opts.Metrics.Raid56FullStripeWrites);
                for (int j = 0; j < nrData; j++)
                {
                    foreach (var patch in g.Patches[j])
                        Buffer.BlockCopy(patch.Buffer, patch.BufOffset, dataBufs[j], (int)(patch.Off - lo), patch.Length);
                }
            }
            else if (opts.FullZeroInit)
            {
                if (opts.Metrics is not null)
                    Interlocked.Increment(ref opts.Metrics.Raid56FullStripeWrites);
                for (int j = 0; j < nrData; j++)
                {
                    dataBufs[j].AsSpan(0, span).Clear();
                    foreach (var patch in g.Patches[j])
                        Buffer.BlockCopy(patch.Buffer, patch.BufOffset, dataBufs[j], (int)(patch.Off - lo), patch.Length);
                }
            }
            else
            {
                if (opts.Metrics is not null)
                    Interlocked.Increment(ref opts.Metrics.Raid56RmwWrites);

                var missingUncovered = new List<int>();
                for (int j = 0; j < nrData; j++)
                    if (slotMissing[j] && !slotCovered[j]) missingUncovered.Add(j);

                if (missingUncovered.Count > 0)
                {
                    for (int j = 0; j < nrData; j++)
                    {
                        if (slotMissing[j]) continue;
                        ds.GetDevice(fs.Data[j].DevId).ReadAt(dataBufs[j].AsSpan(0, span), fs.Data[j].PhysOff + (long)lo);
                    }
                    if (!slotMissing[nrData])
                        ds.GetDevice(fs.P.DevId).ReadAt(pBuf.AsSpan(0, span), fs.P.PhysOff + (long)lo);
                    if (nrParity == 2 && !slotMissing[nrData + 1])
                        ds.GetDevice(fs.Q.DevId).ReadAt(qBuf!.AsSpan(0, span), fs.Q.PhysOff + (long)lo);

                    var optData = new byte[]?[nrData];
                    for (int j = 0; j < nrData; j++) optData[j] = slotMissing[j] ? null : dataBufs[j];

                    if (nrParity == 1)
                    {
                        int m = missingUncovered[0];
                        RecoverRaid5Single(optData, pBuf.AsSpan(0, span), span, m, dataBufs[m].AsSpan(0, span));
                    }
                    else if (missingSlots.Count == 1)
                    {
                        int m = missingSlots[0];
                        RecoverRaid6Single(optData, pBuf.AsSpan(0, span), !slotMissing[nrData], qBuf.AsSpan(0, span), span, m, dataBufs[m].AsSpan(0, span));
                    }
                    else
                    {
                        int fa = missingSlots[0], fb = missingSlots[1];
                        byte[]? tmpA = fa >= nrData ? ArrayPool<byte>.Shared.Rent(span) : null;
                        byte[]? tmpB = fb >= nrData ? ArrayPool<byte>.Shared.Rent(span) : null;
                        try
                        {
                            Span<byte> outA = fa < nrData ? dataBufs[fa].AsSpan(0, span) : tmpA.AsSpan(0, span);
                            Span<byte> outB = fb < nrData ? dataBufs[fb].AsSpan(0, span) : tmpB.AsSpan(0, span);
                            RecoverRaid6Dual(optData, pBuf.AsSpan(0, span), qBuf.AsSpan(0, span), span, fa, fb, outA, outB);
                        }
                        finally
                        {
                            if (tmpA is not null) ArrayPool<byte>.Shared.Return(tmpA);
                            if (tmpB is not null) ArrayPool<byte>.Shared.Return(tmpB);
                        }
                    }
                }
                else
                {
                    for (int j = 0; j < nrData; j++)
                    {
                        if (slotCovered[j]) continue;
                        ds.GetDevice(fs.Data[j].DevId).ReadAt(dataBufs[j].AsSpan(0, span), fs.Data[j].PhysOff + (long)lo);
                    }
                }

                for (int j = 0; j < nrData; j++)
                {
                    foreach (var patch in g.Patches[j])
                        Buffer.BlockCopy(patch.Buffer, patch.BufOffset, dataBufs[j], (int)(patch.Off - lo), patch.Length);
                }
            }

            if (nrParity == 1)
                GenRaid5Parity(dataBufs, span, pBuf.AsSpan(0, span));
            else
                GenRaid6Parity(dataBufs, span, pBuf.AsSpan(0, span), qBuf!.AsSpan(0, span));

            for (int j = 0; j < nrData; j++)
            {
                if (slotMissing[j]) continue;
                if (opts.FullZeroInit)
                {
                    ds.GetDevice(fs.Data[j].DevId).WriteAt(dataBufs[j].AsSpan(0, span), fs.Data[j].PhysOff + (long)lo);
                    continue;
                }
                if (g.Patches[j].Count == 0) continue;
                var dev = ds.GetDevice(fs.Data[j].DevId);
                if (slotCovered[j])
                {
                    dev.WriteAt(dataBufs[j].AsSpan(0, span), fs.Data[j].PhysOff + (long)lo);
                }
                else
                {
                    foreach (var patch in g.Patches[j])
                        dev.WriteAt(patch.Buffer.AsSpan(patch.BufOffset, patch.Length), fs.Data[j].PhysOff + (long)patch.Off);
                }
            }
            if (!slotMissing[nrData])
                ds.GetDevice(fs.P.DevId).WriteAt(pBuf.AsSpan(0, span), fs.P.PhysOff + (long)lo);
            if (nrParity == 2 && !slotMissing[nrData + 1])
                ds.GetDevice(fs.Q.DevId).WriteAt(qBuf!.AsSpan(0, span), fs.Q.PhysOff + (long)lo);
        }
        finally
        {
            for (int j = 0; j < nrData; j++)
                ArrayPool<byte>.Shared.Return(dataBufs[j]);
            ArrayPool<byte>.Shared.Return(pBuf);
            if (qBuf is not null)
                ArrayPool<byte>.Shared.Return(qBuf);
        }
    }

    public delegate bool ValidateBytesDelegate(ReadOnlySpan<byte> cand);
    public delegate bool ExtraOtherSlotVerifier(int otherSlot, ReadOnlySpan<byte> cand, out bool checkedSlot);

    public static bool TryRecoverUnit(
        DeviceSet ds,
        Raid56FullStripe fs,
        int targetSlot,
        ulong inStripeOff,
        int unitLen,
        ValidateBytesDelegate? validate,
        ExtraOtherSlotVerifier? extraOtherVerify,
        Span<byte> output)
    {
        int nrData = fs.NrData;
        int nrParity = fs.NrParity;
        int slotP = nrData;
        int slotQ = nrData + 1;
        int totalSlots = nrData + nrParity;

        var dataBufs = new byte[]?[nrData];
        byte[]? pBuf = null;
        byte[]? qBuf = null;
        var ioFailed = new bool[totalSlots];
        ioFailed[targetSlot] = true;

        try
        {
            for (int j = 0; j < nrData; j++)
            {
                if (j == targetSlot) continue;
                if (!ds.TryGetDevice(fs.Data[j].DevId, out var dev) || dev is null)
                {
                    ioFailed[j] = true;
                    continue;
                }
                byte[] b = ArrayPool<byte>.Shared.Rent(unitLen);
                try
                {
                    dev.ReadAt(b.AsSpan(0, unitLen), fs.Data[j].PhysOff + (long)inStripeOff);
                    dataBufs[j] = b;
                }
                catch
                {
                    ArrayPool<byte>.Shared.Return(b);
                    ioFailed[j] = true;
                }
            }
            if (ds.TryGetDevice(fs.P.DevId, out var pDev) && pDev is not null)
            {
                byte[] b = ArrayPool<byte>.Shared.Rent(unitLen);
                try
                {
                    pDev.ReadAt(b.AsSpan(0, unitLen), fs.P.PhysOff + (long)inStripeOff);
                    pBuf = b;
                }
                catch
                {
                    ArrayPool<byte>.Shared.Return(b);
                    ioFailed[slotP] = true;
                }
            }
            else
            {
                ioFailed[slotP] = true;
            }
            if (nrParity == 2)
            {
                if (ds.TryGetDevice(fs.Q.DevId, out var qDev) && qDev is not null)
                {
                    byte[] b = ArrayPool<byte>.Shared.Rent(unitLen);
                    try
                    {
                        qDev.ReadAt(b.AsSpan(0, unitLen), fs.Q.PhysOff + (long)inStripeOff);
                        qBuf = b;
                    }
                    catch
                    {
                        ArrayPool<byte>.Shared.Return(b);
                        ioFailed[slotQ] = true;
                    }
                }
                else
                {
                    ioFailed[slotQ] = true;
                }
            }

            var failedSlots = new List<int>(totalSlots);
            for (int s = 0; s < totalSlots; s++)
                if (ioFailed[s]) failedSlots.Add(s);

            if (failedSlots.Count > nrParity)
                return false;

            byte[] cand = ArrayPool<byte>.Shared.Rent(unitLen);
            try
            {
                Span<byte> candSpan = cand.AsSpan(0, unitLen);
                if (nrParity == 1)
                {
                    if (pBuf is null) return false;
                    RecoverRaid5Single(dataBufs, pBuf.AsSpan(0, unitLen), unitLen, targetSlot, candSpan);
                    if (validate is not null && !validate(candSpan))
                        return false;
                    candSpan.CopyTo(output);
                    return true;
                }

                // RAID6: 2 known failed slots.
                if (failedSlots.Count == 2)
                {
                    int fa = failedSlots[0], fb = failedSlots[1];
                    byte[] outA = ArrayPool<byte>.Shared.Rent(unitLen);
                    byte[] outB = ArrayPool<byte>.Shared.Rent(unitLen);
                    try
                    {
                        RecoverRaid6Dual(
                            dataBufs,
                            pBuf is not null ? pBuf.AsSpan(0, unitLen) : ReadOnlySpan<byte>.Empty,
                            qBuf is not null ? qBuf.AsSpan(0, unitLen) : ReadOnlySpan<byte>.Empty,
                            unitLen, fa, fb, outA.AsSpan(0, unitLen), outB.AsSpan(0, unitLen));
                        Span<byte> targetCand = fb == targetSlot ? outB.AsSpan(0, unitLen) : outA.AsSpan(0, unitLen);
                        if (validate is not null && !validate(targetCand))
                            return false;
                        targetCand.CopyTo(output);
                        return true;
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(outA);
                        ArrayPool<byte>.Shared.Return(outB);
                    }
                }

                // RAID6: 1 known failed slot (targetSlot). Step 1: fast P recovery.
                if (pBuf is not null)
                {
                    RecoverRaid5Single(dataBufs, pBuf.AsSpan(0, unitLen), unitLen, targetSlot, candSpan);
                    if (validate is null || validate(candSpan))
                    {
                        candSpan.CopyTo(output);
                        return true;
                    }
                }
                if (validate is null)
                    return false;

                // Step 2: Q-only recovery (handles silent Data + silent P corruption).
                if (qBuf is not null)
                {
                    RecoverRaid6DataFromQ(dataBufs, qBuf.AsSpan(0, unitLen), unitLen, targetSlot, candSpan);
                    if (validate(candSpan))
                    {
                        candSpan.CopyTo(output);
                        return true;
                    }
                }

                // Step 3: Dual erasure trial (targetSlot + other data slot) for silent Data+Data corruption.
                if (pBuf is not null && qBuf is not null)
                {
                    byte[] outA = ArrayPool<byte>.Shared.Rent(unitLen);
                    byte[] outB = ArrayPool<byte>.Shared.Rent(unitLen);
                    byte[]? fallback = null;
                    try
                    {
                        for (int other = 0; other < nrData; other++)
                        {
                            if (other == targetSlot) continue;
                            int fa = Math.Min(targetSlot, other);
                            int fb = Math.Max(targetSlot, other);
                            RecoverRaid6Dual(dataBufs, pBuf.AsSpan(0, unitLen), qBuf.AsSpan(0, unitLen),
                                unitLen, fa, fb, outA.AsSpan(0, unitLen), outB.AsSpan(0, unitLen));
                            Span<byte> targetCand = fb == targetSlot ? outB.AsSpan(0, unitLen) : outA.AsSpan(0, unitLen);
                            Span<byte> otherCand = fb == targetSlot ? outA.AsSpan(0, unitLen) : outB.AsSpan(0, unitLen);
                            if (validate(targetCand))
                            {
                                if (extraOtherVerify is null)
                                {
                                    targetCand.CopyTo(output);
                                    return true;
                                }
                                bool ok = extraOtherVerify(other, otherCand, out bool checkedSlot);
                                if (checkedSlot)
                                {
                                    if (ok)
                                    {
                                        targetCand.CopyTo(output);
                                        return true;
                                    }
                                    continue;
                                }
                                fallback ??= targetCand.ToArray();
                            }
                        }
                        if (fallback is not null)
                        {
                            fallback.AsSpan().CopyTo(output);
                            return true;
                        }
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(outA);
                        ArrayPool<byte>.Shared.Return(outB);
                    }
                }

                return false;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(cand);
            }
        }
        finally
        {
            for (int j = 0; j < nrData; j++)
                if (dataBufs[j] is not null) ArrayPool<byte>.Shared.Return(dataBufs[j]!);
            if (pBuf is not null) ArrayPool<byte>.Shared.Return(pBuf);
            if (qBuf is not null) ArrayPool<byte>.Shared.Return(qBuf);
        }
    }

    public static void ReadBlock(
        DeviceSet ds,
        ChunkItem c,
        ulong logical,
        Span<byte> buf,
        ValidateBytesDelegate? validate = null,
        bool heal = false,
        BtrfsMetrics? metrics = null)
    {
        if (buf.Length == 0) return;
        var slices = SplitSlices(c, logical, (ulong)buf.Length);

        if (slices.Count == 1)
        {
            var sl = slices[0];
            bool directOk = false;
            if (ds.TryGetDevice(sl.Target.DevId, out var dev) && dev is not null)
            {
                try
                {
                    dev.ReadAt(buf, sl.Target.PhysOffset);
                    if (validate is null || validate(buf))
                        directOk = true;
                }
                catch { }
            }
            if (directOk)
                return;

            var fs = MapFullStripe(c, sl.StripeNr);
            if (!TryRecoverUnit(ds, fs, sl.DataSlot, sl.InStripeOff, buf.Length, validate, null, buf))
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs raid56: failed to recover block at logical 0x{logical:x}");

            if (metrics is not null)
                Interlocked.Increment(ref metrics.Raid56ReadRebuilds);

            if (heal && ds.TryGetDevice(sl.Target.DevId, out var hDev) && hDev is not null && !hDev.ReadOnly)
            {
                try
                {
                    hDev.WriteAt(buf, sl.Target.PhysOffset);
                    hDev.Sync();
                }
                catch { }
            }
            return;
        }

        // Multi-slice read (unchecksummed NODATASUM extent across stripes/full stripes).
        foreach (var sl in slices)
        {
            Span<byte> dst = buf.Slice(checked((int)sl.BufOff), checked((int)sl.Length));
            bool ok = false;
            if (ds.TryGetDevice(sl.Target.DevId, out var dev) && dev is not null)
            {
                try { dev.ReadAt(dst, sl.Target.PhysOffset); ok = true; }
                catch { }
            }
            if (!ok)
            {
                var fs = MapFullStripe(c, sl.StripeNr);
                if (!TryRecoverUnit(ds, fs, sl.DataSlot, sl.InStripeOff, dst.Length, null, null, dst))
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs raid56: failed to recover slice at logical 0x{sl.Logical:x}");
                if (metrics is not null)
                    Interlocked.Increment(ref metrics.Raid56ReadRebuilds);
            }
        }
        if (validate is not null && !validate(buf))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs raid56: multi-slice block at logical 0x{logical:x} failed validation");
    }

    public delegate bool ExtraLogicalSectorVerifier(ulong otherLogical, ReadOnlySpan<byte> cand, out bool checkedSlot);

    public static void ReadDataVerified(
        DeviceSet ds,
        ChunkItem c,
        ulong logical,
        Span<byte> buf,
        ushort csumType,
        ReadOnlySpan<byte> expectedCsums,
        int csumSz,
        int sectorSize,
        bool heal,
        BtrfsMetrics? metrics,
        ExtraLogicalSectorVerifier? extraLogicalVerify,
        Action<ulong>? onHealedDev = null)
    {
        if (buf.Length == 0) return;
        var slices = SplitSlices(c, logical, (ulong)buf.Length);
        HashSet<ulong>? healedDevs = null;

        foreach (var sl in slices)
        {
            int slLen = checked((int)sl.Length);
            int slBufOff = checked((int)sl.BufOff);
            Span<byte> dst = buf.Slice(slBufOff, slLen);
            int startSec = slBufOff / sectorSize;
            int slSectors = (slLen + sectorSize - 1) / sectorSize;
            ReadOnlySpan<byte> slExp = expectedCsums.Slice(startSec * csumSz, slSectors * csumSz);

            bool directOk = false;
            if (ds.TryGetDevice(sl.Target.DevId, out var dev) && dev is not null)
            {
                try
                {
                    dev.ReadAt(dst, sl.Target.PhysOffset);
                    directOk = true;
                }
                catch { }
            }
            if (directOk && Checksums.VerifySectorsFirstBad(csumType, dst, slExp, sectorSize, csumSz) < 0)
                continue;

            var fs = MapFullStripe(c, sl.StripeNr);
            for (int off = 0; off < slLen; off += sectorSize)
            {
                int sLen = Math.Min(sectorSize, slLen - off);
                int secIdx = startSec + (off / sectorSize);
                byte[] expCopy = expectedCsums.Slice(secIdx * csumSz, csumSz).ToArray();
                Span<byte> secDst = dst.Slice(off, sLen);

                if (directOk)
                {
                    try
                    {
                        Checksums.VerifySectorCsum(csumType, secDst, expCopy, sl.Logical + (ulong)off);
                        continue;
                    }
                    catch { }
                }

                ulong inStripeSecOff = sl.InStripeOff + (ulong)off;
                ulong secLogical = sl.Logical + (ulong)off;
                ExtraOtherSlotVerifier? otherVerify = null;
                if (extraLogicalVerify is not null)
                {
                    otherVerify = (int otherSlot, ReadOnlySpan<byte> cand, out bool checkedSlot) =>
                    {
                        ulong otherLog = fs.LogicalBase + (ulong)otherSlot * fs.StripeLen + inStripeSecOff;
                        return extraLogicalVerify(otherLog, cand, out checkedSlot);
                    };
                }

                bool recovered = TryRecoverUnit(
                    ds, fs, sl.DataSlot, inStripeSecOff, sLen,
                    cand =>
                    {
                        try { Checksums.VerifySectorCsum(csumType, cand, expCopy, secLogical); return true; }
                        catch { return false; }
                    },
                    otherVerify,
                    secDst);

                if (!recovered)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs raid56: data sector 0x{secLogical:x} recovery failed");

                if (metrics is not null)
                    Interlocked.Increment(ref metrics.Raid56ReadRebuilds);

                if (heal && ds.TryGetDevice(sl.Target.DevId, out var hDev) && hDev is not null && !hDev.ReadOnly)
                {
                    try
                    {
                        hDev.WriteAt(secDst, sl.Target.PhysOffset + off);
                        healedDevs ??= [];
                        healedDevs.Add(sl.Target.DevId);
                        onHealedDev?.Invoke(sl.Target.DevId);
                    }
                    catch { }
                }
            }
        }

        if (heal && healedDevs is not null)
        {
            foreach (ulong devId in healedDevs)
            {
                if (ds.TryGetDevice(devId, out var d) && d is not null)
                {
                    try { d.Sync(); } catch { }
                }
            }
        }
    }
}
