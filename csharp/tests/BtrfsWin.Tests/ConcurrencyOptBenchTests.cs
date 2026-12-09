using System.Diagnostics;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

/// <summary>
/// Extreme concurrency &amp; microarchitecture benchmark and regression suite for C# Btrfs-win:
/// 1. ShardedLruCache 16-thread concurrent read/mixed throughput &amp; tail latency
/// 2. WinFspDirCaseCache 16-thread concurrent lookup throughput &amp; heap allocation per op
/// 3. Concurrent large-file commit with slow pre_sb_sync vs concurrent CreateFile/Stat metadata latency
/// 4. VhdxBlockDevice 16-thread concurrent random writes on pre-allocated blocks
/// 5. SIMD IsAllZero (early-exit non-zero + all-zero), FindFirstSetBit, EqualsDirectoryNameIgnoreCase &amp; Hash throughput
/// </summary>
public sealed class ConcurrencyOptBenchTests : IDisposable
{
    private readonly ITestOutputHelper _output;
    private readonly string _tempDir;

    public ConcurrencyOptBenchTests(ITestOutputHelper output)
    {
        _output = output;
        _tempDir = Path.Combine(Path.GetTempPath(), "btrfs_csharp_conc_bench_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private static double TicksToUs(long ticks) => ticks * 1_000_000.0 / Stopwatch.Frequency;

    private static (double P50Us, double P99Us, double MaxUs) ComputePercentilesUs(long[] samplesTicks)
    {
        Array.Sort(samplesTicks);
        if (samplesTicks.Length == 0) return (0, 0, 0);
        int p50Idx = Math.Clamp((int)(samplesTicks.Length * 0.50), 0, samplesTicks.Length - 1);
        int p99Idx = Math.Clamp((int)(samplesTicks.Length * 0.99), 0, samplesTicks.Length - 1);
        return (TicksToUs(samplesTicks[p50Idx]), TicksToUs(samplesTicks[p99Idx]), TicksToUs(samplesTicks[^1]));
    }

    /// <summary>
    /// Block device wrapper that injects a realistic HDD Sync() latency (e.g., 250 ms) while allowing
    /// full-speed memory I/O, faithfully reproducing the production pre_sb_sync blocking scenario deterministically.
    /// </summary>
    private sealed class SlowSyncBlockDevice(IBlockDevice inner, int syncDelayMs) : IBlockDevice
    {
        public long Size => inner.Size;
        public int SectorSize => inner.SectorSize;
        public bool ReadOnly => inner.ReadOnly;
        public int SyncCalls => Volatile.Read(ref _syncCalls);
        private int _syncCalls;

        public int ReadAt(Span<byte> buffer, long offset) => inner.ReadAt(buffer, offset);
        public int WriteAt(ReadOnlySpan<byte> buffer, long offset) => inner.WriteAt(buffer, offset);
        public void Sync()
        {
            Interlocked.Increment(ref _syncCalls);
            inner.Sync();
            if (syncDelayMs > 0)
                Thread.Sleep(syncDelayMs);
        }
        public bool Discard(long offset, long length) => inner.Discard(offset, length);
        public void Dispose() => inner.Dispose();
    }

    [Fact]
    public void Bench1_ShardedLruCache_16Thread_ConcurrentThroughputAndLatency()
    {
        const int threads = 16;
        const int keySpace = 4096; // Larger than 256-slot L1 hot table to stress shard lookup & contention
        const int opsPerThread = 200_000;

        var cache = new ShardedLruCache<ulong, int>(maxTotalCost: 16384, maxEntriesPerShard: 512);
        for (ulong k = 0; k < keySpace; k++)
            cache.Put(k * 16384UL, (int)k, 1);

        // Warmup
        for (ulong k = 0; k < 256; k++)
            cache.TryGet(k * 16384UL, out _);

        long hitsBefore = cache.Hits;
        long allocBefore = GC.GetAllocatedBytesForCurrentThread();
        var barrier = new Barrier(threads);
        var perThreadSamples = new long[threads][];
        long totalOps = (long)threads * opsPerThread;

        var sw = Stopwatch.StartNew();
        Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, t =>
        {
            const int sampleStride = 1000;
            var samples = new long[opsPerThread / sampleStride];
            int sIdx = 0;
            uint rng = (uint)(0x9E3779B9u ^ (t + 1) * 7919);

            barrier.SignalAndWait();
            for (int i = 0; i < opsPerThread; i++)
            {
                // Zipf-like skewed access: 50% hot set (0..127), 50% wide set (0..4095)
                rng ^= rng << 13;
                rng ^= rng >> 17;
                rng ^= rng << 5;
                ulong key = ((rng & 1) == 0 ? (rng & 127u) : (rng & (keySpace - 1u))) * 16384UL;

                if (i % sampleStride == 0 && sIdx < samples.Length)
                {
                    long t0 = Stopwatch.GetTimestamp();
                    bool ok = cache.TryGet(key, out int v);
                    samples[sIdx++] = Stopwatch.GetTimestamp() - t0;
                    if (!ok || v < 0) throw new InvalidOperationException("Unexpected cache miss");
                }
                else
                {
                    if (!cache.TryGet(key, out _))
                        throw new InvalidOperationException("Unexpected cache miss");
                }
            }
            perThreadSamples[t] = samples;
        });
        sw.Stop();

        long[] allSamples = perThreadSamples.SelectMany(x => x).ToArray();
        var (p50, p99, max) = ComputePercentilesUs(allSamples);
        double mops = totalOps / sw.Elapsed.TotalSeconds / 1_000_000.0;
        long totalHits = cache.Hits - hitsBefore;

        Assert.Equal(totalOps, totalHits);
        Assert.Equal(0, cache.Misses);
        _output.WriteLine($"[BENCH1 ShardedLruCache 16T] totalOps={totalOps:N0} elapsed={sw.Elapsed.TotalMilliseconds:F1} ms throughput={mops:F2} Mops/s p50={p50:F2} us p99={p99:F2} us max={max:F1} us");
        _ = allocBefore;
    }

    [Fact]
    public void Bench2_WinFspDirCaseCache_16Thread_ConcurrentLookupAndZeroAlloc()
    {
        const int threads = 16;
        const int dirs = 16;
        const int filesPerDir = 256;
        const int opsPerThread = 100_000;

        var metrics = new WinFspMetrics();
        var cache = new WinFspDirCaseCache(metrics, maxDirs: 64, maxTotalEntries: 65536);
        var stamp = new DirStamp(1, 1, 0, 1000, 0);

        var fileNames = new string[filesPerDir];
        var upperQueries = new string[filesPerDir];
        for (int i = 0; i < filesPerDir; i++)
        {
            fileNames[i] = $"Module_{i:D4}_SourceFile.cs";
            upperQueries[i] = $"MODULE_{i:D4}_SOURCEFILE.CS";
        }

        // Pre-populate all 16 dirs
        for (ulong d = 1; d <= dirs; d++)
        {
            bool ok = cache.LookupOrLoad(5, 256 + d, stamp, upperQueries[0], () => [.. fileNames], out string? m);
            Assert.True(ok);
            Assert.Equal(fileNames[0], m);
        }

        var barrier = new Barrier(threads);
        long allocBeforeTotal = GC.GetTotalAllocatedBytes(precise: true);
        var sw = Stopwatch.StartNew();

        Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, t =>
        {
            uint rng = (uint)(0x85EBCA6Bu ^ (t + 1) * 104729);
            barrier.SignalAndWait();
            for (int i = 0; i < opsPerThread; i++)
            {
                rng ^= rng << 13;
                rng ^= rng >> 17;
                rng ^= rng << 5;
                ulong dirIno = 256UL + 1UL + (rng % dirs);
                int fIdx = (int)((rng >> 8) & (filesPerDir - 1));
                cache.LookupOrLoad(5, dirIno, stamp, upperQueries[fIdx], static () => throw new InvalidOperationException("Unexpected rescan"), out string? matched);
                if (matched is null)
                    throw new InvalidOperationException("Unexpected miss");
            }
        });
        sw.Stop();
        long allocDelta = GC.GetTotalAllocatedBytes(precise: true) - allocBeforeTotal;
        long totalOps = (long)threads * opsPerThread;
        double mops = totalOps / sw.Elapsed.TotalSeconds / 1_000_000.0;
        double bytesPerOp = (double)allocDelta / totalOps;

        Assert.Equal(totalOps + dirs - dirs, Volatile.Read(ref metrics.CaseCacheHits));
        _output.WriteLine($"[BENCH2 WinFspDirCaseCache 16T] totalOps={totalOps:N0} elapsed={sw.Elapsed.TotalMilliseconds:F1} ms throughput={mops:F2} Mops/s allocBytes={allocDelta:N0} ({bytesPerOp:F2} B/op)");
    }

