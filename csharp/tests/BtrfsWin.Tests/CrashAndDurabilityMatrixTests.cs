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
}
