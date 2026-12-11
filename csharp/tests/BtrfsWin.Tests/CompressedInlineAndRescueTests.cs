using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class CompressedInlineAndRescueTests : IDisposable
{
    private readonly string _tempDir;

    public CompressedInlineAndRescueTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "btrfs_win_inl_rescue_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private static byte[] MakeCompressible(int len, string tag)
    {
        byte[] pat = Encoding.ASCII.GetBytes($"BTRFS_INLINE_{tag}_0123456789_ABCDEF!\n");
        var buf = new byte[len];
        for (int i = 0; i < len; i++)
            buf[i] = pat[i % pat.Length];
        return buf;
    }

    private static byte[] MakeRandom(int len, int seed)
    {
        var buf = new byte[len];
        new Random(seed).NextBytes(buf);
        return buf;
    }

    private static string FileSha256(string path)
    {
        using var stream = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(stream));
    }

    private static (BtrfsFileInfo Info, List<FileExtent> Extents) InspectFile(BtrfsFileSystem fs, string path)
    {
        fs.Flush();
        var fi = fs.Stat(path);
        var snap = fs.CurrentSnapshot();
        var ri = snap.Subvols[fi.SubvolId];
        var exts = new List<FileExtent>();
        fs.ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(fi.Ino, BtrfsConstants.ExtentDataKey, 0),
            new DiskKey(fi.Ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
            item =>
            {
                exts.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                return true;
            });
        return (fi, exts);
    }

    private static void StampLogRoot(string imgPath, ulong logRoot, ulong transId, byte level)
    {
        using var dev = FileBlockDevice.Open(imgPath, readOnly: false);
        var sb = BtrfsFileSystem.ReadBestSuperblock(dev);
        sb.LogRoot = logRoot;
        sb.LogRootTransId = transId;
        sb.LogRootLevel = level;
        foreach (long off in BtrfsConstants.SuperblockOffsets)
        {
            if (off + BtrfsConstants.SuperblockSize <= dev.Size)
                dev.WriteAt(sb.Marshal((ulong)off), off);
        }
        dev.Sync();
    }

    [Theory]
    [InlineData(BtrfsConstants.CompressZstd, BtrfsConstants.IncompatCompressZstd, "zstd")]
    [InlineData(BtrfsConstants.CompressZlib, 0UL, "zlib")]
    [InlineData(BtrfsConstants.CompressLzo, BtrfsConstants.IncompatCompressLzo, "lzo")]
    public void CompressedInlineExtent_AllCodecs_LifecycleAndMetrics(byte algo, ulong expectedIncompat, string tag)
    {
        string img = Path.Combine(_tempDir, $"inline_{tag}.img");
        var mkOpts = MkfsOptions.Default();
        mkOpts.Label = "inl-" + tag;
        BtrfsMkfs.PrepareAndFormatPaths([img], 64UL * 1024 * 1024, false, false, true, mkOpts);

        var fsOpts = new BtrfsOptions
        {
            Compression = algo,
            SyncMode = false,
            BackgroundFlushInterval = Timeout.InfiniteTimeSpan,
        };

        using var dev = FileBlockDevice.Open(img, readOnly: false);
        using var fs = BtrfsFileSystem.Open(dev, fsOpts);

        var expected = new Dictionary<string, byte[]>();

        // 1. Offline WriteFile path + async writeback WriteAtByIno path across size thresholds
        int[] sizes = [1200, 2048, 3420, 4096];
        foreach (int sz in sizes)
        {
            string pDirect = $"/direct_{sz}.txt";
            byte[] d1 = MakeCompressible(sz, tag + "_d");
            fs.WriteFile(pDirect, d1, 0x1A4);
            expected[pDirect] = d1;

            string pWb = $"/wb_{sz}.txt";
            byte[] d2 = MakeCompressible(sz, tag + "_wb");
            var fiWb = fs.CreateFileAndStat(pWb, 0x1A4);
            fs.WriteAtByIno(fiWb.SubvolId, fiWb.Ino, d2, 0);
            expected[pWb] = d2;
        }

        // 2. Over sectorSize (4097B) -> regular extent
        byte[] over = MakeCompressible(4097, tag + "_over");
        fs.WriteFile("/over_4097.txt", over, 0x1A4);
        expected["/over_4097.txt"] = over;

        // 3. Incompressible fallbacks (1024B -> uncompressed inline; 3072B -> regular)
        byte[] randSmall = MakeRandom(1024, 100 + algo);
        fs.WriteFile("/rand_1024.bin", randSmall, 0x1A4);
        expected["/rand_1024.bin"] = randSmall;

        byte[] randMed = MakeRandom(3072, 200 + algo);
        fs.WriteFile("/rand_3072.bin", randMed, 0x1A4);
        expected["/rand_3072.bin"] = randMed;

        // 4. INODE_NOCOMPRESS (+m) and INODE_NODATACOW (+C)
        byte[] plainSmall = MakeCompressible(1200, tag + "_flags");
        fs.CreateFile("/nocomp.txt", 0x1A4);
        fs.Chattr("/nocomp.txt", BtrfsConstants.InodeNoCompress, 0);
        fs.WriteAt("/nocomp.txt", plainSmall, 0);
        expected["/nocomp.txt"] = plainSmall;

        fs.WriteFile("/nocow.txt", plainSmall, 0x1A4, noCow: true);
        expected["/nocow.txt"] = plainSmall;

        fs.Flush();

        if (expectedIncompat != 0)
            Assert.NotEqual(0UL, fs.Superblock.IncompatFlags & expectedIncompat);

        foreach (int sz in sizes)
        {
            foreach (string prefix in new[] { "/direct_", "/wb_" })
            {
                string p = $"{prefix}{sz}.txt";
                var (fi, exts) = InspectFile(fs, p);
                Assert.Single(exts);
                Assert.Equal(BtrfsConstants.FileExtentInline, exts[0].Type);
                Assert.Equal(algo, exts[0].Compression);
                Assert.Equal((ulong)sz, exts[0].RamBytes);
                Assert.Equal((ulong)sz, fi.Size);
                Assert.Equal((ulong)sz, fi.NBytes);
                Assert.True(exts[0].InlineData.Length < sz);
            }
        }

        Assert.Equal(BtrfsConstants.FileExtentReg, InspectFile(fs, "/over_4097.txt").Extents[0].Type);
        var (r1Fi, r1Exts) = InspectFile(fs, "/rand_1024.bin");
        Assert.Equal(BtrfsConstants.FileExtentInline, r1Exts[0].Type);
        Assert.Equal(BtrfsConstants.CompressNone, r1Exts[0].Compression);
        Assert.Equal(1024UL, r1Fi.NBytes);
        Assert.Equal(BtrfsConstants.FileExtentReg, InspectFile(fs, "/rand_3072.bin").Extents[0].Type);
        Assert.Equal(BtrfsConstants.CompressNone, InspectFile(fs, "/nocomp.txt").Extents[0].Compression);
        Assert.Equal(BtrfsConstants.FileExtentReg, InspectFile(fs, "/nocow.txt").Extents[0].Type);

        // 5. Partial mid-file overwrite on compressed inline -> stays compressed inline
        byte[] patch = "PATCHED_MID_DATA!"u8.ToArray();
        fs.WriteAt("/wb_3420.txt", patch, 500);
        Buffer.BlockCopy(patch, 0, expected["/wb_3420.txt"], 500, patch.Length);
        var (midFi, midExts) = InspectFile(fs, "/wb_3420.txt");
        Assert.Single(midExts);
        Assert.Equal(BtrfsConstants.FileExtentInline, midExts[0].Type);
        Assert.Equal(algo, midExts[0].Compression);
        Assert.Equal(3420UL, midFi.NBytes);

        // 6. Overwrite with random 3420B -> seamlessly promotes to regular
        byte[] randOver = MakeRandom(3420, 300 + algo);
        fs.WriteAt("/wb_3420.txt", randOver, 0);
        expected["/wb_3420.txt"] = randOver;
        var (roFi, roExts) = InspectFile(fs, "/wb_3420.txt");
        Assert.Equal(BtrfsConstants.FileExtentReg, roExts[0].Type);
        Assert.Equal(4096UL, roFi.NBytes);

        // 7. Append past sectorSize -> promotes inline to regular with exact NBytes
        byte[] tail = MakeRandom(5000, 400 + algo);
        fs.WriteAt("/wb_1200.txt", tail, 1200);
        byte[] combined = new byte[6200];
        Buffer.BlockCopy(expected["/wb_1200.txt"], 0, combined, 0, 1200);
        Buffer.BlockCopy(tail, 0, combined, 1200, 5000);
        expected["/wb_1200.txt"] = combined;
        var (apFi, apExts) = InspectFile(fs, "/wb_1200.txt");
        Assert.Equal(BtrfsConstants.FileExtentReg, apExts[0].Type);
        Assert.Equal(6200UL, apFi.Size);
        Assert.Equal(8192UL, apFi.NBytes);

        // 8. Truncate shrink & grow + reflink + chattr +C on compressed inline
        fs.Truncate("/direct_4096.txt", 1500);
        expected["/direct_4096.txt"] = expected["/direct_4096.txt"][..1500];
        var (shFi, shExts) = InspectFile(fs, "/direct_4096.txt");
        Assert.Equal(BtrfsConstants.FileExtentInline, shExts[0].Type);
        Assert.Equal(algo, shExts[0].Compression);
        Assert.Equal(1500UL, shFi.NBytes);

        fs.CloneFile("/direct_4096.txt", "/cloned_inline.txt");
        expected["/cloned_inline.txt"] = (byte[])expected["/direct_4096.txt"].Clone();
        var (clFi, clExts) = InspectFile(fs, "/cloned_inline.txt");
        Assert.Equal(BtrfsConstants.FileExtentInline, clExts[0].Type);
        Assert.Equal(algo, clExts[0].Compression);
        Assert.Equal(1500UL, clFi.NBytes);

        fs.Truncate("/direct_2048.txt", 3000);
        byte[] g3k = new byte[3000];
        Buffer.BlockCopy(expected["/direct_2048.txt"], 0, g3k, 0, 2048);
        expected["/direct_2048.txt"] = g3k;
        var (g3Fi, g3Exts) = InspectFile(fs, "/direct_2048.txt");
        Assert.Equal(BtrfsConstants.FileExtentInline, g3Exts[0].Type);
        Assert.Equal(algo, g3Exts[0].Compression);
        Assert.Equal(3000UL, g3Fi.NBytes);

        fs.Truncate("/direct_2048.txt", 6000);
        byte[] g6k = new byte[6000];
        Buffer.BlockCopy(g3k, 0, g6k, 0, 3000);
        expected["/direct_2048.txt"] = g6k;
        var (g6Fi, g6Exts) = InspectFile(fs, "/direct_2048.txt");
        Assert.Equal(BtrfsConstants.FileExtentReg, g6Exts[0].Type);
        Assert.Equal(6000UL, g6Fi.Size);
        Assert.Equal(4096UL, g6Fi.NBytes);

        // chattr +C on a compressed inline file must promote and keep NBytes == 4096!
        fs.Chattr("/wb_2048.txt", BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum, 0);
        var (ccFi, ccExts) = InspectFile(fs, "/wb_2048.txt");
        Assert.Equal(BtrfsConstants.FileExtentReg, ccExts[0].Type);
        Assert.Equal(4096UL, ccFi.NBytes);

        // 9. Send/Receive v2 round-trip
        fs.CreateSubvolume("/sv_inl");
        byte[] svData = MakeCompressible(1700, tag + "_sr");
        fs.WriteFile("/sv_inl/tiny.txt", svData, 0x1A4);
        fs.SetSubvolumeReadOnly("/sv_inl", true);
        using var stream = new MemoryStream();
        fs.Send("/sv_inl", stream, new SendOptions { ProtocolVersion = 2, CompressedData = true });
        stream.Position = 0;
        fs.Mkdir("/recv_dir", 0x1ED);
        fs.Receive("/recv_dir", stream);
        Assert.Equal(svData, fs.ReadFile("/recv_dir/sv_inl/tiny.txt"));

        // 10. Readback, Verify, Check(-data), and metrics JSON
        foreach (var (p, want) in expected)
            Assert.Equal(want, fs.ReadFile(p));

        fs.Verify();
        var chk = fs.Check(repair: false, checkData: true);
        Assert.Equal(0, chk.Errors);
        Assert.Equal(0, chk.Remaining);

        byte[] metricsJson = BtrfsMetrics.SerializeSnapshotJson(fs);
        using var doc = JsonDocument.Parse(metricsJson);
        long inlineHits = doc.RootElement.GetProperty("commit").GetProperty("compress_inline_hits").GetInt64();
        Assert.True(inlineHits >= 8, $"expected compress_inline_hits >= 8, got {inlineHits}");
    }

    [Fact]
    public void RescueZeroLog_DoubleConfirmationGuards_CorruptLogRoot_And_MultiDevice()
    {
        // 1. Single-disk BLAKE2 volume with corrupt log_root
        string img = Path.Combine(_tempDir, "rescue_blake2.img");
        var mkOpts = MkfsOptions.Default();
        mkOpts.Label = "rescue-b2";
        mkOpts.CsumType = BtrfsConstants.CsumTypeBlake2;
        BtrfsMkfs.PrepareAndFormatPaths([img], 128UL * 1024 * 1024, false, false, true, mkOpts);
        using (var d = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(d, new BtrfsOptions { SyncMode = true }))
            fs.WriteFile("/before.txt", "safe-before-crash"u8, 0x1A4);

        string cleanHash = FileSha256(img);
        using (var d = DeviceSet.Open(img, readOnly: true))
        {
            var rep = BtrfsRescue.ZeroLog(d, new ZeroLogOptions());
            Assert.True(rep.AlreadyClean);
            Assert.Equal(0, rep.SuperblocksUpdated);
        }
        Assert.Equal(cleanHash, FileSha256(img));

        StampLogRoot(img, 0xDEADBEEF000UL, 88, 1);
        string dirtyHash = FileSha256(img);

        // Normal Open MUST keep ReadOnlyForced and leave disk untouched!
        using (var d = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(d))
        {
            Assert.True(fs.IsReadOnly);
            Assert.True(fs.ReadOnlyForced);
            Assert.Equal(0xDEADBEEF000UL, fs.Superblock.LogRoot);
        }
        Assert.Equal(dirtyHash, FileSha256(img));

        // Missing either confirmation flag -> ConfirmationRequired, zero bytes written!
        foreach (var opts in new[]
        {
            new ZeroLogOptions(false, false, false),
            new ZeroLogOptions(false, true, false),
            new ZeroLogOptions(false, false, true),
        })
        {
            using (var d = DeviceSet.Open(img, readOnly: false))
            {
                var ex = Assert.Throws<BtrfsException>(() => BtrfsRescue.ZeroLog(d, opts));
                Assert.Equal(BtrfsErrorKind.ConfirmationRequired, ex.Kind);
            }
            Assert.Equal(dirtyHash, FileSha256(img));
        }

        // DryRun -> reports mirrors, zero bytes written!
        using (var d = DeviceSet.Open(img, readOnly: true))
        {
            var rep = BtrfsRescue.ZeroLog(d, new ZeroLogOptions(DryRun: true));
            Assert.True(rep.DryRun);
            Assert.False(rep.AlreadyClean);
            Assert.Equal(0, rep.SuperblocksUpdated);
            Assert.True(rep.TargetSuperblocks >= 2);
            Assert.Equal(0xDEADBEEF000UL, rep.PreviousLogRoot);
        }
        Assert.Equal(dirtyHash, FileSha256(img));

        // Unknown compat_ro_flags -> fail-closed rejected!
        string badImg = Path.Combine(_tempDir, "bad_compat_ro.img");
        File.Copy(img, badImg);
        using (var dev = FileBlockDevice.Open(badImg, readOnly: false))
        {
            var sb = BtrfsFileSystem.ReadBestSuperblock(dev);
            sb.CompatRoFlags |= 1UL << 60;
            foreach (long off in BtrfsConstants.SuperblockOffsets)
                if (off + BtrfsConstants.SuperblockSize <= dev.Size)
                    dev.WriteAt(sb.Marshal((ulong)off), off);
            dev.Sync();
        }
        string badHash = FileSha256(badImg);
        using (var d = DeviceSet.Open(badImg, readOnly: false))
        {
            var ex = Assert.Throws<BtrfsException>(() => BtrfsRescue.ZeroLog(d, new ZeroLogOptions(Confirm: true, UnderstandDataLoss: true)));
            Assert.Equal(BtrfsErrorKind.Unsupported, ex.Kind);
        }
        Assert.Equal(badHash, FileSha256(badImg));

		// Confirmed zero-log -> clears all mirrors, refreshes cached superblock, restores RW, passes Check(-data)!
        using (var d = DeviceSet.Open(img, readOnly: false))
        {
            var rep = BtrfsRescue.ZeroLog(d, new ZeroLogOptions(Confirm: true, UnderstandDataLoss: true));
            Assert.Equal(1, rep.DevicesUpdated);
            Assert.Equal(2, rep.SuperblocksUpdated);
            Assert.Equal(0xDEADBEEF000UL, rep.PreviousLogRoot);

            // Reusing the same DeviceSet immediately sees clean log_root (no stale cached LogRoot)!
            var secondRep = BtrfsRescue.ZeroLog(d, new ZeroLogOptions());
            Assert.True(secondRep.AlreadyClean);
            Assert.Equal(0, secondRep.SuperblocksUpdated);
            Assert.Equal(0UL, d.AuthoritativeSuperblock.LogRoot);

            byte[] sbRaw = new byte[BtrfsConstants.SuperblockSize];
            foreach (long off in new[] { BtrfsConstants.SuperblockOffset0, BtrfsConstants.SuperblockOffset1 })
            {
                d.Members[0].Device.ReadAt(sbRaw, off);
                var parsed = Superblock.Parse(sbRaw, (ulong)off);
                Assert.Equal(0UL, parsed.LogRoot);
                Assert.Equal(0UL, parsed.LogRootTransId);
                Assert.Equal(0, parsed.LogRootLevel);
            }
        }
        using (var d = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(d, new BtrfsOptions { SyncMode = true }))
        {
            Assert.False(fs.IsReadOnly);
            Assert.False(fs.ReadOnlyForced);
            fs.WriteFile("/after.txt", "rw-restored"u8, 0x1A4);
            var chk = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Errors);
        }

        // 2. Multi-device (2-disk RAID1) zero-log
        string d1 = Path.Combine(_tempDir, "raid_d1.img");
        string d2 = Path.Combine(_tempDir, "raid_d2.img");
        var mkMulti = MkfsOptions.Default();
        mkMulti.Label = "rescue-r1";
        mkMulti.DataProfile = BtrfsConstants.BlockGroupRaid1;
        mkMulti.MetadataProfile = BtrfsConstants.BlockGroupRaid1;
        BtrfsMkfs.PrepareAndFormatPaths([d1, d2], 128UL * 1024 * 1024, false, false, true, mkMulti);
        StampLogRoot(d1, 0xFEEDFACE000UL, 77, 0);
        StampLogRoot(d2, 0xFEEDFACE000UL, 77, 0);

        // Incomplete single disk MUST fail!
        Assert.Throws<BtrfsException>(() => DeviceSet.Open(d1, readOnly: false));

        using (var ds = DeviceSet.Open($"{d1},{d2}", readOnly: false))
        {
            var rep = BtrfsRescue.ZeroLog(ds, new ZeroLogOptions(Confirm: true, UnderstandDataLoss: true));
            Assert.Equal(2, rep.DevicesUpdated);
            Assert.Equal(4, rep.SuperblocksUpdated);
        }
        using (var ds = DeviceSet.Open($"{d1},{d2}", readOnly: false))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true }))
        {
            Assert.False(fs.IsReadOnly);
            fs.WriteFile("/raid_after.txt", "raid-ok"u8, 0x1A4);
            var chk = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Errors);
        }
    }
}