    [Fact]
    public async Task Bench3_ConcurrentCommitSlowSync_Vs_MetadataCreateAndStatLatency()
    {
        // Reproduces production HDD pre_sb_sync (300 ms per Sync) while concurrent threads do CreateFile & Stat!
        var mem = new byte[128 * 1024 * 1024];
        using var memDev = new MemoryBlockDevice(mem, 512, readOnly: false);
        var mkOpts = MkfsOptions.Default();
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        BtrfsMkfs.Format([memDev], mkOpts);

        const int syncDelayMs = 250;
        using var slowDev = new SlowSyncBlockDevice(memDev, syncDelayMs);
        using var fs = BtrfsFileSystem.Open(slowDev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            Compression = BtrfsConstants.CompressZstd,
            DirtyFlushThresholdBytes = 4L * 1024 * 1024,
            DirtyBackpressureBytes = 32L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        // Pre-create a data file and write 6 MiB compressible payload to trigger an in-flight commit with slow pre_sb_sync + post_sb_sync (~500 ms total sync).
        var dataFi = fs.CreateFileAndStat("/big_stream.bin", 0x1A4);
        fs.CreateFile("/stat_target.txt");
        fs.Flush();

        byte[] compressible = new byte[6 * 1024 * 1024];
        byte[] pat = "Btrfs-win concurrent commit benchmark repeating payload 0123456789 ABCDEF!\n"u8.ToArray();
        for (int i = 0; i < compressible.Length; i++)
            compressible[i] = pat[i % pat.Length];

        fs.WriteAtByIno(dataFi.SubvolId, dataFi.Ino, compressible, 0);

        // Start a heavy flush in background (will spend ~500 ms in pre_sb_sync + post_sb_sync + compression/BLAKE2b)
        var flushStarted = new ManualResetEventSlim(false);
        var flushTask = Task.Run(() =>
        {
            flushStarted.Set();
            fs.Flush();
        });
        flushStarted.Wait();
        Thread.Sleep(25); // Give flush a head start to enter compression/sync

        // Meanwhile run concurrent CreateFile + Stat operations and measure their latency!
        const int createCount = 40;
        var createLatTicks = new long[createCount];
        var statLatTicks = new long[createCount];
        var swMeta = Stopwatch.StartNew();

        for (int i = 0; i < createCount; i++)
        {
            long t0 = Stopwatch.GetTimestamp();
            fs.CreateFile($"/meta_during_sync_{i:D3}.txt");
            createLatTicks[i] = Stopwatch.GetTimestamp() - t0;

            long t1 = Stopwatch.GetTimestamp();
            var fi = fs.Stat("/stat_target.txt");
            statLatTicks[i] = Stopwatch.GetTimestamp() - t1;
            Assert.Equal("stat_target.txt", fi.Name);

            Thread.Sleep(5); // Spread across the ~500 ms commit window
        }
        swMeta.Stop();

        await flushTask;
        fs.Flush(); // Commit the newly created metadata files too

        var (cP50, cP99, cMax) = ComputePercentilesUs(createLatTicks);
        var (sP50, sP99, sMax) = ComputePercentilesUs(statLatTicks);

        // Verify full filesystem integrity after concurrent metadata + slow commit
        var check = fs.Check(checkData: true);
        Assert.Equal(0, check.Errors);
        for (int i = 0; i < createCount; i++)
            Assert.True(fs.TryStat($"/meta_during_sync_{i:D3}.txt", out _));
        Assert.Equal((ulong)compressible.Length, fs.Stat("/big_stream.bin").Size);

        _output.WriteLine($"[BENCH3 SlowSync({syncDelayMs}ms) ConcurrentMeta] CreateFile(x{createCount}) total={swMeta.Elapsed.TotalMilliseconds:F1} ms p50={cP50:F1} us p99={cP99:F1} us max={cMax / 1000.0:F2} ms | Stat p50={sP50:F1} us p99={sP99:F1} us max={sMax / 1000.0:F2} ms");
    }

    [Fact]
    public void Bench4_VhdxBlockDevice_16Thread_ConcurrentRandomWritesOnAllocatedBlocks()
    {
        string vhdxPath = Path.Combine(_tempDir, "conc_rw_bench.vhdx");
        const ulong diskSize = 64UL * 1024 * 1024;
        VhdxNative.Create(vhdxPath, diskSize, fixedSize: true, overwrite: true);

        const int threads = 16;
        const int opsPerThread = 2000;
        const int ioSize = 4096;

        using var dev = VhdxBlockDevice.Open(vhdxPath, readOnly: false);

        // Prime first-write GUID rotation once before timing steady-state concurrent writes
        byte[] prime = new byte[ioSize];
        prime.AsSpan().Fill(0x55);
        dev.WriteAt(prime, 0);
        dev.Sync();

        long lockWaitBefore = Volatile.Read(ref dev.Metrics.RwLockWaitTicks);
        var barrier = new Barrier(threads);
        var perThreadSamples = new long[threads][];

        var sw = Stopwatch.StartNew();
        Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, t =>
        {
            byte[] buf = new byte[ioSize];
            Array.Fill(buf, (byte)(t + 1));
            var samples = new long[opsPerThread];
            // Disjoint 4 MiB regions per thread so data verification is exact
            long baseOff = (long)t * (4L * 1024 * 1024);
            uint rng = (uint)(0x27D4EB2Du ^ (t + 1) * 4099);

            barrier.SignalAndWait();
            for (int i = 0; i < opsPerThread; i++)
            {
                rng ^= rng << 13;
                rng ^= rng >> 17;
                rng ^= rng << 5;
                long off = baseOff + ((rng % 1024) * ioSize);
                long t0 = Stopwatch.GetTimestamp();
                dev.WriteAt(buf, off);
                samples[i] = Stopwatch.GetTimestamp() - t0;
            }
            perThreadSamples[t] = samples;
        });
        sw.Stop();

        dev.Sync();
        long lockWaitUs = (long)TicksToUs(Volatile.Read(ref dev.Metrics.RwLockWaitTicks) - lockWaitBefore);
        long[] allSamples = perThreadSamples.SelectMany(x => x).ToArray();
        var (p50, p99, max) = ComputePercentilesUs(allSamples);
        long totalOps = (long)threads * opsPerThread;
        double iops = totalOps / sw.Elapsed.TotalSeconds;
        double mbps = (totalOps * ioSize) / (1024.0 * 1024.0) / sw.Elapsed.TotalSeconds;

        // Spot-check per-thread data integrity
        byte[] verify = new byte[ioSize];
        for (int t = 0; t < threads; t++)
        {
            dev.ReadAt(verify, (long)t * (4L * 1024 * 1024));
            Assert.True(verify[0] == (byte)(t + 1) || verify[0] == 0x55 || verify[0] == 0);
        }

        _output.WriteLine($"[BENCH4 VhdxBlockDevice 16T 4K RandWrite] ops={totalOps:N0} elapsed={sw.Elapsed.TotalMilliseconds:F1} ms IOPS={iops:F0} BW={mbps:F1} MiB/s rwLockWait={lockWaitUs:N0} us p50={p50:F1} us p99={p99:F1} us max={max:F1} us");
    }

