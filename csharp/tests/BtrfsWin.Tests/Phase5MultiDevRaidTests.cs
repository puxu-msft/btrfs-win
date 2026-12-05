using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
[Trait("Category", "WslOracle")]
public sealed class Phase5MultiDevRaidTests(ITestOutputHelper output)
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-p5", tag);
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
        byte[] pat = Encoding.UTF8.GetBytes($"BTRFS_P5_{tag}_COMPRESSIBLE_STRIPE_DATA_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ\n");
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

    private static string[] CreateMultiDevImages(string tag, int count, int sizeMiB, string mkfsArgs)
    {
        string dir = TempDir(tag);
        var paths = new string[count];
        var wslPaths = new string[count];
        for (int i = 0; i < count; i++)
        {
            paths[i] = Path.Combine(dir, $"dev{i + 1}.img");
            wslPaths[i] = ToWslPath(paths[i]);
        }

        var sb = new StringBuilder();
        sb.AppendLine("set -e");
        foreach (string wp in wslPaths)
            sb.AppendLine($"truncate -s {sizeMiB}M \"{wp}\"");
        sb.Append("mkfs.btrfs -q ").Append(mkfsArgs);
        foreach (string wp in wslPaths)
            sb.Append($" \"{wp}\"");
        sb.AppendLine();
        RunWslScript(sb.ToString());
        return paths;
    }

    private static string VerifyMultiDevWithWsl(string[] imgPaths, string extraMountChecksBash = "", bool mountFs = true)
    {
        var sb = new StringBuilder();
        sb.AppendLine("set -e");
        sb.AppendLine("LOOPS=()");
        sb.AppendLine("M=\"/tmp/p5-mnt-$$\"");
        sb.AppendLine("cleanup() {");
        sb.AppendLine("  umount \"$M\" 2>/dev/null || true");
        sb.AppendLine("  rmdir \"$M\" 2>/dev/null || true");
        sb.AppendLine("  for l in \"${LOOPS[@]}\"; do losetup -d \"$l\" 2>/dev/null || true; done");
        sb.AppendLine("}");
        sb.AppendLine("trap cleanup EXIT");

        foreach (string p in imgPaths)
            sb.AppendLine($"LOOPS+=(\"$(losetup -f --show \"{ToWslPath(p)}\")\")");

        sb.AppendLine("btrfs device scan \"${LOOPS[@]}\" >/dev/null");
        sb.AppendLine("btrfs check --readonly --check-data-csum \"${LOOPS[0]}\"");

        if (mountFs)
        {
            sb.AppendLine("mkdir -p \"$M\"");
            sb.AppendLine("mount -t btrfs \"${LOOPS[0]}\" \"$M\"");
            if (!string.IsNullOrWhiteSpace(extraMountChecksBash))
                sb.AppendLine(extraMountChecksBash);
            sb.AppendLine("sync");
            sb.AppendLine("umount \"$M\"");
            sb.AppendLine("btrfs check --readonly --check-data-csum \"${LOOPS[0]}\"");
        }
        else if (!string.IsNullOrWhiteSpace(extraMountChecksBash))
        {
            sb.AppendLine(extraMountChecksBash);
        }

        sb.AppendLine("echo \"MULTIDEV_ORACLE_PASS\"");
        string res = RunWslScript(sb.ToString());
        Assert.Contains("MULTIDEV_ORACLE_PASS", res);
        return res;
    }

    private static (ulong Logical, ulong Length) FindFirstDataExtentOfFile(BtrfsFileSystem fs, string path)
    {
        var snap = fs.CurrentSnapshot();
        var fi = fs.Stat(path);
        var ri = snap.Subvols[fi.SubvolId];
        ulong foundLogical = 0, foundLen = 0;
        fs.ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(fi.Ino, BtrfsConstants.ExtentDataKey, 0),
            new DiskKey(fi.Ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
            item =>
            {
                var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                if (fe.Type == BtrfsConstants.FileExtentReg && fe.DiskBytenr != 0)
                {
                    foundLogical = fe.DiskBytenr;
                    foundLen = fe.DiskNumBytes;
                    return false;
                }
                return true;
            });
        Assert.NotEqual(0UL, foundLogical);
        return (foundLogical, foundLen);
    }

    private static void CorruptBytes(IBlockDevice dev, long offset, int count)
    {
        var buf = new byte[count];
        dev.ReadAt(buf, offset);
        for (int i = 0; i < buf.Length; i++)
            buf[i] ^= 0xA5;
        dev.WriteAt(buf, offset);
        dev.Sync();
    }

    [Fact]
    public void MultiDev_Raid0Data_Raid1Meta_2Devices_DynamicChunkAndScanDir_LinuxVerified()
    {
        string[] imgs = CreateMultiDevImages("raid0_raid1_2dev", 2, 192, "-d raid0 -m raid1");
        string spec = string.Join(',', imgs);

        // 1. Seed initial file via Linux 6.18 mount (crossing 64 KiB RAID0 stripes)
        byte[] linuxSeed = DeterministicBytes("LINUX_RAID0_SEED", 200 * 1024);
        string seedFile = Path.Combine(Path.GetDirectoryName(imgs[0])!, "seed.bin");
        File.WriteAllBytes(seedFile, linuxSeed);
        VerifyMultiDevWithWsl(imgs, $"""
            cp "{ToWslPath(seedFile)}" "$M/from_linux.bin"
            """);

        // 2. Test -scan-dir auto-discovery from only dev1.img!
        using (var scanned = DeviceSet.Open(imgs[0], readOnly: true, scanDir: Path.GetDirectoryName(imgs[0])))
        using (var fsScan = BtrfsFileSystem.Open(scanned))
        {
            Assert.Equal(2, scanned.Count);
            Assert.Equal(linuxSeed, fsScan.ReadFile("/from_linux.bin"));
        }

        // 3. Open comma-separated RW, write enough data (> initial RAID0 DATA chunk length) to force dynamic new RAID0 chunk allocation!
        var writtenFiles = new List<(string Name, byte[] Data)>();
        int chunksBefore;
        int chunksAfter;

        using (var devs = DeviceSet.Open(spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            Assert.Equal(linuxSeed, fs.ReadFile("/from_linux.bin"));
            chunksBefore = fs.Chunks.Length;
            ulong initDataLen = fs.Chunks.Where(c => (c.Type & BtrfsConstants.BlockGroupData) != 0).Sum(c => (long)c.Length) is long s ? (ulong)s : 0UL;
            const int partSize = 16 * 1024 * 1024;
            int partsNeeded = (int)(initDataLen / (ulong)partSize) + 1;

            for (int i = 0; i < partsNeeded; i++)
            {
                string name = $"striped_{i:D2}.bin";
                byte[] payload = DeterministicBytes($"CSHARP_RAID0_PART_{i}", i == 0 ? partSize + 4096 : partSize);
                fs.WriteFile($"/{name}", payload);
                writtenFiles.Add((name, payload));
            }
            fs.Mkdir("/raid0_dir");
            fs.WriteFile("/raid0_dir/small.txt", "raid0-multi-dev-ok"u8);
            fs.Flush();

            chunksAfter = fs.Chunks.Length;
            Assert.True(chunksAfter > chunksBefore, $"Expected dynamic new RAID0 DATA chunk (initDataLen={initDataLen}, before={chunksBefore}, after={chunksAfter})");
            foreach (var (name, payload) in writtenFiles)
                Assert.Equal(payload, fs.ReadFile($"/{name}"));
            fs.Verify();
        }
        output.WriteLine($"RAID0+RAID1 2-dev chunks: before={chunksBefore}, after={chunksAfter} (wrote {writtenFiles.Count}x16MiB)");

        var verifyLines = new StringBuilder();
        foreach (var (name, payload) in writtenFiles)
            verifyLines.AppendLine($"test \"$(sha256sum \"$M/{name}\" | awk '{{print $1}}')\" = \"{Sha256Hex(payload)}\"");
        verifyLines.AppendLine("test \"$(cat \"$M/raid0_dir/small.txt\")\" = \"raid0-multi-dev-ok\"");
        verifyLines.AppendLine("echo \"post_linux_rw\" > \"$M/post_linux.txt\"");
        VerifyMultiDevWithWsl(imgs, verifyLines.ToString());
    }

    [Fact]
    public void MultiDev_Raid1_SelfHealingRead_And_ScrubRepair_LinuxVerified()
    {
        string[] imgs = CreateMultiDevImages("raid1_heal_scrub", 2, 160, "-d raid1 -m raid1");
        string spec = string.Join(',', imgs);

        byte[] payload = DeterministicBytes("RAID1_MIRROR_DATA", 128 * 1024);
        ulong fsRootBytenr;
        ulong dataLogical;
        ulong dataLen;
        PhysicalLocation[] metaReps = new PhysicalLocation[4];
        PhysicalLocation[] dataReps = new PhysicalLocation[4];

        using (var devs = DeviceSet.Open(spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/mirror.bin", payload);
            var snap = fs.CurrentSnapshot();
            fsRootBytenr = snap.Subvols[BtrfsConstants.FsTreeObjectId].Bytenr;
            (dataLogical, dataLen) = FindFirstDataExtentOfFile(fs, "/mirror.bin");

            var mChunk = snap.ChunksMap.FindChunk(fsRootBytenr, snap.Sb.NodeSize);
            int mCnt = ChunkMap.MapStripeSegment(mChunk, fsRootBytenr, snap.Sb.NodeSize, metaReps, out _);
            Assert.Equal(2, mCnt);

            var dChunk = snap.ChunksMap.FindChunk(dataLogical, dataLen);
            int dCnt = ChunkMap.MapStripeSegment(dChunk, dataLogical, dataLen, dataReps, out _);
            Assert.Equal(2, dCnt);

            // 1. Corrupt replica 0 of BOTH metadata FS_TREE root AND data extent!
            CorruptBytes(devs.GetDevice(metaReps[0].DevId), metaReps[0].PhysOffset + 128, 64);
            CorruptBytes(devs.GetDevice(dataReps[0].DevId), dataReps[0].PhysOffset + 4096, 64);
        }

        // 2. Read-only Scrub MUST report >= 2 errors and NOT touch disk!
        using (var devsRo = DeviceSet.Open(spec, readOnly: true))
        using (var fsRo = BtrfsFileSystem.Open(devsRo))
        {
            var roRep = fsRo.Scrub(repair: false);
            Assert.True(roRep.MetadataErrors >= 1, $"Expected metadata errors, got {roRep.MetadataErrors}");
            Assert.True(roRep.DataErrors >= 1, $"Expected data errors, got {roRep.DataErrors}");
            Assert.Equal(0, roRep.UnrepairableCount);
            Assert.Equal(0, roRep.RepairedCount);
            // RO read still succeeds via replica 1 failover!
            Assert.Equal(payload, fsRo.ReadFile("/mirror.bin"));
        }

        // 3. RW normal read triggers automatic READ-TIME SELF-HEALING on replica 0!
        using (var devsRw = DeviceSet.Open(spec, readOnly: false))
        using (var fsRw = BtrfsFileSystem.Open(devsRw))
        {
            Assert.Equal(payload, fsRw.ReadFile("/mirror.bin"));
            Assert.True(fsRw.SelfHealedBlocks >= 2, $"Expected >=2 self-healed blocks (meta+data), got {fsRw.SelfHealedBlocks}");

            // After read-time self-healing, RO scrub must report 0 errors!
            var postHeal = fsRw.Scrub(repair: false);
            Assert.Equal(0, postHeal.TotalErrors);

            // 4. Now corrupt replica 1 (on the other device!) and repair via Scrub(repair: true)!
            CorruptBytes(devsRw.GetDevice(metaReps[1].DevId), metaReps[1].PhysOffset + 128, 64);
            CorruptBytes(devsRw.GetDevice(dataReps[1].DevId), dataReps[1].PhysOffset + 8192, 64);

            var repairRep = fsRw.Scrub(repair: true);
            Assert.True(repairRep.MetadataErrors >= 1);
            Assert.True(repairRep.DataErrors >= 1);
            Assert.Equal(repairRep.TotalErrors, repairRep.RepairedCount);
            Assert.Equal(0, repairRep.UnrepairableCount);

            var cleanRep = fsRw.Scrub(repair: false);
            Assert.Equal(0, cleanRep.TotalErrors);
        }

        VerifyMultiDevWithWsl(imgs, $$"""
            test "$(sha256sum "$M/mirror.bin" | awk '{print $1}')" = "{{Sha256Hex(payload)}}"
            """);
    }

    [Fact]
    public void MultiDev_4Devices_Raid10AndRaid1C3_And_Raid1C4_MultiReplicaHeal_LinuxVerified()
    {
        // Part A: 4-device RAID10 data + RAID1C3 metadata
        string[] r10Imgs = CreateMultiDevImages("raid10_raid1c3_4dev", 4, 160, "-d raid10 -m raid1c3");
        string r10Spec = string.Join(',', r10Imgs);
        byte[] r10Payload = DeterministicBytes("RAID10_STRIPED_MIRROR", 384 * 1024); // Spans 6 x 64 KiB stripes across both mirror sets!

        using (var devs = DeviceSet.Open(r10Spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/raid10_big.bin", r10Payload);
            Assert.Equal(r10Payload, fs.ReadFile("/raid10_big.bin"));

            // Corrupt 2 of 3 replicas of FS_TREE root (RAID1C3) AND 1 of 2 replicas of RAID10 data stripe!
            var snap = fs.CurrentSnapshot();
            ulong rootAddr = snap.Subvols[BtrfsConstants.FsTreeObjectId].Bytenr;
            var mChunk = snap.ChunksMap.FindChunk(rootAddr, snap.Sb.NodeSize);
            Span<PhysicalLocation> mReps = stackalloc PhysicalLocation[4];
            Assert.Equal(3, ChunkMap.MapStripeSegment(mChunk, rootAddr, snap.Sb.NodeSize, mReps, out _));
            CorruptBytes(devs.GetDevice(mReps[0].DevId), mReps[0].PhysOffset + 128, 64);
            CorruptBytes(devs.GetDevice(mReps[1].DevId), mReps[1].PhysOffset + 128, 64);

            var (dLog, dLen) = FindFirstDataExtentOfFile(fs, "/raid10_big.bin");
            var dChunk = snap.ChunksMap.FindChunk(dLog, dLen);
            Span<PhysicalLocation> dReps = stackalloc PhysicalLocation[4];
            Assert.Equal(2, ChunkMap.MapStripeSegment(dChunk, dLog + 65536, 4096, dReps, out _)); // Second mirror set!
            CorruptBytes(devs.GetDevice(dReps[0].DevId), dReps[0].PhysOffset, 64);
        }

        // Reopen fresh: read-time self-healing recovers from 3rd RAID1C3 copy & 2nd RAID10 copy and heals ALL 3 corrupt copies!
        using (var devs = DeviceSet.Open(r10Spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            Assert.Equal(r10Payload, fs.ReadFile("/raid10_big.bin"));
            Assert.True(fs.SelfHealedBlocks >= 3, $"Expected >=3 self-healed blocks (2x RAID1C3 + 1x RAID10), got {fs.SelfHealedBlocks}");
            var clean = fs.Scrub(repair: false);
            Assert.Equal(0, clean.TotalErrors);
        }

        VerifyMultiDevWithWsl(r10Imgs, $$"""
            test "$(sha256sum "$M/raid10_big.bin" | awk '{print $1}')" = "{{Sha256Hex(r10Payload)}}"
            """);

        // Part B: 4-device RAID1C4 data + RAID1C4 metadata (corrupt 3 of 4 copies and heal via scrub -repair!)
        string[] c4Imgs = CreateMultiDevImages("raid1c4_4dev", 4, 160, "-d raid1c4 -m raid1c4");
        string c4Spec = string.Join(',', c4Imgs);
        byte[] c4Payload = DeterministicBytes("RAID1C4_QUAD_COPY", 64 * 1024);

        using (var devs = DeviceSet.Open(c4Spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/quad.bin", c4Payload);
            var (dLog, dLen) = FindFirstDataExtentOfFile(fs, "/quad.bin");
            var snap = fs.CurrentSnapshot();
            var dChunk = snap.ChunksMap.FindChunk(dLog, dLen);
            Span<PhysicalLocation> dReps = stackalloc PhysicalLocation[4];
            Assert.Equal(4, ChunkMap.MapStripeSegment(dChunk, dLog, dLen, dReps, out _));

            // Destroy 3 out of 4 replicas!
            for (int i = 0; i < 3; i++)
                CorruptBytes(devs.GetDevice(dReps[i].DevId), dReps[i].PhysOffset, 64);

            var rep = fs.Scrub(repair: true);
            Assert.Equal(3, rep.DataErrors);
            Assert.Equal(3, rep.RepairedCount);
            Assert.Equal(0, rep.UnrepairableCount);
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);
        }

        VerifyMultiDevWithWsl(c4Imgs, $$"""
            test "$(sha256sum "$M/quad.bin" | awk '{print $1}')" = "{{Sha256Hex(c4Payload)}}"
            """);
    }

    [Fact]
    public void RaidStripeTree_2Devices_Raid0AndRaid1_WriteReadDelete_LinuxCheckAndDumpTree12()
    {
        // Test BOTH RAID1 RST and RAID0 RST (crossing 64 KiB stripes -> multi-segment RST keys)!
        foreach (string dataProf in new[] { "raid1", "raid0" })
        {
            string[] imgs = CreateMultiDevImages($"rst_{dataProf}_2dev", 2, 160, $"-O raid-stripe-tree -d {dataProf} -m raid1");
            string spec = string.Join(',', imgs);

            byte[] keepData = DeterministicBytes($"RST_{dataProf}_KEEP", 256 * 1024);
            byte[] delData = DeterministicBytes($"RST_{dataProf}_DEL", 128 * 1024);

            using (var devs = DeviceSet.Open(spec, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
            {
                Assert.NotEqual(0UL, fs.Superblock.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree);
                Assert.True(fs.CurrentSnapshot().HasRaidStripeTree);

                fs.WriteFile("/rst_keep.bin", keepData);
                fs.WriteFile("/rst_delete.bin", delData);
                Assert.Equal(keepData, fs.ReadFile("/rst_keep.bin"));
                Assert.Equal(delData, fs.ReadFile("/rst_delete.bin"));

                // Delete one file to verify RST entry removal keeps tree 12 clean!
                fs.Remove("/rst_delete.bin");
                Assert.Equal(keepData, fs.ReadFile("/rst_keep.bin"));
                fs.Verify();
                Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);
            }

            // Verify with btrfs check --readonly --check-data-csum (0 errors) AND dump-tree -t 12!
            string dumpOut = VerifyMultiDevWithWsl(imgs, """
                DUMP12=$(btrfs inspect-internal dump-tree -t 12 "${LOOPS[0]}")
                echo "$DUMP12"
                echo "$DUMP12" | grep -q "RAID_STRIPE"
                """, mountFs: false);
            output.WriteLine($"RST ({dataProf}) dump-tree -t 12 verified ({dumpOut.Length} chars).");
        }
    }

    [Fact]
    public void OnlineBalance_ProfileConversion_CompressedReflinkSnapshotNoCow_LinuxVerified()
    {
        string[] imgs = CreateMultiDevImages("balance_4dev", 4, 192, "-d raid0 -m raid1");
        string spec = string.Join(',', imgs);

        byte[] plain = DeterministicBytes("BAL_PLAIN", 192 * 1024);
        byte[] comp = CompressibleBytes("BAL_ZSTD", 256 * 1024);
        byte[] nocow = DeterministicBytes("BAL_NOCOW", 32 * 1024);
        byte[] svFile = DeterministicBytes("BAL_SUBVOL", 64 * 1024);

        using (var devs = DeviceSet.Open(spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/plain.bin", plain);
            fs.WriteFile("/comp_zstd.bin", comp, compression: BtrfsConstants.CompressZstd);
            fs.CloneFile("/comp_zstd.bin", "/comp_reflink.bin");
            fs.WriteFile("/nocow.bin", nocow, noCow: true);

            // Subvolume + read-only snapshot + writable snapshot (shares data + tree blocks!).
            fs.CreateSubvolume("/sv_bal");
            fs.WriteFile("/sv_bal/data.bin", svFile);
            fs.CreateSnapshot("/sv_bal", "/sv_bal_ro", readOnly: true);
            fs.CreateSnapshot("/sv_bal", "/sv_bal_rw", readOnly: false);

            // Create and remove temporary data so chunk usage is sparse.
            fs.WriteFile("/temp_drop.bin", DeterministicBytes("TEMP", 512 * 1024));
            fs.Remove("/temp_drop.bin");

            // Convert DATA RAID0 -> RAID10 AND METADATA/SYSTEM RAID1 -> RAID1C3!
            var rep1 = fs.Balance(new BalanceOptions
            {
                DataConvertProfile = BtrfsConstants.BlockGroupRaid10,
                MetadataConvertProfile = BtrfsConstants.BlockGroupRaid1C3,
                DataUsageMaxPct = 100,
            });
            output.WriteLine($"Balance 1 (D->RAID10, M->RAID1C3): dataChunks={rep1.DataChunksRelocated} dataExtents={rep1.DataExtentsRelocated} metaChunks={rep1.MetadataChunksRelocated} metaBlocks={rep1.MetadataBlocksRelocated} sysChunks={rep1.SystemChunksRelocated} removed={rep1.ChunksRemoved}");

            Assert.True(rep1.DataChunksRelocated >= 1);
            Assert.True(rep1.MetadataChunksRelocated >= 1);
            Assert.NotEqual(0UL, fs.Superblock.IncompatFlags & BtrfsConstants.IncompatRaid1C34);

            // Verify EVERY remaining DATA chunk is RAID10 and EVERY METADATA/SYSTEM chunk is RAID1C3!
            foreach (var c in fs.Chunks)
            {
                if ((c.Type & BtrfsConstants.BlockGroupData) != 0)
                    Assert.Equal(BtrfsConstants.BlockGroupRaid10, c.Type & BtrfsConstants.BlockGroupProfileMask);
                if ((c.Type & BtrfsConstants.BlockGroupMetadata) != 0)
                    Assert.Equal(BtrfsConstants.BlockGroupRaid1C3, c.Type & BtrfsConstants.BlockGroupProfileMask);
                if ((c.Type & BtrfsConstants.BlockGroupSystem) != 0)
                    Assert.Equal(BtrfsConstants.BlockGroupRaid1C3, c.Type & BtrfsConstants.BlockGroupProfileMask);
            }

            // Verify RO snapshot retained its RO flag!
            Assert.Contains(fs.ListSubvolumes(), s => s.Path == "sv_bal_ro" && s.ReadOnly);

            // Verify every file across all subvolumes & snapshots is byte-for-byte intact!
            Assert.Equal(plain, fs.ReadFile("/plain.bin"));
            Assert.Equal(comp, fs.ReadFile("/comp_zstd.bin"));
            Assert.Equal(comp, fs.ReadFile("/comp_reflink.bin"));
            Assert.Equal(nocow, fs.ReadFile("/nocow.bin"));
            Assert.Equal(svFile, fs.ReadFile("/sv_bal/data.bin"));
            Assert.Equal(svFile, fs.ReadFile("/sv_bal_ro/data.bin"));
            Assert.Equal(svFile, fs.ReadFile("/sv_bal_rw/data.bin"));

            // Also verify -dusage filter: convert DATA RAID10 -> RAID1 with -dusage 50 (current chunk usage << 50%)!
            var rep2 = fs.Balance(new BalanceOptions
            {
                DataConvertProfile = BtrfsConstants.BlockGroupRaid1,
                DataUsageMaxPct = 50,
            });
            Assert.True(rep2.DataChunksRelocated >= 1);
            foreach (var c in fs.Chunks.Where(x => (x.Type & BtrfsConstants.BlockGroupData) != 0))
                Assert.Equal(BtrfsConstants.BlockGroupRaid1, c.Type & BtrfsConstants.BlockGroupProfileMask);

            fs.Verify();
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);
        }

        VerifyMultiDevWithWsl(imgs, $$"""
            test "$(sha256sum "$M/plain.bin" | awk '{print $1}')" = "{{Sha256Hex(plain)}}"
            test "$(sha256sum "$M/comp_zstd.bin" | awk '{print $1}')" = "{{Sha256Hex(comp)}}"
            test "$(sha256sum "$M/comp_reflink.bin" | awk '{print $1}')" = "{{Sha256Hex(comp)}}"
            test "$(sha256sum "$M/nocow.bin" | awk '{print $1}')" = "{{Sha256Hex(nocow)}}"
            test "$(sha256sum "$M/sv_bal/data.bin" | awk '{print $1}')" = "{{Sha256Hex(svFile)}}"
            test "$(sha256sum "$M/sv_bal_ro/data.bin" | awk '{print $1}')" = "{{Sha256Hex(svFile)}}"
            test "$(sha256sum "$M/sv_bal_rw/data.bin" | awk '{print $1}')" = "{{Sha256Hex(svFile)}}"
            """);
    }

    [Fact]
    public void DiscardFreeSpace_And_DiscardOnFree_ProtectsSuperblocks_LinuxVerified()
    {
        string[] imgs = CreateMultiDevImages("discard_2dev", 2, 160, "-d raid1 -m raid1");
        string spec = string.Join(',', imgs);

        byte[] keep = DeterministicBytes("KEEP_AFTER_DISCARD", 256 * 1024);
        byte[] trash = DeterministicBytes("TRASH_TO_DISCARD", 4 * 1024 * 1024);

        using (var devs = DeviceSet.Open(spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true, DiscardOnFree = true }))
        {
            fs.WriteFile("/keep.bin", keep);
            fs.WriteFile("/trash.bin", trash);
            fs.Remove("/trash.bin"); // Also exercises DiscardOnFree post-commit TRIM!

            var rep = fs.DiscardFreeSpace();
            output.WriteLine($"Discard 2-dev RAID1: ranges={rep.RangesDiscarded}, bytes={rep.BytesDiscarded:N0}, skipped={rep.RangesSkipped}");
            Assert.True(rep.RangesDiscarded > 0, "Expected NTFS sparse punch to discard at least one free physical range");
            Assert.True(rep.BytesDiscarded > 1024 * 1024);

            // Verify BOTH primary (64 KiB) AND backup (64 MiB) superblocks on BOTH member devices are 100% intact!
            foreach (var m in devs.Members)
            {
                var sbBuf = new byte[BtrfsConstants.SuperblockSize];
                m.Device.ReadAt(sbBuf, BtrfsConstants.SuperblockOffset0);
                _ = Superblock.Parse(sbBuf, (ulong)BtrfsConstants.SuperblockOffset0);
                m.Device.ReadAt(sbBuf, BtrfsConstants.SuperblockOffset1);
                _ = Superblock.Parse(sbBuf, (ulong)BtrfsConstants.SuperblockOffset1);
            }

            Assert.Equal(keep, fs.ReadFile("/keep.bin"));
            fs.Verify();
        }

        VerifyMultiDevWithWsl(imgs, $$"""
            test "$(sha256sum "$M/keep.bin" | awk '{print $1}')" = "{{Sha256Hex(keep)}}"
            """);
    }

    [Fact]
    public void OnlineBalance_OnRaidStripeTree_Raid0ToRaid1_UpdatesTree12AndPassesBtrfsCheck()
    {
        string[] imgs = CreateMultiDevImages("rst_balance_2dev", 2, 160, "-O raid-stripe-tree -d raid0 -m raid1");
        string spec = string.Join(',', imgs);

        byte[] data = DeterministicBytes("RST_BALANCE_DATA", 256 * 1024);

        using (var devs = DeviceSet.Open(spec, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/rst_bal.bin", data);

            var rep = fs.Balance(new BalanceOptions
            {
                DataConvertProfile = BtrfsConstants.BlockGroupRaid1,
                DataUsageMaxPct = 100,
            });
            Assert.True(rep.DataChunksRelocated >= 1);
            Assert.True(rep.DataExtentsRelocated >= 1);
            foreach (var c in fs.Chunks.Where(x => (x.Type & BtrfsConstants.BlockGroupData) != 0))
                Assert.Equal(BtrfsConstants.BlockGroupRaid1, c.Type & BtrfsConstants.BlockGroupProfileMask);

            Assert.Equal(data, fs.ReadFile("/rst_bal.bin"));
            fs.Verify();
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);
        }

        VerifyMultiDevWithWsl(imgs, """
            DUMP12=$(btrfs inspect-internal dump-tree -t 12 "${LOOPS[0]}")
            echo "$DUMP12"
            echo "$DUMP12" | grep -q "RAID_STRIPE"
            echo "$DUMP12" | grep -q "RAID1"
            """, mountFs: false);
    }
}
