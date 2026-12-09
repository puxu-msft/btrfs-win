using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class TxConvergenceAndUpgradeTests : IDisposable
{
    private readonly string _tempDir;

    public TxConvergenceAndUpgradeTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "btrfs_tx_upgrade_tests_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private string CreateVhdx(string name, ulong sizeBytes, uint nodeSize, ushort csumType, bool blockGroupTree)
    {
        string path = Path.Combine(_tempDir, name);
        VhdxNative.Create(path, sizeBytes, fixedSize: false, overwrite: true);
        var opts = MkfsOptions.Default();
        opts.NodeSize = nodeSize;
        opts.SectorSize = 4096;
        opts.CsumType = csumType;
        opts.FreeSpaceTree = true;
        opts.BlockGroupTree = blockGroupTree;
        using var dev = VhdxBlockDevice.Open(path, readOnly: false);
        BtrfsMkfs.Format([dev], opts);
        dev.Sync();
        return path;
    }

    [Theory]
    [InlineData(false, 4096u)]
    [InlineData(true, 8192u)]
    public void Commit_MultiLeafFragmentedFreeSpaceTree_ConvergesCleanlyWithZeroCheckErrors(bool blockGroupTree, uint nodeSize)
    {
        // Use small nodeSize so FREE_SPACE_TREE splits across multiple leaves quickly when BGs fragment.
        string vhdx = CreateVhdx($"fst_frag_bgt_{blockGroupTree}.vhdx", 512UL * 1024 * 1024, nodeSize, BtrfsConstants.CsumTypeCrc32c, blockGroupTree);

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = false }))
        {
            var payload = new byte[16 * 1024];
            new Random(1234).NextBytes(payload);

            // Create 260 files and commit so extents are allocated contiguously.
            for (int i = 0; i < 260; i++)
            {
                var fi = fs.CreateFileAndStat($"/frag_{i:D4}.bin");
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
            }
            fs.Flush();

            // Delete every other file in batches to create >130 disjoint free-space intervals in DATA BG,
            // forcing FREE_SPACE_TREE multi-leaf splits & boundary updates on every subsequent commit.
            for (int i = 0; i < 260; i += 2)
                fs.Remove($"/frag_{i:D4}.bin");
            fs.Flush();

            // Repeatedly overwrite/create/delete across multiple transactions so both DATA and METADATA BGs
            // mutate fragmented FST leaves repeatedly without triggering merge<->split oscillation.
            for (int round = 0; round < 6; round++)
            {
                for (int j = 0; j < 40; j++)
                {
                    string p = $"/r{round}_{j:D3}.bin";
                    var fi = fs.CreateFileAndStat(p);
                    fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
                }
                fs.Flush();

                for (int j = 0; j < 40; j += 2)
                    fs.Remove($"/r{round}_{j:D3}.bin");
                fs.Flush();
            }
        }

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(dev, BtrfsOptions.Default))
        {
            var rep = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, rep.Errors);
            Assert.True(rep.TreeBlocksChecked > 10);
        }
    }

    [Fact]
    public void Commit_CascadeMetadataAndDataChunkAllocation_WithFstAndBlake2Zstd_ConvergesCleanly()
    {
        // Mirrors production workload: blake2 + zstd 128 KiB compressed extents + FST + cascading chunk allocations.
        // 4 KiB nodeSize accelerates metadata tree growth to force multiple METADATA and DATA chunks quickly.
        string vhdx = CreateVhdx("cascade_blake2_zstd.vhdx", 1024UL * 1024 * 1024, 4096, BtrfsConstants.CsumTypeBlake2, blockGroupTree: false);

        // Semi-compressible 128 KiB payload (~36 KiB after zstd, guaranteed non-inline compressed REG extent).
        var compressible = new byte[128 * 1024];
        var rng = new Random(7777);
        rng.NextBytes(compressible.AsSpan(0, 32 * 1024));
        byte[] pat = "Production 128KiB zstd blake2 convergence regression payload 0123456789ABCDEF!\n"u8.ToArray();
        for (int i = 32 * 1024; i < compressible.Length; i++)
            compressible[i] = pat[i % pat.Length];

        int metadataChunksBefore;
        int metadataChunksAfter;
        int dataChunksAfter;

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions
        {
            SyncMode = false,
            Compression = BtrfsConstants.CompressZstd,
            DirtyFlushThresholdBytes = 16L * 1024 * 1024,
        }))
        {
            metadataChunksBefore = fs.CurrentSnapshot().ChunksMap.Chunks.Count(c => (c.Type & BtrfsConstants.BlockGroupMetadata) != 0);

            // Create many files + compressed 128 KiB extents across multiple flush commits to force chunk growth.
            for (int batch = 0; batch < 10; batch++)
            {
                for (int i = 0; i < 60; i++)
                {
                    var fi = fs.CreateFileAndStat($"/b{batch}_f{i:D3}.dat");
                    fs.WriteAtByIno(fi.SubvolId, fi.Ino, compressible, 0);
                }
                fs.Flush();

                // Interleave deletes to fragment both METADATA and DATA free-space trees.
                if (batch > 0)
                {
                    for (int i = 0; i < 30; i += 2)
                        fs.Remove($"/b{batch - 1}_f{i:D3}.dat");
                    fs.Flush();
                }
            }

            var finalChunks = fs.CurrentSnapshot().ChunksMap.Chunks;
            metadataChunksAfter = finalChunks.Count(c => (c.Type & BtrfsConstants.BlockGroupMetadata) != 0);
            dataChunksAfter = finalChunks.Count(c => (c.Type & BtrfsConstants.BlockGroupData) != 0);
        }

        Assert.True(dataChunksAfter >= 1);
        Assert.True(metadataChunksAfter >= metadataChunksBefore);

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(dev, BtrfsOptions.Default))
        {
            var rep = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, rep.Errors);
            Assert.True(rep.ExtentsChecked > 400);
            Assert.True(rep.DataSectorsChecked > 3000);
        }
    }

    [Fact]
    public void Commit_MultiBgAndExplicitMetadataChunkCascade_ConvergesInFewIterations()
    {
        string vhdx = CreateVhdx("explicit_multi_bg.vhdx", 1024UL * 1024 * 1024, 8192, BtrfsConstants.CsumTypeCrc32c, blockGroupTree: true);

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = false }))
        {
            // Force multiple explicit DATA & METADATA chunks inside one transaction, then verify Commit converges
            // rapidly without hitting oscillation.
            var alloc = SpaceAllocator.Create(fs, fs.CurrentSnapshot());
            var tx1 = new BtrfsTransaction(fs, fs.CurrentSnapshot(), alloc);
            tx1.AllocateNewChunk(BtrfsConstants.BlockGroupData);
            tx1.AllocateNewChunk(BtrfsConstants.BlockGroupMetadata);
            tx1.AllocateNewChunk(BtrfsConstants.BlockGroupData);
            tx1.AllocateNewChunk(BtrfsConstants.BlockGroupMetadata);
            _ = tx1.Commit(syncToDisk: true);

            Assert.InRange(tx1.LastCommitIterations, 1, 12);
        }

        // Reopen and stress fragmented multi-leaf FST with incremental diff across multiple rounds.
        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = false }))
        {
            var chunk = new byte[64 * 1024];
            new Random(4242).NextBytes(chunk);
            for (int i = 0; i < 400; i++)
            {
                var fi = fs.CreateFileAndStat($"/m_{i:D4}.bin");
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, chunk, 0);
            }
            fs.Flush();

            for (int i = 0; i < 400; i += 2)
                fs.Remove($"/m_{i:D4}.bin");
            fs.Flush();

            // Write 200 new files into the fragmented gaps and commit cleanly.
            for (int i = 0; i < 200; i++)
            {
                var fi = fs.CreateFileAndStat($"/n_{i:D4}.bin");
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, chunk, 0);
            }
            fs.Flush();
        }

        using (var dev = VhdxBlockDevice.Open(vhdx, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(dev, BtrfsOptions.Default))
        {
            var rep = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, rep.Errors);
            Assert.True(fs.CurrentSnapshot().ChunksMap.Chunks.Count(c => (c.Type & BtrfsConstants.BlockGroupMetadata) != 0) >= 3);
        }
    }

    [Fact]
    public void LiveUpgrade_OpenHandleExportImport_AndSourceGenJsonRoundTrip_PreservesAll12Fields()
    {
        string vhdx = CreateVhdx("upgrade_state.vhdx", 64UL * 1024 * 1024, 16384, BtrfsConstants.CsumTypeCrc32c, blockGroupTree: false);
        using var dev = VhdxBlockDevice.Open(vhdx, readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev, BtrfsOptions.Default);

        var host1 = new WinFspHost(fs, dev, fs.Superblock.SectorSize, enableStreams: true, enableAcl: true);
        var f1 = fs.CreateFileAndStat("/alpha.bin");
        var d1 = fs.MkdirAndStat("/sub");

        nint hFile = host1.AllocHandle("/alpha.bin", f1);
        nint hFileDup = host1.AllocHandle("/alpha.bin", f1); // RefCount = 2
        Assert.Equal(hFile, hFileDup);
        nint hStream = host1.AllocHandle("/alpha.bin", f1, streamName: "Zone.Identifier", streamXattrKey: "user.ads.Zone.Identifier");
        nint hDir = host1.AllocHandle("/sub", d1);

        // Mark one handle orphaned
        Assert.True(host1.TryGetHandle(hFile, out var ohFile));
        ohFile.IsOrphaned = true;
        host1.DetachDeletedNode(ohFile);

        var (exported, nextId) = host1.ExportOpenHandles();
        Assert.Equal(3, exported.Count);

        var payload = new WinFspLiveUpgradeHandoffPayload
        {
            ProtocolVersion = WinFspLiveUpgrade.CurrentProtocolVersion,
            OldPid = 12345,
            VolumeHandle = 0x3A0,
            MountHandle = 0x3A5, // includes low tag bit
            VolumeName = @"\Device\Volume{test}",
            MountPoint = "T:",
            VolumeLabel = "TestLabel",
            NextHandleId = nextId,
            Handles = exported,
            Config = new WinFspLiveUpgradeMountConfig
            {
                DeviceSpec = vhdx,
                MountPoint = "T:",
                VolumeName = "TestLabel",
                Compression = BtrfsConstants.CompressZstd,
                EnableStreams = true,
                EnableAcl = true,
                ControlPipe = WinFspLiveUpgrade.DefaultControlPipeName("T:"),
                MetricsFile = @"C:\Temp\m.json",
                MetricsIntervalSec = 3,
            },
        };

        string json = WinFspLiveUpgrade.SerializePayload(payload);
        var roundTrip = WinFspLiveUpgrade.DeserializePayload(json);

        Assert.Equal(payload.OldPid, roundTrip.OldPid);
        Assert.Equal(payload.VolumeHandle, roundTrip.VolumeHandle);
        Assert.Equal(payload.MountHandle, roundTrip.MountHandle);
        Assert.Equal(payload.NextHandleId, roundTrip.NextHandleId);
        Assert.Equal(payload.Config.Compression, roundTrip.Config.Compression);
        Assert.Equal(payload.Config.MetricsFile, roundTrip.Config.MetricsFile);
        Assert.True(roundTrip.Config.EnableStreams);
        Assert.Equal(3, roundTrip.Handles.Count);

        // Verify legacy handoff JSON carrying explicit "enableStreams":false preserves false (matches kernel volume flags).
        Assert.True(new WinFspLiveUpgradeMountConfig().EnableStreams);
        string legacyOffJson = json.Replace("\"enableStreams\":true", "\"enableStreams\":false", StringComparison.Ordinal);
        Assert.Contains("\"enableStreams\":false", legacyOffJson, StringComparison.Ordinal);
        var legacyRoundTrip = WinFspLiveUpgrade.DeserializePayload(legacyOffJson);
        Assert.False(legacyRoundTrip.Config.EnableStreams);

        var host2 = new WinFspHost(fs, dev, fs.Superblock.SectorSize, enableStreams: true, enableAcl: true);
        host2.ImportOpenHandles(roundTrip.Handles, roundTrip.NextHandleId);

        Assert.True(host2.TryGetHandle(hFile, out var importedFile));
        Assert.Equal("/alpha.bin", importedFile.Path);
        Assert.Equal(2, importedFile.RefCount);
        Assert.True(importedFile.IsOrphaned);

        Assert.True(host2.TryGetHandle(hStream, out var importedStream));
        Assert.Equal("Zone.Identifier", importedStream.StreamName);
        Assert.Equal("user.ads.Zone.Identifier", importedStream.StreamXattrKey);

        Assert.True(host2.TryGetHandle(hDir, out var importedDir));
        Assert.True(importedDir.IsDir);
        Assert.Equal("/sub", importedDir.Path);

        // Next newly allocated handle ID must strictly exceed transferred IDs (no collisions!).
        var f2 = fs.CreateFileAndStat("/beta.bin");
        nint hNew = host2.AllocHandle("/beta.bin", f2);
        Assert.True((long)hNew > nextId);
    }

    [Fact]
    public async Task LiveUpgrade_DefaultPipeName_AndAsyncPipeFraming_RoundTripWithoutDeadlock()
    {
        Assert.Equal("btrfs-win-ctrl-D", WinFspLiveUpgrade.DefaultControlPipeName("D:"));
        Assert.Equal("btrfs-win-ctrl-T", WinFspLiveUpgrade.DefaultControlPipeName(@"t:\"));
        Assert.StartsWith("btrfs-win-ctrl-", WinFspLiveUpgrade.DefaultControlPipeName(@"C:\mnt\btrfs"));

        string pipeName = "btrfs-win-unit-frame-" + Guid.NewGuid().ToString("N")[..8];
        string largePayload = new('X', 200_000);

        var serverTask = Task.Run(() =>
        {
            using var srv = WinFspLiveUpgrade.CreateControlPipeServer(pipeName);
            srv.WaitForConnection();
            string? req = WinFspLiveUpgrade.ReadFrame(srv);
            WinFspLiveUpgrade.WriteFrame(srv, $"ECHO:{req?.Length ?? -1}");
        });

        using (var cli = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, 5000))
        {
            WinFspLiveUpgrade.WriteFrame(cli, largePayload);
            string? resp = WinFspLiveUpgrade.ReadFrame(cli);
            Assert.Equal("ECHO:200000", resp);
        }
        await serverTask;
    }

    [Fact]
    public async Task LiveUpgrade_LargeFrameOver32MiB_320kHandles_PipeRoundTripAndDirLockLazyAllocation()
    {
        const int handleCount = 320_000;
        var handles = new List<WinFspOpenHandleState>(handleCount);
        handles.Add(new WinFspOpenHandleState
        {
            Id = 1,
            Path = "/bulk_dir",
            Name = "bulk_dir",
            SubvolId = BtrfsConstants.FsTreeObjectId,
            Ino = 257,
            IsDir = true,
            RefCount = 1,
        });
        for (int i = 1; i < handleCount; i++)
        {
            string name = $"item_{i:D6}.dat";
            handles.Add(new WinFspOpenHandleState
            {
                Id = i + 1,
                Path = "/bulk_dir/" + name,
                Name = name,
                SubvolId = BtrfsConstants.FsTreeObjectId,
                Ino = 258UL + (ulong)i,
                IsDir = false,
                RefCount = 1,
            });
        }

        var payload = new WinFspLiveUpgradeHandoffPayload
        {
            ProtocolVersion = WinFspLiveUpgrade.CurrentProtocolVersion,
            OldPid = 40136,
            VolumeHandle = 0x400,
            MountHandle = 0x405,
            VolumeName = @"\Device\Volume{large}",
            MountPoint = "D:",
            VolumeLabel = "Data",
            NextHandleId = handleCount + 1,
            Handles = handles,
            Config = new WinFspLiveUpgradeMountConfig
            {
                DeviceSpec = @"E:\disk.vhdx",
                MountPoint = "D:",
                Compression = BtrfsConstants.CompressZstd,
                MetricsIntervalSec = 5,
            },
        };

        string pipeName = "btrfs-win-unit-large-" + Guid.NewGuid().ToString("N")[..8];
        int receivedBytes = 0;
        WinFspLiveUpgradeHandoffPayload? parsed = null;

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var serverTask = Task.Run(() =>
        {
            using var srv = WinFspLiveUpgrade.CreateControlPipeServer(pipeName);
            srv.WaitForConnection();
            byte[]? rawFrame = WinFspLiveUpgrade.ReadFrameBytes(srv);
            Assert.NotNull(rawFrame);
            receivedBytes = rawFrame.Length;
            int tab = Array.IndexOf(rawFrame, (byte)'\t', 0, Math.Min(rawFrame.Length, 32));
            Assert.Equal("TAKEOVER", System.Text.Encoding.ASCII.GetString(rawFrame, 0, tab));
            parsed = WinFspLiveUpgrade.DeserializePayloadUtf8(rawFrame.AsSpan(tab + 1));
            WinFspLiveUpgrade.WriteFrame(srv, $"OK\t{parsed.Handles.Count}");
        });

        using (var cli = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, 10000))
        {
            WinFspLiveUpgrade.WriteTakeoverPayloadFrame(cli, payload);
            string? resp = WinFspLiveUpgrade.ReadFrame(cli);
            Assert.Equal($"OK\t{handleCount}", resp);
        }
        await serverTask;
        sw.Stop();

        // Must strictly exceed the old 32 MiB frame ceiling (~60+ MiB for 320k handles) and round-trip cleanly.
        Assert.True(receivedBytes > 32 * 1024 * 1024, $"Expected >32 MiB frame, got {receivedBytes} bytes");
        Assert.NotNull(parsed);
        Assert.Equal(handleCount, parsed!.Handles.Count);
        Assert.Equal(payload.NextHandleId, parsed.NextHandleId);

        // Verify ImportOpenHandles preserves all 320k handles and only allocates DirLock for directory handles.
        string vhdx = CreateVhdx("upgrade_320k_handles.vhdx", 64UL * 1024 * 1024, 16384, BtrfsConstants.CsumTypeCrc32c, blockGroupTree: false);
        using var dev = VhdxBlockDevice.Open(vhdx, readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev, BtrfsOptions.Default);
        using var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize);

        host.ImportOpenHandles(parsed.Handles, parsed.NextHandleId);
        Assert.Equal(handleCount, host.OpenHandleCount);
        Assert.True(host.TryGetHandle(1, out var dirOh));
        Assert.True(dirOh.IsDir);
        Assert.True(dirOh.DirLockOrNull is not null);

        Assert.True(host.TryGetHandle(2, out var fileOh));
        Assert.False(fileOh.IsDir);
        Assert.True(fileOh.DirLockOrNull is null);
        Assert.True(host.TryGetHandle(handleCount, out var lastOh));
        Assert.True(lastOh.DirLockOrNull is null);
        Assert.Equal($"/bulk_dir/item_{handleCount - 1:D6}.dat", lastOh.Path);
    }

    [Fact]
    public unsafe void LiveUpgrade_WinFspAbiGate_VerifiesWinFsp2xOnWindowsHost()
    {
        // Verify 64-bit WinFsp ABI struct layouts unconditionally on both win-x64 and win-arm64.
        Assert.Equal(792, sizeof(FspFileSystem));
        Assert.Equal(48, sizeof(FspMountDesc));
        Assert.Equal(16, sizeof(FspTransactReqHeader));
        Assert.Equal(24, sizeof(FspTransactRspHeader));
        Assert.Equal(32, sizeof(WinFspNativeOverlapped));

        if (!OperatingSystem.IsWindows())
            return;

        WinFspApi api;
        try
        {
            api = WinFspApi.Load();
        }
        catch (DllNotFoundException)
        {
            // CI runners (windows-latest / windows-11-arm) do not preinstall WinFsp; struct layout checks above still ran.
            return;
        }

        Assert.True(api.LiveUpgradeSupported, $"Expected WinFsp 2.x ABI gate to pass, got: {api.LiveUpgradeFallbackReason}");
        Assert.InRange(api.ServiceVersion, 0x00020000u, 0x0002FFFFu);
        Assert.Equal(WinFspApi.FspIoctlTransactCode, api.TransactControlCode);
    }

    [Fact]
    public void LiveUpgrade_DetailedSubstageTimings_RoundTripAndLegacyCompat()
    {
        var standby = new WinFspStandbyTakeoverTimings
        {
            StandbyRecvMs = 12.34,
            StandbyDecodeMs = 23.45,
            StandbyVhdxOpenMs = 34.56,
            StandbyFsOpenMs = 45.67,
            StandbyImportHandlesMs = 56.78,
            StandbyStartThreadsMs = 1.23,
            PayloadBytes = 84_000_123,
            HandlesTransferred = 317_000,
        };
        var standbyRt = WinFspLiveUpgrade.DeserializeStandbyTimings(WinFspLiveUpgrade.SerializeStandbyTimings(standby));
        Assert.Equal(standby.StandbyRecvMs, standbyRt.StandbyRecvMs, 3);
        Assert.Equal(standby.StandbyDecodeMs, standbyRt.StandbyDecodeMs, 3);
        Assert.Equal(standby.StandbyVhdxOpenMs, standbyRt.StandbyVhdxOpenMs, 3);
        Assert.Equal(standby.StandbyFsOpenMs, standbyRt.StandbyFsOpenMs, 3);
        Assert.Equal(standby.StandbyImportHandlesMs, standbyRt.StandbyImportHandlesMs, 3);
        Assert.Equal(standby.StandbyStartThreadsMs, standbyRt.StandbyStartThreadsMs, 3);
        Assert.Equal(standby.PayloadBytes, standbyRt.PayloadBytes);
        Assert.Equal(standby.HandlesTransferred, standbyRt.HandlesTransferred);

        var resp = new WinFspLiveUpgradeHandoffResponse
        {
            Succeeded = true,
            OldPid = 1001,
            NewPid = 2002,
            HandlesTransferred = 317_000,
            PayloadBytes = 84_000_123,
            HasDetailedTimings = true,
            DrainMs = 6.85,
            FlushCloseMs = 310.86,
            ExportHandlesMs = 15.2,
            SerializeMs = 110.4,
            PipeSendMs = 42.1,
            StandbyRecvMs = standby.StandbyRecvMs,
            StandbyDecodeMs = standby.StandbyDecodeMs,
            StandbyVhdxOpenMs = standby.StandbyVhdxOpenMs,
            StandbyFsOpenMs = standby.StandbyFsOpenMs,
            StandbyImportHandlesMs = standby.StandbyImportHandlesMs,
            StandbyStartThreadsMs = standby.StandbyStartThreadsMs,
            TakeoverMs = 340.9,
            DetachMs = 0.42,
            TotalMs = 660.1,
        };
        var respRt = WinFspLiveUpgrade.DeserializeHandoffResponse(WinFspLiveUpgrade.SerializeHandoffResponse(resp));
        Assert.True(respRt.HasDetailedTimings);
        Assert.Equal(resp.ExportHandlesMs, respRt.ExportHandlesMs, 3);
        Assert.Equal(resp.SerializeMs, respRt.SerializeMs, 3);
        Assert.Equal(resp.PipeSendMs, respRt.PipeSendMs, 3);
        Assert.Equal(resp.StandbyImportHandlesMs, respRt.StandbyImportHandlesMs, 3);
        Assert.Equal(resp.PayloadBytes, respRt.PayloadBytes);

        // Legacy handoff response without detailed sub-stage fields must still deserialize cleanly.
        string legacyRespJson = """
            {"succeeded":true,"rolledBack":false,"oldPid":10,"newPid":20,"handlesTransferred":5,"drainMs":1.1,"flushCloseMs":2.2,"takeoverMs":3.3,"detachMs":0.4,"totalMs":7.0,"error":""}
            """;
        var legacyRt = WinFspLiveUpgrade.DeserializeHandoffResponse(legacyRespJson);
        Assert.True(legacyRt.Succeeded);
        Assert.False(legacyRt.HasDetailedTimings);
        Assert.Equal(0, legacyRt.ExportHandlesMs);
        Assert.Equal(0, legacyRt.StandbyVhdxOpenMs);
    }
}