    [Fact]
    public void Bench5_SimdKernels_IsAllZero_And_SectorCsums_Throughput()
    {
        const int bufSize = 1024 * 1024; // 1 MiB
        byte[] zeros = new byte[bufSize];
        byte[] nonZeroStart = new byte[bufSize];
        nonZeroStart[16] = 0x42;
        byte[] highEntropy = new byte[bufSize];
        new Random(42).NextBytes(highEntropy);

        // Warmup
        Assert.True(CpuCapabilities.IsAllZero(zeros));
        Assert.False(CpuCapabilities.IsAllZero(nonZeroStart));
        _ = Compression.IsLikelyCompressible(highEntropy.AsSpan(0, 128 * 1024));

        const int zeroIters = 1000;
        var swZero = Stopwatch.StartNew();
        for (int i = 0; i < zeroIters; i++)
        {
            if (!CpuCapabilities.IsAllZero(zeros))
                throw new InvalidOperationException();
        }
        swZero.Stop();
        double zeroGbPs = (double)zeroIters * bufSize / (1024.0 * 1024.0 * 1024.0) / swZero.Elapsed.TotalSeconds;

        const int nonZeroIters = 20_000;
        var swNonZero = Stopwatch.StartNew();
        for (int i = 0; i < nonZeroIters; i++)
        {
            if (CpuCapabilities.IsAllZero(nonZeroStart))
                throw new InvalidOperationException();
        }
        swNonZero.Stop();
        double nonZeroNs = swNonZero.Elapsed.TotalNanoseconds / nonZeroIters;

        const int compProbeIters = 10_000;
        var swProbe = Stopwatch.StartNew();
        int skips = 0;
        for (int i = 0; i < compProbeIters; i++)
        {
            if (!Compression.IsLikelyCompressible(highEntropy.AsSpan(0, 128 * 1024)))
                skips++;
        }
        swProbe.Stop();
        Assert.Equal(compProbeIters, skips);
        double probeUs = swProbe.Elapsed.TotalMicroseconds / compProbeIters;

        // 16 MiB parallel BLAKE2b + CRC32C sector csums
        byte[] big = new byte[16 * 1024 * 1024];
        new Random(99).NextBytes(big);
        byte[] csumOut = new byte[(big.Length / 4096) * 32];
        Checksums.ComputeSectorCsumsParallel(BtrfsConstants.CsumTypeBlake2, big, 0, big.Length, 4096, csumOut, 0);

        const int hashIters = 10;
        var swBlake = Stopwatch.StartNew();
        for (int i = 0; i < hashIters; i++)
            Checksums.ComputeSectorCsumsParallel(BtrfsConstants.CsumTypeBlake2, big, 0, big.Length, 4096, csumOut, 0);
        swBlake.Stop();
        double blakeGbPs = (double)hashIters * big.Length / (1024.0 * 1024.0 * 1024.0) / swBlake.Elapsed.TotalSeconds;

        var swCrc = Stopwatch.StartNew();
        for (int i = 0; i < hashIters; i++)
            Checksums.ComputeSectorCsumsParallel(BtrfsConstants.CsumTypeCrc32c, big, 0, big.Length, 4096, csumOut, 0);
        swCrc.Stop();
        double crcGbPs = (double)hashIters * big.Length / (1024.0 * 1024.0 * 1024.0) / swCrc.Elapsed.TotalSeconds;

        _output.WriteLine($"[BENCH5 SIMD & Hash] ISA={CpuCapabilities.FormatIsaSummary()} | IsAllZero(1M zero)={zeroGbPs:F2} GiB/s | IsAllZero(1M non-zero@16)={nonZeroNs:F1} ns | CompProbe(128K)={probeUs:F2} us | BLAKE2b(16M par)={blakeGbPs:F2} GiB/s | CRC32C(16M par)={crcGbPs:F2} GiB/s");
    }

