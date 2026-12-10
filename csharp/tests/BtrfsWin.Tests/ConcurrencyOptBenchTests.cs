using System.Diagnostics;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

/// <summary>
/// Extreme concurrency &amp; microarchitecture benchmark suite for C# Btrfs-win:
/// 1. ShardedLruCache 16-thread concurrent read/mixed throughput &amp; tail latency
/// 2. WinFspDirCaseCache 16-thread concurrent lookup throughput &amp; heap allocation per op
/// 3. Concurrent large-file commit with slow pre_sb_sync vs concurrent CreateFile/Stat metadata latency
/// 4. VhdxBlockDevice 16-thread concurrent random writes on pre-allocated blocks
/// 5. SIMD IsAllZero, CompProbe &amp; parallel BLAKE2b/CRC32C throughput
/// 6. 16-thread StatByIno + case-insensitive path resolution throughput &amp; allocation
/// 7. High-concurrency mixed writers + metadata mutators + readers stress test
/// (Crash-consistency, TRIM, pin-rollback, and VHDX journal regressions live in <see cref="CrashAndDurabilityMatrixTests"/>.)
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
        // Reproduces production HDD pre_sb_sync (250 ms per Sync) while concurrent threads do CreateFile & Stat,
        // synchronized deterministically via CrashSimBlockDevice.OnPreSbSync (no blind Thread.Sleep head-start!).
        using var sim = new CrashSimBlockDevice(128L * 1024 * 1024, sectorSize: 512, zeroOnDiscard: false);
        var mkOpts = MkfsOptions.Default();
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        BtrfsMkfs.Format([sim], mkOpts);
        sim.Sync();

        const int syncDelayMs = 250;
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            Compression = BtrfsConstants.CompressZstd,
            DirtyFlushThresholdBytes = 4L * 1024 * 1024,
            DirtyBackpressureBytes = 32L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var dataFi = fs.CreateFileAndStat("/big_stream.bin", 0x1A4);
        fs.CreateFile("/stat_target.txt");
        fs.Flush();

        byte[] compressible = new byte[6 * 1024 * 1024];
        byte[] pat = "Btrfs-win concurrent commit benchmark repeating payload 0123456789 ABCDEF!\n"u8.ToArray();
        for (int i = 0; i < compressible.Length; i++)
            compressible[i] = pat[i % pat.Length];

        fs.WriteAtByIno(dataFi.SubvolId, dataFi.Ino, compressible, 0);

        using var preSbEntered = new ManualResetEventSlim(false);
        sim.SyncDelayMs = syncDelayMs;
        sim.OnPreSbSync = () => preSbEntered.Set();

        var flushTask = Task.Run(() => fs.Flush());
        Assert.True(preSbEntered.Wait(TimeSpan.FromSeconds(10)), "Flush never entered pre_sb_sync");

        // Run concurrent CreateFile + Stat directly inside the active pre_sb_sync window!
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
        }
        swMeta.Stop();

        await flushTask;
        sim.OnPreSbSync = null;
        sim.SyncDelayMs = 0;
        fs.Flush();

        var (cP50, cP99, cMax) = ComputePercentilesUs(createLatTicks);
        var (sP50, sP99, sMax) = ComputePercentilesUs(statLatTicks);

        Assert.Equal(0, fs.Check(checkData: true).Errors);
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
        using var sim = new CrashSimBlockDevice(128L * 1024 * 1024, sectorSize: 512, zeroOnDiscard: true);
        var mkOpts = MkfsOptions.Default();
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        BtrfsMkfs.Format([sim], mkOpts);
        sim.Sync();

        sim.SyncDelayMs = 40;
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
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
    public async Task Bench7_Phase3PendingDataIo_W3MetaTailLatency_And_ParallelCheckReadThroughput()
    {
        // Part A: W3-style concurrent large write (slow VHDX/disk data writes) + concurrent CreateFile/Stat.
        // Because data I/O now executes in Phase 3 outside _metaLock, metadata P99 stays sub-millisecond!
        using var sim = new CrashSimBlockDevice(128L * 1024 * 1024, sectorSize: 512, zeroOnDiscard: false);
        var mkOpts = MkfsOptions.Default();
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        BtrfsMkfs.Format([sim], mkOpts);
        sim.Sync();

        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            Compression = BtrfsConstants.CompressNone,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 64L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        fs.CreateFile("/stat_anchor.txt");
        var bigFi = fs.CreateFileAndStat("/w3_stream.bin", 0x1A4);
        fs.Flush();

        byte[] payload16M = new byte[16 * 1024 * 1024];
        new Random(7001).NextBytes(payload16M);
        for (int off = 0; off < payload16M.Length; off += 64 * 1024)
            fs.WriteAtByIno(bigFi.SubvolId, bigFi.Ino, payload16M.AsSpan(off, 64 * 1024), off);

        using var enteredPhase3 = new ManualResetEventSlim(false);
        fs.OnBeforePhase3DataWriteForTest = () =>
        {
            enteredPhase3.Set();
            Thread.Sleep(180); // Simulate slow 180 ms dynamic-VHDX data write burst in Phase 3!
        };

        var flushTask = Task.Run(() => fs.Flush());
        Assert.True(enteredPhase3.Wait(TimeSpan.FromSeconds(10)));

        const int metaOps = 60;
        var createTicks = new long[metaOps];
        var statTicks = new long[metaOps];
        for (int i = 0; i < metaOps; i++)
        {
            long t0 = Stopwatch.GetTimestamp();
            fs.CreateFile($"/w3_meta_{i:D3}.txt");
            createTicks[i] = Stopwatch.GetTimestamp() - t0;

            long t1 = Stopwatch.GetTimestamp();
            _ = fs.Stat("/stat_anchor.txt");
            statTicks[i] = Stopwatch.GetTimestamp() - t1;
        }
        await flushTask;
        fs.OnBeforePhase3DataWriteForTest = null;
        fs.Flush();

        var (cP50, cP99, cMax) = ComputePercentilesUs(createTicks);
        var (sP50, sP99, sMax) = ComputePercentilesUs(statTicks);
        Assert.True(cP99 < 50_000, $"Expected CreateFile P99 < 50 ms during 180 ms Phase-3 data write, got {cP99 / 1000.0:F2} ms");

        // Part B: 64 MiB BLAKE2b offline check -data + 4 MiB direct read throughput.
        const int benchBytes = 64 * 1024 * 1024;
        var mem = new byte[160 * 1024 * 1024];
        using var memDev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([memDev], mkOpts);
        using var fsBench = BtrfsFileSystem.Open(memDev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            Compression = BtrfsConstants.CompressNone,
            DirtyFlushThresholdBytes = 64L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });
        var f64 = fsBench.CreateFileAndStat("/seq_64m.bin", 0x1A4);
        byte[] chunk4M = new byte[4 * 1024 * 1024];
        new Random(7002).NextBytes(chunk4M);
        for (int off = 0; off < benchBytes; off += chunk4M.Length)
            fsBench.WriteAtByIno(f64.SubvolId, f64.Ino, chunk4M, off);
        fsBench.Flush();

        // Warmup once, then measure check -data & 4 MiB direct read
        Assert.Equal(0, fsBench.Check(checkData: true).Errors);
        var swCheck = Stopwatch.StartNew();
        var rep = fsBench.Check(checkData: true);
        swCheck.Stop();
        Assert.Equal(0, rep.Errors);
        double checkMbps = (benchBytes / (1024.0 * 1024.0)) / swCheck.Elapsed.TotalSeconds;

        byte[] readBuf = new byte[4 * 1024 * 1024];
        // Warmup read
        _ = fsBench.ReadAtByIno(f64.SubvolId, f64.Ino, readBuf, 0, out _);
        var swRead = Stopwatch.StartNew();
        for (int off = 0; off < benchBytes; off += readBuf.Length)
        {
            int n = fsBench.ReadAtByIno(f64.SubvolId, f64.Ino, readBuf, off, out _);
            Assert.Equal(readBuf.Length, n);
        }
        swRead.Stop();
        double readMbps = (benchBytes / (1024.0 * 1024.0)) / swRead.Elapsed.TotalSeconds;

        _output.WriteLine($"[BENCH7 Phase3+ParVerify] W3Create(180ms data IO): p50={cP50:F1} us p99={cP99:F1} us max={cMax / 1000.0:F2} ms | Stat p99={sP99:F1} us | CheckData(64M BLAKE2b)={swCheck.Elapsed.TotalMilliseconds:F1} ms ({checkMbps:F0} MiB/s) | DirectRead(64M BLAKE2b 4M chunks)={swRead.Elapsed.TotalMilliseconds:F1} ms ({readMbps:F0} MiB/s)");
    }

    [Fact]
    public void Bench8_SimdBlake2b_4LaneVs8LaneVsSingle_Throughput()
    {
        const int totalBytes = 64 * 1024 * 1024; // 16,384 x 4 KiB sectors
        const int numSectors = totalBytes / 4096;
        byte[] data = new byte[totalBytes];
        new Random(8801).NextBytes(data);
        byte[] outSingle = new byte[numSectors * 32];
        byte[] outAvx2 = new byte[numSectors * 32];
        byte[] outAvx512 = new byte[numSectors * 32];
        byte[] outPar4 = new byte[numSectors * 32];
        byte[] outPar8 = new byte[numSectors * 32];

        // Warmup all paths once
        for (int i = 0; i < 64; i++)
            Checksums.Blake2b256(data.AsSpan(i * 4096, 4096), outSingle.AsSpan(i * 32, 32));
        if (System.Runtime.Intrinsics.X86.Avx2.IsSupported)
            SimdBlake2b.HashBatch4K_Avx2(data, 64, outAvx2);
        if (System.Runtime.Intrinsics.X86.Avx512F.IsSupported)
            SimdBlake2b.HashBatch4K_Avx512(data, 64, outAvx512);

        // Single-threaded 64 MiB
        var swSingle1T = Stopwatch.StartNew();
        for (int i = 0; i < numSectors; i++)
            Checksums.Blake2b256(data.AsSpan(i * 4096, 4096), outSingle.AsSpan(i * 32, 32));
        swSingle1T.Stop();

        var swAvx2_1T = Stopwatch.StartNew();
        if (System.Runtime.Intrinsics.X86.Avx2.IsSupported)
            SimdBlake2b.HashBatch4K_Avx2(data, numSectors, outAvx2);
        swAvx2_1T.Stop();

        var swAvx512_1T = Stopwatch.StartNew();
        if (System.Runtime.Intrinsics.X86.Avx512F.IsSupported)
            SimdBlake2b.HashBatch4K_Avx512(data, numSectors, outAvx512);
        swAvx512_1T.Stop();

        if (System.Runtime.Intrinsics.X86.Avx2.IsSupported)
            Assert.True(outAvx2.AsSpan().SequenceEqual(outSingle));
        if (System.Runtime.Intrinsics.X86.Avx512F.IsSupported)
            Assert.True(outAvx512.AsSpan().SequenceEqual(outSingle));

        // 16-thread Parallel 64 MiB (simulating W1 256 MiB / 4 windows -> scales by 4x)
        int maxDop = Math.Min(Environment.ProcessorCount, 16);
        const int sectorsPerTask = 64;
        int numTasks = numSectors / sectorsPerTask;

        var swSingleMT = Stopwatch.StartNew();
        Parallel.For(0, numTasks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
        {
            int s0 = t * sectorsPerTask;
            for (int k = 0; k < sectorsPerTask; k++)
                Checksums.Blake2b256(data.AsSpan((s0 + k) * 4096, 4096), outSingle.AsSpan((s0 + k) * 32, 32));
        });
        swSingleMT.Stop();

        var swAvx2MT = Stopwatch.StartNew();
        if (System.Runtime.Intrinsics.X86.Avx2.IsSupported)
        {
            Parallel.For(0, numTasks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
            {
                int s0 = t * sectorsPerTask;
                SimdBlake2b.HashBatch4K_Avx2(data.AsSpan(s0 * 4096, sectorsPerTask * 4096), sectorsPerTask, outPar4.AsSpan(s0 * 32, sectorsPerTask * 32));
            });
        }
        swAvx2MT.Stop();

        var swAvx512MT = Stopwatch.StartNew();
        if (System.Runtime.Intrinsics.X86.Avx512F.IsSupported)
        {
            Parallel.For(0, numTasks, new ParallelOptions { MaxDegreeOfParallelism = maxDop }, t =>
            {
                int s0 = t * sectorsPerTask;
                SimdBlake2b.HashBatch4K_Avx512(data.AsSpan(s0 * 4096, sectorsPerTask * 4096), sectorsPerTask, outPar8.AsSpan(s0 * 32, sectorsPerTask * 32));
            });
        }
        swAvx512MT.Stop();

        double gib = totalBytes / (1024.0 * 1024.0 * 1024.0);
        _output.WriteLine(
            $"[BENCH8 BLAKE2b 64MiB] " +
            $"1T: Single={swSingle1T.Elapsed.TotalMilliseconds:F1}ms ({gib / swSingle1T.Elapsed.TotalSeconds:F2} GiB/s) | " +
            $"AVX2-4L={swAvx2_1T.Elapsed.TotalMilliseconds:F1}ms ({gib / Math.Max(swAvx2_1T.Elapsed.TotalSeconds, 1e-9):F2} GiB/s) | " +
            $"AVX512-8L={swAvx512_1T.Elapsed.TotalMilliseconds:F1}ms ({gib / Math.Max(swAvx512_1T.Elapsed.TotalSeconds, 1e-9):F2} GiB/s) || " +
            $"{maxDop}T: Single={swSingleMT.Elapsed.TotalMilliseconds:F1}ms ({gib / swSingleMT.Elapsed.TotalSeconds:F2} GiB/s) | " +
            $"AVX2-4L={swAvx2MT.Elapsed.TotalMilliseconds:F1}ms ({gib / Math.Max(swAvx2MT.Elapsed.TotalSeconds, 1e-9):F2} GiB/s) | " +
            $"AVX512-8L={swAvx512MT.Elapsed.TotalMilliseconds:F1}ms ({gib / Math.Max(swAvx512MT.Elapsed.TotalSeconds, 1e-9):F2} GiB/s)");
    }
}
