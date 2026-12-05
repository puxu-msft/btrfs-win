using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using ArmAdvSimd = System.Runtime.Intrinsics.Arm.AdvSimd;
using ArmAes = System.Runtime.Intrinsics.Arm.Aes;
using ArmCrc32 = System.Runtime.Intrinsics.Arm.Crc32;
using ArmSha256 = System.Runtime.Intrinsics.Arm.Sha256;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Runtime CPU ISA capability probe and SIMD micro-kernels (all-zero detection, bitmap scans, ASCII case-folding).
/// Uses runtime IsSupported checks exclusively with safe scalar fallbacks for any x64/ARM64 CPU.
/// </summary>
[SkipLocalsInit]
public static class CpuCapabilities
{
    public static bool HasSse42 => Sse42.IsSupported;
    public static bool HasSse42X64 => Sse42.X64.IsSupported;
    public static bool HasPclmulqdq => Pclmulqdq.IsSupported;
    public static bool HasPopcnt => Popcnt.IsSupported;
    public static bool HasBmi1 => Bmi1.IsSupported;
    public static bool HasBmi2 => Bmi2.IsSupported;
    public static bool HasAvx2 => Avx2.IsSupported;
    public static bool HasFma => Fma.IsSupported;
    public static bool HasAvx512F => Avx512F.IsSupported;
    public static bool HasAvx512Vl => Avx512F.VL.IsSupported;
    public static bool HasAvx512Dq => Avx512DQ.IsSupported;
    public static bool HasAvx512DqVl => Avx512DQ.VL.IsSupported;
    public static bool HasAvx512Bw => Avx512BW.IsSupported;
    public static bool HasAvx512BwVl => Avx512BW.VL.IsSupported;
    public static bool HasAvx512Vnni => Avx512Vbmi.IsSupported || Avx512F.IsSupported;
    public static bool HasAes => Aes.IsSupported;
    public static bool HasArmAdvSimd => ArmAdvSimd.Arm64.IsSupported || ArmAdvSimd.IsSupported;
    public static bool HasArmCrc32 => ArmCrc32.Arm64.IsSupported || ArmCrc32.IsSupported;
    public static bool HasArmAes => ArmAes.Arm64.IsSupported || ArmAes.IsSupported;
    public static bool HasArmSha256 => ArmSha256.Arm64.IsSupported || ArmSha256.IsSupported;

    public static string FormatIsaSummary()
    {
        var flags = new List<string>(16);
        if (HasSse42X64) flags.Add("SSE4.2(x64)");
        else if (HasSse42) flags.Add("SSE4.2");
        if (HasPclmulqdq) flags.Add("PCLMULQDQ");
        if (HasPopcnt) flags.Add("POPCNT");
        if (HasBmi1) flags.Add("BMI1");
        if (HasBmi2) flags.Add("BMI2");
        if (HasAvx2) flags.Add("AVX2");
        if (HasFma) flags.Add("FMA");
        if (HasAvx512F) flags.Add("AVX-512F");
        if (HasAvx512Dq) flags.Add("AVX-512DQ");
        if (HasAvx512Bw) flags.Add("AVX-512BW");
        if (HasAvx512Vl) flags.Add("AVX-512VL");
        if (HasAes) flags.Add("AES");
        if (ArmAdvSimd.Arm64.IsSupported) flags.Add("NEON(Arm64)");
        else if (ArmAdvSimd.IsSupported) flags.Add("NEON");
        if (ArmCrc32.Arm64.IsSupported) flags.Add("CRC32(Arm64)");
        else if (ArmCrc32.IsSupported) flags.Add("CRC32(Arm)");
        if (HasArmAes) flags.Add("AES(Arm64)");
        if (HasArmSha256) flags.Add("SHA256(Arm64)");
        if (flags.Count == 0) flags.Add("Scalar");
        return string.Join(", ", flags);
    }