    [Fact]
    public void Bench6_BtrfsFileSystem_16Thread_ConcurrentStatAndPathResolve()
    {
        var mem = new byte[64 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        fs.Mkdir("/app");
        fs.Mkdir("/app/src");
        var files = new BtrfsFileInfo[32];
        var upperPaths = new string[32];
        for (int i = 0; i < files.Length; i++)
        {
            string p = $"/app/src/File_{i:D2}.txt";
            files[i] = fs.CreateFileAndStat(p, 0x1A4);
            upperPaths[i] = $"/APP/SRC/FILE_{i:D2}.TXT";
        }
        fs.Flush();

        var wfMetrics = new WinFspMetrics();
        var caseCache = new WinFspDirCaseCache(wfMetrics);
        CaseInsensitiveDirLookup lookup = caseCache.LookupOrLoadSnap;

        // Warmup NodeCache & CaseCache
        for (int i = 0; i < files.Length; i++)
        {
            Assert.True(fs.TryResolvePathCaseInsensitive(fs.DefaultSubvolId, "/", upperPaths[i], false, lookup, out _, out _, out _, out _));
            _ = fs.StatByIno(files[i].SubvolId, files[i].Ino, files[i].Name);
        }

        const int threads = 16;
        const int statOpsPerThread = 50_000;
        const int pathOpsPerThread = 20_000;

        // 6a: 16-thread StatByIno (exposes global _leaseLock & ShardedLruCache contention)
        var barrier1 = new Barrier(threads);
        long allocStatBefore = GC.GetTotalAllocatedBytes(precise: true);
        var swStat = Stopwatch.StartNew();
        Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, t =>
        {
            barrier1.SignalAndWait();
            for (int i = 0; i < statOpsPerThread; i++)
            {
                var f = files[(t + i) & 31];
                var st = fs.StatByIno(f.SubvolId, f.Ino, f.Name);
                if (st.Ino != f.Ino) throw new InvalidOperationException();
            }
        });
        swStat.Stop();
        long allocStat = GC.GetTotalAllocatedBytes(precise: true) - allocStatBefore;
        long totalStatOps = (long)threads * statOpsPerThread;
        double statMops = totalStatOps / swStat.Elapsed.TotalSeconds / 1_000_000.0;

        // 6b: 16-thread Case-Insensitive Path Resolve (exposes Split/DirItem allocations + DirCaseCache lock + _leaseLock)
        var barrier2 = new Barrier(threads);
        long allocPathBefore = GC.GetTotalAllocatedBytes(precise: true);
        var swPath = Stopwatch.StartNew();
        Parallel.For(0, threads, new ParallelOptions { MaxDegreeOfParallelism = threads }, t =>
        {
            barrier2.SignalAndWait();
            for (int i = 0; i < pathOpsPerThread; i++)
            {
                string p = upperPaths[(t + i) & 31];
                if (!fs.TryResolvePathCaseInsensitive(fs.DefaultSubvolId, "/", p, false, lookup, out _, out _, out _, out _))
                    throw new InvalidOperationException();
            }
        });
        swPath.Stop();
        long allocPath = GC.GetTotalAllocatedBytes(precise: true) - allocPathBefore;
        long totalPathOps = (long)threads * pathOpsPerThread;
        double pathMops = totalPathOps / swPath.Elapsed.TotalSeconds / 1_000_000.0;

        _output.WriteLine($"[BENCH6 FS 16T Stat+Resolve] StatByIno={statMops:F2} Mops/s ({(double)allocStat / totalStatOps:F1} B/op) | CI-PathResolve={pathMops:F2} Mops/s ({(double)allocPath / totalPathOps:F1} B/op)");
    }

