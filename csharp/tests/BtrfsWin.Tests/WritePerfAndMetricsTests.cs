using System.Buffers.Binary;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class WritePerfAndMetricsTests : IDisposable
{
    private readonly string _tempDir;

    public WritePerfAndMetricsTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "btrfs_win_perf_tests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private string CreateFormattedVhdx(string name, ulong sizeBytes, ushort csumType = BtrfsConstants.CsumTypeBlake2, bool noHoles = true, bool enableWriteLog = false)
    {
        string path = Path.Combine(_tempDir, name);
        VhdxNative.Create(path, sizeBytes, fixedSize: false, overwrite: true);
        var mkfsOpts = MkfsOptions.Default();
        mkfsOpts.CsumType = csumType;
        mkfsOpts.NoHoles = noHoles;
        using var dev = VhdxBlockDevice.Open(path, readOnly: false, new VhdxOpenOptions { EnableWriteLog = enableWriteLog });
        BtrfsMkfs.Format([dev], mkfsOpts);
        dev.Sync();
        return path;
    }

    private static byte[] MakeHighEntropyData(int length, int seed = 1337)
    {
        var buf = new byte[length];
        var rng = new Random(seed);
        rng.NextBytes(buf);
        return buf;
    }

    private static byte[] MakeCompressibleData(int length)
    {
        var buf = new byte[length];
        byte[] pattern = "Btrfs-win transparent Zstd parallel compression test pattern 0123456789 ABCDEFGH!\n"u8.ToArray();
        for (int i = 0; i < length; i++)
            buf[i] = pattern[i % pattern.Length];
        return buf;
    }

    private static List<FileExtent> InspectCommittedExtents(BtrfsFileSystem fs, ulong subvolId, ulong ino)
    {
        var snap = fs.CurrentSnapshot();
        var ri = snap.Subvols[subvolId];
        var list = new List<FileExtent>();
        fs.ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0),
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
            item =>
            {
                list.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                return true;
            });
        return list;
    }

    private static ulong SumExtentNBytes(List<FileExtent> exts)
    {
        ulong sum = 0;
        foreach (var fe in exts)
        {
            if (fe.Type == BtrfsConstants.FileExtentInline) sum += fe.RamBytes;
            else if (fe.Type == BtrfsConstants.FileExtentPrealloc) sum += fe.NumBytes;
            else if (fe.Type == BtrfsConstants.FileExtentReg && fe.DiskBytenr != 0) sum += fe.NumBytes;
        }
        return sum;
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void LocalExtentScan_AndIncrementalNBytes_RemainExactAcrossAppendsSplitsTrimsAndTruncates(bool noHoles)
    {
        string vhdx = CreateFormattedVhdx($"nbytes_noholes_{noHoles}.vhdx", 256UL * 1024 * 1024, BtrfsConstants.CsumTypeCrc32c, noHoles);

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            MaxDataExtentBytes = 64UL * 1024, // force many extents quickly
            DirtyFlushThresholdBytes = 512L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            var fi = fs.CreateFileAndStat("/many_extents.bin", 0x1A4);

            // 1. Start as inline (< 2048 bytes), then promote to regular.
            byte[] expected = new byte[8 * 1024 * 1024];
            var rng = new Random(9001);
            rng.NextBytes(expected);

            fs.WriteAtByIno(fi.SubvolId, fi.Ino, expected.AsSpan(0, 500), 0);
            fs.Flush();
            Assert.Equal(500UL, fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).NBytes);

            // Promote inline -> regular by writing past maxInline.
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, expected.AsSpan(500, 65536 - 500), 500);
            fs.Flush();
            var promotedInfo = fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name);
            Assert.Equal(SumExtentNBytes(InspectCommittedExtents(fs, fi.SubvolId, fi.Ino)), promotedInfo.NBytes);

            // 2. Append 127 more 64 KiB extents sequentially (total 8 MiB = 128 extents) -> should hit AppendFastPathHits!
            long scannedBeforeAppend = Volatile.Read(ref fs.Metrics.ListExtentsItemsScanned);
            for (int off = 65536; off < expected.Length; off += 65536)
            {
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, expected.AsSpan(off, 65536), off);
                if (off % (256 * 1024) == 0)
                    fs.Flush();
            }
            fs.Flush();
            Assert.True(Volatile.Read(ref fs.Metrics.AppendFastPathHits) >= 30);
            Assert.Equal(scannedBeforeAppend, Volatile.Read(ref fs.Metrics.ListExtentsItemsScanned));

            var exts = InspectCommittedExtents(fs, fi.SubvolId, fi.Ino);
            Assert.Equal(128, exts.Count);
            Assert.Equal((ulong)expected.Length, fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).NBytes);

            // 3. Overwrite in the middle (splits extent), left edge, right edge, and multi-extent span -> local scan only!
            long scannedBeforeOverwrite = Volatile.Read(ref fs.Metrics.ListExtentsItemsScanned);
            byte[] patchSplit = MakeHighEntropyData(8192, 101);
            Buffer.BlockCopy(patchSplit, 0, expected, 100 * 65536 + 16384, patchSplit.Length);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, patchSplit, 100 * 65536 + 16384);

            byte[] patchSpan = MakeHighEntropyData(96 * 1024, 102);
            Buffer.BlockCopy(patchSpan, 0, expected, 20 * 65536 + 4096, patchSpan.Length);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, patchSpan, 20 * 65536 + 4096);
            fs.Flush();

            long scannedDuringOverwrite = Volatile.Read(ref fs.Metrics.ListExtentsItemsScanned) - scannedBeforeOverwrite;
            // Local range query touches only the few overlapping extents, NOT all 128 extents!
            Assert.InRange(scannedDuringOverwrite, 1, 20);
            Assert.Equal(SumExtentNBytes(InspectCommittedExtents(fs, fi.SubvolId, fi.Ino)), fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).NBytes);

            // 4. Unaligned shrink truncate, then sparse grow truncate, then hole overwrite!
            ulong shrunkSize = 4 * 1024 * 1024 + 1234;
            fs.TruncateByIno(fi.SubvolId, fi.Ino, shrunkSize);
            fs.Flush();
            Assert.Equal(shrunkSize, fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).Size);
            Assert.Equal(SumExtentNBytes(InspectCommittedExtents(fs, fi.SubvolId, fi.Ino)), fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).NBytes);

            ulong grownSize = 6 * 1024 * 1024;
            fs.TruncateByIno(fi.SubvolId, fi.Ino, grownSize);
            fs.Flush();
            Assert.Equal(grownSize, fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).Size);
            Assert.Equal(SumExtentNBytes(InspectCommittedExtents(fs, fi.SubvolId, fi.Ino)), fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).NBytes);

            // Write into the hole region [5 MiB, 5 MiB + 16 KiB)
            byte[] holeFill = MakeHighEntropyData(16384, 303);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, holeFill, 5 * 1024 * 1024);
            fs.Flush();
            Assert.Equal(SumExtentNBytes(InspectCommittedExtents(fs, fi.SubvolId, fi.Ino)), fs.StatByIno(fi.SubvolId, fi.Ino, fi.Name).NBytes);

            // Verify byte-for-byte content after shrink + grow + hole fill
            byte[] actual = fs.ReadFile("/many_extents.bin");
            Assert.Equal((int)grownSize, actual.Length);
            Assert.True(actual.AsSpan(0, (int)shrunkSize).SequenceEqual(expected.AsSpan(0, (int)shrunkSize)));
            Assert.True(CpuCapabilities.IsAllZero(actual.AsSpan((int)shrunkSize, 5 * 1024 * 1024 - (int)shrunkSize)));
            Assert.True(actual.AsSpan(5 * 1024 * 1024, holeFill.Length).SequenceEqual(holeFill));
            Assert.True(CpuCapabilities.IsAllZero(actual.AsSpan(5 * 1024 * 1024 + holeFill.Length)));
        }

        // Offline check -data validates NBytes, CSUM_TREE, EXTENT_TREE, FST!
        using var roDev = VhdxBlockDevice.Open(vhdx, readOnly: true);
        using var roFs = BtrfsFileSystem.Open(roDev);
        var report = roFs.Check(checkData: true);
        Assert.True(report.Errors == 0, string.Join("\n", report.Findings.Select(i => i.Message)));
    }

    [Fact]
    public void DoubleBufferedAsyncWriteback_SameInodeConcurrentReadWriteTruncate_StaysConsistent()
    {
        string vhdx = CreateFormattedVhdx("async_doublebuf.vhdx", 256UL * 1024 * 1024, BtrfsConstants.CsumTypeBlake2);

        const int totalBytes = 24 * 1024 * 1024;
        byte[] payload = MakeHighEntropyData(totalBytes, 777);

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            DirtyFlushThresholdBytes = 2L * 1024 * 1024,
            DirtyBackpressureBytes = 8L * 1024 * 1024,
            BackgroundFlushInterval = TimeSpan.FromMilliseconds(200),
            Compression = BtrfsConstants.CompressZstd,
        }))
        {
            var fi = fs.CreateFileAndStat("/stream.bin", 0x1A4);
            var readBuf = new byte[65536];

            // Stream 24 MiB to ONE single inode while async background commits overlap,
            // reading back both recent and earlier offsets mid-stream!
            for (int off = 0; off < totalBytes; off += 65536)
            {
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload.AsSpan(off, 65536), off);

                if ((off & 0x3FFFF) == 0) // every 256 KiB, verify read-your-own-writes across committed + flushing + dirty!
                {
                    int n = fs.ReadAtByIno(fi.SubvolId, fi.Ino, readBuf, off, out _);
                    Assert.Equal(65536, n);
                    Assert.True(readBuf.AsSpan().SequenceEqual(payload.AsSpan(off, 65536)));
                    if (off >= 3 * 1024 * 1024)
                    {
                        int earlierOff = off - 3 * 1024 * 1024;
                        int n2 = fs.ReadAtByIno(fi.SubvolId, fi.Ino, readBuf, earlierOff, out _);
                        Assert.Equal(65536, n2);
                        Assert.True(readBuf.AsSpan().SequenceEqual(payload.AsSpan(earlierOff, 65536)));
                    }
                }
            }

            // Also test truncate-while-flushing + write beyond truncated point on a second file!
            var fi2 = fs.CreateFileAndStat("/trunc_race.bin", 0x1A4);
            byte[] partA = new byte[3 * 1024 * 1024];
            Array.Fill(partA, (byte)0xAA);
            fs.WriteAtByIno(fi2.SubvolId, fi2.Ino, partA, 0); // triggers async threshold flush!
            fs.TruncateByIno(fi2.SubvolId, fi2.Ino, 5000);
            byte[] partB = new byte[2000];
            Array.Fill(partB, (byte)0xBB);
            fs.WriteAtByIno(fi2.SubvolId, fi2.Ino, partB, 8000);

            // Read BEFORE explicit Flush: [0..5000) == 0xAA, [5000..8000) == 0x00, [8000..10000) == 0xBB!
            byte[] liveTrunc = fs.ReadFile("/trunc_race.bin");
            Assert.Equal(10000, liveTrunc.Length);
            Assert.True(liveTrunc.AsSpan(0, 5000).SequenceEqual(partA.AsSpan(0, 5000)));
            Assert.True(CpuCapabilities.IsAllZero(liveTrunc.AsSpan(5000, 3000)));
            Assert.True(liveTrunc.AsSpan(8000, 2000).SequenceEqual(partB));

            fs.Flush();
            Assert.True(Volatile.Read(ref fs.Metrics.TriggerThreshold) > 0);
        }

        // Reopen RO: verify offline integrity + exact data for both files!
        using var roDev = VhdxBlockDevice.Open(vhdx, readOnly: true);
        using var roFs = BtrfsFileSystem.Open(roDev);
        var check = roFs.Check(checkData: true);
        Assert.True(check.Errors == 0, string.Join("\n", check.Findings.Select(i => i.Message)));

        byte[] readBack = roFs.ReadFile("/stream.bin");
        Assert.Equal(totalBytes, readBack.Length);
        Assert.True(readBack.AsSpan().SequenceEqual(payload));

        byte[] readBack2 = roFs.ReadFile("/trunc_race.bin");
        Assert.Equal(10000, readBack2.Length);
        for (int i = 0; i < 5000; i++) Assert.Equal((byte)0xAA, readBack2[i]);
        for (int i = 5000; i < 8000; i++) Assert.Equal((byte)0x00, readBack2[i]);
        for (int i = 8000; i < 10000; i++) Assert.Equal((byte)0xBB, readBack2[i]);
    }

    [Fact]
    public void CompressionHeuristic_IncompressibleCoalescesTo8MiB_AndMixedCompressesInParallel()
    {
        string vhdx = CreateFormattedVhdx("comp_coalesce.vhdx", 256UL * 1024 * 1024, BtrfsConstants.CsumTypeBlake2);

        byte[] random16M = MakeHighEntropyData(16 * 1024 * 1024, 4242);
        byte[] mixed8M = new byte[8 * 1024 * 1024];
        Buffer.BlockCopy(MakeCompressibleData(2 * 1024 * 1024), 0, mixed8M, 0, 2 * 1024 * 1024);
        Buffer.BlockCopy(MakeHighEntropyData(4 * 1024 * 1024, 5151), 0, mixed8M, 2 * 1024 * 1024, 4 * 1024 * 1024);
        // last 2 MiB stays all-zero (highly compressible!)

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            Compression = BtrfsConstants.CompressZstd,
            DirtyFlushThresholdBytes = 32L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            // 1. 16 MiB incompressible data: heuristic skips Zstd and coalesces into 2 x 8 MiB uncompressed extents!
            var fRand = fs.CreateFileAndStat("/incompressible.vhd", 0x1A4);
            for (int off = 0; off < random16M.Length; off += 256 * 1024)
                fs.WriteAtByIno(fRand.SubvolId, fRand.Ino, random16M.AsSpan(off, 256 * 1024), off);
            fs.Flush();

            var randExts = InspectCommittedExtents(fs, fRand.SubvolId, fRand.Ino);
            Assert.Equal(2, randExts.Count);
            Assert.All(randExts, fe =>
            {
                Assert.Equal(BtrfsConstants.CompressNone, fe.Compression);
                Assert.Equal(8UL * 1024 * 1024, fe.NumBytes);
            });
            Assert.Equal(128, Volatile.Read(ref fs.Metrics.CompressHeuristicSkips));
            Assert.Equal(0, Volatile.Read(ref fs.Metrics.CompressAttempts));

            // 2. 8 MiB mixed data: 2 MiB text (16 compressed) + 4 MiB random (1 coalesced 4 MiB uncompressed!) + 2 MiB zeros (16 compressed) = 33 extents total!
            var fMix = fs.CreateFileAndStat("/mixed.vhd", 0x1A4);
            fs.WriteAtByIno(fMix.SubvolId, fMix.Ino, mixed8M, 0);
            fs.Flush();

            var mixExts = InspectCommittedExtents(fs, fMix.SubvolId, fMix.Ino);
            Assert.Equal(33, mixExts.Count);
            var uncompMid = mixExts.Single(fe => fe.Compression == BtrfsConstants.CompressNone);
            Assert.Equal(2UL * 1024 * 1024, uncompMid.FileOffset);
            Assert.Equal(4UL * 1024 * 1024, uncompMid.NumBytes);
            Assert.Equal(32, Volatile.Read(ref fs.Metrics.CompressHits));
            Assert.True(Volatile.Read(ref fs.Metrics.CompressOutBytes) < Volatile.Read(ref fs.Metrics.CompressInBytes) / 4);
        }

        // Reopen RO, run check -data, and verify byte-for-byte content!
        using var roDev = VhdxBlockDevice.Open(vhdx, readOnly: true);
        using var roFs = BtrfsFileSystem.Open(roDev);
        var check = roFs.Check(checkData: true);
        Assert.True(check.Errors == 0, string.Join("\n", check.Findings.Select(i => i.Message)));

        Assert.True(roFs.ReadFile("/incompressible.vhd").AsSpan().SequenceEqual(random16M));
        Assert.True(roFs.ReadFile("/mixed.vhd").AsSpan().SequenceEqual(mixed8M));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void VhdxDeferredBatPublishing_BatchesFlushesOnSync_AndPreservesCrashSafety(bool enableWriteLog)
    {
        string vhdx = Path.Combine(_tempDir, $"vhdx_bat_log_{enableWriteLog}.vhdx");
        VhdxNative.Create(vhdx, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);

        byte[][] blocks = new byte[4][];
        for (int b = 0; b < 4; b++)
            blocks[b] = MakeHighEntropyData(4096, 800 + b);

        long blkSize;
        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = enableWriteLog }))
        {
            blkSize = (long)dev.BlockSize;
            for (int b = 0; b < 4; b++)
                dev.WriteAt(blocks[b], b * blkSize);

            // Before Sync(): all 4 BAT entries are deferred (on-disk BAT still NotPresent -> crash-safe!)
            Assert.Equal(4, dev.PendingBatCount);
            Assert.Equal(4, Volatile.Read(ref dev.Metrics.BlocksAllocated));
            Assert.Equal(0, Volatile.Read(ref dev.Metrics.BatBatchFlushes));

            // Crash-safety proof (not just counter check): copy the host VHDX BEFORE Sync() and reopen RO;
            // all 4 unpublished blocks MUST read clean zeros (on-disk BAT still NotPresent!).
            string preSyncCrashCopy = Path.Combine(_tempDir, $"vhdx_bat_presync_{enableWriteLog}.vhdx");
            using (var srcFs = new FileStream(vhdx, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var dstFs = new FileStream(preSyncCrashCopy, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                srcFs.CopyTo(dstFs);
            }
            using (var crashRo = VhdxBlockDevice.Open(preSyncCrashCopy, readOnly: true))
            {
                byte[] crashProbe = new byte[4096];
                for (int b = 0; b < 4; b++)
                {
                    crashRo.ReadAt(crashProbe, b * blkSize);
                    Assert.True(CpuCapabilities.IsAllZero(crashProbe), $"Block {b} leaked into on-disk BAT before Sync()!");
                }
            }

            // In-process reads see newly written data immediately.
            byte[] probe = new byte[4096];
            for (int b = 0; b < 4; b++)
            {
                dev.ReadAt(probe, b * blkSize);
                Assert.True(probe.AsSpan().SequenceEqual(blocks[b]));
            }

            // Sync() publishes ALL 4 BAT entries in ONE batch!
            dev.Sync();
            Assert.Equal(0, dev.PendingBatCount);
            Assert.Equal(1, Volatile.Read(ref dev.Metrics.BatBatchFlushes));
            Assert.Equal(4, Volatile.Read(ref dev.Metrics.BatEntriesPublished));
        }

        // Reopen RO and verify all 4 blocks persisted cleanly!
        using var ro = VhdxBlockDevice.Open(vhdx, readOnly: true);
        Assert.Equal(0, ro.ReplayedLogEntries);
        byte[] got = new byte[4096];
        for (int b = 0; b < 4; b++)
        {
            ro.ReadAt(got, b * blkSize);
            Assert.True(got.AsSpan().SequenceEqual(blocks[b]));
        }
    }

    [Fact]
    public void MetricsSnapshotJson_ContainsAllSectionsAndValidCounters()
    {
        string vhdx = CreateFormattedVhdx("metrics_json.vhdx", 128UL * 1024 * 1024, BtrfsConstants.CsumTypeBlake2);
        string metricsPath = Path.Combine(_tempDir, "metrics.json");

        using var devs = DeviceSet.Open(vhdx, readOnly: false);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions
        {
            SyncMode = false,
            Compression = BtrfsConstants.CompressZstd,
            DirtyFlushThresholdBytes = 8L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var winFspMetrics = new WinFspMetrics();
        Interlocked.Increment(ref winFspMetrics.WriteCalls);
        Interlocked.Add(ref winFspMetrics.WriteBytes, 1024 * 1024);
        winFspMetrics.RecordWriteSizeBucket(1024 * 1024);
        Interlocked.Add(ref winFspMetrics.CaseCacheHits, 42);
        Interlocked.Add(ref winFspMetrics.CaseCacheMisses, 3);
        Interlocked.Add(ref winFspMetrics.CaseCacheDirScans, 3);
        Volatile.Write(ref winFspMetrics.CaseCacheEntries, 128);

        var fi = fs.CreateFileAndStat("/probe.bin", 0x1A4);
        fs.WriteAtByIno(fi.SubvolId, fi.Ino, MakeCompressibleData(2 * 1024 * 1024), 0);
        fs.Flush();

        BtrfsMetrics.WriteSnapshotToFileAtomic(metricsPath, fs, devs, winFspMetrics);
        Assert.True(File.Exists(metricsPath));

        using var doc = JsonDocument.Parse(File.ReadAllBytes(metricsPath));
        var root = doc.RootElement;
        Assert.True(root.GetProperty("generation").GetUInt64() > 0);
        var wf = root.GetProperty("winfsp");
        Assert.Equal(1, wf.GetProperty("cb_write_calls").GetInt64());
        Assert.Equal(1, wf.GetProperty("write_size_buckets").GetProperty("le_1m").GetInt64());
        Assert.Equal(42, wf.GetProperty("case_cache_hits").GetInt64());
        Assert.Equal(3, wf.GetProperty("case_cache_misses").GetInt64());
        Assert.Equal(3, wf.GetProperty("case_cache_dir_scans").GetInt64());
        Assert.Equal(128, wf.GetProperty("case_cache_entries").GetInt64());
        Assert.True(root.GetProperty("writeback").GetProperty("commits_total").GetInt64() >= 1);
        Assert.True(root.GetProperty("commit").GetProperty("compress_hits").GetInt64() > 0);
        Assert.True(root.GetProperty("commit").GetProperty("data_write_bytes").GetInt64() > 0);
        Assert.True(root.GetProperty("commit").GetProperty("btree_csum_items_total").GetInt64() > 0);
        Assert.True(root.GetProperty("vhdx").GetProperty("sync_calls").GetInt64() >= 1);
        Assert.True(root.GetProperty("node_cache").GetProperty("capacity").GetInt32() == 16384);
        var gc = root.GetProperty("gc");
        Assert.True(gc.GetProperty("heap_bytes").GetInt64() > 0);
        Assert.True(gc.GetProperty("committed_bytes").GetInt64() >= 0);
    }

    [Fact]
    public unsafe void CaseCache_LargeDirectoryCreateAndLookup_ConstantScansAndBoundedLru()
    {
        string vhdx = CreateFormattedVhdx("case_cache_large.vhdx", 256UL * 1024 * 1024, BtrfsConstants.CsumTypeCrc32c);
        const int fileCount = 2500;

        using var dev = VhdxBlockDevice.Open(vhdx, readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });
        fs.Mkdir("/bigdir");

        // Exception-free TryStat sanity checks
        Assert.True(fs.TryStat("/bigdir", out var dirFi));
        Assert.True(dirFi.IsDir);
        Assert.False(fs.TryStat("/bigdir/missing.txt", out _, out var errKind));
        Assert.Equal(BtrfsErrorKind.NotFound, errKind);

        using var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize, caseSensitive: false);

        // Simulate Windows bulk file creation: ResolveCaseInsensitive miss (GetSecurityByName) + HandleCreateEx!
        for (int i = 0; i < fileCount; i++)
        {
            string winPath = $@"\bigdir\file_{i:D4}.txt";
            var (_, _, preSt) = host.ResolveCaseInsensitive(winPath);
            Assert.Equal(WinFspAbi.StatusObjectNameNotFound, preSt);

            uint createSt = host.HandleCreateEx(winPath, 0, WinFspAbi.FileAttributeArchive, ReadOnlySpan<byte>.Empty, out nint ctx);
            Assert.Equal(WinFspAbi.StatusSuccess, createSt);
            host.FreeHandle(ctx);
        }

        // Only 1 directory scan for the entire 2,500-file bulk create!
        Assert.Equal(1, Volatile.Read(ref host.Metrics.CaseCacheDirScans));
        Assert.Equal(fileCount - 1, Volatile.Read(ref host.Metrics.CaseCacheHits));
        Assert.Equal(fileCount, Volatile.Read(ref host.Metrics.CaseCacheEntries));

        // Case-insensitive queries hit cache with zero additional directory scans!
        long scansBeforeCi = Volatile.Read(ref host.Metrics.CaseCacheDirScans);
        for (int i = 0; i < fileCount; i += 25)
        {
            var (resolved, fi, st) = host.ResolveCaseInsensitive($@"\bigdir\FILE_{i:D4}.TXT");
            Assert.Equal(WinFspAbi.StatusSuccess, st);
            Assert.Equal($"/bigdir/file_{i:D4}.txt", resolved);
            Assert.Equal($"file_{i:D4}.txt", fi.Name);
        }
        Assert.Equal(scansBeforeCi, Volatile.Read(ref host.Metrics.CaseCacheDirScans));

        // Verify bounded LRU eviction with small maxDirs = 2 across 4 directories.
        using var smallHost = new WinFspHost(fs, dev, fs.Superblock.SectorSize, caseSensitive: false, caseCacheMaxDirs: 2, caseCacheMaxEntries: 100);
        for (int d = 0; d < 4; d++)
        {
            fs.Mkdir($"/lru_{d}");
            fs.CreateFile($"/lru_{d}/Item_{d}.txt");
            var (res, _, st) = smallHost.ResolveCaseInsensitive($@"\lru_{d}\item_{d}.txt");
            Assert.Equal(WinFspAbi.StatusSuccess, st);
            Assert.Equal($"/lru_{d}/Item_{d}.txt", res);
        }
        Assert.True(smallHost._caseCache.CachedDirCount <= 2);
        Assert.Equal(2, Volatile.Read(ref smallHost.Metrics.CaseCacheEntries));
    }

    [Fact]
    public unsafe void CaseCache_CollisionsRenameDeleteAndExternalSubvolInvalidation_StayConsistent()
    {
        string vhdx = CreateFormattedVhdx("case_cache_consistency.vhdx", 256UL * 1024 * 1024, BtrfsConstants.CsumTypeCrc32c);

        using var dev = VhdxBlockDevice.Open(vhdx, readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });
        fs.Mkdir("/col");
        // Create 3 case-colliding names directly in Btrfs!
        fs.CreateFile("/col/Foo");
        fs.CreateFile("/col/foo");
        fs.CreateFile("/col/fOo");

        using var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize, caseSensitive: false);

        // Warm cache via case-insensitive miss ("FOO" is not exact, triggers 1 dir scan).
        var (r1, _, st1) = host.ResolveCaseInsensitive(@"\col\FOO");
        Assert.Equal(WinFspAbi.StatusSuccess, st1);
        Assert.Equal("/col/Foo", r1);
        Assert.Equal(1, Volatile.Read(ref host.Metrics.CaseCacheDirScans));

        // Delete "Foo" through WinFsp -> "FOO" and "Foo" must now resolve to surviving collision "foo" with 0 rescans!
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleOpen(@"\col\Foo", 0, out nint fooCtx));
        host.HandleCleanupDelete(fooCtx, @"\col\Foo");
        host.FreeHandle(fooCtx);

        var (r2, _, st2) = host.ResolveCaseInsensitive(@"\col\FOO");
        Assert.Equal(WinFspAbi.StatusSuccess, st2);
        Assert.Equal("/col/foo", r2);
        Assert.Equal(1, Volatile.Read(ref host.Metrics.CaseCacheDirScans));

        // Rename "foo" -> "Bar" -> "FOO" must resolve to remaining "fOo", and "bar" must resolve to "Bar" with 0 rescans!
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleOpen(@"\col\foo", 0, out nint lowerCtx));
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleRename(lowerCtx, @"\col\foo", @"\col\Bar", replaceIfExists: false));
        host.FreeHandle(lowerCtx);

        var (r3, _, st3) = host.ResolveCaseInsensitive(@"\col\FOO");
        Assert.Equal(WinFspAbi.StatusSuccess, st3);
        Assert.Equal("/col/fOo", r3);

        var (rBar, _, stBar) = host.ResolveCaseInsensitive(@"\col\bar");
        Assert.Equal(WinFspAbi.StatusSuccess, stBar);
        Assert.Equal("/col/Bar", rBar);
        Assert.Equal(1, Volatile.Read(ref host.Metrics.CaseCacheDirScans));

        // Delete final collision "fOo" -> "FOO" must now return StatusObjectNameNotFound with 0 rescans!
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleOpen(@"\col\fOo", 0, out nint mixedCtx));
        host.HandleCleanupDelete(mixedCtx, @"\col\fOo");
        host.FreeHandle(mixedCtx);

        var (_, _, stGone) = host.ResolveCaseInsensitive(@"\col\FOO");
        Assert.Equal(WinFspAbi.StatusObjectNameNotFound, stGone);
        Assert.Equal(1, Volatile.Read(ref host.Metrics.CaseCacheDirScans));

        // External mutation bypassing WinFspHost (direct fs.CreateFile) -> DirStamp invalidates cache automatically!
        fs.CreateFile("/col/ExternalAdded.dat");
        var (rExt, _, stExt) = host.ResolveCaseInsensitive(@"\col\externaladded.dat");
        Assert.Equal(WinFspAbi.StatusSuccess, stExt);
        Assert.Equal("/col/ExternalAdded.dat", rExt);
        Assert.Equal(2, Volatile.Read(ref host.Metrics.CaseCacheDirScans));

        // External subvolume creation + deletion in /col -> DirStamp invalidates cache both times!
        fs.CreateSubvolume("/col/SubVolChild");
        var (rSv, svFi, stSv) = host.ResolveCaseInsensitive(@"\col\subvolchild");
        Assert.Equal(WinFspAbi.StatusSuccess, stSv);
        Assert.Equal("/col/SubVolChild", rSv);
        Assert.True(svFi.IsDir);

        fs.DeleteSubvolume("/col/SubVolChild");
        var (_, _, stSvGone) = host.ResolveCaseInsensitive(@"\col\subvolchild");
        Assert.Equal(WinFspAbi.StatusObjectNameNotFound, stSvGone);
    }

    [Fact]
    public void StagedMetadataBatch_LargeBatchWithOpUndoRollbacks_RemainsConsistentAndCheckClean()
    {
        string vhdx = CreateFormattedVhdx("staged_large_undo.vhdx", 256UL * 1024 * 1024, BtrfsConstants.CsumTypeBlake2);
        const int fileCount = 1500;

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
            StagedMetaMaxOps = 4096,
            StagedMetaMaxDirtyNodes = 512,
            StagedMetaMaxDelayedRefs = 2048,
        }))
        {
            fs.Mkdir("/batch");
            fs.Mkdir("/batch/nonempty");
            fs.CreateFile("/batch/nonempty/keep.txt");

            for (int i = 0; i < fileCount; i++)
            {
                string p = $"/batch/f_{i:D4}.txt";
                var fi = fs.CreateFileAndStat(p);
                Assert.Equal($"f_{i:D4}.txt", fi.Name);

                // Periodically inject failing metadata ops mid-batch to exercise incremental OpUndo rollback!
                if (i % 150 == 50)
                {
                    var dupEx = Assert.Throws<BtrfsException>(() => fs.CreateFile(p));
                    Assert.Equal(BtrfsErrorKind.AlreadyExists, dupEx.Kind);

                    var notEmptyEx = Assert.Throws<BtrfsException>(() => fs.Remove("/batch/nonempty"));
                    Assert.Equal(BtrfsErrorKind.NotEmpty, notEmptyEx.Kind);

                    var notFoundEx = Assert.Throws<BtrfsException>(() => fs.Rename("/batch/does_not_exist", "/batch/x"));
                    Assert.Equal(BtrfsErrorKind.NotFound, notFoundEx.Kind);
                }
            }

            // All 1,500 files staged in ONE transaction with zero premature StagedMeta commits!
            Assert.Equal(0, Volatile.Read(ref fs.Metrics.TriggerStagedMeta));
            Assert.Equal(0, Volatile.Read(ref fs.Metrics.CommitsTotal));

            // Verify live staged snapshot sees all files via StagedNodeMap before Flush!
            Assert.True(fs.TryStat("/batch/f_0000.txt", out _));
            Assert.True(fs.TryStat($"/batch/f_{fileCount - 1:D4}.txt", out _));
            Assert.True(fs.TryStat("/batch/nonempty/keep.txt", out _));

            fs.Flush();
            Assert.Equal(1, Volatile.Read(ref fs.Metrics.CommitsTotal));
        }

        using var roDev = VhdxBlockDevice.Open(vhdx, readOnly: true);
        using var roFs = BtrfsFileSystem.Open(roDev);
        var report = roFs.Check(checkData: true);
        Assert.True(report.Errors == 0, string.Join("\n", report.Findings.Select(f => f.Message)));
        Assert.Equal(fileCount + 1, roFs.ReadDir("/batch").Count);
    }

    [Fact]
    public void LiveUpgradeMountConfig_FlushIntervalAndDirtyMb_BackwardCompatibleSerialization()
    {
        // Old payload JSON without flushIntervalMs / dirtyMb must deserialize cleanly to 0 (engine defaults).
        string legacyJson = """
            {"protocolVersion":1,"oldPid":1234,"volumeHandle":10,"mountHandle":20,"volumeName":"v","mountPoint":"D:","volumeLabel":"Btrfs","nextHandleId":1,"handles":[],"config":{"deviceSpec":"disk.vhdx","mountPoint":"D:","metricsIntervalSec":5},"simulateTakeoverFailure":false}
            """;
        var legacy = WinFspLiveUpgrade.DeserializePayload(legacyJson);
        Assert.Equal(0, legacy.Config.FlushIntervalMs);
        Assert.Equal(0, legacy.Config.DirtyMb);

        // New payload preserves custom FlushIntervalMs and DirtyMb cleanly.
        legacy.Config.FlushIntervalMs = 5000;
        legacy.Config.DirtyMb = 96;
        string roundTripJson = WinFspLiveUpgrade.SerializePayload(legacy);
        var roundTrip = WinFspLiveUpgrade.DeserializePayload(roundTripJson);
        Assert.Equal(5000, roundTrip.Config.FlushIntervalMs);
        Assert.Equal(96, roundTrip.Config.DirtyMb);
    }

    [Fact]
    public void SpaceAllocator_FreeSpaceTree_ExtentAndBitmap_MatchesExtentTree_AndFallsBackSafelyOnAnomaly()
    {
        string vhdx = CreateFormattedVhdx("fst_alloc_parity.vhdx", 512UL * 1024 * 1024, BtrfsConstants.CsumTypeCrc32c);
        string eventLogPath = Path.Combine(_tempDir, "fst_alloc_events.jsonl");

        // 1. Create fragmented DATA/METADATA BGs + an empty BG (allocated chunk with 0 used).
        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            byte[] block = MakeHighEntropyData(32 * 1024, 555);
            for (int i = 0; i < 120; i++)
            {
                var fi = fs.CreateFileAndStat($"/f_{i:D3}.bin");
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, block, 0);
            }
            fs.Flush();

            // Delete alternating files to create dozens of fragmented free intervals.
            for (int i = 0; i < 120; i += 2)
                fs.Remove($"/f_{i:D3}.bin");
            fs.Flush();

            // Allocate an extra empty DATA chunk so we test empty BG (1 free interval == full BG, Used == 0).
            var allocTmp = SpaceAllocator.Create(fs, fs.CurrentSnapshot());
            var txEmpty = new BtrfsTransaction(fs, fs.CurrentSnapshot(), allocTmp);
            txEmpty.AllocateNewChunk(BtrfsConstants.BlockGroupData);
            _ = txEmpty.Commit(syncToDisk: true);
        }

        // 2. Reopen and verify FST-backed SpaceAllocator matches EXTENT_TREE scan byte-for-byte on EVERY BG!
        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        {
            var evLog = new BtrfsEventLog(eventLogPath, throttleInterval: TimeSpan.Zero);
            using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { EventLog = evLog });
            var snap = fs.CurrentSnapshot();

            var fromFst = SpaceAllocator.Create(fs, snap);
            Assert.Equal("free_space_tree", Volatile.Read(ref fs.Metrics.SpaceAllocSource));
            Assert.Equal(fromFst.Groups.Count, Volatile.Read(ref fs.Metrics.SpaceAllocBgCount));
            Assert.True(Volatile.Read(ref fs.Metrics.SpaceAllocNodesRead) >= 1);

            var fromExtent = SpaceAllocator.CreateFromExtentTree(fs, snap, out long extentNodesRead);
            Assert.True(extentNodesRead >= 1);
            AssertAllocatorsIdentical(fromExtent, fromFst);

            // 3. Rewrite one fragmented DATA BG in FREE_SPACE_TREE into multi-item FREE_SPACE_BITMAP format
            //    (splitting across two bitmap items so cross-boundary run merging is exercised) AND rewrite another BG as 100%-full synthetic check.
            var fragBg = fromFst.Groups.First(g => (g.Item.Flags & BtrfsConstants.BlockGroupData) != 0 && g.Allocated.Count >= 10);
            var origFree = SpaceAllocator.FreeSpaceIntervals(fragBg);
            ulong sectorSize = snap.Sb.SectorSize;
            ulong bgStart = fragBg.Item.Start;
            ulong bgLen = fragBg.Item.Length;

            // Split bitmap into two halves aligned to 8 * sectorSize so a free run crossing the midpoint must merge cleanly!
            ulong halfLen = ((bgLen / 2) / (sectorSize * 8)) * (sectorSize * 8);
            byte[] BuildBitmap(ulong rangeStart, ulong rangeLen)
            {
                ulong sectors = rangeLen / sectorSize;
                byte[] bm = new byte[(sectors + 7) / 8];
                foreach (var fv in origFree)
                {
                    ulong ovStart = Math.Max(fv.Start, rangeStart);
                    ulong ovEnd = Math.Min(fv.End, rangeStart + rangeLen);
                    for (ulong p = ovStart; p < ovEnd; p += sectorSize)
                    {
                        ulong bit = (p - rangeStart) / sectorSize;
                        bm[(int)(bit >> 3)] |= (byte)(1 << (int)(bit & 7));
                    }
                }
                return bm;
            }

            byte[] bm1 = BuildBitmap(bgStart, halfLen);
            byte[] bm2 = BuildBitmap(bgStart + halfLen, bgLen - halfLen);

            // Commit FST bitmap representation directly to disk (preserving EXTENT_TREE untouched).
            var txBm = new BtrfsTransaction(fs, snap, fromFst);
            var fstTree = txBm.Tree(BtrfsConstants.FreeSpaceTreeObjectId);
            var delKeys = new List<DiskKey>();
            fstTree.ScanRange(
                new DiskKey(bgStart, 0, 0),
                new DiskKey(bgStart + bgLen - 1, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type is BtrfsConstants.FreeSpaceInfoKey or BtrfsConstants.FreeSpaceExtentKey or BtrfsConstants.FreeSpaceBitmapKey)
                        delKeys.Add(item.Key);
                    return true;
                });
            foreach (var dk in delKeys)
                fstTree.Delete(dk);
            fstTree.Put(
                new DiskKey(bgStart, BtrfsConstants.FreeSpaceInfoKey, bgLen),
                new FreeSpaceInfo((uint)origFree.Count, BtrfsConstants.FreeSpaceUsingBitmaps).Marshal());
            fstTree.Put(new DiskKey(bgStart, BtrfsConstants.FreeSpaceBitmapKey, halfLen), bm1);
            fstTree.Put(new DiskKey(bgStart + halfLen, BtrfsConstants.FreeSpaceBitmapKey, bgLen - halfLen), bm2);
            // Note: do NOT mark fragBg.Dirty so Commit doesn't rewrite our custom bitmap back into extent format!
            fragBg.Dirty = false;
            var snapBm = txBm.Commit(syncToDisk: true);

            // Verify SpaceAllocator.Create decodes FREE_SPACE_BITMAP accurately and matches EXTENT_TREE byte-for-byte!
            var allocFromBm = SpaceAllocator.Create(fs, snapBm);
            Assert.Equal("free_space_tree", Volatile.Read(ref fs.Metrics.SpaceAllocSource));
            var allocFromExt2 = SpaceAllocator.CreateFromExtentTree(fs, snapBm, out _);
            AssertAllocatorsIdentical(allocFromExt2, allocFromBm);

            // 3b. Also verify 100%-full BG representation (0 free extents, ExtentCount=0, Used==Length):
            //     reserve all free space in the empty DATA BG inside a synthetic snapshot check.
            var emptyBg = allocFromBm.Groups.Last(g => (g.Item.Flags & BtrfsConstants.BlockGroupData) != 0 && g.Item.Used == 0);
            var txFull = new BtrfsTransaction(fs, snapBm, allocFromBm);
            ulong fullStart = emptyBg.Item.Start;
            ulong fullLen = emptyBg.Item.Length;
            Assert.True(allocFromBm.TryReserveExactRange(fullStart, fullLen));
            var fullFst = txFull.Tree(BtrfsConstants.FreeSpaceTreeObjectId);
            var fullDel = new List<DiskKey>();
            fullFst.ScanRange(
                new DiskKey(fullStart, 0, 0),
                new DiskKey(fullStart + fullLen - 1, byte.MaxValue, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type is BtrfsConstants.FreeSpaceInfoKey or BtrfsConstants.FreeSpaceExtentKey or BtrfsConstants.FreeSpaceBitmapKey)
                        fullDel.Add(item.Key);
                    return true;
                });
            foreach (var dk in fullDel) fullFst.Delete(dk);
            fullFst.Put(new DiskKey(fullStart, BtrfsConstants.FreeSpaceInfoKey, fullLen), new FreeSpaceInfo(0, 0).Marshal());
            // Also record matching full-BG extent in EXTENT_TREE so CreateFromExtentTree agrees with FST!
            txFull.QueueDataRefAdd(fullStart, fullLen, BtrfsConstants.FsTreeObjectId, 256, 0);
            var snapFull = txFull.Commit(syncToDisk: true);

            var allocFromFull = SpaceAllocator.Create(fs, snapFull);
            Assert.Equal("free_space_tree", Volatile.Read(ref fs.Metrics.SpaceAllocSource));
            var fullBgState = allocFromFull.FindBg(fullStart);
            Assert.NotNull(fullBgState);
            Assert.Equal(fullLen, fullBgState!.Item.Used);
            Assert.Single(fullBgState.Allocated);
            Assert.Equal(new ByteInterval(fullStart, fullStart + fullLen), fullBgState.Allocated[0]);
            var allocFromExtFull = SpaceAllocator.CreateFromExtentTree(fs, snapFull, out _);
            AssertAllocatorsIdentical(allocFromExtFull, allocFromFull);

            // 4. Corrupt FREE_SPACE_INFO.ExtentCount for fragBg and verify safe fallback to EXTENT_TREE + event log!
            var txBad = new BtrfsTransaction(fs, snapFull, allocFromFull);
            var fstBad = txBad.Tree(BtrfsConstants.FreeSpaceTreeObjectId);
            fstBad.Put(
                new DiskKey(bgStart, BtrfsConstants.FreeSpaceInfoKey, bgLen),
                new FreeSpaceInfo((uint)origFree.Count + 99u, BtrfsConstants.FreeSpaceUsingBitmaps).Marshal());
            allocFromFull.FindBg(bgStart)!.Dirty = false;
            var snapBad = txBad.Commit(syncToDisk: true);

            var allocFallback = SpaceAllocator.Create(fs, snapBad);
            Assert.Equal("extent_tree_fallback", Volatile.Read(ref fs.Metrics.SpaceAllocSource));
            var allocFromExt3 = SpaceAllocator.CreateFromExtentTree(fs, snapBad, out _);
            AssertAllocatorsIdentical(allocFromExt3, allocFallback);
        }

        // Verify JSONL event log recorded both normal FST init and fallback event with reason.
        string[] lines = File.ReadAllLines(eventLogPath);
        var initEvents = lines
            .Select(l => JsonDocument.Parse(l).RootElement.Clone())
            .Where(e => e.GetProperty("event").GetString() == "space_allocator_initialized")
            .ToList();
        Assert.Contains(initEvents, e => e.GetProperty("source").GetString() == "free_space_tree" && !e.GetProperty("fallback").GetBoolean());
        Assert.Contains(initEvents, e =>
            e.GetProperty("source").GetString() == "extent_tree_fallback" &&
            e.GetProperty("fallback").GetBoolean() &&
            !string.IsNullOrEmpty(e.GetProperty("fallback_reason").GetString()));
    }

    private static void AssertAllocatorsIdentical(SpaceAllocator expected, SpaceAllocator actual)
    {
        Assert.Equal(expected.Groups.Count, actual.Groups.Count);
        for (int i = 0; i < expected.Groups.Count; i++)
        {
            var e = expected.Groups[i];
            var a = actual.Groups[i];
            Assert.Equal(e.Item.Start, a.Item.Start);
            Assert.Equal(e.Item.Length, a.Item.Length);
            Assert.Equal(e.Item.Used, a.Item.Used);
            Assert.Equal(e.HintCursor, a.HintCursor);
            Assert.Equal(e.Allocated.Count, a.Allocated.Count);
            for (int j = 0; j < e.Allocated.Count; j++)
                Assert.Equal(e.Allocated[j], a.Allocated[j]);
        }
    }

    [Fact]
    public void TuningProfiles_PrecedenceAndLiveUpgradeConfig_AreStrictlyLayeredAndBackwardCompatible()
    {
        // 1. Verify all 4 profiles resolve to distinct, sensible instance presets.
        var defOpts = BtrfsOptions.Resolve(BtrfsTuningProfile.Default);
        var hddOpts = BtrfsOptions.Resolve(BtrfsTuningProfile.Hdd);
        var ssdOpts = BtrfsOptions.Resolve(BtrfsTuningProfile.Ssd);
        var lowOpts = BtrfsOptions.Resolve(BtrfsTuningProfile.LowMem);

        Assert.Equal(64L * 1024 * 1024, defOpts.DirtyFlushThresholdBytes);
        Assert.Equal(192L * 1024 * 1024, defOpts.DirtyBackpressureBytes);
        Assert.Equal(5000, (int)defOpts.BackgroundFlushInterval.TotalMilliseconds);
        Assert.Equal(16384, defOpts.NodeCacheCapacity);

        Assert.Equal(128L * 1024 * 1024, hddOpts.DirtyFlushThresholdBytes);
        Assert.Equal(384L * 1024 * 1024, hddOpts.DirtyBackpressureBytes);
        Assert.Equal(15000, (int)hddOpts.BackgroundFlushInterval.TotalMilliseconds);
        Assert.Equal(32768, hddOpts.NodeCacheCapacity);
        Assert.Equal(8192, hddOpts.StagedMetaMaxOps);

        Assert.Equal(32L * 1024 * 1024, ssdOpts.DirtyFlushThresholdBytes);
        Assert.Equal(2000, (int)ssdOpts.BackgroundFlushInterval.TotalMilliseconds);

        Assert.Equal(16L * 1024 * 1024, lowOpts.DirtyFlushThresholdBytes);
        Assert.Equal(48L * 1024 * 1024, lowOpts.DirtyBackpressureBytes);
        Assert.Equal(4096, lowOpts.NodeCacheCapacity);
        Assert.Equal(16L * 1024 * 1024, lowOpts.CompressedExtentCacheBytes);
        Assert.Equal(5000u, BtrfsOptions.GetTuningPreset(BtrfsTuningProfile.LowMem).FileInfoTimeoutMs);

        // 2. Explicit CLI overrides MUST beat profile presets, which MUST beat general defaults.
        var overridden = BtrfsOptions.Resolve(
            profile: BtrfsTuningProfile.LowMem,
            dirtyMb: 96,
            backpressureMb: 256,
            flushIntervalMs: 7500,
            nodeCacheNodes: 24576,
            compCacheMb: 80,
            stagedMaxOps: 6000,
            stagedMaxDirtyNodes: 768,
            stagedMaxDelayedRefs: 3072);
        Assert.Equal(BtrfsTuningProfile.LowMem, overridden.Profile);
        Assert.Equal(96L * 1024 * 1024, overridden.DirtyFlushThresholdBytes);
        Assert.Equal(256L * 1024 * 1024, overridden.DirtyBackpressureBytes);
        Assert.Equal(7500, (int)overridden.BackgroundFlushInterval.TotalMilliseconds);
        Assert.Equal(24576, overridden.NodeCacheCapacity);
        Assert.Equal(80L * 1024 * 1024, overridden.CompressedExtentCacheBytes);
        Assert.Equal(6000, overridden.StagedMetaMaxOps);
        Assert.Equal(768, overridden.StagedMetaMaxDirtyNodes);
        Assert.Equal(3072, overridden.StagedMetaMaxDelayedRefs);

        // 3. Parse FileInfoTimeoutMs (numeric + infinite).
        Assert.Equal(WinFspAbi.FileInfoTimeoutInfinite, WinFspMountOptions.ParseFileInfoTimeoutMs("infinite"));
        Assert.Equal(5000u, WinFspMountOptions.ParseFileInfoTimeoutMs("5000"));

        // 4. Backward compatibility with legacy WinFspLiveUpgradeMountConfig JSON (none of the new Layer 2 fields present).
        string legacyCfgJson = """
            {"deviceSpec":"disk.vhdx","mountPoint":"D:","metricsIntervalSec":5,"flushIntervalMs":0,"dirtyMb":0}
            """;
        var legacyPayload = WinFspLiveUpgrade.DeserializePayload(
            "{\"protocolVersion\":1,\"oldPid\":1,\"volumeHandle\":2,\"mountHandle\":3,\"volumeName\":\"v\",\"mountPoint\":\"D:\",\"volumeLabel\":\"L\",\"nextHandleId\":1,\"handles\":[],\"config\":" + legacyCfgJson + "}");
        Assert.Equal(BtrfsTuningProfile.Default, legacyPayload.Config.EffectiveProfile);
        Assert.Null(legacyPayload.Config.FileInfoTimeoutMs);
        Assert.Equal(string.Empty, legacyPayload.Config.EventLog);

        // ApplyOverrides carries profile, tuning knobs, FileInfoTimeoutMs, and EventLog forward cleanly.
        var req = new WinFspLiveUpgradeHandoffRequest
        {
            TakeoverPipe = "p",
            TargetPid = 99,
            OverrideProfile = "low-mem",
            OverrideBackpressureMb = 64,
            OverrideNodeCacheNodes = 8192,
            OverrideFileInfoTimeoutMs = 3000u,
            OverrideDirCaseCacheMaxDirs = 128,
            OverrideDirCaseCacheMaxEntries = 16384,
            OverrideEventLog = @"C:\Temp\events.jsonl",
        };
        var nextCfg = legacyPayload.Config.ApplyOverrides(req, "D:");
        Assert.Equal(BtrfsTuningProfile.LowMem, nextCfg.EffectiveProfile);
        var (fit, maxDirs, maxEntries) = nextCfg.ResolveWinFspTuning();
        Assert.Equal(3000u, fit);
        Assert.Equal(128, maxDirs);
        Assert.Equal(16384, maxEntries);
        Assert.Equal(@"C:\Temp\events.jsonl", nextCfg.EventLog);
        var nextBtrfsOpts = nextCfg.BuildBtrfsOptions();
        Assert.Equal(64L * 1024 * 1024, nextBtrfsOpts.DirtyBackpressureBytes);
        Assert.Equal(8192, nextBtrfsOpts.NodeCacheCapacity);
    }

    [Fact]
    public void ExtendedMetricsJson_AndEventLogJsonlThrottling_EmitExpectedFields()
    {
        string vhdx = CreateFormattedVhdx("extended_obs.vhdx", 128UL * 1024 * 1024, BtrfsConstants.CsumTypeBlake2);
        string metricsPath = Path.Combine(_tempDir, "ext_metrics.json");
        string eventLogPath = Path.Combine(_tempDir, "ext_events.jsonl");

        // Configure low thresholds & throttle window (1500ms) wide enough for 3 real FlushFileBuffers on slow CI runners
        // so slow_commit + convergence_high_iters + throttling are deterministically tested.
        var evLog = new BtrfsEventLog(
            eventLogPath,
            throttleInterval: TimeSpan.FromMilliseconds(1500),
            slowCommitTotalMs: 0.0001,
            slowCommitPreSbSyncMs: 0.0001,
            highConvergenceIters: 1);

        using var devs = DeviceSet.Open(vhdx, readOnly: false);
        var opts = BtrfsOptions.Resolve(
            profile: BtrfsTuningProfile.Hdd,
            compression: BtrfsConstants.CompressZstd,
            dirtyMb: 128,
            eventLog: evLog);
        using var fs = BtrfsFileSystem.Open(devs, opts);
        using var host = new WinFspHost(fs, devs.Members[0].Device, fs.Superblock.SectorSize, fileInfoTimeoutMs: 5000u);

        // Exercise WinFsp handle tracking & callback metrics directly.
        var fi = fs.CreateFileAndStat("/obs.bin", 0x1A4);
        nint h1 = host.AllocHandle("/obs.bin", fi);
        nint h2 = host.AllocHandle("/obs.bin", fi); // refcount 2 -> 1 unique OpenHandle
        Assert.Equal(h1, h2);
        Assert.Equal(1, Volatile.Read(ref host.Metrics.OpenHandlesCurrent));
        Assert.Equal(1, Volatile.Read(ref host.Metrics.OpenHandlesPeak));
        host.Metrics.WriteLatency.RecordTicks(100);
        host.FreeHandle(h1);
        host.FreeHandle(h2);
        Assert.Equal(0, Volatile.Read(ref host.Metrics.OpenHandlesCurrent));
        Assert.Equal(1, Volatile.Read(ref host.Metrics.OpenHandlesPeak));

        // Commit 3 times rapidly (within throttle window), then wait past throttle window and commit again.
        byte[] payload = MakeCompressibleData(64 * 1024);
        for (int i = 0; i < 3; i++)
        {
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, i * payload.Length);
            fs.Flush();
        }
        Thread.Sleep(1700);
        fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 3 * payload.Length);
        fs.Flush();

        BtrfsMetrics.WriteSnapshotToFileAtomic(metricsPath, fs, devs, host.Metrics, host.BuildMetricsConfigSnapshot());
        using var doc = JsonDocument.Parse(File.ReadAllBytes(metricsPath));
        var root = doc.RootElement;

        // config section
        var cfg = root.GetProperty("config");
        Assert.Equal("hdd", cfg.GetProperty("profile").GetString());
        Assert.Equal("zstd", cfg.GetProperty("compression").GetString());
        Assert.Equal("blake2b", cfg.GetProperty("csum").GetString());
        Assert.Equal(128.0, cfg.GetProperty("dirty_mb").GetDouble());
        Assert.Equal(384.0, cfg.GetProperty("backpressure_mb").GetDouble());
        Assert.Equal(15000L, cfg.GetProperty("flush_interval_ms").GetInt64());
        Assert.Equal(32768, cfg.GetProperty("node_cache_capacity").GetInt32());
        Assert.Equal(5000u, cfg.GetProperty("file_info_timeout_ms").GetUInt32());
        Assert.False(cfg.GetProperty("live_upgrade_active").GetBoolean());

        // startup section
        var startup = root.GetProperty("startup");
        Assert.True(startup.GetProperty("vhdx_open_us").GetInt64() >= 0);
        Assert.True(startup.GetProperty("chunk_tree_load_us").GetInt64() >= 0);
        Assert.True(startup.GetProperty("root_tree_load_us").GetInt64() >= 0);
        Assert.True(startup.GetProperty("space_alloc_init_us").GetInt64() >= 0);
        Assert.Equal("free_space_tree", startup.GetProperty("space_alloc_source").GetString());
        Assert.True(startup.GetProperty("space_alloc_nodes_read").GetInt64() >= 1);
        Assert.True(startup.GetProperty("space_alloc_bg_count").GetInt32() >= 2);

        // Histograms + full WinFsp callback fields
        var wf = root.GetProperty("winfsp");
        Assert.True(wf.GetProperty("cb_write_latency").GetProperty("le_1ms").GetInt64() >= 1);
        Assert.True(wf.TryGetProperty("cb_open_calls", out _));
        Assert.True(wf.TryGetProperty("cb_close_calls", out _));
        Assert.True(wf.TryGetProperty("cb_cleanup_calls", out _));
        Assert.True(wf.TryGetProperty("cb_read_dir_calls", out _));
        Assert.True(wf.TryGetProperty("cb_get_sec_by_name_calls", out _));
        Assert.True(wf.TryGetProperty("cb_set_basic_info_calls", out _));
        Assert.True(wf.TryGetProperty("cb_rename_calls", out _));
        Assert.True(wf.TryGetProperty("cb_can_delete_or_set_delete_calls", out _));
        Assert.Equal(0, wf.GetProperty("open_handles_current").GetInt64());
        Assert.Equal(1, wf.GetProperty("open_handles_peak").GetInt64());

        var commit = root.GetProperty("commit");
        var ctHist = commit.GetProperty("commit_total_latency");
        Assert.True(
            ctHist.GetProperty("le_1ms").GetInt64() + ctHist.GetProperty("le_10ms").GetInt64() +
            ctHist.GetProperty("le_50ms").GetInt64() + ctHist.GetProperty("le_250ms").GetInt64() +
            ctHist.GetProperty("le_1s").GetInt64() + ctHist.GetProperty("gt_1s").GetInt64() >= 4);
        Assert.True(commit.GetProperty("pre_sb_sync_latency").GetProperty("max_us").GetInt64() >= 0);
        Assert.True(root.GetProperty("vhdx").GetProperty("sync_latency").GetProperty("max_us").GetInt64() >= 0);

        // JSONL event log assertions (including throttling + suppressed_since_last)
        var events = File.ReadAllLines(eventLogPath)
            .Select(l => JsonDocument.Parse(l).RootElement.Clone())
            .ToList();
        Assert.Contains(events, e => e.GetProperty("event").GetString() == "space_allocator_initialized");
        var slowCommits = events.Where(e => e.GetProperty("event").GetString() == "slow_commit").ToList();
        Assert.Equal(2, slowCommits.Count); // 4 commits: 1st emitted, 2nd & 3rd throttled, 4th emitted with suppressed_since_last >= 2!
        Assert.True(slowCommits[1].GetProperty("suppressed_since_last").GetInt64() >= 2);
        Assert.Contains(events, e => e.GetProperty("event").GetString() == "convergence_high_iters");
    }
}
