using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class ZonedBtrfsTests
{
    private static string CreateTempDir()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"btrfs_cs_zoned_{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        return dir;
    }

    [Fact]
    public void EmulatedZonedStrictHardwareSemantics()
    {
        const ulong zoneSize = 64 * 1024;
        const int sectorSize = 4096;
        const uint numZones = 6;
        const ulong totalBytes = zoneSize * numZones;
        string dir = CreateTempDir();
        try
        {
            string img = Path.Combine(dir, "hmsmr.img");
            using (var dev = EmulatedZonedBlockDevice.Create(img, totalBytes, new EmulatedZonedOptions
            {
                Model = ZonedModel.HostManaged,
                ZoneSize = zoneSize,
                SectorSize = sectorSize,
                ConvZones = 1,
                MaxOpenZones = 2,
                MaxActiveZones = 3,
            }))
            {
                byte[] buf4k = Enumerable.Repeat((byte)0xAB, sectorSize).ToArray();
                dev.WriteAt(buf4k, 16 * 1024);
                dev.WriteAt(buf4k, 0);

                // Straddling conv -> SWR fails
                var exStraddle = Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(new byte[8192], (long)(zoneSize - sectorSize)));
                Assert.Equal(ZonedErrorKind.BoundaryViolation, exStraddle.Kind);

                long z1 = (long)zoneSize;
                Assert.Equal(ZonedErrorKind.UnalignedWrite, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(buf4k, z1 + 512)).Kind);
                Assert.Equal(ZonedErrorKind.UnalignedWrite, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(new byte[512], z1)).Kind);
                Assert.Equal(ZonedErrorKind.UnalignedWrite, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(buf4k, z1 + sectorSize)).Kind);

                byte[] p1 = Enumerable.Repeat((byte)0x11, sectorSize).ToArray();
                dev.WriteAt(p1, z1);
                // Re-write behind WP fails
                Assert.Equal(ZonedErrorKind.UnalignedWrite, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(p1, z1)).Kind);

                // URSWRZ zero read beyond WP
                byte[] rd = Enumerable.Repeat((byte)0xFF, 8192).ToArray();
                dev.ReadAt(rd, z1);
                Assert.Equal(p1, rd[..sectorSize]);
                Assert.Equal(new byte[sectorSize], rd[sectorSize..]);

                // ZoneAppend
                byte[] p2 = Enumerable.Repeat((byte)0x22, sectorSize).ToArray();
                ulong appendOff = dev.ZoneAppend((ulong)z1, p2);
                Assert.Equal((ulong)(z1 + sectorSize), appendOff);

                // MaxOpenZones = 2 & MaxActiveZones = 3 enforcement
                ulong z2 = 2 * zoneSize, z3 = 3 * zoneSize, z4 = 4 * zoneSize;
                dev.WriteAt(p1, (long)z2);
                Assert.Equal(ZonedErrorKind.ResourceLimit, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(p1, (long)z3)).Kind);
                dev.CloseZone(z2);
                dev.WriteAt(p1, (long)z3);
                dev.CloseZone(z3);
                Assert.Equal(ZonedErrorKind.ResourceLimit, Assert.Throws<ZonedDeviceException>(() => dev.OpenZone(z4)).Kind);
                dev.FinishZone(z3);
                Assert.Equal(ZonedErrorKind.ReadOnlyOrOffline, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(p1, (long)z3)).Kind);
                dev.WriteAt(p1, (long)z4);

                // Cross-zone boundary violation on SWR
                Assert.Equal(ZonedErrorKind.BoundaryViolation, Assert.Throws<ZonedDeviceException>(() => dev.WriteAt(new byte[zoneSize], (long)(z4 + sectorSize))).Kind);

                // ResetZone
                dev.ResetZone((ulong)z1);
                var z1Rep = dev.ReportZones((ulong)z1, 1);
                Assert.Single(z1Rep);
                Assert.Equal(ZoneCondition.Empty, z1Rep[0].Condition);
                Assert.Equal((ulong)z1, z1Rep[0].WritePointer);
                dev.Sync();
            }

            // Reopen via BlockDeviceFactory.Open (auto-sidecar detection)
            using var reopened = BlockDeviceFactory.Open(img, readOnly: false);
            var zd = ZonedFormatting.AsZoned(reopened);
            Assert.NotNull(zd);
            var allZ = zd!.ReportZones(0, 0);
            Assert.Equal((int)numZones, allZ.Length);
            Assert.Equal(ZoneType.Conventional, allZ[0].Type);
            Assert.Equal(ZoneCondition.Empty, allZ[1].Condition);
            Assert.Equal(ZoneCondition.Closed, allZ[2].Condition);
            Assert.Equal(ZoneCondition.Full, allZ[3].Condition);
            Assert.Equal(4 * zoneSize + (ulong)sectorSize, allZ[4].WritePointer);
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
        }
    }

    [Fact]
    public unsafe void ScsiZbcCodecAndWindowsSptdLayout()
    {
        Assert.True(ScsiZbcCodec.TryParseScsiAddressPath(@"\\.\Scsi2:0:1:3", out var addr));
        Assert.Equal(@"\\.\Scsi2:", addr.PortPath);
        Assert.Equal((byte)0, addr.PathId);
        Assert.Equal((byte)1, addr.TargetId);
        Assert.Equal((byte)3, addr.Lun);
        Assert.False(ScsiZbcCodec.TryParseScsiAddressPath(@"\\.\PhysicalDrive0", out _));
        Assert.Throws<ArgumentException>(() => ScsiZbcCodec.TryParseScsiAddressPath(@"\\.\Scsi2:bad", out _));

        Assert.Equal([0x12, 0x00, 0x00, 0x00, 96, 0x00], ScsiZbcCodec.BuildInquiryCdb(96));
        Assert.Equal([0x12, 0x01, 0xB1, 0x00, 64, 0x00], ScsiZbcCodec.BuildInquiryVpdCdb(0xB1, 64));
        var rcCdb = ScsiZbcCodec.BuildReadCapacity16Cdb(32);
        Assert.Equal((byte)0x9E, rcCdb[0]);
        Assert.Equal((byte)0x10, rcCdb[1]);
        Assert.Equal(32u, BinaryPrimitives.ReadUInt32BigEndian(rcCdb.AsSpan(10, 4)));

        var rzCdb = ScsiZbcCodec.BuildReportZonesCdb(0x80000, 4096, 0x01, partial: true);
        Assert.Equal((byte)0x95, rzCdb[0]);
        Assert.Equal(0x80000UL, BinaryPrimitives.ReadUInt64BigEndian(rzCdb.AsSpan(2, 8)));
        Assert.Equal((byte)0x81, rzCdb[14]);

        Assert.Equal((byte)0x01, ScsiZbcCodec.BuildCloseZoneCdb(0x1000)[1]);
        Assert.Equal((byte)0x02, ScsiZbcCodec.BuildFinishZoneCdb(0x1000)[1]);
        Assert.Equal((byte)0x03, ScsiZbcCodec.BuildOpenZoneCdb(0x1000)[1]);
        Assert.Equal((byte)0x04, ScsiZbcCodec.BuildResetWritePointerCdb(0x1000, all: true)[1]);
        Assert.Equal((byte)0x01, ScsiZbcCodec.BuildResetWritePointerCdb(0x1000, all: true)[14]);

        byte[] inqResp = new byte[36];
        inqResp[0] = ScsiZbcCodec.PdtHostManaged;
        Encoding.ASCII.GetBytes("HGST    ").CopyTo(inqResp, 8);
        Encoding.ASCII.GetBytes("HSH721414AL4200 ").CopyTo(inqResp, 16);
        Encoding.ASCII.GetBytes("A220").CopyTo(inqResp, 32);
        var inq = ScsiZbcCodec.ParseInquiry(inqResp);
        Assert.Equal(ScsiZbcCodec.PdtHostManaged, inq.PeripheralDeviceType);
        Assert.Equal("HGST", inq.Vendor);

        byte[] b1 = new byte[64];
        b1[1] = 0xB1;
        b1[8] = 0x10;
        Assert.Equal((byte)1, ScsiZbcCodec.ParseVpdB1(b1).ZonedField);

        byte[] b6 = new byte[64];
        b6[1] = 0xB6;
        b6[4] = 0x01;
        BinaryPrimitives.WriteUInt32BigEndian(b6.AsSpan(16, 4), 128);
        var parsedB6 = ScsiZbcCodec.ParseVpdB6(b6);
        Assert.True(parsedB6.Urswrz);
        Assert.Equal(128u, parsedB6.MaxOpenSwr);

        byte[] rz = new byte[ScsiZbcCodec.ReportZonesHeaderSize + 2 * ScsiZbcCodec.ReportZonesDescSize];
        BinaryPrimitives.WriteUInt32BigEndian(rz.AsSpan(0, 4), 128);
        rz[64] = 0x01;
        BinaryPrimitives.WriteUInt64BigEndian(rz.AsSpan(64 + 8, 8), 4096);
        rz[128] = 0x02;
        rz[129] = 0x20;
        BinaryPrimitives.WriteUInt64BigEndian(rz.AsSpan(128 + 8, 8), 4096);
        BinaryPrimitives.WriteUInt64BigEndian(rz.AsSpan(128 + 16, 8), 4096);
        BinaryPrimitives.WriteUInt64BigEndian(rz.AsSpan(128 + 24, 8), 4100);
        var parsedRz = ScsiZbcCodec.ParseReportZones(rz, 4096);
        Assert.Equal(2, parsedRz.Zones.Length);
        Assert.Equal(ZoneType.Conventional, parsedRz.Zones[0].Type);
        Assert.Equal(ZoneCondition.ImplicitOpen, parsedRz.Zones[1].Condition);
        Assert.Equal(16UL * 1024 * 1024 + 16 * 1024, parsedRz.Zones[1].WritePointer);

        // Sense error mapping
        byte[] fixedUnaligned = new byte[18];
        fixedUnaligned[0] = 0x70;
        fixedUnaligned[2] = 0x05;
        fixedUnaligned[12] = 0x21;
        fixedUnaligned[13] = 0x04;
        Assert.Equal(ZonedErrorKind.UnalignedWrite, ScsiZbcCodec.MapSenseError("WRITE(16)", ScsiZbcCodec.StatusCheckCondition, fixedUnaligned)!.Kind);
        Assert.Equal(ZonedErrorKind.ResourceLimit, ScsiZbcCodec.MapSenseError("OPEN ZONE", ScsiZbcCodec.StatusCheckCondition, [0x72, 0x05, 0x55, 0x0E])!.Kind);
        Assert.Equal(ZonedErrorKind.BoundaryViolation, ScsiZbcCodec.MapSenseError("WRITE(16)", ScsiZbcCodec.StatusCheckCondition, [0x72, 0x05, 0x21, 0x05])!.Kind);
        Assert.Equal(ZonedErrorKind.ReadOnlyOrOffline, ScsiZbcCodec.MapSenseError("WRITE(16)", ScsiZbcCodec.StatusCheckCondition, [0x72, 0x07, 0x27, 0x00])!.Kind);

        if (OperatingSystem.IsWindows() && IntPtr.Size == 8)
        {
            Assert.Equal(56, sizeof(WindowsZbcBlockDevice.ScsiPassThroughDirect));
            Assert.Equal(24, (int)Marshal.OffsetOf<WindowsZbcBlockDevice.ScsiPassThroughDirect>(nameof(WindowsZbcBlockDevice.ScsiPassThroughDirect.DataBuffer)));
            Assert.Equal(32, (int)Marshal.OffsetOf<WindowsZbcBlockDevice.ScsiPassThroughDirect>(nameof(WindowsZbcBlockDevice.ScsiPassThroughDirect.SenseInfoOffset)));
            Assert.Equal(56, (int)Marshal.OffsetOf<WindowsZbcBlockDevice.ScsiPassThroughDirectWithBuf>(nameof(WindowsZbcBlockDevice.ScsiPassThroughDirectWithBuf.Sense)));
        }
    }

    [Theory]
    [InlineData(0u)]
    [InlineData(2u)]
    public void ZonedBtrfsFullSWRAndMixedConvLifecycle(uint convZones)
    {
        string dir = CreateTempDir();
        try
        {
            string img = Path.Combine(dir, "zoned.img");
            string evPath = Path.Combine(dir, "events.jsonl");

            var mkOpts = MkfsOptions.Default();
            mkOpts.Label = $"cs-zoned-{convZones}";
            mkOpts.SimpleQuota = true;
            var rep = BtrfsMkfs.PrepareAndFormatZonedEmuPaths([img], 128UL * 1024 * 1024, new EmulatedZonedOptions
            {
                Model = ZonedModel.HostManaged,
                ZoneSize = 8UL * 1024 * 1024,
                SectorSize = 4096,
                ConvZones = convZones,
                MaxOpenZones = 4,
            }, force: true, mkOpts);
            Assert.NotEqual(0UL, rep.IncompatFlags & BtrfsConstants.IncompatZoned);

            // Opening raw file without ZonedDevice must fail clearly
            using (var plain = FileBlockDevice.Open(img, readOnly: true))
            {
                Assert.ThrowsAny<Exception>(() => BtrfsFileSystem.Open(plain));
            }

            byte[] compData = Encoding.ASCII.GetBytes(string.Concat(Enumerable.Repeat("CSHARP-ZONED-HMSMR-ZSTD-0123456789\n", 2048)));
            using (var ds = DeviceSet.Open(img, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions
            {
                Compression = BtrfsConstants.CompressZstd,
                EventLog = new BtrfsEventLog(evPath),
            }))
            {
                Assert.True(fs.IsZoned);
                Assert.Equal(8UL * 1024 * 1024, fs.ZoneSize);

                fs.WriteFile("/test.txt", "hello zoned"u8);
                Assert.Throws<BtrfsException>(() => fs.Chattr("/test.txt", BtrfsConstants.InodeNoDataCow, 0));
                Assert.Throws<BtrfsException>(() => fs.WriteFile("/nocow.bin", new byte[8192], noCow: true));

                fs.WriteFile("/comp.bin", compData);
                fs.CloneFile("/comp.bin", "/comp_ref.bin");
                fs.CreateSubvolume("/sv1");
                fs.WriteFile("/sv1/inside.bin", compData.AsSpan(0, 16384));
                fs.CreateSnapshot("/sv1", "/sv1_ro", readOnly: true);

                using var sendMs = new MemoryStream();
                fs.Send("/sv1_ro", sendMs);
                sendMs.Position = 0;
                fs.Mkdir("/recv");
                fs.Receive("/recv", sendMs);

                _ = fs.EnableVerity("/comp.bin");
                fs.Flush();

                foreach (var c in fs.Chunks)
                {
                    if ((c.Type & BtrfsConstants.BlockGroupDup) != 0)
                    {
                        Assert.Equal(2, c.Stripes.Length);
                        Assert.NotEqual(c.Stripes[0].Offset, c.Stripes[1].Offset);
                    }
                }

                byte[] metricsJson = BtrfsMetrics.SerializeSnapshotJson(fs, ds);
                using var doc = JsonDocument.Parse(metricsJson);
                var zObj = doc.RootElement.GetProperty("zoned");
                Assert.True(zObj.GetProperty("enabled").GetBoolean());
                Assert.True(zObj.GetProperty("zoned_sb_log_writes").GetInt64() >= 1);
                Assert.Equal(0, zObj.GetProperty("zoned_wp_errors").GetInt64());
            }

            using (var ds2 = DeviceSet.Open(img, readOnly: false))
            using (var fs2 = BtrfsFileSystem.Open(ds2))
            {
                Assert.Equal(compData, fs2.ReadFile("/comp.bin"));
                Assert.Equal(compData, fs2.ReadFile("/comp_ref.bin"));
                Assert.Equal(compData[..16384], fs2.ReadFile("/recv/sv1_ro/inside.bin"));
                var chk = fs2.Check(repair: false, checkData: true);
                Assert.Equal(0, chk.Errors);
                _ = fs2.Verify();
            }
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void ZonedBtrfsZoneResetReclaimOver2xCapacity()
    {
        const ulong zoneSize = 4UL * 1024 * 1024;
        const ulong totalBytes = 16UL * zoneSize; // 64 MiB
        string dir = CreateTempDir();
        try
        {
            string img = Path.Combine(dir, "reclaim.img");
            string evPath = Path.Combine(dir, "events.jsonl");

            BtrfsMkfs.PrepareAndFormatZonedEmuPaths([img], totalBytes, new EmulatedZonedOptions
            {
                Model = ZonedModel.HostManaged,
                ZoneSize = zoneSize,
                SectorSize = 4096,
                ConvZones = 0,
                MaxOpenZones = 8,
            }, force: true, MkfsOptions.Default());

            using var ds = DeviceSet.Open(img, readOnly: false);
            using var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { EventLog = new BtrfsEventLog(evPath) });

            byte[] payload = new byte[2 * 1024 * 1024];
            ulong totalWritten = 0;
            for (int round = 0; round < 9; round++)
            {
                for (int i = 0; i < payload.Length; i++)
                    payload[i] = (byte)((i * 31 + round * 17 + (i >> 8)) & 0xFF);
                for (int f = 0; f < 8; f++)
                {
                    fs.WriteFile($"/r{round}_f{f}.bin", payload);
                    totalWritten += (ulong)payload.Length;
                }
                fs.Flush();

                for (int f = 0; f < 4; f++)
                    fs.Remove($"/r{round}_f{f}.bin");
                fs.Flush();

                fs.Balance(new BalanceOptions { DataUsageMaxPct = 100 });

                for (int f = 4; f < 8; f++)
                {
                    string name = $"/r{round}_f{f}.bin";
                    Assert.Equal(payload, fs.ReadFile(name));
                    fs.Remove(name);
                }
                fs.Flush();
            }

            Assert.True(totalWritten > 2 * totalBytes);
            Assert.True(Volatile.Read(ref fs.Metrics.ZonedResets) >= 10);
            Assert.Equal(0, Volatile.Read(ref fs.Metrics.ZonedWpErrors));
            var chk = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Errors);
            Assert.Contains("\"event\":\"zoned_zone_reset\"", File.ReadAllText(evPath));
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void ZonedBtrfsDualZoneSuperblockLogWrapAndReset()
    {
        const ulong zoneSize = 4UL * 1024 * 1024;
        const ulong totalBytes = 12UL * zoneSize;
        const ulong slotsPerZone = zoneSize / BtrfsConstants.SuperblockSize;

        using var dev = EmulatedZonedBlockDevice.CreateInMemory(totalBytes, new EmulatedZonedOptions
        {
            Model = ZonedModel.HostManaged,
            ZoneSize = zoneSize,
            SectorSize = 4096,
            ConvZones = 0,
            MaxOpenZones = 8,
        });
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        byte[] anchor = "dual-zone-sb-wrap-csharp"u8.ToArray();
        ulong wantGen;
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            fs.WriteFile("/anchor.txt", anchor);
            fs.Flush();

            var sb = fs.Superblock;
            var z01 = dev.ReportZones(0, 2);
            ulong z0Used = (z01[0].WritePointer - z01[0].Start) / BtrfsConstants.SuperblockSize;
            for (ulong s = z0Used; s < slotsPerZone - 2; s++)
                BtrfsZoned.WriteSuperblock(dev, dev, sb, fs.Metrics, null);

            for (int k = 0; k < 3; k++)
            {
                fs.WriteFile($"/switch_{k}.txt", Encoding.ASCII.GetBytes($"switch-{k}"));
                fs.Flush();
            }
            z01 = dev.ReportZones(0, 2);
            Assert.Equal(ZoneCondition.Full, z01[0].Condition);
            Assert.Equal(ZoneCondition.ImplicitOpen, z01[1].Condition);

            sb = fs.Superblock;
            ulong z1Used = (z01[1].WritePointer - z01[1].Start) / BtrfsConstants.SuperblockSize;
            for (ulong s = z1Used; s < slotsPerZone - 2; s++)
                BtrfsZoned.WriteSuperblock(dev, dev, sb, fs.Metrics, null);

            long resetsBefore = Volatile.Read(ref fs.Metrics.ZonedResets);
            for (int k = 0; k < 4; k++)
            {
                fs.WriteFile($"/wrap_{k}.txt", Encoding.ASCII.GetBytes($"wrap-{k}"));
                fs.Flush();
            }
            wantGen = fs.Superblock.Generation;
            Assert.True(Volatile.Read(ref fs.Metrics.ZonedResets) > resetsBefore);
        }

        var zAfter = dev.ReportZones(0, 2);
        Assert.Equal(ZoneCondition.ImplicitOpen, zAfter[0].Condition);
        Assert.Equal(ZoneCondition.Full, zAfter[1].Condition);

        using var fs2 = BtrfsFileSystem.Open(dev);
        Assert.Equal(wantGen, fs2.Superblock.Generation);
        Assert.Equal(anchor, fs2.ReadFile("/anchor.txt"));
        Assert.Equal("wrap-3"u8.ToArray(), fs2.ReadFile("/wrap_3.txt"));
        Assert.Equal(0, fs2.Check(repair: false, checkData: true).Errors);
    }

    [Fact]
    public void ZonedBtrfsScrubRepairViaCowRelocation()
    {
        const ulong zoneSize = 4UL * 1024 * 1024;
        const ulong totalBytes = 16UL * zoneSize;
        string dir = CreateTempDir();
        try
        {
            string img = Path.Combine(dir, "scrub_zoned.img");
            BtrfsMkfs.PrepareAndFormatZonedEmuPaths([img], totalBytes, new EmulatedZonedOptions
            {
                Model = ZonedModel.HostManaged,
                ZoneSize = zoneSize,
                SectorSize = 4096,
                ConvZones = 0,
                MaxOpenZones = 8,
            }, force: true, MkfsOptions.Default());

            long corruptPhysOff;
            using (var ds = DeviceSet.Open(img, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(ds))
            {
                fs.WriteFile("/important.txt", "csharp-scrub-hmsmr"u8);
                fs.Flush();
                ulong rootBytenr = fs.Superblock.Root;
                var chunk = fs.Chunks.Single(c => rootBytenr >= c.Logical && rootBytenr < c.Logical + c.Length);
                Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
                int cnt = ChunkMap.MapStripeSegment(chunk, rootBytenr, fs.Superblock.NodeSize, reps, out _);
                Assert.Equal(2, cnt);
                corruptPhysOff = reps[1].PhysOffset;
            }

            // Flip 1 byte in raw file on replica 1
            using (var raw = new FileStream(img, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                raw.Position = corruptPhysOff + 128;
                int b = raw.ReadByte();
                raw.Position = corruptPhysOff + 128;
                raw.WriteByte((byte)(b ^ 0xFF));
            }

            using (var ds2 = DeviceSet.Open(img, readOnly: false))
            using (var fs2 = BtrfsFileSystem.Open(ds2))
            {
                var rep = fs2.Scrub(repair: true);
                Assert.True(rep.MetadataErrors >= 1);
                Assert.Equal(rep.MetadataErrors, rep.RepairedCount);
                Assert.Equal(0, rep.UnrepairableCount);
                Assert.Equal(0, Volatile.Read(ref fs2.Metrics.ZonedWpErrors));

                var rep2 = fs2.Scrub(repair: false);
                Assert.Equal(0, rep2.MetadataErrors);
                Assert.Equal(0, rep2.DataErrors);
                Assert.Equal(0, fs2.Check(repair: false, checkData: true).Errors);
                Assert.Equal("csharp-scrub-hmsmr"u8.ToArray(), fs2.ReadFile("/important.txt"));
            }
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void ZonedBtrfsProfileAndFeatureRejections()
    {
        const ulong zoneSize = 4UL * 1024 * 1024;
        using var dev = EmulatedZonedBlockDevice.CreateInMemory(12 * zoneSize, new EmulatedZonedOptions
        {
            Model = ZonedModel.HostManaged,
            ZoneSize = zoneSize,
        });

        var mixedOpts = MkfsOptions.Default();
        mixedOpts.MixedBg = true;
        Assert.Throws<BtrfsException>(() => BtrfsMkfs.Format([dev], mixedOpts));

        var dupNoRst = MkfsOptions.Default();
        dupNoRst.DataProfile = BtrfsConstants.BlockGroupDup;
        dupNoRst.HasDataProfile = true;
        Assert.Throws<BtrfsException>(() => BtrfsMkfs.Format([dev], dupNoRst));

        dupNoRst.RaidStripeTree = true;
        BtrfsMkfs.Format([dev], dupNoRst);
        using var fs = BtrfsFileSystem.Open(dev);
        fs.WriteFile("/rst_zoned.bin", Enumerable.Repeat((byte)0x5A, 32768).ToArray());
        fs.Flush();
        Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
    }
}