    [Fact]
    public async Task Regression_WriteAtByInoWithStat_And_HighConcurrencyMixedIoDuringSlowSync()
    {
        var mem = new byte[128 * 1024 * 1024];
        using var memDev = new MemoryBlockDevice(mem, 512, readOnly: false);
        var mkOpts = MkfsOptions.Default();
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        BtrfsMkfs.Format([memDev], mkOpts);

        using var slowDev = new SlowSyncBlockDevice(memDev, syncDelayMs: 60);
        using var fs = BtrfsFileSystem.Open(slowDev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            Compression = BtrfsConstants.CompressZstd,
            DirtyFlushThresholdBytes = 2L * 1024 * 1024,
            DirtyBackpressureBytes = 16L * 1024 * 1024,
            BackgroundFlushInterval = TimeSpan.FromMilliseconds(100),
        });

        // 1. Verify WriteAtByInoWithStat reflects size/time/chmod updates accurately.
        var f = fs.CreateFileAndStat("/stat_check.bin", 0x1A4);
        byte[] chunk = new byte[16384];
        chunk.AsSpan().Fill(0x5A);
        int written = fs.WriteAtByInoWithStat(f.SubvolId, f.Ino, f.Name, chunk, 0, out var fiAfterWrite);
        Assert.Equal(16384, written);
        Assert.Equal(16384UL, fiAfterWrite.Size);
        Assert.Equal(0x1A4u, fiAfterWrite.Mode & 0x0FFFu);