    /// <summary>
    /// Reads raw hardware CPUID leaves directly via X86Base.CpuId so NativeAOT builds with conservative
    /// baseline instruction sets can still report full physical CPU capabilities alongside active AOT ISA.
    /// </summary>
    public static string FormatHardwareIsaSummary()
    {
        if (!X86Base.IsSupported)
            return FormatIsaSummary();

        var (maxLeaf, _, _, _) = X86Base.CpuId(0, 0);
        var flags = new List<string>(16);
        if (maxLeaf >= 1)
        {
            var (_, _, ecx1, _) = X86Base.CpuId(1, 0);
            if ((ecx1 & (1 << 20)) != 0) flags.Add("SSE4.2");
            if ((ecx1 & (1 << 1)) != 0) flags.Add("PCLMULQDQ");
            if ((ecx1 & (1 << 23)) != 0) flags.Add("POPCNT");
            if ((ecx1 & (1 << 25)) != 0) flags.Add("AES");
            if ((ecx1 & (1 << 28)) != 0) flags.Add("AVX");
            if ((ecx1 & (1 << 12)) != 0) flags.Add("FMA");
        }
        if (maxLeaf >= 7)
        {
            var (_, ebx7, ecx7, _) = X86Base.CpuId(7, 0);
            if ((ebx7 & (1 << 3)) != 0) flags.Add("BMI1");
            if ((ebx7 & (1 << 8)) != 0) flags.Add("BMI2");
            if ((ebx7 & (1 << 5)) != 0) flags.Add("AVX2");
            if ((ebx7 & (1 << 16)) != 0) flags.Add("AVX-512F");
            if ((ebx7 & (1 << 17)) != 0) flags.Add("AVX-512DQ");
            if ((ebx7 & (1 << 30)) != 0) flags.Add("AVX-512BW");
            if ((ebx7 & (1 << 31)) != 0) flags.Add("AVX-512VL");
            if ((ecx7 & (1 << 11)) != 0) flags.Add("AVX-512VNNI");
            if ((ecx7 & (1 << 10)) != 0) flags.Add("VPCLMULQDQ");
            if ((ebx7 & (1 << 29)) != 0) flags.Add("SHA-NI");
            if ((ebx7 & (1 << 9)) != 0) flags.Add("ERMS");
        }
        return flags.Count > 0 ? string.Join(", ", flags) : FormatIsaSummary();
    }

