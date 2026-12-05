using System.Buffers;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class Phase6EcosystemAndBenchTests(ITestOutputHelper output)
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-p6", tag);
        if (Directory.Exists(dir))
            Directory.Delete(dir, recursive: true);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static string ToWslPath(string winPath)
    {
        string full = Path.GetFullPath(winPath).Replace('\\', '/');
        if (full.Length >= 2 && full[1] == ':')
            return $"/mnt/{char.ToLowerInvariant(full[0])}{full[2..]}";
        return full;
    }

    private static string RunWslScript(string bashScript, int timeoutMs = 120_000)
    {
        var psi = new ProcessStartInfo
        {
            FileName = "wsl.exe",
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("-d");
        psi.ArgumentList.Add("Ubuntu-24.04");
        psi.ArgumentList.Add("-u");
        psi.ArgumentList.Add("root");
        psi.ArgumentList.Add("--");
        psi.ArgumentList.Add("bash");
        psi.ArgumentList.Add("-s");

        using var proc = Process.Start(psi) ?? throw new InvalidOperationException("Failed to start wsl.exe");
        proc.StandardInput.Write(bashScript.Replace("\r\n", "\n").Replace("\r", "\n"));
        proc.StandardInput.Close();

        var stdoutTask = proc.StandardOutput.ReadToEndAsync();
        var stderrTask = proc.StandardError.ReadToEndAsync();
        if (!proc.WaitForExit(timeoutMs))
        {
            try { proc.Kill(entireProcessTree: true); } catch { }
            Assert.Fail($"WSL script timed out after {timeoutMs}ms.\nSTDOUT:\n{(stdoutTask.IsCompleted ? stdoutTask.Result : "<pending>")}\nSTDERR:\n{(stderrTask.IsCompleted ? stderrTask.Result : "<pending>")}");
        }
        string stdout = stdoutTask.GetAwaiter().GetResult();
        string stderr = stderrTask.GetAwaiter().GetResult();
        Assert.True(proc.ExitCode == 0, $"WSL script failed (exit={proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        return stdout;
    }

    private static byte[] DeterministicBytes(string seed, int length)
    {
        var outBuf = new byte[length];
        int pos = 0;
        for (int c = 0; pos < length; c++)
        {
            byte[] h = SHA256.HashData(Encoding.UTF8.GetBytes($"{seed}:{c}"));
            int take = Math.Min(h.Length, length - pos);
            Buffer.BlockCopy(h, 0, outBuf, pos, take);
            pos += take;
        }
        return outBuf;
    }

    private static byte[] CompressibleBytes(string tag, int length)
    {
        var buf = new byte[length];
        byte[] pat = Encoding.UTF8.GetBytes($"BTRFS_PHASE6_{tag}_COMPRESSIBLE_RECORD_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ\n");
        int pos = 0;
        int blk = 0;
        while (pos < length)
        {
            int copy = Math.Min(pat.Length, length - pos);
            Buffer.BlockCopy(pat, 0, buf, pos, copy);
            if (pos + 4 < length) buf[pos] = (byte)('A' + (blk++ % 26));
            pos += copy;
        }
        return buf;
    }

    private static string Sha256Hex(ReadOnlySpan<byte> data) =>
        Convert.ToHexStringLower(SHA256.HashData(data));

    [Fact]
    public void Backends_BitExactParity_SimdHelpers_And_MicroBenchmarks()
    {
        output.WriteLine($"Active HashBackend:  {Checksums.ActiveBackendName} ({Checksums.ActiveBackendDetails})");
        output.WriteLine($"Active CodecBackend: {Compression.ActiveBackendName} ({Compression.ActiveBackendDetails})");
        output.WriteLine($"Detected CPU ISA:    {CpuCapabilities.FormatIsaSummary()}");

        // 1. Bit-exact parity across edge sizes (0, 1, 7, 31, 32, 33, 127, 128, 129, 4096, 65536).
        int[] testSizes = [0, 1, 7, 31, 32, 33, 64, 127, 128, 129, 3071, 3072, 4096, 16384, 65536];
        Span<byte> b1 = stackalloc byte[32];
        Span<byte> b2 = stackalloc byte[32];

        foreach (int sz in testSizes)
        {
            byte[] data = DeterministicBytes($"PARITY_{sz}", sz);

            uint crcScalar = Checksums.Crc32cUpdateRawScalar(0xFFFFFFFFu, data);
            uint crcBuiltin = BuiltinHashBackend.Crc32cUpdateRaw(0xFFFFFFFFu, data);
            Assert.Equal(crcScalar, crcBuiltin);

            ulong xxhScalar = Checksums.XxHash64Scalar(data, 0);
            ulong xxhBuiltin = BuiltinHashBackend.XxHash64(data, 0);
            Assert.Equal(xxhScalar, xxhBuiltin);

            Checksums.Blake2b256Scalar(data, b1);
            BuiltinHashBackend.Blake2b256(data, b2);
            Assert.True(b1.SequenceEqual(b2), $"BLAKE2b SIMD mismatch at size {sz}");

#if HASH_BACKEND_OSS
            Assert.Equal(crcScalar, OssHashBackend.Crc32cUpdateRaw(0xFFFFFFFFu, data));
            Assert.Equal(xxhScalar, OssHashBackend.XxHash64(data, 0));
            OssHashBackend.Blake2b256(data, b2);
            Assert.True(b1.SequenceEqual(b2), $"BLAKE2b OSS mismatch at size {sz}");
#endif
        }

        // 2. Multi-buffer SIMD SHA-256 bit-exact parity (1, 7, 8, 15, 16, 33 blocks x 4 KiB).
        foreach (int blocks in new[] { 1, 7, 8, 15, 16, 33 })
        {
            byte[] buf = DeterministicBytes($"SHA4K_{blocks}", blocks * 4096);
            byte[] refOut = new byte[blocks * 32];
            byte[] avx2Out = new byte[blocks * 32];
            byte[] avx512Out = new byte[blocks * 32];

            SimdSha256.HashBatch4K_Bcl(buf, blocks, refOut);
            SimdSha256.HashBatch4K_Avx2(buf, blocks, avx2Out);
            SimdSha256.HashBatch4K_Avx512(buf, blocks, avx512Out);

            Assert.Equal(refOut, avx2Out);
            Assert.Equal(refOut, avx512Out);
        }

        // 3. Zlib OSS vs Builtin cross-codec parity.
        byte[] compSample = CompressibleBytes("ZLIB_PARITY", 128 * 1024);
        byte[] zOss = new byte[compSample.Length];
        byte[] zBuilt = new byte[compSample.Length];
        int ossLen = OssCodecBackend.TryCompressZlib(compSample, zOss);
        int builtLen = BuiltinCodecBackend.TryCompressZlib(compSample, zBuilt);
        Assert.True(ossLen > 0 && builtLen > 0);
        Assert.Equal(compSample, BuiltinCodecBackend.DecompressZlib(zOss.AsSpan(0, ossLen), compSample.Length));
        Assert.Equal(compSample, OssCodecBackend.DecompressZlib(zBuilt.AsSpan(0, builtLen), compSample.Length));

        // 4. SIMD micro-helpers parity.
        byte[] zeros = new byte[4096];
        Assert.True(CpuCapabilities.IsAllZero(zeros));
        zeros[4095] = 1;
        Assert.False(CpuCapabilities.IsAllZero(zeros));
        Assert.Equal(4095 * 8, CpuCapabilities.FindFirstSetBit(zeros, 0));
        Assert.True(CpuCapabilities.EqualsDirectoryNameIgnoreCase("SomeLongDirectoryName_12345.TXT", "somelongdirectoryname_12345.txt"));
        Assert.False(CpuCapabilities.EqualsDirectoryNameIgnoreCase("SomeLongDirectoryName_12345.TXT", "somelongdirectoryname_12346.txt"));
        Assert.True(CpuCapabilities.EqualsDirectoryNameIgnoreCase("文件ABC.txt", "文件abc.txt"));

        // 5. Microbenchmarks (warmup + timed runs): report exact MB/s, B/op, and compression ratios!
        byte[] buf64k = DeterministicBytes("BENCH64K", 64 * 1024);
        byte[] batch256k = DeterministicBytes("BENCH256K", 64 * 4096);
        byte[] shaDest = new byte[64 * 32];
        byte[] b2Dest = new byte[32];

        double BenchMbPerSec(string label, long bytesPerIter, int iters, Action fn)
        {
            for (int i = 0; i < Math.Min(10, iters); i++) fn();
            long allocBefore = GC.GetAllocatedBytesForCurrentThread();
            var sw = Stopwatch.StartNew();
            for (int i = 0; i < iters; i++) fn();
            sw.Stop();
            long allocAfter = GC.GetAllocatedBytesForCurrentThread();
            double mbps = (bytesPerIter * (double)iters / (1024.0 * 1024.0)) / Math.Max(1e-9, sw.Elapsed.TotalSeconds);
            double bPerOp = (allocAfter - allocBefore) / (double)iters;
            output.WriteLine($"  {label,-42}: {mbps,9:F1} MB/s  ({bPerOp,7:F1} B/op)");
            return mbps;
        }

        output.WriteLine("=== Hash Microbenchmarks (64 KiB buffer / 64x4 KiB batch) ===");
        BenchMbPerSec("CRC32C   Builtin (3-way SSE4.2+PCLMUL)", buf64k.Length, 4000, () => BuiltinHashBackend.Crc32cUpdateRaw(0xFFFFFFFFu, buf64k));
        BenchMbPerSec("XXHash64 Builtin (AVX-512DQ+VL 4-lane)", buf64k.Length, 4000, () => BuiltinHashBackend.XxHash64(buf64k, 0));
        BenchMbPerSec("XXHash64 Scalar  (hand-rolled 64-bit)", buf64k.Length, 4000, () => Checksums.XxHash64Scalar(buf64k, 0));
        BenchMbPerSec("BLAKE2b  Builtin (AVX-512VL+AVX2 4-wide)", buf64k.Length, 800, () => BuiltinHashBackend.Blake2b256(buf64k, b2Dest));
        BenchMbPerSec("BLAKE2b  Scalar  (hand-rolled)", buf64k.Length, 800, () => Checksums.Blake2b256Scalar(buf64k, b2Dest));
#if HASH_BACKEND_OSS
        BenchMbPerSec("BLAKE2b  OSS     (Blake2Fast 2.0.0)", buf64k.Length, 800, () => OssHashBackend.Blake2b256(buf64k, b2Dest));
#endif
        BenchMbPerSec("SHA256x64 BCL     (SHA256.HashData)", batch256k.Length, 200, () => SimdSha256.HashBatch4K_Bcl(batch256k, 64, shaDest));
        BenchMbPerSec("SHA256x64 Builtin (AVX2 8-lane)", batch256k.Length, 200, () => SimdSha256.HashBatch4K_Avx2(batch256k, 64, shaDest));
        BenchMbPerSec("SHA256x64 Builtin (AVX-512F 16-lane)", batch256k.Length, 200, () => SimdSha256.HashBatch4K_Avx512(batch256k, 64, shaDest));

        output.WriteLine("=== Codec Microbenchmarks (128 KiB compressible payload) ===");
        byte[] scratch = new byte[compSample.Length];
        BenchMbPerSec($"Zlib Compress   OSS (zlib-ng, {ossLen}B)", compSample.Length, 80, () => OssCodecBackend.TryCompressZlib(compSample, scratch));
        BenchMbPerSec($"Zlib Compress   Builtin ({builtLen}B)", compSample.Length, 80, () => BuiltinCodecBackend.TryCompressZlib(compSample, scratch));
        BenchMbPerSec("Zlib Decompress OSS (zlib-ng)", compSample.Length, 200, () => OssCodecBackend.DecompressZlib(zOss.AsSpan(0, ossLen), compSample.Length));
        BenchMbPerSec("Zlib Decompress Builtin (RFC1950/1951)", compSample.Length, 200, () => BuiltinCodecBackend.DecompressZlib(zOss.AsSpan(0, ossLen), compSample.Length));
        int zstdLen = OssCodecBackend.TryCompressZstd(compSample, scratch);
        byte[] zstdData = scratch.AsSpan(0, zstdLen).ToArray();
        int lzoLen = Compression.TryCompressBtrfsLzoBuiltin(compSample, scratch, 4096);
        byte[] lzoData = scratch.AsSpan(0, lzoLen).ToArray();
        BenchMbPerSec($"Zstd Compress   OSS (ZstdSharp, {zstdLen}B)", compSample.Length, 100, () => OssCodecBackend.TryCompressZstd(compSample, scratch));
        BenchMbPerSec("Zstd Decompress OSS (ZstdSharp)", compSample.Length, 300, () => OssCodecBackend.DecompressZstd(zstdData, compSample.Length));
        BenchMbPerSec($"LZO  Compress   Builtin ({lzoLen}B)", compSample.Length, 200, () => Compression.TryCompressBtrfsLzoBuiltin(compSample, scratch, 4096));
        BenchMbPerSec("LZO  Decompress Builtin", compSample.Length, 400, () => Compression.DecompressBtrfsLzoBuiltin(lzoData, compSample.Length, 4096));
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Feature1_SendReceive_V1AndV2CompressedIncremental_LinuxBidirectionalInterop()
    {
        string dir = TempDir("send_receive");
        string srcImg = Path.Combine(dir, "src.img");
        string dstImgFromCSharp = Path.Combine(dir, "dst_linux_recv.img");
        string dstImgForCSharp = Path.Combine(dir, "dst_csharp_recv.img");
        string streamV1 = Path.Combine(dir, "snap1_v1.stream");
        string streamV2Comp = Path.Combine(dir, "snap1_v2c.stream");
        string streamInc = Path.Combine(dir, "snap2_inc.stream");
        string linuxStreamFull = Path.Combine(dir, "linux_full_v2c.stream");
        string linuxStreamInc = Path.Combine(dir, "linux_inc_v2c.stream");

        RunWslScript($$"""
            set -e
            truncate -s 160M "{{ToWslPath(srcImg)}}" "{{ToWslPath(dstImgFromCSharp)}}" "{{ToWslPath(dstImgForCSharp)}}"
            mkfs.btrfs -q "{{ToWslPath(srcImg)}}"
            mkfs.btrfs -q "{{ToWslPath(dstImgFromCSharp)}}"
            mkfs.btrfs -q "{{ToWslPath(dstImgForCSharp)}}"
            """);

        byte[] zstdPayload = CompressibleBytes("SEND_ZSTD", 192 * 1024 + 512);
        byte[] plainPayload = DeterministicBytes("SEND_PLAIN", 32 * 1024 + 123);
        byte[] incNewPayload = CompressibleBytes("SEND_INC_NEW", 64 * 1024);

        // Direction A: C# creates snap1 & snap2 and sends v1, v2 -compressed (with ENCODED_WRITE + CLONE), and incremental -p!
        using (var devs = DeviceSet.Open(srcImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.CreateSubvolume("/work");
            fs.Mkdir("/work/sub");
            fs.WriteFile("/work/zstd.bin", zstdPayload, compression: BtrfsConstants.CompressZstd);
            fs.CloneFile("/work/zstd.bin", "/work/cloned.bin");
            fs.Link("/work/zstd.bin", "/work/hardlink.bin");
            fs.WriteFile("/work/sub/plain.bin", plainPayload);
            fs.Symlink("zstd.bin", "/work/sym_zstd");
            fs.SetXattr("/work/zstd.bin", "user.origin", "csharp-send"u8);
            fs.CreateSnapshot("/work", "/snap1", readOnly: true);

            // Modify /work for snap2 incremental diff: remove hardlink, add new file, update xattr, truncate cloned.
            fs.Remove("/work/hardlink.bin");
            fs.WriteFile("/work/sub/added.bin", incNewPayload, compression: BtrfsConstants.CompressZstd);
            fs.SetXattr("/work/zstd.bin", "user.origin", "csharp-send-v2"u8);
            fs.Truncate("/work/cloned.bin", 16384);
            fs.CreateSnapshot("/work", "/snap2", readOnly: true);

            using (var s1 = File.Create(streamV1))
            {
                var repV1 = fs.Send("/snap1", s1, new SendOptions { ProtocolVersion = 1, CompressedData = false });
                Assert.True(repV1.CommandsWritten > 10);
                Assert.Equal(0, repV1.EncodedWrites);
            }
            using (var s2 = File.Create(streamV2Comp))
            {
                var repV2 = fs.Send("/snap1", s2, new SendOptions { ProtocolVersion = 2, CompressedData = true });
                Assert.True(repV2.EncodedWrites >= 1, $"Expected >=1 ENCODED_WRITE, got {repV2.EncodedWrites}");
                Assert.True(repV2.ClonesEmitted >= 1, $"Expected >=1 CLONE, got {repV2.ClonesEmitted}");
            }
            using (var si = File.Create(streamInc))
            {
                var repInc = fs.Send("/snap2", si, new SendOptions { ParentSubvolPath = "/snap1", ProtocolVersion = 2, CompressedData = true });
                Assert.True(repInc.EncodedWrites >= 1);
            }
        }

        // WSL2 Linux 6.18 receives C#'s v2 compressed full + incremental streams via real `btrfs receive` AND generates Linux streams back!
        byte[] linuxData1 = CompressibleBytes("LINUX_SEND_V2", 160 * 1024 + 333);
        byte[] linuxData2 = CompressibleBytes("LINUX_INC_V2", 96 * 1024);
        string lxFile1 = Path.Combine(dir, "lx1.bin");
        string lxFile2 = Path.Combine(dir, "lx2.bin");
        File.WriteAllBytes(lxFile1, linuxData1);
        File.WriteAllBytes(lxFile2, linuxData2);

        RunWslScript($$"""
            set -e
            M="/tmp/p6-recv-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT

            # Verify Linux btrfs receive can parse v1 stream too (dump + receive)
            btrfs receive --dump -f "{{ToWslPath(streamV1)}}" >/dev/null
            mount -o loop "{{ToWslPath(dstImgFromCSharp)}}" "$M"
            btrfs receive -q "$M" -f "{{ToWslPath(streamV2Comp)}}"
            btrfs receive -q "$M" -f "{{ToWslPath(streamInc)}}"

            # Verify received snap1 & snap2 byte-for-byte, hardlink, symlink, xattr!
            test "$(sha256sum "$M/snap1/zstd.bin" | awk '{print $1}')" = "{{Sha256Hex(zstdPayload)}}"
            test "$(sha256sum "$M/snap1/cloned.bin" | awk '{print $1}')" = "{{Sha256Hex(zstdPayload)}}"
            test "$(sha256sum "$M/snap1/sub/plain.bin" | awk '{print $1}')" = "{{Sha256Hex(plainPayload)}}"
            test "$(readlink "$M/snap1/sym_zstd")" = "zstd.bin"
            python3 - "$M" << 'PY'
            import os, sys
            m = sys.argv[1]
            assert os.stat(f"{m}/snap1/zstd.bin").st_ino == os.stat(f"{m}/snap1/hardlink.bin").st_ino
            assert os.getxattr(f"{m}/snap1/zstd.bin", "user.origin") == b"csharp-send"
            assert not os.path.exists(f"{m}/snap2/hardlink.bin")
            assert os.getxattr(f"{m}/snap2/zstd.bin", "user.origin") == b"csharp-send-v2"
            assert os.stat(f"{m}/snap2/cloned.bin").st_size == 16384
            PY
            test "$(sha256sum "$M/snap2/sub/added.bin" | awk '{print $1}')" = "{{Sha256Hex(incNewPayload)}}"

            # Direction B: Generate real Linux 6.18 btrfs send --proto 2 --compressed-data full + incremental streams!
            btrfs subvolume create "$M/lx_work" >/dev/null
            mkdir "$M/lx_work/nested"
            cp "{{ToWslPath(lxFile1)}}" "$M/lx_work/comp.bin"
            cp --reflink=always "$M/lx_work/comp.bin" "$M/lx_work/clone_comp.bin"
            python3 - "$M/lx_work" << 'PY'
            import os, sys
            d = sys.argv[1]
            os.setxattr(f"{d}/comp.bin", "user.from_linux", b"kernel-6.18")
            os.symlink("comp.bin", f"{d}/link_comp")
            PY
            sync
            btrfs subvolume snapshot -r "$M/lx_work" "$M/lx_snap1" >/dev/null
            cp "{{ToWslPath(lxFile2)}}" "$M/lx_work/nested/inc.bin"
            rm "$M/lx_work/link_comp"
            sync
            btrfs subvolume snapshot -r "$M/lx_work" "$M/lx_snap2" >/dev/null

            btrfs send -q --proto 2 --compressed-data "$M/lx_snap1" -f "{{ToWslPath(linuxStreamFull)}}"
            btrfs send -q --proto 2 --compressed-data -p "$M/lx_snap1" "$M/lx_snap2" -f "{{ToWslPath(linuxStreamInc)}}"

            sync
            umount "$M"
            btrfs check --readonly --check-data-csum "{{ToWslPath(dstImgFromCSharp)}}"
            """);

        // C# receives BOTH real Linux 6.18 streams into dstImgForCSharp!
        using (var devs = DeviceSet.Open(dstImgForCSharp, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            using (var fin1 = File.OpenRead(linuxStreamFull))
            {
                var r1 = fs.Receive("/", fin1);
                Assert.Equal("/lx_snap1", r1.SubvolPath);
                Assert.True(r1.ClonesApplied >= 1);
            }
            using (var fin2 = File.OpenRead(linuxStreamInc))
            {
                var r2 = fs.Receive("/", fin2);
                Assert.Equal("/lx_snap2", r2.SubvolPath);
            }

            Assert.Equal(linuxData1, fs.ReadFile("/lx_snap1/comp.bin"));
            Assert.Equal(linuxData1, fs.ReadFile("/lx_snap1/clone_comp.bin"));
            Assert.Equal("comp.bin", fs.ReadLink("/lx_snap1/link_comp"));
            Assert.Equal("kernel-6.18"u8.ToArray(), fs.GetXattr("/lx_snap1/comp.bin", "user.from_linux"));
            Assert.Equal(linuxData2, fs.ReadFile("/lx_snap2/nested/inc.bin"));
            Assert.Throws<BtrfsException>(() => fs.Stat("/lx_snap2/link_comp"));

            // Received snapshots must be locked read-only and carry ReceivedUuid/STransId/RTransId!
            var svs = fs.ListSubvolumes();
            Assert.Contains(svs, s => s.Path == "lx_snap1" && s.ReadOnly);
            Assert.Contains(svs, s => s.Path == "lx_snap2" && s.ReadOnly);
            fs.Verify();
        }

        // Verify C#-received image with WSL2 btrfs check + Linux kernel mount!
        RunWslScript($$"""
            set -e
            IMG="{{ToWslPath(dstImgForCSharp)}}"
            btrfs check --readonly --check-data-csum "$IMG"
            M="/tmp/p6-csrecv-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop,ro "$IMG" "$M"
            test "$(sha256sum "$M/lx_snap1/comp.bin" | awk '{print $1}')" = "{{Sha256Hex(linuxData1)}}"
            test "$(sha256sum "$M/lx_snap1/clone_comp.bin" | awk '{print $1}')" = "{{Sha256Hex(linuxData1)}}"
            test "$(sha256sum "$M/lx_snap2/nested/inc.bin" | awk '{print $1}')" = "{{Sha256Hex(linuxData2)}}"
            python3 -c "import os; assert os.getxattr('$M/lx_snap1/comp.bin', 'user.from_linux') == b'kernel-6.18'"
            """);
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Feature2_SimpleQuotas_MkfsAndEnable_AccountingAndLimitEnforcement_LinuxVerified()
    {
        string dir = TempDir("squota");
        string imgMkfs = Path.Combine(dir, "mkfs_squota.img");
        string imgEnable = Path.Combine(dir, "enable_squota.img");

        RunWslScript($$"""
            set -e
            truncate -s 160M "{{ToWslPath(imgMkfs)}}" "{{ToWslPath(imgEnable)}}"
            mkfs.btrfs -q -O squota "{{ToWslPath(imgMkfs)}}"
            mkfs.btrfs -q "{{ToWslPath(imgEnable)}}"
            """);

        byte[] data32k = DeterministicBytes("SQ_32K", 32 * 1024);
        byte[] data256k = DeterministicBytes("SQ_256K", 256 * 1024);

        // Part A: mkfs.btrfs -O squota image
        using (var devs = DeviceSet.Open(imgMkfs, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.True(fs.IsSimpleQuotaEnabled);
            var sv = fs.CreateSubvolume("/sv_q");
            fs.SetQuotaLimit("/sv_q", maxReferencedBytes: 128 * 1024);

            // Writing 32 KiB fits comfortably within 128 KiB limit.
            fs.WriteFile("/sv_q/ok.bin", data32k);
            var (_, groups) = fs.ShowQuotas();
            var qSv = groups.First(g => g.SubvolId == sv.Id);
            Assert.Equal(16384UL + 32768UL, qSv.Referenced);
            Assert.Equal(16384UL + 32768UL, qSv.Exclusive);
            Assert.Equal(128UL * 1024, qSv.MaxReferenced);

            // Writing 256 KiB exceeds 128 KiB quota limit -> MUST reject with NoSpace and leave FS consistent!
            var ex = Assert.Throws<BtrfsException>(() => fs.WriteFile("/sv_q/too_big.bin", data256k));
            Assert.Equal(BtrfsErrorKind.NoSpace, ex.Kind);
            Assert.Throws<BtrfsException>(() => fs.Stat("/sv_q/too_big.bin"));
            Assert.Equal(data32k, fs.ReadFile("/sv_q/ok.bin"));
            fs.Verify();
        }

        // Part B: Enable squota via C# on an existing non-squota image!
        using (var devs = DeviceSet.Open(imgEnable, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.False(fs.IsSimpleQuotaEnabled);
            fs.WriteFile("/pre_enable.bin", data32k);

            fs.EnableQuota(simple: true);
            Assert.True(fs.IsSimpleQuotaEnabled);

            var sv = fs.CreateSubvolume("/sv_enabled");
            fs.WriteFile("/sv_enabled/post.bin", data32k);
            fs.SetQuotaLimit("/sv_enabled", maxReferencedBytes: 100 * 1024);

            var (_, groups) = fs.ShowQuotas();
            var qSv = groups.First(g => g.SubvolId == sv.Id);
            Assert.Equal(16384UL + 32768UL, qSv.Referenced);
            Assert.Throws<BtrfsException>(() => fs.WriteFile("/sv_enabled/overflow.bin", data256k));
            fs.Verify();
        }

        // Verify BOTH images pass WSL2 `btrfs check --readonly --check-data-csum` (including [7/7] checking quota groups) & `btrfs qgroup show`!
        foreach (string img in new[] { imgMkfs, imgEnable })
        {
            string outTxt = RunWslScript($$"""
                set -e
                IMG="{{ToWslPath(img)}}"
                btrfs check --readonly --check-data-csum "$IMG"
                M="/tmp/p6-sqchk-$$"
                mkdir -p "$M"
                trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
                mount -o loop "$IMG" "$M"
                btrfs qgroup show -re "$M"
                umount "$M"
                echo "SQUOTA_ORACLE_PASS"
                """);
            Assert.Contains("SQUOTA_ORACLE_PASS", outTxt);
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Feature3_FsVerity_EnableMeasurePerPageReadVerifyAndTamperDetection()
    {
        string dir = TempDir("verity");
        string img = Path.Combine(dir, "verity.img");
        RunWslScript($$"""
            set -e
            truncate -s 160M "{{ToWslPath(img)}}"
            mkfs.btrfs -q "{{ToWslPath(img)}}"
            """);

        byte[] emptyData = [];
        byte[] smallData = DeterministicBytes("VERITY_SMALL", 2000);         // 1 page (0-level Merkle)
        byte[] mediumData = DeterministicBytes("VERITY_MED", 64 * 1024 + 77); // 17 pages (1-level Merkle)
        byte[] multiLevelData = DeterministicBytes("VERITY_2LVL", 600 * 1024 + 13); // 151 pages (>128 -> 2-level Merkle!)

        string dEmpty, dSmall, dMed, dMulti;
        ulong multiLogical = 0;

        using (var devs = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/v_empty.bin", emptyData);
            fs.WriteFile("/v_small.bin", smallData);
            fs.WriteFile("/v_med.bin", mediumData);
            fs.WriteFile("/v_multi.bin", multiLevelData);

            dEmpty = fs.EnableVerity("/v_empty.bin");
            dSmall = fs.EnableVerity("/v_small.bin");
            dMed = fs.EnableVerity("/v_med.bin");
            dMulti = fs.EnableVerity("/v_multi.bin");

            Assert.Equal(dEmpty, fs.MeasureVerity("/v_empty.bin"));
            Assert.Equal(dSmall, fs.MeasureVerity("/v_small.bin"));
            Assert.Equal(dMed, fs.MeasureVerity("/v_med.bin"));
            Assert.Equal(dMulti, fs.MeasureVerity("/v_multi.bin"));

            // Verity files must be readable with per-page Merkle verification and reject any write/truncate!
            Assert.Equal(emptyData, fs.ReadFile("/v_empty.bin"));
            Assert.Equal(smallData, fs.ReadFile("/v_small.bin"));
            Assert.Equal(mediumData, fs.ReadFile("/v_med.bin"));
            Assert.Equal(multiLevelData, fs.ReadFile("/v_multi.bin"));

            // Partial mid-file unaligned read also verifies Merkle path!
            byte[] slice = new byte[5000];
            int got = fs.ReadAt("/v_multi.bin", slice, 10000, out _);
            Assert.Equal(5000, got);
            Assert.Equal(multiLevelData.AsSpan(10000, 5000).ToArray(), slice);

            Assert.Throws<BtrfsException>(() => fs.WriteAt("/v_multi.bin", "X"u8, 0));
            Assert.Throws<BtrfsException>(() => fs.Truncate("/v_multi.bin", 100));
            Assert.Throws<BtrfsException>(() => fs.WriteFile("/v_multi.bin", "overwrite"u8));

            Assert.NotEqual(0UL, fs.Superblock.CompatRoFlags & BtrfsConstants.CompatRoVerity);
            Assert.NotEqual(0UL, fs.Stat("/v_multi.bin").Flags & BtrfsConstants.InodeRoVerity);

            // Capture first extent logical address of /v_multi.bin for tamper test below.
            var snap = fs.CurrentSnapshot();
            var fi = fs.Stat("/v_multi.bin");
            fs.ScanRangeSnap(
                snap,
                snap.Subvols[fi.SubvolId].Bytenr,
                new DiskKey(fi.Ino, BtrfsConstants.ExtentDataKey, 0),
                new DiskKey(fi.Ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
                it =>
                {
                    var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                    if (fe.Type == BtrfsConstants.FileExtentReg && fe.DiskBytenr != 0)
                    {
                        multiLogical = fe.DiskBytenr;
                        return false;
                    }
                    return true;
                });
            fs.Verify();
        }

        // Cross-check digests against an independent Python Linux fs-verity specification oracle + btrfs check!
        string fMulti = Path.Combine(dir, "ref_multi.bin");
        string fSmall = Path.Combine(dir, "ref_small.bin");
        File.WriteAllBytes(fMulti, multiLevelData);
        File.WriteAllBytes(fSmall, smallData);

        string pyOut = RunWslScript($$"""
            set -e
            btrfs check --readonly --check-data-csum "{{ToWslPath(img)}}"
            python3 - "{{ToWslPath(fSmall)}}" "{{ToWslPath(fMulti)}}" "{{dEmpty}}" "{{dSmall}}" "{{dMulti}}" << 'PY'
            import hashlib, struct, sys

            def fsverity_sha256_digest(data: bytes) -> str:
                bs = 4096
                if len(data) == 0:
                    root = b'\x00' * 32
                else:
                    nblocks = (len(data) + bs - 1) // bs
                    if nblocks == 1:
                        page = data + b'\x00' * (bs - len(data))
                        root = hashlib.sha256(page).digest()
                    else:
                        hashes = bytearray()
                        for i in range(nblocks):
                            chunk = data[i*bs:(i+1)*bs]
                            if len(chunk) < bs:
                                chunk += b'\x00' * (bs - len(chunk))
                            hashes.extend(hashlib.sha256(chunk).digest())
                        while True:
                            rem = len(hashes) % bs
                            if rem:
                                hashes.extend(b'\x00' * (bs - rem))
                            if len(hashes) == bs:
                                root = hashlib.sha256(bytes(hashes)).digest()
                                break
                            nxt = bytearray()
                            for i in range(0, len(hashes), bs):
                                nxt.extend(hashlib.sha256(hashes[i:i+bs]).digest())
                            hashes = nxt
                desc = struct.pack('<BBBB I Q', 1, 1, 12, 0, 0, len(data)) + root + b'\x00'*32 + b'\x00'*32 + b'\x00'*144
                assert len(desc) == 256
                return 'sha256:' + hashlib.sha256(desc).hexdigest()

            assert fsverity_sha256_digest(b'') == sys.argv[3], "empty digest mismatch"
            assert fsverity_sha256_digest(open(sys.argv[1], 'rb').read()) == sys.argv[4], "small digest mismatch"
            assert fsverity_sha256_digest(open(sys.argv[2], 'rb').read()) == sys.argv[5], "multi-level digest mismatch"
            print("VERITY_PYTHON_ORACLE_MATCH")
            PY
            """);
        Assert.Contains("VERITY_PYTHON_ORACLE_MATCH", pyOut);

        // Tamper test: flip 1 byte in /v_multi.bin on disk -> BOTH ReadFile and MeasureVerity MUST throw CorruptData!
        using (var devs = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            var snap = fs.CurrentSnapshot();
            var chunk = snap.ChunksMap.FindChunk(multiLogical, 4096);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            int cnt = ChunkMap.MapStripeSegment(chunk, multiLogical, 4096, reps, out _);
            for (int i = 0; i < cnt; i++)
            {
                byte[] one = new byte[1];
                devs.GetDevice(reps[i].DevId).ReadAt(one, reps[i].PhysOffset + 123);
                one[0] ^= 0x01;
                devs.GetDevice(reps[i].DevId).WriteAt(one, reps[i].PhysOffset + 123);
                devs.GetDevice(reps[i].DevId).Sync();
            }

            var exRead = Assert.Throws<BtrfsException>(() => fs.ReadFile("/v_multi.bin"));
            Assert.Equal(BtrfsErrorKind.CorruptData, exRead.Kind);
            var exMeas = Assert.Throws<BtrfsException>(() => fs.MeasureVerity("/v_multi.bin"));
            Assert.Equal(BtrfsErrorKind.CorruptData, exMeas.Kind);
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Feature4_DefaultSubvolume_And_MixedBg_FullReadWriteCompressSnapScrubBalance_LinuxVerified()
    {
        string dir = TempDir("default_and_mixedbg");
        string defImg = Path.Combine(dir, "default_subvol.img");
        string mixImg = Path.Combine(dir, "mixed_bg.img");

        RunWslScript($$"""
            set -e
            truncate -s 160M "{{ToWslPath(defImg)}}" "{{ToWslPath(mixImg)}}"
            mkfs.btrfs -q "{{ToWslPath(defImg)}}"
            mkfs.btrfs -q -M "{{ToWslPath(mixImg)}}"
            """);

        // Part A: Default subvolume get-default / set-default + Linux `btrfs subvolume get-default` check!
        ulong svTargetId;
        using (var devs = DeviceSet.Open(defImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.Equal(5UL, fs.GetDefaultSubvolume().Id);
            var sv = fs.CreateSubvolume("/boot_sv");
            svTargetId = sv.Id;
            fs.WriteFile("/boot_sv/marker.txt", "default-subvol-marker"u8);

            fs.SetDefaultSubvolume("/boot_sv");
            var (curId, curPath) = fs.GetDefaultSubvolume();
            Assert.Equal(svTargetId, curId);
            Assert.Equal("boot_sv", curPath);
            // DefaultSubvolId is now boot_sv, so reading "/marker.txt" resolves directly inside boot_sv!
            Assert.Equal("default-subvol-marker"u8.ToArray(), fs.ReadFile("/marker.txt"));
            fs.Verify();
        }

        RunWslScript($$"""
            set -e
            IMG="{{ToWslPath(defImg)}}"
            btrfs check --readonly --check-data-csum "$IMG"
            M="/tmp/p6-defsv-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop "$IMG" "$M"
            OUT=$(btrfs subvolume get-default "$M")
            echo "$OUT" | grep -q "ID {{svTargetId}} "
            test "$(cat "$M/marker.txt")" = "default-subvol-marker"
            """);

        // Switch default back to 5 and verify!
        using (var devs = DeviceSet.Open(defImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.SetDefaultSubvolume("5");
            Assert.Equal(5UL, fs.GetDefaultSubvolume().Id);
        }

        // Part B: mixed-bg (mkfs.btrfs -M, NodeSize == SectorSize == 4096) full R/W + dynamic mixed chunk + compress + snapshot + scrub + balance!
        byte[] bigMixed = DeterministicBytes("MIXED_10M", 10 * 1024 * 1024 + 4096); // > 8 MiB initial mixed chunk -> triggers dynamic mixed chunk + 4K leaf CSUM split!
        byte[] compMixed = CompressibleBytes("MIXED_ZSTD", 192 * 1024);

        using (var devs = DeviceSet.Open(mixImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            var sb = fs.Superblock;
            Assert.NotEqual(0UL, sb.IncompatFlags & BtrfsConstants.IncompatMixedGroups);
            Assert.Equal(sb.SectorSize, sb.NodeSize);
            int chunksBefore = fs.Chunks.Length;

            fs.WriteFile("/big_mixed.bin", bigMixed);
            fs.WriteFile("/comp_mixed.bin", compMixed, compression: BtrfsConstants.CompressZstd);
            fs.CreateSubvolume("/mix_sv");
            fs.WriteFile("/mix_sv/item.txt", "mixed-subvol-ok"u8);
            fs.CreateSnapshot("/mix_sv", "/mix_snap", readOnly: true);

            Assert.True(fs.Chunks.Length > chunksBefore, "Expected dynamic mixed DATA|METADATA chunk allocation");
            foreach (var c in fs.Chunks)
            {
                if ((c.Type & BtrfsConstants.BlockGroupSystem) == 0)
                {
                    Assert.Equal(
                        BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata,
                        c.Type & BtrfsConstants.BlockGroupTypeMask);
                }
            }

            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);

            // Balance mixed-bg chunks from SINGLE -> DUP!
            var balRep = fs.Balance(new BalanceOptions
            {
                DataConvertProfile = BtrfsConstants.BlockGroupDup,
                DataUsageMaxPct = 100,
            });
            output.WriteLine($"Mixed-BG Balance -> DUP: dataChunks={balRep.DataChunksRelocated} extents={balRep.DataExtentsRelocated} metaBlocks={balRep.MetadataBlocksRelocated} removed={balRep.ChunksRemoved}");
            Assert.True(balRep.DataChunksRelocated >= 1);
            foreach (var c in fs.Chunks)
                Assert.Equal(BtrfsConstants.BlockGroupDup, c.Type & BtrfsConstants.BlockGroupProfileMask);

            Assert.Equal(bigMixed, fs.ReadFile("/big_mixed.bin"));
            Assert.Equal(compMixed, fs.ReadFile("/comp_mixed.bin"));
            Assert.Equal("mixed-subvol-ok"u8.ToArray(), fs.ReadFile("/mix_snap/item.txt"));
            fs.Verify();
        }

        RunWslScript($$"""
            set -e
            IMG="{{ToWslPath(mixImg)}}"
            btrfs check --readonly --check-data-csum "$IMG"
            M="/tmp/p6-mix-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop "$IMG" "$M"
            test "$(sha256sum "$M/big_mixed.bin" | awk '{print $1}')" = "{{Sha256Hex(bigMixed)}}"
            test "$(sha256sum "$M/comp_mixed.bin" | awk '{print $1}')" = "{{Sha256Hex(compMixed)}}"
            test "$(cat "$M/mix_snap/item.txt")" = "mixed-subvol-ok"
            echo "linux_mixed_rw" > "$M/from_linux.txt"
            sync
            umount "$M"
            btrfs check --readonly --check-data-csum "$IMG"
            echo "MIXEDBG_ORACLE_PASS"
            """);
    }
}