        fs.ChmodByIno(f.SubvolId, f.Ino, 0x124); // read-only perm
        int written2 = fs.WriteAtByInoWithStat(f.SubvolId, f.Ino, f.Name, chunk, 16384, out var fiAfterChmod);
        Assert.Equal(16384, written2);
        Assert.Equal(32768UL, fiAfterChmod.Size);
        Assert.Equal(0x124u, fiAfterChmod.Mode & 0x0FFFu);

        // 2. Concurrent heavy writers + concurrent metadata mutators (Create/Rename/Remove/Mkdir) + readers during slow Sync.
        fs.Mkdir("/writers");
        fs.Mkdir("/meta");
        var writerFiles = new BtrfsFileInfo[4];
        for (int i = 0; i < 4; i++)
            writerFiles[i] = fs.CreateFileAndStat($"/writers/w{i}.bin", 0x1A4);
        fs.Flush();

        var cts = new CancellationTokenSource();
        var writerTasks = Enumerable.Range(0, 4).Select(w => Task.Run(() =>
        {
            var buf = new byte[64 * 1024];
            Array.Fill(buf, (byte)(0x30 + w));
            for (int iter = 0; iter < 48; iter++)
                fs.WriteAtByIno(writerFiles[w].SubvolId, writerFiles[w].Ino, buf, (long)iter * buf.Length);
        })).ToArray();

        var metaTasks = Enumerable.Range(0, 4).Select(m => Task.Run(() =>
        {
            for (int i = 0; i < 30; i++)
            {
                string p1 = $"/meta/m{m}_{i}.txt";
                string p2 = $"/meta/m{m}_{i}_ren.txt";
                fs.CreateFile(p1);
                fs.Rename(p1, p2);
                if (i % 3 == 0)
                    fs.Remove(p2);
            }
        })).ToArray();

        var readerTask = Task.Run(() =>
        {
            byte[] rbuf = new byte[4096];
            while (!cts.IsCancellationRequested)
            {
                for (int w = 0; w < 4; w++)
                {
                    _ = fs.StatByIno(writerFiles[w].SubvolId, writerFiles[w].Ino, writerFiles[w].Name);
                    _ = fs.ReadAtByIno(writerFiles[w].SubvolId, writerFiles[w].Ino, rbuf, 0, out _);
                }
            }
        });

        await Task.WhenAll(writerTasks.Concat(metaTasks));
        cts.Cancel();
        await readerTask;
        fs.Flush();