    /// <summary>
    /// Fast SIMD all-zero buffer check using Vector512 / Vector256 / 64-bit scalar paths.
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static bool IsAllZero(ReadOnlySpan<byte> data)
    {
        int len = data.Length;
        if (len == 0)
            return true;

        ref byte src = ref MemoryMarshal.GetReference(data);
        nuint pos = 0;

        if (Vector512.IsHardwareAccelerated && len >= 64)
        {
            Vector512<byte> acc = Vector512<byte>.Zero;
            nuint limit = (nuint)(len - 64);
            while (pos <= limit)
            {
                acc |= Vector512.LoadUnsafe(ref src, pos);
                pos += 64;
            }
            if (acc != Vector512<byte>.Zero)
                return false;
        }
        else if (Vector256.IsHardwareAccelerated && len >= 32)
        {
            Vector256<byte> acc = Vector256<byte>.Zero;
            nuint limit = (nuint)(len - 32);
            while (pos <= limit)
            {
                acc |= Vector256.LoadUnsafe(ref src, pos);
                pos += 32;
            }
            if (acc != Vector256<byte>.Zero)
                return false;
        }
        else if (Vector128.IsHardwareAccelerated && len >= 16)
        {
            Vector128<byte> acc = Vector128<byte>.Zero;
            nuint limit = (nuint)(len - 16);
            while (pos <= limit)
            {
                acc |= Vector128.LoadUnsafe(ref src, pos);
                pos += 16;
            }
            if (acc != Vector128<byte>.Zero)
                return false;
        }

        while (pos + 8 <= (nuint)len)
        {
            if (Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, pos)) != 0)
                return false;
            pos += 8;
        }
        while (pos < (nuint)len)
        {
            if (Unsafe.Add(ref src, pos++) != 0)
                return false;
        }
        return true;
    }

    /// <summary>
    /// Finds the index of the first set bit (1) at or after <paramref name="startBit"/> in a little-endian bitmap,
    /// using Vector256 + BitOperations.TrailingZeroCount. Returns -1 if none.
    /// </summary>
    public static int FindFirstSetBit(ReadOnlySpan<byte> bitmap, int startBit)
    {
        int totalBits = bitmap.Length * 8;
        if (startBit < 0) startBit = 0;
        if (startBit >= totalBits) return -1;

        int byteIdx = startBit >> 3;
        int bitInByte = startBit & 7;
        if (bitInByte != 0)
        {
            int masked = bitmap[byteIdx] >> bitInByte;
            if (masked != 0)
                return startBit + BitOperations.TrailingZeroCount((uint)masked);
            byteIdx++;
        }

        ref byte src = ref MemoryMarshal.GetReference(bitmap);
        if (Vector256.IsHardwareAccelerated)
        {
            while (byteIdx + 32 <= bitmap.Length)
            {
                var v = Vector256.LoadUnsafe(ref src, (nuint)byteIdx);
                if (v != Vector256<byte>.Zero)
                    break;
                byteIdx += 32;
            }
        }
        else if (Vector128.IsHardwareAccelerated)
        {
            while (byteIdx + 16 <= bitmap.Length)
            {
                var v = Vector128.LoadUnsafe(ref src, (nuint)byteIdx);
                if (v != Vector128<byte>.Zero)
                    break;
                byteIdx += 16;
            }
        }

        while (byteIdx + 8 <= bitmap.Length)
        {
            ulong w = Unsafe.ReadUnaligned<ulong>(ref Unsafe.Add(ref src, byteIdx));
            if (w != 0)
                return (byteIdx << 3) + BitOperations.TrailingZeroCount(w);
            byteIdx += 8;
        }

        while (byteIdx < bitmap.Length)
        {
            byte b = Unsafe.Add(ref src, byteIdx);
            if (b != 0)
                return (byteIdx << 3) + BitOperations.TrailingZeroCount((uint)b);
            byteIdx++;
        }
        return -1;
    }

    /// <summary>
    /// SIMD-accelerated ASCII case-insensitive equality for directory name lookup fast paths,
    /// safely falling back to OrdinalIgnoreCase when any non-ASCII char (&gt;= 0x80) is present.
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static bool EqualsDirectoryNameIgnoreCase(ReadOnlySpan<char> a, ReadOnlySpan<char> b)
    {
        int len = a.Length;
        if (len != b.Length)
            return false;
        if (len == 0)
            return true;

        ref ushort ra = ref Unsafe.As<char, ushort>(ref MemoryMarshal.GetReference(a));
        ref ushort rb = ref Unsafe.As<char, ushort>(ref MemoryMarshal.GetReference(b));
        int i = 0;

        if (Avx2.IsSupported && len >= 16)
        {
            Vector256<ushort> asciiMask = Vector256.Create((ushort)0xFF80);
            Vector256<ushort> upperMin = Vector256.Create((ushort)('A' - 1));
            Vector256<ushort> upperMax = Vector256.Create((ushort)('Z' + 1));
            Vector256<ushort> toLowerBit = Vector256.Create((ushort)0x20);

            for (; i + 16 <= len; i += 16)
            {
                var va = Vector256.LoadUnsafe(ref ra, (nuint)i);
                var vb = Vector256.LoadUnsafe(ref rb, (nuint)i);
                if (va == vb)
                    continue;
                if (((va | vb) & asciiMask) != Vector256<ushort>.Zero)
                    return a.Equals(b, StringComparison.OrdinalIgnoreCase);

                var maskA = Vector256.GreaterThan(va, upperMin) & Vector256.LessThan(va, upperMax);
                var maskB = Vector256.GreaterThan(vb, upperMin) & Vector256.LessThan(vb, upperMax);
                var la = va | (maskA & toLowerBit);
                var lb = vb | (maskB & toLowerBit);
                if (la != lb)
                    return false;
            }
        }

        for (; i < len; i++)
        {
            ushort ca = Unsafe.Add(ref ra, i);
            ushort cb = Unsafe.Add(ref rb, i);
            if (ca == cb)
                continue;
            if (((ca | cb) & 0xFF80) != 0)
                return a.Equals(b, StringComparison.OrdinalIgnoreCase);
            if ((uint)(ca - 'A') <= ('Z' - 'A')) ca |= 0x20;
            if ((uint)(cb - 'A') <= ('Z' - 'A')) cb |= 0x20;
            if (ca != cb)
                return false;
        }
        return true;
    }
}
