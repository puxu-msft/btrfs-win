using System.Diagnostics;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

/// <summary>
/// Systematic, extensible crash-consistency, durability-barrier, TRIM-safety, and concurrency invariant test matrix.
/// Built on the shared <see cref="CrashSimBlockDevice"/> harness (separate volatile OS page cache vs durable disk image,
/// real zero-on-discard TRIM, and deterministic synchronization hooks with zero Thread.Sleep race windows).
/// </summary>
public sealed class CrashAndDurabilityMatrixTests : IDisposable
{
    private readonly string _tempDir;

    public CrashAndDurabilityMatrixTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "btrfs_csharp_crash_matrix_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private static CrashSimBlockDevice CreateFormattedCrashSim(
        long sizeBytes = 64L * 1024 * 1024,
        ushort csumType = BtrfsConstants.CsumTypeCrc32c,
        ulong metadataProfile = BtrfsConstants.BlockGroupDup,
        bool zeroOnDiscard = true)
    {
        var dev = new CrashSimBlockDevice(sizeBytes, sectorSize: 512, zeroOnDiscard: zeroOnDiscard);
        var mk = MkfsOptions.Default();
        mk.CsumType = csumType;
        mk.MetadataProfile = metadataProfile;
        BtrfsMkfs.Format([dev], mk);
        dev.Sync();
        dev.ResetStats();
        return dev;
    }

    private static List<FileExtent> GetFileExtents(BtrfsFileSystem fs, ulong subvolId, ulong ino)
    {
        var snap = fs.CurrentSnapshot();
        var list = new List<FileExtent>();
        fs.ScanRangeSnap(
            snap,
            snap.Subvols[subvolId].Bytenr,
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0),
            new DiskKey(ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
            it => { list.Add(FileExtent.Parse(it.Key.Offset, it.Span)); return true; });
        return list;
    }

    private static void AssertDurableImageClean(CrashSimBlockDevice sim, Action<BtrfsFileSystem>? extraVerify = null)
    {
        using var durableRo = sim.OpenDurableSnapshotReadOnly();
        using var roFs = BtrfsFileSystem.Open(durableRo);
        var check = roFs.Check(checkData: true);
        Assert.True(check.Errors == 0, string.Join("\n", check.Findings.Select(f => f.Message)));
        extraVerify?.Invoke(roFs);
    }

    // =========================================================================
    // Tier 1: Host Page-Cache Process Crash -> Reopen Barrier -> Power Loss
    // =========================================================================

    [Fact]
    public void Tier1_HostPageCacheSurvival_ReopenBarrier_ThenPowerLoss_NeverCorruptsPriorOrNewGen()
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, zeroOnDiscard: true);

        byte[] gen1Data = new byte[512 * 1024];
        new Random(1001).NextBytes(gen1Data);
        byte[] gen2Data = new byte[512 * 1024];
        new Random(1002).NextBytes(gen2Data);
        byte[] gen3Data = new byte[512 * 1024];
        new Random(1003).NextBytes(gen3Data);

        // Process A: commit gen G-1 durably, then overwrite in deferred on-flush commit G (SB G stays only in OS page cache!).
        ulong genG;
        {
            var viewA = sim.OpenVolatileView(readOnly: false);
            var fsA = BtrfsFileSystem.Open(viewA, new BtrfsOptions
            {
                SyncMode = false,
                AsyncWriteback = false,
                PostSbSync = PostSbSyncMode.OnFlush,
                DiscardOnFree = true,
                DirtyFlushThresholdBytes = 256L * 1024,
                BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
            });

            var fA = fsA.CreateFileAndStat("/target.bin", 0x1A4);
            fsA.WriteAtByIno(fA.SubvolId, fA.Ino, gen1Data, 0);
            fsA.Flush(); // Gen G-1 durable on platter

            // Overwrite via threshold commit (syncToDisk == false): pre_sb_sync ran, SB G written ONLY to volatile page cache!
            fsA.WriteAtByIno(fA.SubvolId, fA.Ino, gen2Data, 0);
            genG = fsA.Superblock.Generation;
            Assert.True(fsA.NeedsDiskSync);
            Assert.True(fsA.SyncedSuperblockGeneration < genG);

            // Simulate sudden PROCESS CRASH (no Flush, no Dispose) — OS page cache still holds SB G, platter still holds G-1!
            // Verify durable platter right now still recovers clean G-1!
            AssertDurableImageClean(sim, ro => Assert.True(ro.ReadFile("/target.bin").AsSpan().SequenceEqual(gen1Data)));
        }

        // Process B: writable reopen on the surviving OS page cache MUST run an initial SyncAll() barrier so SB G
        // becomes durable BEFORE Process B allocates/reuses any blocks freed in G!
        int syncsBeforeReopen = sim.TotalSyncCount;
        using (var viewB = sim.OpenVolatileView(readOnly: false))
        using (var fsB = BtrfsFileSystem.Open(viewB, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DiscardOnFree = true,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            Assert.True(sim.TotalSyncCount > syncsBeforeReopen, "Writable Open() must flush OS page cache barrier");
            Assert.Equal(genG, fsB.Superblock.Generation);

            // Process B writes gen3Data (may freely reuse blocks freed in G now that SB G is durable) WITHOUT final Flush!
            var fB = fsB.CreateFileAndStat("/reused_after_reopen.bin", 0x1A4);
            fsB.WriteAtByIno(fB.SubvolId, fB.Ino, gen3Data, 0);

            // Sudden MACHINE POWER LOSS before Process B finishes post_sb_sync!
            sim.SimulatePowerLoss();
        }

        // After sudden power loss, durable platter MUST be 100% consistent (at gen G with gen2Data intact, never corrupt G-1)!
        AssertDurableImageClean(sim, ro =>
        {
            Assert.True(ro.Superblock.Generation >= genG);
            Assert.True(ro.ReadFile("/target.bin").AsSpan().SequenceEqual(gen2Data));
        });
    }

    // =========================================================================
    // Tier 2: Barrier Fault Injection, Partial SB Mirror Flush & Unflushed VHDX BAT
    // =========================================================================

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void Tier2_PartialSuperblockMirrorFlush_ReopenAndSecondPowerLoss_StaysConsistent(int mirrorIndex)
    {
        // Need >= 70 MiB so backup Superblock mirror 1 at 64 MiB exists!
        using var sim = CreateFormattedCrashSim(80L * 1024 * 1024, zeroOnDiscard: true);

        byte[] v1 = new byte[128 * 1024];
        new Random(2001).NextBytes(v1);
        byte[] v2 = new byte[300 * 1024];
        new Random(2002).NextBytes(v2);
        byte[] v3 = new byte[300 * 1024];
        new Random(2003).NextBytes(v3);

        ulong gen2;
        {
            var view = sim.OpenVolatileView(readOnly: false);
            var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
            {
                SyncMode = false,
                AsyncWriteback = false,
                PostSbSync = PostSbSyncMode.OnFlush,
                DirtyFlushThresholdBytes = 256L * 1024,
                BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
            });
            var f = fs.CreateFileAndStat("/mirror.bin", 0x1A4);
            fs.WriteAtByIno(f.SubvolId, f.Ino, v1, 0);
            fs.Flush();

            // Write gen 2 with deferred post_sb_sync (pre_sb_sync made all gen 2 tree/data blocks durable).
            fs.WriteAtByIno(f.SubvolId, f.Ino, v2, 0);
            gen2 = fs.Superblock.Generation;

            // Simulate torn power loss where ONLY one superblock mirror (0 or 1) reached platter!
            sim.SimulatePartialSuperblockMirrorFlush(mirrorIndex);
        }

        // Reopen writable after torn mirror power loss: must pick highest valid mirror (gen2), sync, and accept new writes!
        using (var view2 = sim.OpenVolatileView(readOnly: false))
        using (var fs2 = BtrfsFileSystem.Open(view2, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            Assert.Equal(gen2, fs2.Superblock.Generation);
            Assert.True(fs2.ReadFile("/mirror.bin").AsSpan().SequenceEqual(v2));

            var f2 = fs2.CreateFileAndStat("/after_torn_sb.bin", 0x1A4);
            fs2.WriteAtByIno(f2.SubvolId, f2.Ino, v3, 0); // deferred commit (not post-synced)
            sim.SimulatePowerLoss(); // Second power loss before post_sb_sync!
        }

        AssertDurableImageClean(sim, ro =>
        {
            Assert.True(ro.Superblock.Generation >= gen2);
            Assert.True(ro.ReadFile("/mirror.bin").AsSpan().SequenceEqual(v2));
        });
    }

    [Fact]
    public async Task Tier2_PreSbSyncFault_DeterministicWindow_WithSubsequentStagedMetadata_KeepsSnapshotReadable()
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, zeroOnDiscard: false);
        using var enteredPreSb = new ManualResetEventSlim(false);
        using var allowFail = new ManualResetEventSlim(false);

        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        fs.CreateFile("/base.txt");
        fs.Flush();

        fs.CreateFile("/gen_n1.txt");
        sim.FailNextPreSbSync = true;
        sim.OnPreSbSync = () =>
        {
            enteredPreSb.Set();
            Assert.True(allowFail.Wait(TimeSpan.FromSeconds(10)));
        };

        var flushTask = Task.Run(() => fs.Flush());
        Assert.True(enteredPreSb.Wait(TimeSpan.FromSeconds(10)), "Flush never reached pre_sb_sync");

        // Deterministically stage a dependent metadata op while Stage 3 is paused INSIDE pre_sb_sync!
        fs.CreateFile("/gen_n2_dependent.txt");
        allowFail.Set();

        await Assert.ThrowsAsync<IOException>(() => flushTask);

        // Must freeze RW and keep active snapshot + _inFlightNodes readable with zero dangling node errors,
        // while durable platter still recovers clean /base.txt!
        Assert.NotNull(fs.StickyWriteError);
        Assert.True(fs.IsReadOnly);
        Assert.True(fs.ReadOnlyForced);
        Assert.Equal("base.txt", fs.Stat("/base.txt").Name);
        Assert.Equal("gen_n1.txt", fs.Stat("/gen_n1.txt").Name);
        Assert.Equal("gen_n2_dependent.txt", fs.Stat("/gen_n2_dependent.txt").Name);
        AssertDurableImageClean(sim, ro => Assert.True(ro.TryStat("/base.txt", out _)));
    }

    [Fact]
    public void Tier2_PrepareDirtyBatchFault_PreservesBothStagedMetadataAndDirtyDataAtomically()
    {
        using var sim = CreateFormattedCrashSim(32L * 1024 * 1024, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            Compression = BtrfsConstants.CompressZstd,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var fi = fs.CreateFileAndStat("/prep_data.bin", 0x1A4);
        fs.Flush();

        // Stage a brand-new file (in _stagedTx) AND buffer dirty writes on /prep_data.bin.
        fs.CreateFile("/staged_must_survive.txt");
        byte[] payload = new byte[256 * 1024];
        new Random(2050).NextBytes(payload);
        fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);

        fs.InjectPrepareBatchFaultForTest = () => throw new InvalidOperationException("injected prepare fault");
        Assert.Throws<InvalidOperationException>(() => fs.Flush());

        // Staged metadata, restored dirty buffers, zero _flushingBytes, and sticky write error must ALL hold!
        Assert.NotNull(fs.StickyWriteError);
        Assert.Equal(0, fs.CurrentFlushingBytes);
        Assert.True(fs.CurrentDirtyBytes >= payload.Length);
        Assert.True(fs.TryStat("/staged_must_survive.txt", out _));
        Assert.True(fs.ReadFile("/prep_data.bin").AsSpan().SequenceEqual(payload));

        fs.InjectPrepareBatchFaultForTest = null;
        Assert.Throws<BtrfsException>(() => fs.Flush());
    }

    [Fact]
    public void Tier2_DynamicVhdx_UnflushedDeferredBatSnapshot_ReopensCleanWithoutCorruptPointers()
    {
        if (!OperatingSystem.IsWindows())
            return;

        string vhdxPath = Path.Combine(_tempDir, "unflushed_bat_crash.vhdx");
        string crashCopyPath = Path.Combine(_tempDir, "unflushed_bat_crash_copy.vhdx");
        VhdxNative.Create(vhdxPath, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);

        byte[] committedPayload = new byte[64 * 1024];
        new Random(2099).NextBytes(committedPayload);

        using (var dev = VhdxBlockDevice.Open(vhdxPath, readOnly: false))
        {
            BtrfsMkfs.Format([dev], MkfsOptions.Default());
            dev.Sync();
        }

        using (var dev = VhdxBlockDevice.Open(vhdxPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        }))
        {
            var f = fs.CreateFileAndStat("/durable.bin", 0x1A4);
            fs.WriteAtByIno(f.SubvolId, f.Ino, committedPayload, 0);
            fs.Flush();

            // Allocate brand-new VHDX payload blocks directly (deferred BAT, NOT yet synced to on-disk BAT!).
            byte[] unpub = new byte[4096];
            unpub.AsSpan().Fill(0xEE);
            long farOff = 20L * (long)dev.BlockSize;
            dev.WriteAt(unpub, farOff);
            Assert.True(dev.PendingBatCount > 0);

            // Snapshot the host VHDX file BEFORE dev.Sync() publishes BAT (simulating crash before BAT publication).
            using (var src = new FileStream(vhdxPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var dst = new FileStream(crashCopyPath, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                src.CopyTo(dst);
            }

            // On the crash snapshot: farOff block's BAT entry is still NotPresent (reads clean zeros) AND Btrfs check -data == 0!
            using (var roDev = VhdxBlockDevice.Open(crashCopyPath, readOnly: true))
            {
                byte[] probe = new byte[4096];
                roDev.ReadAt(probe, farOff);
                Assert.True(CpuCapabilities.IsAllZero(probe), "Unpublished BAT entry leaked onto disk before Sync()!");

                using var roFs = BtrfsFileSystem.Open(roDev);
                Assert.Equal(0, roFs.Check(checkData: true).Errors);
                Assert.True(roFs.ReadFile("/durable.bin").AsSpan().SequenceEqual(committedPayload));
            }
        }
    }

    // =========================================================================
    // Tier 3: PostSbSync Modes, Multi-BG Pin Rollback, Zero-TRIM & NoSpace Recovery
    // =========================================================================

    [Theory]
    [InlineData(PostSbSyncMode.Always)]
    [InlineData(PostSbSyncMode.OnFlush)]
    public void Tier3_PostSbSyncMode_AlwaysVsOnFlush_BarriersAndMetricsAlignment(PostSbSyncMode mode)
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, zeroOnDiscard: true);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = mode,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });
        sim.ResetStats();

        var fi = fs.CreateFileAndStat("/mode_test.bin", 0x1A4);
        byte[] chunk = new byte[300 * 1024];
        new Random(3001).NextBytes(chunk);
        fs.WriteAtByIno(fi.SubvolId, fi.Ino, chunk, 0); // intermediate threshold commit

        Assert.False(sim.SawSbWriteBeforePreSync);
        Assert.True(sim.PreSbSyncCount >= 1);

        if (mode == PostSbSyncMode.OnFlush)
        {
            Assert.Equal(0, sim.PostSbSyncCount);
            Assert.True(Volatile.Read(ref fs.Metrics.PostSbSyncSkipped) >= 1);
            Assert.Equal(0, Volatile.Read(ref fs.Metrics.PostSbSyncTicks));
            Assert.True(fs.NeedsDiskSync);
            Assert.True(fs.SyncedSuperblockGeneration < fs.Superblock.Generation);

            // Empty explicit Flush() MUST still flush pending superblock to durable storage!
            int syncsBefore = sim.TotalSyncCount;
            fs.Flush();
            Assert.True(sim.TotalSyncCount > syncsBefore);
            Assert.Equal(1, sim.PostSbSyncCount);
            Assert.False(fs.NeedsDiskSync);
            Assert.Equal(fs.Superblock.Generation, fs.SyncedSuperblockGeneration);
        }
        else
        {
            Assert.Equal(0, Volatile.Read(ref fs.Metrics.PostSbSyncSkipped));
            Assert.True(sim.PostSbSyncCount >= 1);
            Assert.False(fs.NeedsDiskSync);
            Assert.Equal(fs.Superblock.Generation, fs.SyncedSuperblockGeneration);
        }

        byte[] jsonBytes = BtrfsMetrics.SerializeSnapshotJson(fs);
        using var doc = JsonDocument.Parse(jsonBytes);
        var cfgElem = doc.RootElement.GetProperty("config");
        var commitElem = doc.RootElement.GetProperty("commit");
        Assert.Equal(BtrfsOptions.PostSbSyncModeName(mode), cfgElem.GetProperty("post_sb_sync").GetString());
        Assert.False(cfgElem.GetProperty("effective_vhdx_log").GetBoolean());
        Assert.Equal(fs.CommittedSuperblockGeneration, commitElem.GetProperty("last_written_sb_gen").GetUInt64());
        Assert.Equal(fs.SyncedSuperblockGeneration, commitElem.GetProperty("last_synced_sb_gen").GetUInt64());
        Assert.Equal(fs.TotalPinnedBytes, commitElem.GetProperty("pending_pin_bytes").GetUInt64());
        AssertDurableImageClean(sim);
    }

    [Fact]
    public void Tier3_ZeroingTrim_CoversBothExplicitDiscardFreeSpaceAndOnlineDeferredTrim()
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, zeroOnDiscard: true);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DiscardOnFree = true,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        // 1. Online deferred TRIM gating + reuse protection across transactions.
        var fA = fs.CreateFileAndStat("/a.bin", 0x1A4);
        var fB = fs.CreateFileAndStat("/b.bin", 0x1A4);
        byte[] a1 = new byte[512 * 1024];
        new Random(3101).NextBytes(a1);
        fs.WriteAtByIno(fA.SubvolId, fA.Ino, a1, 0);
        fs.Flush();

        var e1 = Assert.Single(GetFileExtents(fs, fA.SubvolId, fA.Ino));
        int discardsBeforeOverwrite = sim.Discards.Count;

        // Overwrite /a.bin via unsynced threshold commit -> E1 pinned_awaiting_sync, TRIM MUST be gated!
        byte[] a2 = new byte[512 * 1024];
        new Random(3102).NextBytes(a2);
        fs.WriteAtByIno(fA.SubvolId, fA.Ino, a2, 0);
        ulong genG = fs.Superblock.Generation;
        Assert.True(fs.NeedsDiskSync);
        Assert.True(fs.PendingDiscardCount > 0);
        Assert.Equal(discardsBeforeOverwrite, sim.Discards.Count);

        // Next threshold commit writes /b.bin: MUST NOT reuse E1 during Phase 2, AND pre_sb_sync releases E1's TRIM!
        byte[] b1 = new byte[512 * 1024];
        new Random(3103).NextBytes(b1);
        fs.WriteAtByIno(fB.SubvolId, fB.Ino, b1, 0);
        foreach (var fe in GetFileExtents(fs, fB.SubvolId, fB.Ino))
            Assert.False(fe.DiskBytenr < e1.DiskBytenr + e1.DiskNumBytes && fe.DiskBytenr + fe.DiskNumBytes > e1.DiskBytenr);
        Assert.True(fs.SyncedSuperblockGeneration >= genG);
        Assert.True(sim.Discards.Count > discardsBeforeOverwrite);

        // 2. Active-reader pin protection under explicit zero-on-discard DiscardFreeSpace()!
        fs.Flush();
        var e2 = Assert.Single(GetFileExtents(fs, fA.SubvolId, fA.Ino));
        using (var readerLease = fs.AcquireSnapshotLease())
        {
            byte[] a3 = new byte[512 * 1024];
            new Random(3104).NextBytes(a3);
            fs.WriteAtByIno(fA.SubvolId, fA.Ino, a3, 0);
            fs.Flush(); // Superblock synced, but active reader still pins E2!

            Assert.True(fs.TotalPinnedBytes >= e2.DiskNumBytes);
            fs.DiscardFreeSpace(); // Zero-on-discard TRIM MUST NOT touch E2!

            // Verify raw physical bytes of E2 were NOT zeroed while readerLease is held!
            var chunk = readerLease.Snapshot.ChunksMap.FindChunk(e2.DiskBytenr, e2.DiskNumBytes);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            int repCnt = ChunkMap.MapStripeSegment(chunk, e2.DiskBytenr, 4096, reps, out _);
            byte[] physCheck = new byte[4096];
            for (int r = 0; r < repCnt; r++)
            {
                sim.ReadAt(physCheck, reps[r].PhysOffset);
                Assert.True(physCheck.AsSpan().SequenceEqual(a2.AsSpan(0, 4096)), "DiscardFreeSpace zeroed an active-reader pinned extent!");
            }
        }

        // 3. Same-generation unpinned extent reuse (ei.Generation == Gen, pin == false) MUST NOT be erased by deferred TRIM!
        fs.Flush();
        using var view2 = sim.OpenVolatileView(readOnly: false);
        using var fs2 = BtrfsFileSystem.Open(view2, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DiscardOnFree = true,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });
        var fReused = fs2.CreateFileAndStat("/reused_same_gen.bin", 0x1A4);
        fs2.Flush();

        ulong sameGenAddr;
        {
            var snapNow = fs2.CurrentSnapshot();
            var txAlloc = SpaceAllocator.Create(fs2, snapNow);
            var tx = new BtrfsTransaction(fs2, snapNow, txAlloc);
            byte[] dummy = new byte[4096];
            dummy.AsSpan().Fill(0x77);
            sameGenAddr = tx.AllocDataExtent(dummy, BtrfsConstants.FsTreeObjectId, fReused.Ino, 0, withCsum: true);
            tx.QueueDataFree(sameGenAddr, 4096, BtrfsConstants.FsTreeObjectId, fReused.Ino, 0);
            fs2.EnqueueDeferredDiscards(snapNow.Sb.Generation, snapNow.ChunksMap, [(sameGenAddr, 4096UL)]);
        }

        byte[] wantReused = new byte[64 * 1024];
        new Random(3105).NextBytes(wantReused);
        fs2.WriteAtByIno(fReused.SubvolId, fReused.Ino, wantReused, 0);
        fs2.Flush();

        Assert.Contains(GetFileExtents(fs2, fReused.SubvolId, fReused.Ino),
            fe => fe.DiskBytenr <= sameGenAddr && sameGenAddr < fe.DiskBytenr + fe.DiskNumBytes);
        Assert.True(fs2.ReadFile("/reused_same_gen.bin").AsSpan().SequenceEqual(wantReused));
        AssertDurableImageClean(sim);
    }

    [Fact]
    public void Tier3_CrossBlockGroupPins_SurvivePrePublishRollbackAndAllocatorRebuild()
    {
        // Size payload dynamically above the initial DATA BG length so extents are guaranteed to span >= 2 DATA BGs!
        using var sim = CreateFormattedCrashSim(128L * 1024 * 1024, zeroOnDiscard: true);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        ulong initialDataBgLen = fs.BlockGroups().First(bg => (bg.Flags & BtrfsConstants.BlockGroupData) != 0).Length;
        int eachFileSize = checked((int)Math.Min(initialDataBgLen / 2 + 2UL * 1024 * 1024, 24UL * 1024 * 1024));

        fs.Mkdir("/existing_dir");
        var f1 = fs.CreateFileAndStat("/bg_span_1.bin", 0x1A4);
        var f2 = fs.CreateFileAndStat("/bg_span_2.bin", 0x1A4);
        byte[] pad1 = new byte[eachFileSize];
        new Random(3201).NextBytes(pad1);
        byte[] pad2 = new byte[eachFileSize];
        new Random(3202).NextBytes(pad2);

        fs.WriteAtByIno(f1.SubvolId, f1.Ino, pad1, 0);
        fs.WriteAtByIno(f2.SubvolId, f2.Ino, pad2, 0);
        fs.Flush();

        var exts1 = GetFileExtents(fs, f1.SubvolId, f1.Ino);
        var exts2 = GetFileExtents(fs, f2.SubvolId, f2.Ino);
        var bgs = fs.BlockGroups().Where(bg => (bg.Flags & BtrfsConstants.BlockGroupData) != 0).ToList();
        Assert.True(bgs.Count >= 2, $"Expected >= 2 DATA block groups, got {bgs.Count}");

        var bgIdsWithExtents = new HashSet<ulong>();
        var protectedRanges = new List<(ulong Start, ulong End)>();
        foreach (var fe in exts1.Concat(exts2))
        {
            protectedRanges.Add((fe.DiskBytenr, fe.DiskBytenr + fe.DiskNumBytes));
            var ownerBg = bgs.FirstOrDefault(bg => fe.DiskBytenr >= bg.Start && fe.DiskBytenr < bg.Start + bg.Length);
            if (ownerBg is not null && ownerBg.Length > 0) bgIdsWithExtents.Add(ownerBg.Start);
        }
        Assert.True(bgIdsWithExtents.Count >= 2, "Test extents must span at least 2 distinct DATA block groups");

        // Remove BOTH files (freeing extents across >= 2 DATA BGs) and commit via unsynced threshold write!
        fs.Remove("/bg_span_1.bin");
        fs.Remove("/bg_span_2.bin");
        var fTrigger = fs.CreateFileAndStat("/trigger_unsynced.bin", 0x1A4);
        byte[] trig = new byte[300 * 1024];
        new Random(3203).NextBytes(trig);
        fs.WriteAtByIno(fTrigger.SubvolId, fTrigger.Ino, trig, 0);

        Assert.True(fs.NeedsDiskSync);
        ulong expectedPinned = (ulong)pad1.Length + (ulong)pad2.Length;
        Assert.True(fs.TotalPinnedBytes >= expectedPinned);

        // Force pre-publish RunTx rollback (destroys & rebuilds SpaceAllocator) + verify ALL cross-BG pins survive!
        var ex = Assert.Throws<BtrfsException>(() => fs.WriteFile("/existing_dir", trig));
        Assert.Equal(BtrfsErrorKind.IsDir, ex.Kind);
        Assert.True(fs.NeedsDiskSync);
        Assert.True(fs.TotalPinnedBytes >= expectedPinned, "Cross-BG pinned_awaiting_sync lost across allocator rebuild!");

        // Write a new 2 MiB file -> rebuilt allocator MUST NOT reuse ANY extent in ANY pinned BG!
        var fNew = fs.CreateFileAndStat("/post_rollback_new.bin", 0x1A4);
        byte[] dNew = new byte[2 * 1024 * 1024];
        new Random(3204).NextBytes(dNew);
        fs.WriteAtByIno(fNew.SubvolId, fNew.Ino, dNew, 0);

        foreach (var fe in GetFileExtents(fs, fNew.SubvolId, fNew.Ino))
        {
            ulong s = fe.DiskBytenr, e = s + fe.DiskNumBytes;
            foreach (var (ps, pe) in protectedRanges)
                Assert.False(s < pe && e > ps, $"Rebuilt allocator reused cross-BG pinned range [0x{ps:x}, 0x{pe:x})!");
        }

        // Flush + verify SetVolumeLabel also drains pins cleanly!
        fs.Flush();
        Assert.False(fs.NeedsDiskSync);
        Assert.Equal(0UL, fs.TotalPinnedBytes);
        AssertDurableImageClean(sim);
    }

    [Fact]
    public void Tier3_DeferredPins_NoSpaceAutoSyncsAndRecoversWithoutStickyError()
    {
        using var sim = CreateFormattedCrashSim(32L * 1024 * 1024, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 2L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        byte[] big1 = new byte[8 * 1024 * 1024];
        new Random(3301).NextBytes(big1);
        var f1 = fs.CreateFileAndStat("/fill1.bin", 0x1A4);
        fs.WriteAtByIno(f1.SubvolId, f1.Ino, big1, 0);
        fs.Flush();

        fs.Remove("/fill1.bin");
        byte[] big2 = new byte[4 * 1024 * 1024];
        new Random(3302).NextBytes(big2);
        var f2 = fs.CreateFileAndStat("/fill2.bin", 0x1A4);
        fs.WriteAtByIno(f2.SubvolId, f2.Ino, big2, 0);
        Assert.True(fs.NeedsDiskSync);
        Assert.True(fs.TotalPinnedBytes >= (ulong)big1.Length);

        // Stage a brand-new file BEFORE writing big3 so the staged CreateFile's DelayedRefs/TreeAlloc
        // MUST survive TxSavepoint rollback + pin-sync retry without losing extent references!
        var fStaged = fs.CreateFileAndStat("/staged_during_nospace_retry.txt", 0x1A4);
        byte[] big3 = new byte[10 * 1024 * 1024];
        new Random(3303).NextBytes(big3);
        var f3 = fs.CreateFileAndStat("/fill3.bin", 0x1A4);
        fs.WriteAtByIno(f3.SubvolId, f3.Ino, big3, 0);
        fs.Flush();

        Assert.Null(fs.StickyWriteError);
        Assert.True(fs.TryStat("/staged_during_nospace_retry.txt", out var stStaged));
        Assert.Equal(fStaged.Ino, stStaged.Ino);
        Assert.True(fs.ReadFile("/fill3.bin").AsSpan().SequenceEqual(big3));
        AssertDurableImageClean(sim);
    }

    // =========================================================================
    // Tier 4: Concurrency Lock-Order, Cache Bounds, VHDX Log Chunking & Config Matrix
    // =========================================================================

    [Fact]
    public async Task Tier4_ReadNodeMissSnap_CorruptDupPrimaryDuringStage3_DeterministicNoAbBaDeadlock()
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, metadataProfile: BtrfsConstants.BlockGroupDup, zeroOnDiscard: false);
        using var enteredStage3 = new ManualResetEventSlim(false);
        using var metaFinished = new ManualResetEventSlim(false);

        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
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

        // Corrupt replica 0 of the FS_TREE root block while replica 1 remains intact.
        var snap = fs.CurrentSnapshot();
        ulong fsRootLogical = snap.Subvols[BtrfsConstants.FsTreeObjectId].Bytenr;
        var chunk = snap.ChunksMap.FindChunk(fsRootLogical, snap.Sb.NodeSize);
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        int repCount = ChunkMap.MapStripeSegment(chunk, fsRootLogical, snap.Sb.NodeSize, reps, out _);
        Assert.True(repCount >= 2);
        sim.CorruptByte(reps[0].PhysOffset + 40);

        byte[] data = new byte[256 * 1024];
        Array.Fill(data, (byte)0x42);
        fs.WriteAtByIno(big.SubvolId, big.Ino, data, 0);

        // Deterministically hold Stage 3 inside pre_sb_sync (holding _commitLock) until concurrent CreateFile finishes!
        sim.OnPreSbSync = () =>
        {
            enteredStage3.Set();
            Assert.True(metaFinished.Wait(TimeSpan.FromSeconds(10)), "AB-BA deadlock between _metaLock and _commitLock!");
        };

        var flushTask = Task.Run(() => fs.Flush());
        Assert.True(enteredStage3.Wait(TimeSpan.FromSeconds(10)));

        fs.NodeCache.Clear();
        fs.CreateFile("/dir/during_degraded_stage3.txt");
        Assert.Equal("during_degraded_stage3.txt", fs.Stat("/dir/during_degraded_stage3.txt").Name);
        metaFinished.Set();

        await flushTask;
        sim.OnPreSbSync = null;
        fs.Flush();
        AssertDurableImageClean(sim, ro => Assert.True(ro.TryStat("/dir/during_degraded_stage3.txt", out _)));
    }

    [Fact]
    public async Task Tier4_ExclusiveRunTx_And_SetVolumeLabel_WithConcurrentCreateFile_NeverFailOrLeakPins()
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        fs.Mkdir("/race");
        var fPin = fs.CreateFileAndStat("/pin_lbl.bin", 0x1A4);
        byte[] d1 = new byte[300 * 1024];
        new Random(4001).NextBytes(d1);
        fs.WriteAtByIno(fPin.SubvolId, fPin.Ino, d1, 0);
        fs.Flush();

        using var cts = new CancellationTokenSource();
        using var creatorStarted = new ManualResetEventSlim(false);
        int createdCount = 0;
        var creatorTask = Task.Run(() =>
        {
            int idx = 0;
            do
            {
                fs.CreateFile($"/race/f_{idx++:D4}.txt");
                if (Interlocked.Increment(ref createdCount) == 1)
                    creatorStarted.Set();
            } while (!cts.IsCancellationRequested && idx < 150);
        });

        Assert.True(creatorStarted.Wait(TimeSpan.FromSeconds(10)), "Background creatorTask failed to start in time");

        for (int i = 0; i < 6; i++)
        {
            fs.CreateSubvolume($"/sv_{i}");
            fs.CreateSnapshot($"/sv_{i}", $"/snap_{i}", readOnly: true);
            fs.SetVolumeLabel($"Label_{i}");
        }

        cts.Cancel();
        await creatorTask;

        // Verify SetVolumeLabel drains pending pins & clears NeedsDiskSync after an unsynced commit!
        byte[] d2 = new byte[300 * 1024];
        new Random(4002).NextBytes(d2);
        fs.WriteAtByIno(fPin.SubvolId, fPin.Ino, d2, 0);
        Assert.True(fs.NeedsDiskSync);
        fs.SetVolumeLabel("FinalSyncedLabel");
        Assert.False(fs.NeedsDiskSync);
        Assert.Equal(0UL, fs.TotalPinnedBytes);
        Assert.Equal("FinalSyncedLabel", fs.Superblock.LabelString);
        Assert.True(createdCount > 0);
        AssertDurableImageClean(sim);

        // Verify SetVolumeLabel superblock write failure (including short write) routes through unified PublishUncertain transition,
        // and equal-generation divergent label mirrors reconcile cleanly on writable reopen.
        sim.ShortNextSuperblockWrite = true;
        Assert.Throws<IOException>(() => fs.SetVolumeLabel("ShortSbWrite"));
        Assert.NotNull(fs.StickyWriteError);
        Assert.True(fs.IsReadOnly);
        Assert.True(fs.ReadOnlyForced);
        AssertDurableImageClean(sim, ro => Assert.Equal("FinalSyncedLabel", ro.Superblock.LabelString));

        // Simulate equal-generation torn relabel across mirror 0 (new label) vs mirror 1 (old label) on an 80 MiB image.
        using var simLbl = CreateFormattedCrashSim(80L * 1024 * 1024, zeroOnDiscard: false);
        using (var v1 = simLbl.OpenVolatileView(readOnly: false))
        using (var fs1 = BtrfsFileSystem.Open(v1))
        {
            fs1.SetVolumeLabel("OldLabel");
        }
        // Overwrite only mirror 0 with a new label at the EXACT same generation, leaving mirror 1 with "OldLabel".
        using (var vMut = simLbl.OpenVolatileView(readOnly: false))
        {
            byte[] sbRaw = new byte[BtrfsConstants.SuperblockSize];
            vMut.ReadAt(sbRaw, BtrfsConstants.SuperblockOffset0);
            var sb0 = Superblock.Parse(sbRaw, (ulong)BtrfsConstants.SuperblockOffset0);
            Array.Clear(sb0.Label);
            "NewLabel"u8.CopyTo(sb0.Label);
            vMut.WriteAt(sb0.Marshal((ulong)BtrfsConstants.SuperblockOffset0), BtrfsConstants.SuperblockOffset0);
            vMut.Sync();
        }
        // Writable reopen must heal mirror 1's divergent equal-generation label to "NewLabel"!
        using (var vReopen = simLbl.OpenVolatileView(readOnly: false))
        using (var fsReopen = BtrfsFileSystem.Open(vReopen))
        {
            Assert.Equal("NewLabel", fsReopen.Superblock.LabelString);
        }
        using (var durable = simLbl.OpenDurableSnapshotReadOnly())
        {
            byte[] sb1Raw = new byte[BtrfsConstants.SuperblockSize];
            durable.ReadAt(sb1Raw, BtrfsConstants.SuperblockOffset1);
            var sb1 = Superblock.Parse(sb1Raw, (ulong)BtrfsConstants.SuperblockOffset1);
            Assert.Equal("NewLabel", sb1.LabelString);
        }
    }

    [Fact]
    public async Task Tier4_ShardedLruCache_HighConcurrencyReadStorm_StrictlyRespectsCapacity()
    {
        var cache = new ShardedLruCache<ulong, int>(maxTotalCost: 256, maxEntriesPerShard: 4);
        for (ulong k = 0; k < 256; k++)
            cache.Put(k, (int)k, 1);

        using var cts = new CancellationTokenSource();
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

        for (ulong k = 1000; k < 3048; k++)
            cache.Put(k, (int)k, 1);

        cts.Cancel();
        await Task.WhenAll(readers);

        Assert.True(cache.Evictions >= 1500, $"Expected >= 1500 evictions under concurrent read storm, got {cache.Evictions}");
    }

    [Fact]
    public void Tier4_VhdxOverlappedIocp_OversizedJournaledBatChunking_CompactToggle_AndMetrics()
    {
        if (!OperatingSystem.IsWindows())
            return;

        // 1. Overlapped sparse Discard + Compact must not post stack NativeOverlapped* to .NET IOCP.
        string sparseVhdx = Path.Combine(_tempDir, "sparse_overlapped_iocp.vhdx");
        VhdxNative.Create(sparseVhdx, 32UL * 1024 * 1024, fixedSize: false, overwrite: true);
        using (var psi = Process.Start(new ProcessStartInfo("fsutil", $"sparse setflag \"{sparseVhdx}\"")
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        }))
        {
            psi?.WaitForExit(5000);
        }

        using (var dev = VhdxBlockDevice.Open(sparseVhdx, readOnly: false))
        {
            byte[] blk = new byte[2 * 1024 * 1024];
            blk.AsSpan().Fill(0xAB);
            for (int iter = 0; iter < 4; iter++)
            {
                dev.WriteAt(blk, (long)iter * blk.Length);
                dev.Sync();
                Assert.True(dev.Discard((long)iter * blk.Length, blk.Length));
            }
            var rep = dev.CompactInPlace();
            Assert.True(rep.NewFileBytes <= rep.OldFileBytes);
        }

        // 2. Oversized journaled BAT batch (300 x 4 KiB = 1.2 MiB > 1 MiB circular log) auto-chunks & replays cleanly.
        int maxPer1M = VhdxLog.MaxDataUpdatesPerEntry(1024u * 1024u);
        Assert.InRange(maxPer1M, 64, 127);
        Assert.True(VhdxLog.EntryByteLength(maxPer1M) <= 512 * 1024);

        string bigLogVhdx = Path.Combine(_tempDir, "oversized_log_batch.vhdx");
        VhdxNative.Create(bigLogVhdx, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);
        const int sectorCount = 300;
        var updates = new Dictionary<ulong, byte[]>(sectorCount);
        using (var dev = VhdxBlockDevice.Open(bigLogVhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = true }))
        {
            byte[] seed = new byte[4 * 1024 * 1024];
            seed.AsSpan().Fill(0x11);
            dev.WriteAt(seed, 0);
            dev.Sync();

            long fileLen = new FileInfo(bigLogVhdx).Length;
            ulong baseOff = (ulong)(fileLen - 2 * 1024 * 1024);
            for (int i = 0; i < sectorCount; i++)
            {
                byte[] sec = new byte[4096];
                sec.AsSpan().Fill((byte)((i % 251) + 1));
                updates[baseOff + (ulong)i * 4096UL] = sec;
            }
            dev.LeaveLogDirtyOnDisposeForTest = true;
            dev.CommitJournaledMetadataSectorsForTest(updates);
        }

        using (var reopened = VhdxBlockDevice.Open(bigLogVhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = true }))
        {
            Assert.True(reopened.ReplayedLogEntries >= 1);
            Assert.True(reopened.WriteLogEnabled);
        }

        // 3. Metrics effective_vhdx_log + Compact default-log & explicit -no-vhdx-log toggle.
        string fsVhdx = Path.Combine(_tempDir, "metrics_vhdx_log.vhdx");
        VhdxNative.Create(fsVhdx, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);
        using (var d0 = VhdxBlockDevice.Open(fsVhdx, readOnly: false))
        {
            BtrfsMkfs.Format([d0], MkfsOptions.Default());
            d0.Sync();
        }
        foreach (bool enableLog in new[] { false, true })
        {
            using var devs = DeviceSet.Open(fsVhdx, readOnly: false, vhdxOptions: new VhdxOpenOptions { EnableWriteLog = enableLog });
            using var fs = BtrfsFileSystem.Open(devs);
            byte[] json = BtrfsMetrics.SerializeSnapshotJson(fs, devs);
            using var doc = JsonDocument.Parse(json);
            Assert.Equal(enableLog, doc.RootElement.GetProperty("config").GetProperty("effective_vhdx_log").GetBoolean());
        }
        Assert.True(VhdxBlockDevice.Compact(fsVhdx).NewFileBytes > 0);
        Assert.True(VhdxBlockDevice.Compact(fsVhdx, new VhdxOpenOptions { EnableWriteLog = false }).NewFileBytes > 0);

        // 4. Regression: logless VHDX (LogOffset=0, LogLength=0) whose first journaled BAT update occurs
        //    during Step 3 relocation MUST NOT truncate the newly appended log region!
        string loglessVhdx = Path.Combine(_tempDir, "logless_compact_relocate.vhdx");
        VhdxNative.Create(loglessVhdx, 32UL * 1024 * 1024, fixedSize: false, overwrite: true);
        byte[] blk0Data = new byte[2 * 1024 * 1024];
        byte[] blk1Data = new byte[2 * 1024 * 1024];
        byte[] blk2Data = new byte[2 * 1024 * 1024];
        new Random(4101).NextBytes(blk0Data);
        new Random(4102).NextBytes(blk1Data);
        new Random(4103).NextBytes(blk2Data);

        long blkSz;
        using (var d = VhdxBlockDevice.Open(loglessVhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = false }))
        {
            blkSz = (long)d.BlockSize;
            d.WriteAt(blk0Data, 0);
            d.WriteAt(blk1Data, blkSz);
            d.WriteAt(blk2Data, 2 * blkSz);
            d.Sync();
        }

        // Clear LogLength/LogOffset in both VHDX headers (simulating a VHDX created with no log region) AND clear
        // BAT[1] to BatStateNotPresent so Step 1 performs zero writes and Step 3 relocation is the FIRST journaled write!
        using (var rawFs = new FileStream(loglessVhdx, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            // Find BAT region offset from Region Table 0 at 0x30000
            byte[] reg = new byte[65536];
            rawFs.Position = 0x30000;
            rawFs.ReadExactly(reg);
            uint regCount = System.Buffers.Binary.BinaryPrimitives.ReadUInt32LittleEndian(reg.AsSpan(8, 4));
            ReadOnlySpan<byte> batGuid = [0x66, 0x77, 0xc2, 0x2d, 0x23, 0xf6, 0x00, 0x42, 0x9d, 0x64, 0x11, 0x5e, 0x9b, 0xfd, 0x4a, 0x08];
            long batOff = 0;
            for (uint i = 0; i < regCount; i++)
            {
                int b = 16 + (int)(i * 32);
                if (reg.AsSpan(b, 16).SequenceEqual(batGuid))
                {
                    batOff = (long)System.Buffers.Binary.BinaryPrimitives.ReadUInt64LittleEndian(reg.AsSpan(b + 16, 8));
                    break;
                }
            }
            Assert.True(batOff >= 1024 * 1024);

            // Clear BAT[1] -> creates a 2 MiB hole between block 0 and block 2 without touching Step 1 zero-pruning.
            rawFs.Position = batOff + 8;
            rawFs.Write(new byte[8]);

            // Zero LogLength (offset 68) and LogOffset (offset 72) in both headers (0x10000 and 0x20000) and recompute CRC32C.
            byte[] hdr = new byte[4096];
            foreach (long hOff in new[] { 0x10000L, 0x20000L })
            {
                rawFs.Position = hOff;
                rawFs.ReadExactly(hdr);
                Array.Clear(hdr, 48, 16); // LogGuid = 0
                System.Buffers.Binary.BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(68, 4), 0u);  // LogLength = 0
                System.Buffers.Binary.BinaryPrimitives.WriteUInt64LittleEndian(hdr.AsSpan(72, 8), 0UL); // LogOffset = 0
                System.Buffers.Binary.BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(4, 4), 0u);
                uint crc = Checksums.Crc32c(hdr);
                System.Buffers.Binary.BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(4, 4), crc);
                rawFs.Position = hOff;
                rawFs.Write(hdr);
            }
            rawFs.Flush(true);
        }

        // Default Compact (EnableWriteLog=true): Step 3 relocates block 2 into block 1's hole and lazily creates
        // a 1 MiB log region; Step 4 MUST keep the newly created log region inside final file length!
        var compactRep = VhdxBlockDevice.Compact(loglessVhdx);
        Assert.True(compactRep.BlocksRelocated >= 1);

        // Verify header LogOffset+LogLength fits within final file length, AND reopened VHDX reads exact data & logs cleanly!
        long finalVhdxLen = new FileInfo(loglessVhdx).Length;
        using (var rawCheck = new FileStream(loglessVhdx, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            byte[] hdr = new byte[4096];
            rawCheck.Position = 0x10000;
            rawCheck.ReadExactly(hdr);
            uint logLen = System.Buffers.Binary.BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(68, 4));
            ulong logOff = System.Buffers.Binary.BinaryPrimitives.ReadUInt64LittleEndian(hdr.AsSpan(72, 8));
            Assert.True(logLen >= 1024 * 1024);
            Assert.True(logOff + logLen <= (ulong)finalVhdxLen, $"Compact truncated newly created log region [0x{logOff:x}, +0x{logLen:x}) past file len 0x{finalVhdxLen:x}!");
        }

        using (var reopenedLogless = VhdxBlockDevice.Open(loglessVhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = true }))
        {
            byte[] r0 = new byte[blk0Data.Length];
            byte[] r1 = new byte[blk1Data.Length];
            byte[] r2 = new byte[blk2Data.Length];
            reopenedLogless.ReadAt(r0, 0);
            reopenedLogless.ReadAt(r1, blkSz);
            reopenedLogless.ReadAt(r2, 2 * blkSz);
            Assert.True(r0.AsSpan().SequenceEqual(blk0Data));
            Assert.True(CpuCapabilities.IsAllZero(r1));
            Assert.True(r2.AsSpan().SequenceEqual(blk2Data));

            // Subsequent journaled write on the newly created log region must succeed cleanly!
            reopenedLogless.WriteAt(blk1Data, blkSz);
            reopenedLogless.Sync();
        }
    }

    [Fact]
    public void Tier4_PostSbSyncConfigDefaults_And_LiveUpgradeHandshakeEnforcement()
    {
        Assert.Equal(PostSbSyncMode.OnFlush, BtrfsOptions.ParsePostSbSyncModeStrict("on-flush"));
        Assert.Equal(PostSbSyncMode.OnFlush, BtrfsOptions.ParsePostSbSyncModeStrict("ON-FLUSH"));
        Assert.Equal(PostSbSyncMode.Always, BtrfsOptions.ParsePostSbSyncModeStrict("always"));
        Assert.Equal(PostSbSyncMode.Always, BtrfsOptions.ParsePostSbSyncModeStrict("Always"));
        Assert.Throws<BtrfsException>(() => BtrfsOptions.ParsePostSbSyncModeStrict(""));
        Assert.Throws<BtrfsException>(() => BtrfsOptions.ParsePostSbSyncModeStrict("invalid"));

        // Global default across all profiles & legacy configs is Always.
        Assert.Equal(PostSbSyncMode.Always, BtrfsOptions.Default.PostSbSync);
        foreach (var prof in new[] { BtrfsTuningProfile.Default, BtrfsTuningProfile.Hdd, BtrfsTuningProfile.Ssd, BtrfsTuningProfile.LowMem })
            Assert.Equal(PostSbSyncMode.Always, BtrfsOptions.Resolve(prof).PostSbSync);

        var legacy = new WinFspLiveUpgradeMountConfig { DeviceSpec = "disk.vhdx", MountPoint = "W:" };
        Assert.Equal(PostSbSyncMode.Always, legacy.EffectivePostSbSync);

        var updated = legacy.ApplyOverrides(new WinFspLiveUpgradeHandoffRequest { TakeoverPipe = "p", OverridePostSbSync = "on-flush" }, "W:");
        Assert.Equal(PostSbSyncMode.OnFlush, updated.EffectivePostSbSync);
        Assert.Throws<BtrfsException>(() => legacy.ApplyOverrides(new WinFspLiveUpgradeHandoffRequest { TakeoverPipe = "p", OverridePostSbSync = "   " }, "W:"));

        // Effective policy resolution: explicit CLI override > inherited STATUS > global default ("always").
        Assert.Equal("always", WinFspLiveUpgrade.ResolveEffectivePostSbSync(null, null));
        Assert.Equal("always", WinFspLiveUpgrade.ResolveEffectivePostSbSync("always", null));
        Assert.Equal("on-flush", WinFspLiveUpgrade.ResolveEffectivePostSbSync("on-flush", null));
        Assert.Equal("on-flush", WinFspLiveUpgrade.ResolveEffectivePostSbSync("always", "on-flush"));
        Assert.Equal("always", WinFspLiveUpgrade.ResolveEffectivePostSbSync("on-flush", "always"));

        // Cross-language strict exact-value ACK: standby MUST reply "OK\tpost_sb_sync=<expected>"!
        // Reject bare "OK", old valueless "OK\tPOST_SB_SYNC", mismatched value, and ERR frames.
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "OK", "old.exe"));
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "OK\tPOST_SB_SYNC", "mid.exe"));
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "OK\tpost_sb_sync=on-flush", "mismatch.exe"));
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("on-flush", "OK\tpost_sb_sync=always", "mismatch.exe"));
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", null, "eof.exe"));
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "OK\tpost_sb_sync=always\textra=1", "extra.exe"));
        Assert.Throws<NotSupportedException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "OK\tpost_sb_sync=always\tpost_sb_sync=on-flush", "conflict.exe"));
        Assert.Throws<IOException>(() =>
            WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "ERR\tbad", "new.exe"));

        // Exact full-frame ACKs pass cleanly.
        WinFspLiveUpgrade.ValidatePostSbSyncHandshake("always", "OK\tpost_sb_sync=always", "new.exe");
        WinFspLiveUpgrade.ValidatePostSbSyncHandshake("on-flush", "OK\tpost_sb_sync=on-flush", "new.exe");
    }

    [Theory]
    [InlineData(BtrfsConstants.CompressNone)]
    [InlineData(BtrfsConstants.CompressZstd)]
    public void Tier4_ZeroCopyMultiSegment8MiBExtent_SingleExtentAndByteExactReadback(byte compression)
    {
        using var sim = CreateFormattedCrashSim(96L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        const int totalBytes = 24 * 1024 * 1024;
        byte[] payload = new byte[totalBytes];
        new Random(778899).NextBytes(payload);

        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            Compression = compression,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 32L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var fi = fs.CreateFileAndStat("/zero_copy_24m.bin", 0x1A4);
        for (int off = 0; off < totalBytes; off += 64 * 1024)
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload.AsSpan(off, 64 * 1024), off);
        fs.Flush();

        var exts = GetFileExtents(fs, fi.SubvolId, fi.Ino);
        Assert.Equal(3, exts.Count);
        foreach (var fe in exts)
        {
            Assert.Equal(8UL * 1024 * 1024, fe.NumBytes);
            Assert.Equal(8UL * 1024 * 1024, fe.DiskNumBytes);
            Assert.Equal(BtrfsConstants.CompressNone, fe.Compression);
        }

        AssertDurableImageClean(sim, ro => Assert.True(ro.ReadFile("/zero_copy_24m.bin").AsSpan().SequenceEqual(payload)));
    }

    [Fact]
    public async Task Tier4_Phase3PendingDataIo_ConcurrentReadsAndMetaUnblocked_BeforeDiskWrite()
    {
        using var sim = CreateFormattedCrashSim(128L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            Compression = BtrfsConstants.CompressZstd,
            PostSbSync = PostSbSyncMode.Always,
            DirtyFlushThresholdBytes = 64L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        // Seed an inline small file (< maxInline) to exercise inline->regular promotion + same-tx RMW under PendingDataIo!
        var inlineFi = fs.CreateFileAndStat("/promote_rmw.bin", 0x1A4);
        byte[] inlineSeed = new byte[128];
        for (int i = 0; i < inlineSeed.Length; i++) inlineSeed[i] = (byte)(0xA0 + (i & 0x3F));
        fs.WriteAtByIno(inlineFi.SubvolId, inlineFi.Ino, inlineSeed, 0);
        fs.Flush();

        // Prepare 3 distinct Phase-3 deferred-data workloads in a single commit batch:
        // 1) 4 MiB incompressible multi-segment extent (zero-copy DirtySegment refs)
        // 2) 512 KiB compressible zstd extents (PreparedBatch CompBuf + coalesced owned pooled buffer)
        // 3) Inline->regular promoted file with RMW at offset 2048..6144 (reads promoted extent from PendingDataIo!)
        var bigFi = fs.CreateFileAndStat("/big_uncomp.bin", 0x1A4);
        byte[] bigPayload = new byte[4 * 1024 * 1024];
        new Random(5101).NextBytes(bigPayload);
        for (int off = 0; off < bigPayload.Length; off += 64 * 1024)
            fs.WriteAtByIno(bigFi.SubvolId, bigFi.Ino, bigPayload.AsSpan(off, 64 * 1024), off);

        var compFi = fs.CreateFileAndStat("/comp_zstd.bin", 0x1A4);
        byte[] compPayload = new byte[512 * 1024];
        byte[] pat = "Phase3-PendingDataIo-Zstd-Coalesced-Verification-Payload-0123456789!\n"u8.ToArray();
        for (int i = 0; i < compPayload.Length; i++) compPayload[i] = pat[i % pat.Length];
        fs.WriteAtByIno(compFi.SubvolId, compFi.Ino, compPayload, 0);

        byte[] promoteTail = new byte[4096];
        for (int i = 0; i < promoteTail.Length; i++) promoteTail[i] = (byte)(0x33 ^ (i & 0xFF));
        fs.WriteAtByIno(inlineFi.SubvolId, inlineFi.Ino, promoteTail, 2048);

        byte[] expectedPromote = new byte[6144];
        inlineSeed.CopyTo(expectedPromote, 0);
        promoteTail.CopyTo(expectedPromote, 2048);

        using var enteredPhase3 = new ManualResetEventSlim(false);
        using var allowDataWrite = new ManualResetEventSlim(false);
        fs.OnBeforePhase3DataWriteForTest = () =>
        {
            enteredPhase3.Set();
            Assert.True(allowDataWrite.Wait(TimeSpan.FromSeconds(15)), "Timed out waiting to release Phase-3 data I/O");
        };

        var flushTask = Task.Run(() => fs.Flush());
        Assert.True(enteredPhase3.Wait(TimeSpan.FromSeconds(10)), "Flush did not enter Phase-3 PendingDataIo");

        try
        {
            // While ZERO new data bytes have hit disk yet, concurrent multi-threaded reads of NextSnap MUST
            // observe 100% byte-exact data across uncompressed multi-segment, zstd compressed, and promoted RMW files!
            Parallel.For(0, 8, new ParallelOptions { MaxDegreeOfParallelism = 8 }, t =>
            {
                byte[] bigRead = new byte[bigPayload.Length];
                int nBig = fs.ReadAtByIno(bigFi.SubvolId, bigFi.Ino, bigRead, 0, out _);
                Assert.Equal(bigPayload.Length, nBig);
                Assert.True(bigRead.AsSpan().SequenceEqual(bigPayload));

                byte[] compRead = new byte[compPayload.Length];
                int nComp = fs.ReadAtByIno(compFi.SubvolId, compFi.Ino, compRead, 0, out _);
                Assert.Equal(compPayload.Length, nComp);
                Assert.True(compRead.AsSpan().SequenceEqual(compPayload));

                byte[] promRead = new byte[expectedPromote.Length];
                int nProm = fs.ReadAtByIno(inlineFi.SubvolId, inlineFi.Ino, promRead, 0, out _);
                Assert.Equal(expectedPromote.Length, nProm);
                Assert.True(promRead.AsSpan().SequenceEqual(expectedPromote));
            });

            // Concurrent metadata operations (CreateFile + Stat) MUST NOT block while Phase-3 data I/O is paused!
            var swMeta = Stopwatch.StartNew();
            for (int i = 0; i < 20; i++)
            {
                fs.CreateFile($"/unblocked_meta_{i:D2}.txt");
                Assert.True(fs.TryStat($"/unblocked_meta_{i:D2}.txt", out _));
            }
            swMeta.Stop();
            Assert.True(swMeta.Elapsed < TimeSpan.FromSeconds(5), $"Metadata blocked during Phase-3 data write: {swMeta.Elapsed}");

            // Appending newer dirty data to the SAME file while its prior batch is still in Phase-3 PendingDataIo
            // must seamlessly overlay newer _dirtyFiles bytes on top of in-flight Phase-3 data!
            byte[] overlayPatch = new byte[8192];
            overlayPatch.AsSpan().Fill(0xEE);
            fs.WriteAtByIno(bigFi.SubvolId, bigFi.Ino, overlayPatch, 4096);
            byte[] checkWindow = new byte[16384];
            Assert.Equal(16384, fs.ReadAtByIno(bigFi.SubvolId, bigFi.Ino, checkWindow, 0, out _));
            Assert.True(checkWindow.AsSpan(0, 4096).SequenceEqual(bigPayload.AsSpan(0, 4096)));
            Assert.True(checkWindow.AsSpan(4096, 8192).SequenceEqual(overlayPatch));
            Assert.True(checkWindow.AsSpan(12288, 4096).SequenceEqual(bigPayload.AsSpan(12288, 4096)));

            // Apply expected patch for post-flush verification.
            overlayPatch.CopyTo(bigPayload, 4096);
        }
        finally
        {
            allowDataWrite.Set();
        }

        await flushTask;
        fs.OnBeforePhase3DataWriteForTest = null;
        fs.Flush();

        AssertDurableImageClean(sim, ro =>
        {
            Assert.True(ro.ReadFile("/big_uncomp.bin").AsSpan().SequenceEqual(bigPayload));
            Assert.True(ro.ReadFile("/comp_zstd.bin").AsSpan().SequenceEqual(compPayload));
            Assert.True(ro.ReadFile("/promote_rmw.bin").AsSpan().SequenceEqual(expectedPromote));
            for (int i = 0; i < 20; i++)
                Assert.True(ro.TryStat($"/unblocked_meta_{i:D2}.txt", out _));
        });
    }

    [Fact]
    public async Task Tier4_Phase3PendingDataIo_PrePublishFailureRollback_And_NoSpaceRetryCleanup()
    {
        // 1. Pre-publish Phase-3 data write failure: reverts snapshot cleanly, retires _inFlightData without
        //    deadlocking concurrent readers, restores batch back to _dirtyFiles, and preserves durable image!
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            Compression = BtrfsConstants.CompressZstd,
            PostSbSync = PostSbSyncMode.Always,
            DirtyFlushThresholdBytes = 32L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var f = fs.CreateFileAndStat("/rollback_target.bin", 0x1A4);
        byte[] v1 = new byte[256 * 1024];
        new Random(5201).NextBytes(v1);
        fs.WriteAtByIno(f.SubvolId, f.Ino, v1, 0);
        fs.Flush();

        byte[] v2 = new byte[2 * 1024 * 1024];
        for (int i = 0; i < v2.Length; i++) v2[i] = (byte)(i & 0x7F);
        fs.WriteAtByIno(f.SubvolId, f.Ino, v2, 0);

        using var cts = new CancellationTokenSource();
        var readerTask = Task.Run(() =>
        {
            byte[] rbuf = new byte[64 * 1024];
            while (!cts.IsCancellationRequested)
            {
                try { _ = fs.ReadAtByIno(f.SubvolId, f.Ino, rbuf, 0, out _); }
                catch { /* transient error allowed only after fault injection */ }
            }
        });

        fs.OnBeforePhase3DataWriteForTest = () => throw new IOException("injected phase-3 data I/O failure");
        Assert.Throws<IOException>(() => fs.Flush());
        fs.OnBeforePhase3DataWriteForTest = null;

        cts.Cancel();
        await readerTask;

        // Pre-publish failure must not force ReadOnly and must preserve v2 in _dirtyFiles while durable disk holds v1!
        Assert.NotNull(fs.StickyWriteError);
        Assert.False(fs.ReadOnlyForced);
        byte[] readAfterRollback = new byte[v2.Length];
        Assert.Equal(v2.Length, fs.ReadAtByIno(f.SubvolId, f.Ino, readAfterRollback, 0, out _));
        Assert.True(readAfterRollback.AsSpan().SequenceEqual(v2));
        AssertDurableImageClean(sim, ro => Assert.True(ro.ReadFile("/rollback_target.bin").AsSpan().SequenceEqual(v1)));

        // 2. NoSpace pin-sync retry with deferred PendingDataIo: first attempt allocates + queues PendingDataIo
        //    then hits NoSpace, rolls back savepoint & discards PendingDataIo, syncs prior SB, and retries cleanly!
        using var simRetry = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        using var viewRetry = simRetry.OpenVolatileView(readOnly: false);
        using var fsRetry = BtrfsFileSystem.Open(viewRetry, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = false,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 256L * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var fGrow = fsRetry.CreateFileAndStat("/fill_retry.bin", 0x1A4);
        byte[] chunk4M = new byte[4 * 1024 * 1024];
        new Random(5202).NextBytes(chunk4M);
        for (int i = 0; i < 6; i++)
        {
            fsRetry.WriteAtByIno(fGrow.SubvolId, fGrow.Ino, chunk4M, (long)i * chunk4M.Length);
            fsRetry.Flush();
        }
        // Overwrite with un-synced commits to pin space, then overwrite again triggering pin-sync reclaim retry.
        for (int round = 0; round < 4; round++)
        {
            chunk4M[0] = (byte)(round + 1);
            fsRetry.WriteAtByIno(fGrow.SubvolId, fGrow.Ino, chunk4M, 0);
            fsRetry.CreateFile($"/retry_meta_{round}.txt");
            fsRetry.WriteAtByIno(fGrow.SubvolId, fGrow.Ino, chunk4M, 4 * 1024 * 1024);
        }
        fsRetry.Flush();
        AssertDurableImageClean(simRetry, ro =>
        {
            byte[] got = new byte[4096];
            var st = ro.Stat("/fill_retry.bin");
            Assert.Equal(4096, ro.ReadAtByIno(st.SubvolId, st.Ino, got, 0, out _));
            Assert.Equal((byte)4, got[0]);
            for (int round = 0; round < 4; round++)
                Assert.True(ro.TryStat($"/retry_meta_{round}.txt", out _));
        });
    }

    [Theory]
    [InlineData(BtrfsConstants.CsumTypeBlake2)]
    [InlineData(BtrfsConstants.CsumTypeSha256)]
    public void Tier4_ParallelCheckData_DetectsMultipleBadSectorsDeterministically_And_RepairsReplicas(ushort csumType)
    {
        // 1. Single-replica >= 512 sectors (2 MiB, well above 64-sector parallel threshold):
        //    corrupt 4 sectors spanning multiple parallel tasks and verify deterministic ascending findings!
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: csumType, zeroOnDiscard: false);
        const int fileBytes = 2 * 1024 * 1024; // 512 sectors
        byte[] payload = new byte[fileBytes];
        new Random(6101 + csumType).NextBytes(payload);

        ulong extLogical;
        using (var v = sim.OpenVolatileView(readOnly: false))
        using (var fs = BtrfsFileSystem.Open(v, new BtrfsOptions { SyncMode = true, BackgroundFlushInterval = Timeout.InfiniteTimeSpan }))
        {
            var fi = fs.CreateFileAndStat("/par_check_single.bin", 0x1A4);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
            fs.Flush();
            var exts = GetFileExtents(fs, fi.SubvolId, fi.Ino);
            Assert.Single(exts);
            extLogical = exts[0].DiskBytenr;

            var snap = fs.CurrentSnapshot();
            var chunk = snap.ChunksMap.FindChunk(extLogical, (ulong)fileBytes);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            Assert.Equal(1, ChunkMap.MapStripeSegment(chunk, extLogical, (ulong)fileBytes, reps, out _));

            int[] badSectors = [0, 73, 255, 511];
            foreach (int sec in badSectors)
                sim.CorruptByte(reps[0].PhysOffset + (long)sec * 4096 + 17);

            var rep = fs.Check(checkData: true, repair: false);
            var dataFindings = rep.Findings.Where(f => f.Category == "data_csum").ToList();
            Assert.Equal(badSectors.Length, dataFindings.Count);
            for (int i = 0; i < badSectors.Length; i++)
            {
                ulong wantLogical = extLogical + (ulong)badSectors[i] * 4096UL;
                Assert.Contains($"0x{wantLogical:x}", dataFindings[i].Message);
            }
        }

        // 2. Multi-replica (DUP data) >= 512 sectors: corrupt different sectors on replica 0 & replica 1,
        //    verify parallel check -data -repair heals BOTH replicas and re-check passes with 0 errors!
        using var simDup = new CrashSimBlockDevice(96L * 1024 * 1024, sectorSize: 512, zeroOnDiscard: false);
        var mkDup = MkfsOptions.Default();
        mkDup.CsumType = csumType;
        mkDup.DataProfile = BtrfsConstants.BlockGroupDup;
        mkDup.HasDataProfile = true;
        mkDup.MetadataProfile = BtrfsConstants.BlockGroupDup;
        mkDup.HasMetadataProfile = true;
        BtrfsMkfs.Format([simDup], mkDup);
        simDup.Sync();

        using (var v = simDup.OpenVolatileView(readOnly: false))
        using (var fs = BtrfsFileSystem.Open(v, new BtrfsOptions { SyncMode = true, BackgroundFlushInterval = Timeout.InfiniteTimeSpan }))
        {
            var fi = fs.CreateFileAndStat("/par_check_dup.bin", 0x1A4);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
            fs.Flush();
            var exts = GetFileExtents(fs, fi.SubvolId, fi.Ino);
            Assert.Single(exts);
            ulong dupLogical = exts[0].DiskBytenr;

            var snap = fs.CurrentSnapshot();
            var chunk = snap.ChunksMap.FindChunk(dupLogical, (ulong)fileBytes);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            Assert.Equal(2, ChunkMap.MapStripeSegment(chunk, dupLogical, (ulong)fileBytes, reps, out _));

            simDup.CorruptByte(reps[0].PhysOffset + 73L * 4096 + 9);
            simDup.CorruptByte(reps[1].PhysOffset + 300L * 4096 + 13);

            var repRepair = fs.Check(checkData: true, repair: true);
            var healed = repRepair.Findings.Where(f => f.Category == "data_csum").ToList();
            Assert.Equal(2, healed.Count);
            Assert.All(healed, f => Assert.True(f.Repaired));

            var repAfter = fs.Check(checkData: true, repair: false);
            Assert.Equal(0, repAfter.Errors);
            Assert.True(fs.ReadFile("/par_check_dup.bin").AsSpan().SequenceEqual(payload));
        }
    }

    [Theory]
    [InlineData(BtrfsConstants.CsumTypeBlake2)]
    [InlineData(BtrfsConstants.CsumTypeSha256)]
    public void Tier4_ParallelReadExtentVerified_DetectsLowestBadSector_And_SelfHealsReplicas(ushort csumType)
    {
        const int fileBytes = 2 * 1024 * 1024; // 512 sectors
        byte[] payload = new byte[fileBytes];
        new Random(6201 + csumType).NextBytes(payload);

        // 1. Single replica: corrupt sectors 199 and 310 -> parallel VerifySectorsFirstBad deterministically reports sector 199!
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: csumType, zeroOnDiscard: false);
        using (var v = sim.OpenVolatileView(readOnly: false))
        using (var fs = BtrfsFileSystem.Open(v, new BtrfsOptions { SyncMode = true, BackgroundFlushInterval = Timeout.InfiniteTimeSpan }))
        {
            var fi = fs.CreateFileAndStat("/par_read_single.bin", 0x1A4);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
            fs.Flush();
            var exts = GetFileExtents(fs, fi.SubvolId, fi.Ino);
            ulong extLogical = exts[0].DiskBytenr;
            var snap = fs.CurrentSnapshot();
            var chunk = snap.ChunksMap.FindChunk(extLogical, (ulong)fileBytes);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            Assert.Equal(1, ChunkMap.MapStripeSegment(chunk, extLogical, (ulong)fileBytes, reps, out _));

            sim.CorruptByte(reps[0].PhysOffset + 199L * 4096 + 5);
            sim.CorruptByte(reps[0].PhysOffset + 310L * 4096 + 5);

            byte[] readBuf = new byte[fileBytes];
            var ex = Assert.Throws<BtrfsException>(() => fs.ReadAtByIno(fi.SubvolId, fi.Ino, readBuf, 0, out _));
            Assert.Equal(BtrfsErrorKind.CorruptData, ex.Kind);
            Assert.Contains($"0x{extLogical + 199UL * 4096UL:x}", ex.Message);
        }

        // 2. Multi-replica DUP: corrupt replica 0 sector 150 -> parallel read detects mismatch, falls back to
        //    per-sector failover & online self-healing, returns 100% intact data, and increments SelfHealedBlocks!
        using var simDup = new CrashSimBlockDevice(96L * 1024 * 1024, sectorSize: 512, zeroOnDiscard: false);
        var mkDup = MkfsOptions.Default();
        mkDup.CsumType = csumType;
        mkDup.DataProfile = BtrfsConstants.BlockGroupDup;
        mkDup.HasDataProfile = true;
        mkDup.MetadataProfile = BtrfsConstants.BlockGroupDup;
        mkDup.HasMetadataProfile = true;
        BtrfsMkfs.Format([simDup], mkDup);
        simDup.Sync();

        using (var v = simDup.OpenVolatileView(readOnly: false))
        using (var fs = BtrfsFileSystem.Open(v, new BtrfsOptions { SyncMode = true, BackgroundFlushInterval = Timeout.InfiniteTimeSpan }))
        {
            var fi = fs.CreateFileAndStat("/par_read_dup.bin", 0x1A4);
            fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
            fs.Flush();
            var exts = GetFileExtents(fs, fi.SubvolId, fi.Ino);
            ulong dupLogical = exts[0].DiskBytenr;
            var snap = fs.CurrentSnapshot();
            var chunk = snap.ChunksMap.FindChunk(dupLogical, (ulong)fileBytes);
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            Assert.Equal(2, ChunkMap.MapStripeSegment(chunk, dupLogical, (ulong)fileBytes, reps, out _));

            simDup.CorruptByte(reps[0].PhysOffset + 150L * 4096 + 11);

            byte[] readBuf = new byte[fileBytes];
            int n = fs.ReadAtByIno(fi.SubvolId, fi.Ino, readBuf, 0, out _);
            Assert.Equal(fileBytes, n);
            Assert.True(readBuf.AsSpan().SequenceEqual(payload));
            Assert.True(fs.SelfHealedBlocks >= 1);

            // Replica 0 was healed in place; full offline check -data must now report 0 errors!
            Assert.Equal(0, fs.Check(checkData: true, repair: false).Errors);
        }
    }

    [Fact]
    public async Task Tier4_Phase3PendingDataIo_NoCowReflinkTruncateOverwrite_And_FailedDataFenceBlocksNoDataSumRead()
    {
        // 1. Regression: +C (NOCOW) reflinked file truncated + overwritten in the same writeback batch.
        //    Truncate COW-splits the shared tail sector into PendingDataIo; subsequent write to that sector
        //    MUST NOT bypass PendingDataIo and be overwritten back by Phase-3 FlushPendingDataIo!
        using (var sim = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false))
        {
            using var v = sim.OpenVolatileView(readOnly: false);
            using var fs = BtrfsFileSystem.Open(v, new BtrfsOptions
            {
                SyncMode = false,
                AsyncWriteback = false,
                PostSbSync = PostSbSyncMode.Always,
                DirtyFlushThresholdBytes = 32L * 1024 * 1024,
                BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
            });

            var src = fs.CreateFileAndStat("/nocow_src.bin", 0x1A4);
            fs.ApplyChattrSpec("/nocow_src.bin", "+C");
            byte[] initial16K = new byte[16 * 1024];
            initial16K.AsSpan().Fill(0x41);
            fs.WriteAtByIno(src.SubvolId, src.Ino, initial16K, 0);
            fs.Flush();

            fs.CloneFile("/nocow_src.bin", "/nocow_clone.bin");

            // Buffer BOTH shrink-truncate to 8191 (COWs shared tail sector [4096..8192)) AND overwrite at offset 5000!
            fs.TruncateByIno(src.SubvolId, src.Ino, 8191);
            byte[] patch = [0x99, 0x88, 0x77, 0x66];
            fs.WriteAtByIno(src.SubvolId, src.Ino, patch, 5000);
            fs.Flush();

            AssertDurableImageClean(sim, ro =>
            {
                byte[] gotSrc = ro.ReadFile("/nocow_src.bin");
                Assert.Equal(8191, gotSrc.Length);
                Assert.True(gotSrc.AsSpan(5000, 4).SequenceEqual(patch));
                Assert.Equal((byte)0x41, gotSrc[0]);
                Assert.Equal((byte)0x41, gotSrc[8190]);

                // Clone must remain completely untouched at 16 KiB of 0x41!
                byte[] gotClone = ro.ReadFile("/nocow_clone.bin");
                Assert.Equal(16 * 1024, gotClone.Length);
                Assert.All(gotClone, b => Assert.Equal((byte)0x41, b));
            });
        }

        // 2. Regression: Phase-3 data write failure with dependent staged metadata (PublishUncertain freeze) on a
        //    +C (NODATASUM) file MUST fail reads explicitly via CommitDataFence instead of falling back to unwritten disk!
        using (var sim2 = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false))
        {
            using var v2 = sim2.OpenVolatileView(readOnly: false);
            using var fs2 = BtrfsFileSystem.Open(v2, new BtrfsOptions
            {
                SyncMode = false,
                AsyncWriteback = false,
                PostSbSync = PostSbSyncMode.Always,
                DirtyFlushThresholdBytes = 32L * 1024 * 1024,
                BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
            });

            var nc = fs2.CreateFileAndStat("/nodatasum_append.bin", 0x1A4);
            fs2.ApplyChattrSpec("/nodatasum_append.bin", "+C");
            byte[] baseData = new byte[4096];
            baseData.AsSpan().Fill(0x22);
            fs2.WriteAtByIno(nc.SubvolId, nc.Ino, baseData, 0);
            fs2.Flush();

            byte[] appended = new byte[8192];
            appended.AsSpan().Fill(0x55);
            fs2.WriteAtByIno(nc.SubvolId, nc.Ino, appended, 4096);

            using var enteredPhase3 = new ManualResetEventSlim(false);
            using var allowFail = new ManualResetEventSlim(false);
            fs2.OnBeforePhase3DataWriteForTest = () =>
            {
                enteredPhase3.Set();
                Assert.True(allowFail.Wait(TimeSpan.FromSeconds(10)));
                throw new IOException("injected phase-3 data failure before disk write");
            };

            var flushTask = Task.Run(() => fs2.Flush());
            Assert.True(enteredPhase3.Wait(TimeSpan.FromSeconds(10)));

            // Stage an unrelated CreateFile on top of plan.NextSnap (deriving stagedSnap via `with`),
            // then fail Phase-3 data write so PublishUncertain freezes the dependent snapshot!
            fs2.CreateFile("/dependent_staged.txt");
            allowFail.Set();
            await Assert.ThrowsAsync<IOException>(async () => await flushTask);
            fs2.OnBeforePhase3DataWriteForTest = null;

            Assert.True(fs2.ReadOnlyForced);
            // Reading the uncommitted NODATASUM append from the frozen dependent snapshot MUST fail explicitly,
            // NEVER silently return unwritten zeros/garbage from disk!
            byte[] probe = new byte[8192];
            var readEx = Assert.Throws<BtrfsException>(() => fs2.ReadAtByIno(nc.SubvolId, nc.Ino, probe, 4096, out _));
            Assert.Equal(BtrfsErrorKind.Internal, readEx.Kind);
            Assert.Contains("Phase-3 data write failure", readEx.Message);
        }
    }

    [Fact]
    public async Task Tier4_SmallFileAntiStarvationBackpressure_AllowsInteractiveWritesUpToHeadroomAndBlocksAboveHardCap()
    {
        // Configure a tight 2 MiB threshold / 4 MiB backpressure watermark so we can deterministically:
        // 1) Hold an in-flight background commit in Phase 3 (holding _commitLock),
        // 2) Fill _totalDirtyBytes >= backpressureBytes (4 MiB) via a streaming writer,
        // 3) Verify a 4 KiB small-file write returns IMMEDIATELY without waiting on _commitLock,
        // 4) Verify a large streaming write (> 64 KiB) DOES block on backpressure at 4 MiB,
        // 5) Fill dirty buffer past backpressureBytes + 16 MiB (20 MiB) hard cap and verify even a 4 KiB
        //    small-file write blocks on _commitLock to prevent unbounded OOM!
        using var sim = CreateFormattedCrashSim(128L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            Compression = BtrfsConstants.CompressNone,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 2L * 1024 * 1024,
            DirtyBackpressureBytes = 4L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var streamA = fs.CreateFileAndStat("/stream_a.bin", 0x1A4);
        var streamB = fs.CreateFileAndStat("/stream_b.bin", 0x1A4);
        var small1 = fs.CreateFileAndStat("/small_1.txt", 0x1A4);
        var small2 = fs.CreateFileAndStat("/small_2.txt", 0x1A4);
        fs.Flush();

        using var phase3Entered = new ManualResetEventSlim(false);
        using var releasePhase3 = new ManualResetEventSlim(false);
        int blockFirstCommit = 1;
        fs.OnBeforePhase3DataWriteForTest = () =>
        {
            if (Interlocked.Exchange(ref blockFirstCommit, 0) == 1)
            {
                phase3Entered.Set();
                Assert.True(releasePhase3.Wait(TimeSpan.FromSeconds(15)));
            }
        };

        // Trigger background flush #1 (holds _commitLock inside Phase 3).
        byte[] buf2M = new byte[2 * 1024 * 1024];
        buf2M.AsSpan().Fill(0x11);
        fs.WriteAtByIno(streamA.SubvolId, streamA.Ino, buf2M, 0);
        Assert.True(phase3Entered.Wait(TimeSpan.FromSeconds(10)), "Background flush did not enter Phase 3");

        try
        {
            // Phase-3 flush #1 retains 2 MiB of pooled ArrayPool buffers (_flushingAllocatedBytes = 2 MiB).
            // Writing 2 MiB to streamB brings retainedBuffered = 4 MiB (== backpressureBytes) and dirty = 2 MiB (== threshold).
            byte[] buf2MStreamB = new byte[2 * 1024 * 1024];
            buf2MStreamB.AsSpan().Fill(0x22);
            fs.WriteAtByIno(streamB.SubvolId, streamB.Ino, buf2MStreamB, 0);

            // 1) Small interactive write (4 KiB on empty file) MUST NOT block while retained (4M) < bp + 16M (20M)!
            byte[] small4K = new byte[4096];
            small4K.AsSpan().Fill(0x77);
            var swSmall = Stopwatch.StartNew();
            int nSmall = fs.WriteAtByIno(small1.SubvolId, small1.Ino, small4K, 0);
            swSmall.Stop();
            Assert.Equal(4096, nSmall);
            Assert.True(swSmall.Elapsed < TimeSpan.FromMilliseconds(500), $"Small write unexpectedly blocked on backpressure: {swSmall.Elapsed}");

            // 2) Large write (128 KiB > 64 KiB) MUST block on _commitLock because retained (4M+) >= bp (4M)!
            byte[] big128K = new byte[128 * 1024];
            big128K.AsSpan().Fill(0x33);
            var largeWriteTask = Task.Run(() => fs.WriteAtByIno(streamB.SubvolId, streamB.Ino, big128K, 2 * 1024 * 1024));
            Assert.NotSame(largeWriteTask, await Task.WhenAny(largeWriteTask, Task.Delay(120)));

            // 3) Fill retained capacity past bp + 16 MiB (20 MiB) using 256 separate small files of 64 KiB each (= 16 MiB):
            //    all 256 writes see retained < 20 MiB so they return immediately; once total retained >= 20 MiB hard cap,
            //    the next small 4 KiB write MUST block to prevent OOM!
            byte[] small64K = new byte[64 * 1024];
            small64K.AsSpan().Fill(0x44);
            for (int i = 0; i < 256; i++)
            {
                var fi = fs.CreateFileAndStat($"/headroom_fill_{i:D3}.bin", 0x1A4);
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, small64K, 0);
            }
            // Now retained >= 2M (flushing) + 2M (streamB) + 4K (small1) + 16M = 20.004M > 20M hard cap!
            var hardCapSmallTask = Task.Run(() => fs.WriteAtByIno(small2.SubvolId, small2.Ino, small4K, 0));
            Assert.NotSame(hardCapSmallTask, await Task.WhenAny(hardCapSmallTask, Task.Delay(120)));

            // Release Phase 3 -> both blocked writers must unblock and complete cleanly!
            releasePhase3.Set();
            Assert.Equal(big128K.Length, await largeWriteTask);
            Assert.Equal(small4K.Length, await hardCapSmallTask);
        }
        finally
        {
            releasePhase3.Set();
            fs.OnBeforePhase3DataWriteForTest = null;
        }

        fs.Flush();
        AssertDurableImageClean(sim, ro =>
        {
            Assert.Equal(4096, ro.ReadFile("/small_1.txt").Length);
            Assert.Equal(4096, ro.ReadFile("/small_2.txt").Length);
            Assert.Equal(2 * 1024 * 1024 + 128 * 1024, ro.ReadFile("/stream_b.bin").Length);
        });
    }

    [Fact]
    public async Task Tier4_RunMetadataTx_TwoTierStagedMetaThreshold_AsyncAt1x_SyncHardCapAt2x()
    {
        using var sim = CreateFormattedCrashSim(64L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            Compression = BtrfsConstants.CompressNone,
            PostSbSync = PostSbSyncMode.OnFlush,
            DirtyFlushThresholdBytes = 2L * 1024 * 1024,
            DirtyBackpressureBytes = 16L * 1024 * 1024,
            StagedMetaMaxOps = 8,
            StagedMetaMaxDirtyNodes = 512,
            StagedMetaMaxDelayedRefs = 2048,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        var big = fs.CreateFileAndStat("/hold_commit.bin", 0x1A4);
        fs.Flush();

        using var phase3Entered = new ManualResetEventSlim(false);
        using var releasePhase3 = new ManualResetEventSlim(false);
        int blockFirst = 1;
        fs.OnBeforePhase3DataWriteForTest = () =>
        {
            if (Interlocked.Exchange(ref blockFirst, 0) == 1)
            {
                phase3Entered.Set();
                Assert.True(releasePhase3.Wait(TimeSpan.FromSeconds(15)));
            }
        };

        // Trigger a background commit that holds _commitLock in Phase 3 while _metaLock is completely free!
        byte[] buf2M = new byte[2 * 1024 * 1024];
        buf2M.AsSpan().Fill(0x55);
        fs.WriteAtByIno(big.SubvolId, big.Ino, buf2M, 0);
        Assert.True(phase3Entered.Wait(TimeSpan.FromSeconds(10)));

        try
        {
            // Ops 1..15 cross the 1x soft threshold (8) without reaching the 2x hard cap (16):
            // every CreateFile MUST return non-blockingly without stalling on _commitLock!
            var swSoft = Stopwatch.StartNew();
            for (int i = 0; i < 15; i++)
                fs.CreateFile($"/soft_meta_{i:D2}.txt");
            swSoft.Stop();
            Assert.True(swSoft.Elapsed < TimeSpan.FromMilliseconds(500), $"1x staged-meta soft threshold unexpectedly blocked on _commitLock: {swSoft.Elapsed}");

            // Op 16 reaches the 2x hard cap (16) -> MUST synchronously flush (blocking on _commitLock until Phase 3 finishes)!
            var hardCapTask = Task.Run(() => fs.CreateFile("/hard_meta_16.txt"));
            Assert.NotSame(hardCapTask, await Task.WhenAny(hardCapTask, Task.Delay(120)));

            // Op 17 arriving concurrently while _stagedTx is already at the 2x hard cap MUST ALSO block BEFORE staging!
            var concurrentCapTask = Task.Run(() => fs.CreateFile("/hard_meta_17.txt"));
            Assert.NotSame(concurrentCapTask, await Task.WhenAny(concurrentCapTask, Task.Delay(120)));
            Assert.False(fs.TryStat("/hard_meta_17.txt", out _));

            releasePhase3.Set();
            await hardCapTask;
            await concurrentCapTask;
        }
        finally
        {
            releasePhase3.Set();
            fs.OnBeforePhase3DataWriteForTest = null;
        }

        fs.Flush();
        AssertDurableImageClean(sim, ro =>
        {
            for (int i = 0; i < 15; i++)
                Assert.True(ro.TryStat($"/soft_meta_{i:D2}.txt", out _));
            Assert.True(ro.TryStat("/hard_meta_16.txt", out _));
            Assert.True(ro.TryStat("/hard_meta_17.txt", out _));
        });
    }

    private static int _dispatchProbeEnter;
    private static int _dispatchProbeOp;
    private static int _dispatchProbeLeave;

    [System.Runtime.InteropServices.UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static unsafe uint ProbeOpEnter(nint fsPtr, void* req, void* rsp)
    {
        Interlocked.Increment(ref _dispatchProbeEnter);
        return WinFspAbi.StatusSuccess;
    }

    [System.Runtime.InteropServices.UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static unsafe uint ProbeOpFn(nint fsPtr, void* req, void* rsp)
    {
        Interlocked.Increment(ref _dispatchProbeOp);
        return WinFspAbi.StatusSuccess;
    }

    [System.Runtime.InteropServices.UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static unsafe uint ProbeOpLeave(nint fsPtr, void* req, void* rsp)
    {
        Interlocked.Increment(ref _dispatchProbeLeave);
        return WinFspAbi.StatusSuccess;
    }

    [Fact]
    public unsafe void Tier4_WinFspOpGuardBypass_FileFlushReadWriteSkipGuard_VolumeFlushKeepsGuard()
    {
        byte* req = stackalloc byte[64];
        byte* rsp = stackalloc byte[64];
        new Span<byte>(req, 64).Clear();
        new Span<byte>(rsp, 64).Clear();

        void AssertDispatch(uint kind, uint reqBytes, bool expectBypass)
        {
            Volatile.Write(ref _dispatchProbeEnter, 0);
            Volatile.Write(ref _dispatchProbeOp, 0);
            Volatile.Write(ref _dispatchProbeLeave, 0);
            uint st = WinFspHost.DispatchTransactOperation(
                0,
                kind,
                req,
                reqBytes,
                rsp,
                &ProbeOpEnter,
                &ProbeOpLeave,
                &ProbeOpFn);
            Assert.Equal(WinFspAbi.StatusSuccess, st);
            Assert.Equal(1, Volatile.Read(ref _dispatchProbeOp));
            Assert.Equal(expectBypass ? 0 : 1, Volatile.Read(ref _dispatchProbeEnter));
            Assert.Equal(expectBypass ? 0 : 1, Volatile.Read(ref _dispatchProbeLeave));
        }

        // Read(5) and Write(6) bypass OpGuardLock in the actual dispatcher branch
        AssertDispatch(WinFspHost.TransactReadKind, 64, expectBypass: true);
        AssertDispatch(WinFspHost.TransactWriteKind, 64, expectBypass: true);

        // Volume-level FlushBuffers (UserContext == 0 && UserContext2 == 0) MUST invoke OpEnter/OpLeave!
        AssertDispatch(WinFspHost.TransactFlushBuffersKind, 64, expectBypass: false);

        // File-level FlushBuffers (UserContext != 0) skips OpEnter/OpLeave
        *(ulong*)(req + WinFspHost.FlushUserContextOffset) = 0x1234UL;
        AssertDispatch(WinFspHost.TransactFlushBuffersKind, 64, expectBypass: true);

        // Defensive length check: truncated request < 32 bytes MUST invoke OpEnter/OpLeave
        AssertDispatch(WinFspHost.TransactFlushBuffersKind, 24, expectBypass: false);

        // File-level FlushBuffers (UserContext == 0, UserContext2 != 0) skips OpEnter/OpLeave
        *(ulong*)(req + WinFspHost.FlushUserContextOffset) = 0UL;
        *(ulong*)(req + WinFspHost.FlushUserContext2Offset) = 0x5678UL;
        AssertDispatch(WinFspHost.TransactFlushBuffersKind, 64, expectBypass: true);

        // Metadata/namespace ops (Create=1, Overwrite=2, Cleanup=3, Close=4, SetInfo=8, QueryVol=12, SetVol=13, QueryDir=14) keep OpEnter/OpLeave!
        foreach (uint kind in new uint[] { 1, 2, 3, 4, 8, 12, 13, 14 })
            AssertDispatch(kind, 64, expectBypass: false);
    }

    [Fact]
    public async Task Tier4_WinFspConcurrentSlowFlush_WithRenameReadWriteAndMetrics_NoBlockingOrDataRace()
    {
        using var sim = CreateFormattedCrashSim(128L * 1024 * 1024, csumType: BtrfsConstants.CsumTypeBlake2, zeroOnDiscard: false);
        using var view = sim.OpenVolatileView(readOnly: false);
        using var fs = BtrfsFileSystem.Open(view, new BtrfsOptions
        {
            SyncMode = false,
            AsyncWriteback = true,
            Compression = BtrfsConstants.CompressNone,
            PostSbSync = PostSbSyncMode.Always,
            DirtyFlushThresholdBytes = 32L * 1024 * 1024,
            DirtyBackpressureBytes = 64L * 1024 * 1024,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        });

        using var host = new WinFspHost(fs, view, fs.Superblock.SectorSize);

        // Prepare: (1) a 4 MiB streaming file to flush slowly, (2) a committed 2 MiB file for read breakdown,
        //          (3) a rename target file + an active concurrent R/W file.
        Assert.Equal(WinFspAbi.StatusSuccess, host.CreateExWithSecurityForTest(@"\flush_big.bin", 0, 0x20, null, [], out nint flushCtx));
        Assert.Equal(WinFspAbi.StatusSuccess, host.CreateExWithSecurityForTest(@"\read_2m.bin", 0, 0x20, null, [], out nint readCtx));
        Assert.Equal(WinFspAbi.StatusSuccess, host.CreateExWithSecurityForTest(@"\rw_concurrent.bin", 0, 0x20, null, [], out nint rwCtx));
        Assert.Equal(WinFspAbi.StatusSuccess, host.CreateExWithSecurityForTest(@"\rename_a.txt", 0, 0x20, null, [], out nint renameCtx));

        byte[] readPayload = new byte[2 * 1024 * 1024];
        new Random(9901).NextBytes(readPayload);
        Assert.Equal(WinFspAbi.StatusSuccess, host.WriteForTest(readCtx, readPayload, 0, writeToEof: false, out _, out _));
        Assert.Equal(WinFspAbi.StatusSuccess, host.FlushForTest(readCtx, out _));

        byte[] bigPayload = new byte[4 * 1024 * 1024];
        new Random(9902).NextBytes(bigPayload);
        Assert.Equal(WinFspAbi.StatusSuccess, host.WriteForTest(flushCtx, bigPayload, 0, writeToEof: false, out _, out _));

        using var flushInPhase3 = new ManualResetEventSlim(false);
        using var releaseSlowFlush = new ManualResetEventSlim(false);
        int blockOnce = 1;
        fs.OnBeforePhase3DataWriteForTest = () =>
        {
            if (Interlocked.Exchange(ref blockOnce, 0) == 1)
            {
                flushInPhase3.Set();
                // Hold CbFlush in Phase 3 for 150ms (or until concurrent tests finish + release)
                Assert.True(releaseSlowFlush.Wait(TimeSpan.FromSeconds(15)));
            }
        };

        var slowFlushTask = Task.Run(() => host.FlushForTest(flushCtx, out _));
        Assert.True(flushInPhase3.Wait(TimeSpan.FromSeconds(10)), "Slow HandleFlush did not enter Phase 3");

        try
        {
            // While CbFlush is paused inside 150ms+ slow disk I/O:
            // 1) Concurrent Rename loop MUST run unblocked (no OpGuardLock stall!)
            var swRename = Stopwatch.StartNew();
            var renameTask = Task.Run(() =>
            {
                for (int i = 0; i < 30; i++)
                {
                    string src = (i & 1) == 0 ? @"\rename_a.txt" : @"\rename_b.txt";
                    string dst = (i & 1) == 0 ? @"\rename_b.txt" : @"\rename_a.txt";
                    Assert.Equal(WinFspAbi.StatusSuccess, host.HandleRename(renameCtx, src, dst, replaceIfExists: false));
                }
            });

            // 2) Concurrent Read of committed 2 MiB file + in-flight 4 MiB file + GetFileInfo/GetSecurity
            var readTask = Task.Run(() =>
            {
                byte[] r2m = new byte[readPayload.Length];
                Assert.Equal(WinFspAbi.StatusSuccess, host.ReadForTest(readCtx, r2m, 0, out uint n1));
                Assert.Equal((uint)readPayload.Length, n1);
                Assert.True(r2m.AsSpan().SequenceEqual(readPayload));

                byte[] rBig = new byte[64 * 1024];
                Assert.Equal(WinFspAbi.StatusSuccess, host.ReadForTest(flushCtx, rBig, 0, out uint n2));
                Assert.Equal((uint)rBig.Length, n2);
                Assert.True(rBig.AsSpan().SequenceEqual(bigPayload.AsSpan(0, rBig.Length)));

                for (int i = 0; i < 20; i++)
                {
                    Assert.Equal(WinFspAbi.StatusSuccess, host.GetFileInfoForTest(renameCtx, out _));
                    Assert.Equal(WinFspAbi.StatusSuccess, host.GetSecurityForTest(renameCtx, out byte[] sd));
                    Assert.True(sd.Length > 0);
                }
            });

            // 3) Concurrent Write + Readback on independent handle
            var writeTask = Task.Run(() =>
            {
                byte[] wBuf = new byte[4096];
                byte[] rBuf = new byte[4096];
                for (int i = 0; i < 25; i++)
                {
                    wBuf.AsSpan().Fill((byte)(0x40 + i));
                    Assert.Equal(WinFspAbi.StatusSuccess, host.WriteForTest(rwCtx, wBuf, (ulong)i * 4096UL, writeToEof: false, out uint wn, out _));
                    Assert.Equal(4096u, wn);
                    Assert.Equal(WinFspAbi.StatusSuccess, host.ReadForTest(rwCtx, rBuf, (ulong)i * 4096UL, out uint rn));
                    Assert.Equal(4096u, rn);
                    Assert.True(rBuf.AsSpan().SequenceEqual(wBuf));
                }
            });

            await Task.WhenAll(renameTask, readTask, writeTask);
            swRename.Stop();
            Assert.True(swRename.Elapsed < TimeSpan.FromSeconds(3), $"Concurrent Rename/Read/Write stalled behind slow CbFlush: {swRename.Elapsed}");
        }
        finally
        {
            releaseSlowFlush.Set();
        }

        Assert.Equal(WinFspAbi.StatusSuccess, await slowFlushTask);
        fs.OnBeforePhase3DataWriteForTest = null;
        fs.Flush();

        // Verify WinFspMetrics (cb_get_file_info_*, cb_get_security_*) & BtrfsMetrics read breakdown JSON export!
        byte[] metricsJson = BtrfsMetrics.SerializeSnapshotJson(fs, winFsp: host.Metrics);
        using var doc = JsonDocument.Parse(metricsJson);
        var wf = doc.RootElement.GetProperty("winfsp");
        Assert.True(wf.GetProperty("cb_get_file_info_calls").GetInt64() >= 20);
        Assert.True(wf.GetProperty("cb_get_file_info_us").GetInt64() >= 0);
        Assert.True(wf.GetProperty("cb_get_security_calls").GetInt64() >= 20);
        Assert.True(wf.GetProperty("cb_get_security_us").GetInt64() >= 0);

        var rd = doc.RootElement.GetProperty("read");
        Assert.True(rd.GetProperty("read_csum_lookup_us").GetInt64() >= 0);
        Assert.True(rd.GetProperty("read_dev_io_us").GetInt64() >= 0);
        Assert.True(rd.GetProperty("read_verify_us").GetInt64() >= 0);
        Assert.True(Volatile.Read(ref fs.Metrics.ReadCsumLookupTicks) > 0);
        Assert.True(Volatile.Read(ref fs.Metrics.ReadVhdxIoTicks) > 0);
        Assert.True(Volatile.Read(ref fs.Metrics.ReadVerifyTicks) > 0);

        // Verify shared inode DOSATTRIB invalidation propagates immediately to already-open ADS stream handles!
        Assert.Equal(WinFspAbi.StatusSuccess, host.CreateExWithSecurityForTest(@"\ads_base.txt", 0, WinFspAbi.FileAttributeArchive, null, [], out nint baseAdsCtx));
        Assert.Equal(WinFspAbi.StatusSuccess, host.CreateExWithSecurityForTest(@"\ads_base.txt:meta", 0, WinFspAbi.FileAttributeArchive, null, [], out nint streamAdsCtx));
        Assert.Equal(WinFspAbi.StatusSuccess, host.GetFileInfoForTest(streamAdsCtx, out var adsFiBefore));
        Assert.Equal(0u, adsFiBefore.FileAttributes & WinFspAbi.FileAttributeHidden);
        Assert.Equal(WinFspAbi.StatusSuccess, host.SetBasicInfoForTest(baseAdsCtx, WinFspAbi.FileAttributeArchive | WinFspAbi.FileAttributeHidden, out _));
        Assert.Equal(WinFspAbi.StatusSuccess, host.GetFileInfoForTest(streamAdsCtx, out var adsFiAfter));
        Assert.NotEqual(0u, adsFiAfter.FileAttributes & WinFspAbi.FileAttributeHidden);
        fs.Flush();

        AssertDurableImageClean(sim, ro =>
        {
            Assert.True(ro.ReadFile("/flush_big.bin").AsSpan().SequenceEqual(bigPayload));
            Assert.True(ro.ReadFile("/read_2m.bin").AsSpan().SequenceEqual(readPayload));
            Assert.True(ro.TryStat("/rename_a.txt", out _));
            Assert.Equal(25 * 4096, ro.ReadFile("/rw_concurrent.bin").Length);
        });
    }
}