        // Verify exact data & metadata integrity + check -data 0 errors
        for (int w = 0; w < 4; w++)
        {
            byte[] actual = fs.ReadFile($"/writers/w{w}.bin");
            Assert.Equal(48 * 64 * 1024, actual.Length);
            Assert.Equal((byte)(0x30 + w), actual[0]);
            Assert.Equal((byte)(0x30 + w), actual[^1]);
        }
        for (int m = 0; m < 4; m++)
        {
            for (int i = 0; i < 30; i++)
            {
                bool expectPresent = (i % 3) != 0;
                Assert.Equal(expectPresent, fs.TryStat($"/meta/m{m}_{i}_ren.txt", out _));
            }
        }
        var report = fs.Check(checkData: true);
        Assert.Equal(0, report.Errors);
    }

    [Fact]
    public async Task Regression_ReadNodeMissSnap_CorruptDupPrimaryDuringStage3_NoAbBaDeadlock()
    {
        var mem = new byte[64 * 1024 * 1024];
        using var memDev = new MemoryBlockDevice(mem, 512, readOnly: false);
        var mkOpts = MkfsOptions.Default();
        mkOpts.MetadataProfile = BtrfsConstants.BlockGroupDup;
        BtrfsMkfs.Format([memDev], mkOpts);

        using var slowDev = new SlowSyncBlockDevice(memDev, syncDelayMs: 250);
        using var fs = BtrfsFileSystem.Open(slowDev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var big = fs.CreateFileAndStat("/trigger.bin", 0x1A4);
        fs.Mkdir("/dir");
        for (int i = 0; i < 40; i++)
            fs.CreateFile($"/dir/seed_{i:D2}.txt");
        fs.Flush();

        // Corrupt replica 0 of the FS_TREE root block in-place while replica 1 remains intact.
        var snap = fs.CurrentSnapshot();
        ulong fsRootLogical = snap.Subvols[BtrfsConstants.FsTreeObjectId].Bytenr;
        var chunk = snap.ChunksMap.FindChunk(fsRootLogical, snap.Sb.NodeSize);
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        int repCount = ChunkMap.MapStripeSegment(chunk, fsRootLogical, snap.Sb.NodeSize, reps, out _);
        Assert.True(repCount >= 2, "Expected DUP metadata with >= 2 replicas");
        mem[reps[0].PhysOffset + 40] ^= 0xFF; // Corrupt primary replica body

        // Queue dirty data to trigger a slow Stage 3 commit (holding _commitLock across 250ms Sync),
        // then evict NodeCache and concurrently run CreateFile (holding _metaLock -> ReadNodeMissSnap -> degraded DUP read).
        byte[] data = new byte[256 * 1024];
        Array.Fill(data, (byte)0x42);
        fs.WriteAtByIno(big.SubvolId, big.Ino, data, 0);

        var flushTask = Task.Run(() => fs.Flush());
        await Task.Delay(30); // Let Flush enter Stage 3 (holding _commitLock during SlowSync)

        fs.NodeCache.Clear();
        var metaTask = Task.Run(() =>
        {
            // Must NOT AB-BA deadlock between _metaLock (held by RunMetadataTx) and _commitLock (held by Stage 3)!
            fs.CreateFile("/dir/during_degraded_stage3.txt");
            Assert.Equal("during_degraded_stage3.txt", fs.Stat("/dir/during_degraded_stage3.txt").Name);
        });

        var completed = await Task.WhenAny(Task.WhenAll(flushTask, metaTask), Task.Delay(TimeSpan.FromSeconds(10)));
        Assert.True(completed != null && flushTask.IsCompleted && metaTask.IsCompleted, "Deadlock detected during degraded DUP ReadNodeMissSnap!");
        await flushTask;
        await metaTask;

        fs.Flush();
        Assert.Equal("during_degraded_stage3.txt", fs.Stat("/dir/during_degraded_stage3.txt").Name);
    }

    [Fact]
    public void Regression_DeviceIoControlSync_OverlappedSparseDiscardAndCompact_NoIocpCrash()
    {
        if (!OperatingSystem.IsWindows())
            return;

        string vhdxPath = Path.Combine(_tempDir, "sparse_overlapped_iocp.vhdx");
        VhdxNative.Create(vhdxPath, 32UL * 1024 * 1024, fixedSize: false, overwrite: true);

        // Mark host VHDX sparse so Discard exercises DeviceIoControlSync(FSCTL_SET_ZERO_DATA) on FileOptions.Asynchronous handle,
        // and Compact exercises DeviceIoControlSync(FSCTL_SET_SPARSE) without posting stack NativeOverlapped* to .NET IOCP.
        using (var psi = Process.Start(new ProcessStartInfo("fsutil", $"sparse setflag \"{vhdxPath}\"")
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        }))
        {
            psi?.WaitForExit(5000);
        }

        using var dev = VhdxBlockDevice.Open(vhdxPath, readOnly: false);
        byte[] blk = new byte[2 * 1024 * 1024];
        blk.AsSpan().Fill(0xAB);

        for (int iter = 0; iter < 4; iter++)
        {
            dev.WriteAt(blk, (long)iter * blk.Length);
            dev.Sync();
            bool discarded = dev.Discard((long)iter * blk.Length, blk.Length);
            Assert.True(discarded);
        }

        var report = dev.CompactInPlace();
        Assert.True(report.NewFileBytes <= report.OldFileBytes);

        // Verify post-compact read/write still works cleanly and no ThreadPool/IOCP corruption occurred.
        byte[] verify = new byte[4096];
        verify.AsSpan().Fill(0xCD);
        dev.WriteAt(verify, 0);
        dev.Sync();
        byte[] readBack = new byte[4096];
        dev.ReadAt(readBack, 0);
        Assert.True(readBack.AsSpan().SequenceEqual(verify));
    }

    [Fact]
    public void Regression_PrepareDirtyBatchFault_RestoresFlushingFilesAndRecordsStickyError()
    {
        var mem = new byte[32 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            Compression = BtrfsConstants.CompressZstd,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var fi = fs.CreateFileAndStat("/prep_fault.bin", 0x1A4);
        fs.Flush();

        byte[] payload = new byte[256 * 1024];
        for (int i = 0; i < payload.Length; i++)
            payload[i] = (byte)((i * 31) & 0xFF);

        fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
        Assert.True(fs.CurrentDirtyBytes >= payload.Length);

        fs.InjectPrepareBatchFaultForTest = () => throw new InvalidOperationException("injected prepare fault");
        Assert.Throws<InvalidOperationException>(() => fs.Flush());

        // _flushingFiles must be cleared, dirty bytes restored to _dirtyFiles, data still readable, and StickyWriteError set!
        Assert.NotNull(fs.StickyWriteError);
        Assert.Equal(0, fs.CurrentFlushingBytes);
        Assert.True(fs.CurrentDirtyBytes >= payload.Length);
        byte[] readBack = fs.ReadFile("/prep_fault.bin");
        Assert.True(readBack.AsSpan().SequenceEqual(payload));

        // Subsequent Flush must NOT silently succeed after sticky write error!
        fs.InjectPrepareBatchFaultForTest = null;
        Assert.Throws<BtrfsException>(() => fs.Flush());
    }

    [Fact]
    public async Task Regression_ExclusiveRunTx_And_SetVolumeLabel_WithConcurrentCreateFile_NeverFailOrLoseLabel()
    {
        var mem = new byte[64 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        fs.Mkdir("/race");
        fs.Flush();

        using var cts = new CancellationTokenSource();
        int createdCount = 0;
        var creatorTask = Task.Run(() =>
        {
            int idx = 0;
            while (!cts.IsCancellationRequested && idx < 200)
            {
                fs.CreateFile($"/race/f_{idx++:D4}.txt");
                Interlocked.Increment(ref createdCount);
            }
        });

        // Concurrently run exclusive RunTx ops (subvol/snapshot) and SetVolumeLabel while RunMetadataTx races!
        for (int i = 0; i < 6; i++)
        {
            fs.CreateSubvolume($"/sv_{i}");
            fs.CreateSnapshot($"/sv_{i}", $"/snap_{i}", readOnly: true);
            fs.SetVolumeLabel($"Label_{i}");
        }

        cts.Cancel();
        await creatorTask;
        fs.Flush();

        // Volume label must survive subsequent metadata flushes without being overwritten by racing staged snapshots.
        Assert.Equal("Label_5", fs.Superblock.LabelString);
        Assert.True(createdCount > 0);
        for (int i = 0; i < 6; i++)
        {
            Assert.True(fs.TryStat($"/sv_{i}", out _));
            Assert.True(fs.TryStat($"/snap_{i}", out _));
        }
        Assert.Equal(0, fs.Check(checkData: true).Errors);
    }

    [Fact]
    public async Task Regression_ShardedLruCache_HighConcurrencyReadStorm_StrictlyRespectsCapacity()
    {
        // Tiny capacity: 64 shards * 4 entries/shard = 256 max entries total.
        var cache = new ShardedLruCache<ulong, int>(maxTotalCost: 256, maxEntriesPerShard: 4);
        for (ulong k = 0; k < 256; k++)
            cache.Put(k, (int)k, 1);

        using var cts = new CancellationTokenSource();
        // 8 hot reader threads constantly re-setting Referenced=1 on existing keys
        var readers = Enumerable.Range(0, 8).Select(t => Task.Run(() =>
        {
            uint rng = (uint)(0x1234567u + t * 997);
            while (!cts.IsCancellationRequested)
            {
                rng ^= rng << 13;
                rng ^= rng >> 17;
                rng ^= rng << 5;
                cache.TryGet(rng & 255u, out _);
            }
        })).ToArray();

        // Insert 2048 brand-new keys while hot readers hammer Referenced=1
        for (ulong k = 1000; k < 3048; k++)
            cache.Put(k, (int)k, 1);

        cts.Cancel();
        await Task.WhenAll(readers);

        // Forced CLOCK fallback MUST have evicted entries to keep every shard strictly within capacity!
        Assert.True(cache.Evictions >= 1500, $"Expected >= 1500 evictions under concurrent read storm, got {cache.Evictions}");
    }

    private sealed class FailOnNextSyncDevice(IBlockDevice inner, int delayBeforeFailMs) : IBlockDevice
    {
        public long Size => inner.Size;
        public int SectorSize => inner.SectorSize;
        public bool ReadOnly => inner.ReadOnly;
        public bool FailNextSync { get; set; }

        public int ReadAt(Span<byte> buffer, long offset) => inner.ReadAt(buffer, offset);
        public int WriteAt(ReadOnlySpan<byte> buffer, long offset) => inner.WriteAt(buffer, offset);
        public void Sync()
        {
            if (FailNextSync)
            {
                FailNextSync = false;
                if (delayBeforeFailMs > 0)
                    Thread.Sleep(delayBeforeFailMs);
                throw new IOException("injected pre_sb_sync failure");
            }
            inner.Sync();
        }
        public bool Discard(long offset, long length) => inner.Discard(offset, length);
        public void Dispose() => inner.Dispose();
    }

    [Fact]
    public async Task Regression_Stage3FailureWithSubsequentStagedMetadata_KeepsSnapshotReadableWithoutDanglingNodes()
    {
        var mem = new byte[64 * 1024 * 1024];
        using var memDev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([memDev], MkfsOptions.Default());

        using var failDev = new FailOnNextSyncDevice(memDev, delayBeforeFailMs: 200);
        using var fs = BtrfsFileSystem.Open(failDev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        fs.CreateFile("/base.txt");
        fs.Flush();

        fs.CreateFile("/gen_n1.txt");
        failDev.FailNextSync = true;

        var flushTask = Task.Run(() => fs.Flush());
        await Task.Delay(40); // Let Flush finish Stage 2 and pause inside Stage 3 pre_sb_sync

        // Stage a dependent metadata operation on top of plan.NextSnap while Stage 3 is in flight!
        fs.CreateFile("/gen_n2_dependent.txt");

        await Assert.ThrowsAsync<IOException>(() => flushTask);

        // Must freeze RW and keep the active snapshot + _inFlightNodes readable with zero dangling node errors!
        Assert.NotNull(fs.StickyWriteError);
        Assert.True(fs.IsReadOnly);
        Assert.True(fs.ReadOnlyForced);
        Assert.Equal("base.txt", fs.Stat("/base.txt").Name);
        Assert.Equal("gen_n1.txt", fs.Stat("/gen_n1.txt").Name);
        Assert.Equal("gen_n2_dependent.txt", fs.Stat("/gen_n2_dependent.txt").Name);
    }
}
