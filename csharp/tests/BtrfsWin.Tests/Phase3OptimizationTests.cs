using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class Phase3OptimizationTests
{
    private sealed class VerifyManifest
    {
        [JsonPropertyName("exact")]
        public bool Exact { get; set; }

        [JsonPropertyName("entries")]
        public List<VerifyEntry> Entries { get; set; } = [];
    }

    private sealed class VerifyEntry
    {
        [JsonPropertyName("path")]
        public string Path { get; set; } = string.Empty;

        [JsonPropertyName("type")]
        public string Type { get; set; } = string.Empty;

        [JsonPropertyName("size")]
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public ulong? Size { get; set; }

        [JsonPropertyName("sha256")]
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public string? Sha256 { get; set; }
    }

    private static string OptTempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-opt", tag);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static string CopyFixtureToOptTemp(string tag, string fixture)
    {
        string dir = OptTempDir(tag);
        string src = Path.Combine(TestPaths.FixturesDir, fixture);
        string dst = Path.Combine(dir, fixture);
        File.Copy(src, dst, overwrite: true);
        return dst;
    }

    private static byte[] DeterministicPayload(string seed, int length)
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

    private static string Sha256Hex(ReadOnlySpan<byte> data) =>
        Convert.ToHexStringLower(SHA256.HashData(data));

    private static void VerifyWithLinuxOracle(string imgPath, VerifyManifest? manifest, bool rwProbe)
    {
        string scriptPath = Path.Combine(TestPaths.RepoRoot, "tests", "golden.ps1");
        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("-NoProfile");
        psi.ArgumentList.Add("-ExecutionPolicy");
        psi.ArgumentList.Add("Bypass");
        psi.ArgumentList.Add("-File");
        psi.ArgumentList.Add(scriptPath);
        psi.ArgumentList.Add("-Action");
        psi.ArgumentList.Add("verify");
        psi.ArgumentList.Add("-ImagePath");
        psi.ArgumentList.Add(Path.GetFullPath(imgPath));

        if (manifest is not null)
        {
            string mPath = Path.Combine(Path.GetDirectoryName(imgPath)!, Path.GetFileNameWithoutExtension(imgPath) + "_expected.json");
            string json = JsonSerializer.Serialize(manifest, new JsonSerializerOptions { WriteIndented = true });
            File.WriteAllText(mPath, json, new UTF8Encoding(false));
            psi.ArgumentList.Add("-ManifestPath");
            psi.ArgumentList.Add(Path.GetFullPath(mPath));
        }
        if (rwProbe)
            psi.ArgumentList.Add("-RwProbe");

        using var proc = Process.Start(psi) ?? throw new InvalidOperationException("Failed to start powershell.exe");
        string stdout = proc.StandardOutput.ReadToEnd();
        string stderr = proc.StandardError.ReadToEnd();
        proc.WaitForExit();

        if (proc.ExitCode != 0)
            Assert.Fail($"Linux btrfs oracle FAILED for {imgPath} (exit={proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        Assert.Contains("VERIFY_PASS", stdout);
    }

    [Fact]
    public void SimdCrc32c_MatchesScalarBitForBitAcrossAllStrides()
    {
        byte[] buf = DeterministicPayload("crc32c_simd_oracle", 65536 + 73);
        int[] lengths = [0, 1, 2, 3, 4, 7, 8, 15, 16, 31, 32, 63, 64, 127, 255, 256, 257, 511, 512, 767, 768, 769, 1023, 1024, 1025, 3071, 3072, 3073, 4095, 4096, 4097, 8192, 16384, 32768, 65536, buf.Length];
        uint[] initCrcs = [0u, 0xFFFFFFFFu, 0xFFFFFFFEu, 0x12345678u];

        foreach (uint init in initCrcs)
        {
            foreach (int len in lengths)
            {
                var slice = buf.AsSpan(0, len);
                uint simd = Checksums.Crc32cUpdateRaw(init, slice);
                uint scalar = Checksums.Crc32cUpdateRawScalar(init, slice);
                Assert.Equal(scalar, simd);
            }
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void MultiThreadedConcurrentReads_DefaultAndCompressed_AreRaceFree()
    {
        string defImg = Path.Combine(TestPaths.FixturesDir, "default_crc32c.img");
        string compImg = Path.Combine(TestPaths.FixturesDir, "compressed.img");

        using (var dev = BlockDeviceFactory.Open(defImg, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            byte[] expectedLarge = fs.ReadFile("/large_1m.bin");
            byte[] expectedSparse = fs.ReadFile("/sparse.bin");
            var largeInfo = fs.Stat("/large_1m.bin");

            Parallel.For(0, 16, new ParallelOptions { MaxDegreeOfParallelism = 16 }, worker =>
            {
                var rng = new Random(1000 + worker);
                var buf = new byte[4096];
                for (int i = 0; i < 120; i++)
                {
                    int off = rng.Next(0, expectedLarge.Length - 4096);
                    int n = fs.ReadAtByIno(largeInfo.SubvolId, largeInfo.Ino, buf, off, out _);
                    Assert.Equal(4096, n);
                    Assert.True(buf.AsSpan().SequenceEqual(expectedLarge.AsSpan(off, 4096)));

                    if ((i & 7) == 0)
                    {
                        var sp = fs.ReadFile("/sparse.bin");
                        Assert.Equal(expectedSparse.Length, sp.Length);
                        Assert.Equal(expectedSparse[65536], sp[65536]);
                    }
                    if ((i & 15) == 0)
                    {
                        var entries = fs.ReadDir("/many_files");
                        Assert.Equal(160, entries.Count);
                    }
                }
            });
        }

        using (var dev = BlockDeviceFactory.Open(compImg, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            string[] paths = ["/zlib/large_text.txt", "/zstd/large_text.txt", "/lzo/large_text.txt", "/zstd/mixed.bin"];
            var expected = paths.ToDictionary(p => p, p => fs.ReadFile(p));
            var infos = paths.ToDictionary(p => p, p => fs.Stat(p));

            Parallel.For(0, 16, new ParallelOptions { MaxDegreeOfParallelism = 16 }, worker =>
            {
                var rng = new Random(2000 + worker);
                var buf = new byte[4096];
                for (int i = 0; i < 80; i++)
                {
                    string p = paths[(worker + i) % paths.Length];
                    byte[] exp = expected[p];
                    var fi = infos[p];
                    int off = rng.Next(0, exp.Length - 4096);
                    int n = fs.ReadAtByIno(fi.SubvolId, fi.Ino, buf, off, out _);
                    Assert.Equal(4096, n);
                    Assert.True(buf.AsSpan().SequenceEqual(exp.AsSpan(off, 4096)));
                }
            });
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public async Task WritebackCoalescing_Random4k_TruncateRenameDelete_AndAutoThreshold_PassLinuxOracle()
    {
        string imgPath = CopyFixtureToOptTemp("wb_stress", "rw_base_default.img");

        // 12 MiB file streamed in 64 KiB chunks -> tests coalescing into 8 MiB + 4 MiB extents + dynamic chunk alloc
        byte[] stream12M = DeterministicPayload("wb_12m", 12 * 1024 * 1024);
        // 6 MiB extra stream -> combined with 12 MiB crosses 16 MiB DirtyFlushThresholdBytes auto-flush!
        byte[] stream6M = DeterministicPayload("wb_6m", 6 * 1024 * 1024);
        // 512 KiB random-4K + sub-sector overwrite file
        byte[] randFile = DeterministicPayload("wb_rand_base", 512 * 1024);
        var fixedMtime = new DateTime(2026, 7, 20, 8, 15, 30, DateTimeKind.Utc);
        byte[] truncThenWriteExpected = new byte[12000];

        using (var dev = BlockDeviceFactory.Open(imgPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            DirtyFlushThresholdBytes = 16L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            // 1. Stream 12 MiB in 64 KiB chunks via WriteAtByIno (stays buffered, single coalesced write!)
            var f12 = fs.CreateFileAndStat("/stream_12m.bin", 0x1A4);
            ulong genBefore = fs.Superblock.Generation;
            for (int off = 0; off < stream12M.Length; off += 65536)
                fs.WriteAtByIno(f12.SubvolId, f12.Ino, stream12M.AsSpan(off, 65536), off);

            // Must still be buffered (generation unchanged before threshold/flush) AND readable immediately (read-your-own-writes)!
            Assert.Equal(genBefore, fs.Superblock.Generation);
            Assert.Equal((ulong)stream12M.Length, fs.StatByIno(f12.SubvolId, f12.Ino, f12.Name).Size);
            var verifySlice = new byte[65536];
            Assert.Equal(65536, fs.ReadAtByIno(f12.SubvolId, f12.Ino, verifySlice, 5 * 1024 * 1024 + 123, out _));
            Assert.True(verifySlice.AsSpan().SequenceEqual(stream12M.AsSpan(5 * 1024 * 1024 + 123, 65536)));

            // 2. Stream 6 MiB more -> total dirty reaches 18 MiB >= 16 MiB threshold -> automatic COW flush triggers!
            var f6 = fs.CreateFileAndStat("/stream_6m.bin", 0x1A4);
            for (int off = 0; off < stream6M.Length; off += 65536)
                fs.WriteAtByIno(f6.SubvolId, f6.Ino, stream6M.AsSpan(off, 65536), off);
            Assert.True(fs.Superblock.Generation > genBefore, "Expected DirtyFlushThresholdBytes auto-flush to commit");

            // 3. Random 4K + sub-sector overwrites (including two writes in the SAME 4 KiB sector) + SetTimes after write
            var fRand = fs.CreateFileAndStat("/rand_4k.bin", 0x1A4);
            fs.WriteAtByIno(fRand.SubvolId, fRand.Ino, randFile, 0);
            fs.Flush(); // commit baseline, then do buffered random overwrites over committed extents

            var rng = new Random(4242);
            for (int i = 0; i < 120; i++)
            {
                int patchLen = (i % 3 == 0) ? 4096 : rng.Next(17, 5000);
                int off = (i % 3 == 0) ? rng.Next(0, (randFile.Length / 4096) - 1) * 4096 : rng.Next(0, randFile.Length - patchLen);
                var patch = new byte[patchLen];
                rng.NextBytes(patch);
                fs.WriteAtByIno(fRand.SubvolId, fRand.Ino, patch, off);
                Buffer.BlockCopy(patch, 0, randFile, off, patchLen);
            }
            // Two disjoint sub-sector writes inside the SAME 4 KiB sector [0..4096)
            byte[] subA = "SUB_SECTOR_A"u8.ToArray();
            byte[] subB = "SUB_SECTOR_B"u8.ToArray();
            fs.WriteAtByIno(fRand.SubvolId, fRand.Ino, subA, 100);
            fs.WriteAtByIno(fRand.SubvolId, fRand.Ino, subB, 300);
            Buffer.BlockCopy(subA, 0, randFile, 100, subA.Length);
            Buffer.BlockCopy(subB, 0, randFile, 300, subB.Length);

            // SetTimes on dirty file must NOT be clobbered when Flush commits!
            fs.SetTimesByIno(fRand.SubvolId, fRand.Ino, fixedMtime, fixedMtime, fixedMtime);

            // Verify read-your-own-writes across committed + dirty mix BEFORE flush
            byte[] liveRand = fs.ReadFile("/rand_4k.bin");
            Assert.Equal(Sha256Hex(randFile), Sha256Hex(liveRand));

            // 4. Truncate shrink mid-sector + write inside same truncated sector + regrow (buffered!)
            byte[] base20k = Enumerable.Repeat((byte)'Z', 20000).ToArray();
            fs.WriteFile("/trunc_wb.bin", base20k, 0x1A4);
            var fTrunc = fs.Stat("/trunc_wb.bin");
            fs.TruncateByIno(fTrunc.SubvolId, fTrunc.Ino, 5000);
            byte[] midTag = "AFTER_SHRINK"u8.ToArray();
            fs.WriteAtByIno(fTrunc.SubvolId, fTrunc.Ino, midTag, 5100);
            fs.TruncateByIno(fTrunc.SubvolId, fTrunc.Ino, 12000);

            Buffer.BlockCopy(base20k, 0, truncThenWriteExpected, 0, 5000);
            Buffer.BlockCopy(midTag, 0, truncThenWriteExpected, 5100, midTag.Length);
            Assert.Equal(Sha256Hex(truncThenWriteExpected), Sha256Hex(fs.ReadFile("/trunc_wb.bin")));

            // 5. Rename a dirty file + delete a dirty ephemeral file (DeleteOnClose pattern)
            var fMove = fs.CreateFileAndStat("/dirty_before_move.txt", 0x1A4);
            byte[] movePayload = "buffered payload survives rename!"u8.ToArray();
            fs.WriteAtByIno(fMove.SubvolId, fMove.Ino, movePayload, 0);
            fs.Rename("/dirty_before_move.txt", "/dirty_after_move.txt");

            var fEphem = fs.CreateFileAndStat("/ephemeral_dirty.tmp", 0x1A4);
            fs.WriteAtByIno(fEphem.SubvolId, fEphem.Ino, new byte[128 * 1024], 0);
            fs.Remove("/ephemeral_dirty.tmp");

            // 6. Concurrent readers reading dirty + clean files while Flush runs!
            Exception? readerErr = null;
            using var startRead = new ManualResetEventSlim(false);
            var readerTask = Task.Run(() =>
            {
                try
                {
                    startRead.Set();
                    for (int i = 0; i < 40; i++)
                    {
                        byte[] r = fs.ReadFile("/rand_4k.bin");
                        if (!r.AsSpan().SequenceEqual(randFile))
                            throw new Exception("Concurrent reader observed inconsistent rand_4k.bin during flush!");
                        byte[] t = fs.ReadFile("/trunc_wb.bin");
                        if (!t.AsSpan().SequenceEqual(truncThenWriteExpected))
                            throw new Exception("Concurrent reader observed inconsistent trunc_wb.bin during flush!");
                    }
                }
                catch (Exception ex) { readerErr = ex; }
            });
            startRead.Wait();
            fs.Flush();
            await readerTask;
            Assert.Null(readerErr);

            // Verify explicit mtime survived flush
            Assert.Equal(fixedMtime, fs.Stat("/rand_4k.bin").MTime);
            fs.Verify();
        }

        var manifest = new VerifyManifest
        {
            Exact = true,
            Entries =
            [
                new VerifyEntry { Path = "dirty_after_move.txt", Type = "file", Size = 33, Sha256 = Sha256Hex("buffered payload survives rename!"u8) },
                new VerifyEntry { Path = "existing_dir", Type = "dir" },
                new VerifyEntry { Path = "existing_dir/child.txt", Type = "file", Size = 15, Sha256 = Sha256Hex("existing child\n"u8) },
                new VerifyEntry { Path = "init.txt", Type = "file", Size = 15, Sha256 = Sha256Hex("initial readme\n"u8) },
                new VerifyEntry { Path = "rand_4k.bin", Type = "file", Size = (ulong)randFile.Length, Sha256 = Sha256Hex(randFile) },
                new VerifyEntry { Path = "stream_12m.bin", Type = "file", Size = (ulong)stream12M.Length, Sha256 = Sha256Hex(stream12M) },
                new VerifyEntry { Path = "stream_6m.bin", Type = "file", Size = (ulong)stream6M.Length, Sha256 = Sha256Hex(stream6M) },
                new VerifyEntry { Path = "trunc_wb.bin", Type = "file", Size = (ulong)truncThenWriteExpected.Length, Sha256 = Sha256Hex(truncThenWriteExpected) },
            ],
        };
        VerifyWithLinuxOracle(imgPath, manifest, rwProbe: true);
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void BackgroundTimerFlush_AndSyncMode_BothWorkAndPassLinuxOracle()
    {
        // A. Background timer auto-flush
        string bgImg = CopyFixtureToOptTemp("wb_timer", "rw_base_default.img");
        byte[] payload = DeterministicPayload("bg_timer_payload", 128 * 1024);

        using (var dev = BlockDeviceFactory.Open(bgImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = TimeSpan.FromMilliseconds(120),
        }))
        {
            var fi = fs.CreateFileAndStat("/timer_flushed.bin", 0x1A4);
            ulong genAfterCreate = fs.Superblock.Generation;
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);

            var sw = Stopwatch.StartNew();
            while (fs.Superblock.Generation == genAfterCreate && sw.Elapsed < TimeSpan.FromSeconds(5))
                Thread.Sleep(25);
            Assert.True(fs.Superblock.Generation > genAfterCreate, "Background timer did not flush dirty writeback buffer");
        }
        VerifyWithLinuxOracle(bgImg, new VerifyManifest
        {
            Exact = false,
            Entries = [new VerifyEntry { Path = "timer_flushed.bin", Type = "file", Size = (ulong)payload.Length, Sha256 = Sha256Hex(payload) }],
        }, rwProbe: true);

        // B. Strict -sync mode commits immediately on every WriteAt
        string syncImg = CopyFixtureToOptTemp("sync_mode", "rw_base_default.img");
        byte[] syncPayload = DeterministicPayload("sync_mode_payload", 128 * 1024);

        using (var dev = BlockDeviceFactory.Open(syncImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true }))
        {
            var fi = fs.CreateFileAndStat("/sync_file.bin", 0x1A4);
            ulong g0 = fs.Superblock.Generation;
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, syncPayload.AsSpan(0, 65536), 0);
            ulong g1 = fs.Superblock.Generation;
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, syncPayload.AsSpan(65536, 65536), 65536);
            ulong g2 = fs.Superblock.Generation;
            Assert.Equal(g0 + 1, g1);
            Assert.Equal(g1 + 1, g2);
            fs.Verify();
        }
        VerifyWithLinuxOracle(syncImg, new VerifyManifest
        {
            Exact = false,
            Entries = [new VerifyEntry { Path = "sync_file.bin", Type = "file", Size = (ulong)syncPayload.Length, Sha256 = Sha256Hex(syncPayload) }],
        }, rwProbe: true);
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void WinFspHost_O1DirPaginationAndConcurrentHandles_WorkCorrectly()
    {
        string imgPath = Path.Combine(TestPaths.FixturesDir, "default_crc32c.img");
        using var dev = BlockDeviceFactory.Open(imgPath, readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);
        using var host = new WinFspHost(fs, dev, 4096);

        var (resolved, fi, st) = host.ResolveCaseInsensitive(@"\many_files");
        Assert.Equal(WinFspAbi.StatusSuccess, st);
        nint hDir = host.AllocHandle(resolved, fi);

        // Paginate 160 files + "." + ".." in small pages of 13 entries using Marker cursor
        var collected = new List<string>();
        string? marker = null;
        int pages = 0;
        while (true)
        {
            var page = host.ReadDirectoryPageForTest(hDir, marker, maxItemsPerPage: 13, out bool reachedEnd);
            pages++;
            collected.AddRange(page);
            if (reachedEnd) break;
            marker = page[^1];
            Assert.True(pages < 30, "Pagination failed to terminate");
        }

        Assert.Equal(162, collected.Count); // ".", "..", and 160 files
        Assert.Equal(".", collected[0]);
        Assert.Equal("..", collected[1]);
        Assert.Equal(162, collected.Distinct(StringComparer.Ordinal).Count());
        Assert.Equal("file_0000.txt", collected[2]);
        Assert.Equal("file_0159.txt", collected[^1]);

        // Arbitrary mid-directory marker lookup (binary search fallback)
        var tailPage = host.ReadDirectoryPageForTest(hDir, "file_0155.txt", maxItemsPerPage: 20, out bool endTail);
        Assert.True(endTail);
        Assert.Equal(["file_0156.txt", "file_0157.txt", "file_0158.txt", "file_0159.txt"], tailPage);

        // Restart scan (null marker) works cleanly on the same handle
        var firstAgain = host.ReadDirectoryPageForTest(hDir, null, maxItemsPerPage: 3, out bool endFirst);
        Assert.False(endFirst);
        Assert.Equal([".", "..", "file_0000.txt"], firstAgain);

        // Standard WinFsp FileNode model: multiple opens of the same (SubvolId, Ino) reuse the same FileNode context with refcounting!
        var largeFi = fs.Stat("/large_1m.bin");
        nint h1 = host.AllocHandle("/large_1m.bin", largeFi);
        nint h2 = host.AllocHandle("/large_1m.bin", largeFi);
        Assert.Equal(h1, h2);
        Assert.True(host.TryGetHandle(h1, out var node1));
        Assert.Equal(2, node1.RefCount);
        host.FreeHandle(h1);
        Assert.True(host.TryGetHandle(h1, out var nodeAfterOneClose));
        Assert.Equal(1, nodeAfterOneClose.RefCount);
        host.FreeHandle(h2);
        Assert.False(host.TryGetHandle(h1, out _));

        // DetachDeletedNode keeps dying handle valid until Close while allowing fresh FileNode allocation for the inode
        nint hDel = host.AllocHandle("/large_1m.bin", largeFi);
        Assert.True(host.TryGetHandle(hDel, out var delNode));
        host.DetachDeletedNode(delNode);
        Assert.True(host.TryGetHandle(hDel, out _));
        nint hFresh = host.AllocHandle("/large_1m.bin", largeFi);
        Assert.NotEqual(hDel, hFresh);
        host.FreeHandle(hDel);
        host.FreeHandle(hFresh);

        // Multi-threaded concurrent refcounted FileNode alloc/lookup/free on the SAME inode
        Parallel.For(0, 8, worker =>
        {
            for (int i = 0; i < 50; i++)
            {
                nint h = host.AllocHandle("/large_1m.bin", largeFi);
                Assert.True(host.TryGetHandle(h, out var oh));
                Assert.Equal("/large_1m.bin", oh.Path);
                host.FreeHandle(h);
            }
        });
        Assert.False(host.TryGetHandle(hFresh, out _));

        host.FreeHandle(hDir);
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void HotPathReadAtByIno_ZeroHeapAllocationPerSteadyStateRead()
    {
        string imgPath = Path.Combine(TestPaths.FixturesDir, "default_crc32c.img");
        using var dev = BlockDeviceFactory.Open(imgPath, readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);
        var fi = fs.Stat("/large_1m.bin");
        var buf = new byte[4096];

        // Warm caches & JIT
        for (int i = 0; i < 16; i++)
            fs.ReadAtByIno(fi.SubvolId, fi.Ino, buf, i * 4096L, out _);

        long before = GC.GetAllocatedBytesForCurrentThread();
        for (int i = 0; i < 100; i++)
            fs.ReadAtByIno(fi.SubvolId, fi.Ino, buf, (i % 64) * 4096L, out _);
        long allocated = GC.GetAllocatedBytesForCurrentThread() - before;

        // 100 steady-state 4K aligned reads with CRC32C verification should allocate 0 bytes on the heap!
        Assert.Equal(0, allocated);
    }
}
