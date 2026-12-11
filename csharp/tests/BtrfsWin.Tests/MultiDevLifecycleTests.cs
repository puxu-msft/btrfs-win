using System.Security.Cryptography;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class MultiDevLifecycleTests
{
    private static MemoryBlockDevice[] MakeVolume(int count, int sizeMiB, ulong dataProf, ulong metaProf)
    {
        var devs = new MemoryBlockDevice[count];
        for (int i = 0; i < count; i++)
            devs[i] = new MemoryBlockDevice(new byte[sizeMiB * 1024 * 1024], 4096, readOnly: false);

        BtrfsMkfs.Format(devs, new MkfsOptions
        {
            DataProfile = dataProf,
            HasDataProfile = true,
            MetadataProfile = metaProf,
            HasMetadataProfile = true,
        });
        return devs;
    }

    [Fact]
    public void VhdxResize_GrowShrinkLogAndBatRelocation()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"btrfs-cs-vhdx-resize-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        try
        {
            string path = Path.Combine(dir, "dyn.vhdx");
            VhdxNative.Create(path, 64UL * 1024 * 1024, fixedSize: false, overwrite: true);

            byte[] lowData = Enumerable.Repeat((byte)0xA5, 4096).ToArray();
            byte[] highData = Enumerable.Repeat((byte)0x5A, 4096).ToArray();
            using (var dev = VhdxBlockDevice.Open(path, readOnly: false))
            {
                dev.WriteAt(lowData, 4L * 1024 * 1024);
                dev.WriteAt(highData, 40L * 1024 * 1024);
                dev.Sync();
            }

            // 1. Grow 64 MiB -> 160 MiB with write-log enabled.
            var growRep = VhdxBlockDevice.Resize(path, 160UL * 1024 * 1024, enableWriteLog: true);
            Assert.Equal(64L * 1024 * 1024, growRep.OldVirtualSize);
            Assert.Equal(160L * 1024 * 1024, growRep.NewVirtualSize);
            Assert.False(growRep.BatRelocated);

            byte[] tailData = Enumerable.Repeat((byte)0xCC, 4096).ToArray();
            using (var dev = VhdxBlockDevice.Open(path, readOnly: false))
            {
                Assert.Equal(160L * 1024 * 1024, dev.Size);
                byte[] buf = new byte[4096];
                dev.ReadAt(buf, 4L * 1024 * 1024);
                Assert.Equal(lowData, buf);
                dev.ReadAt(buf, 40L * 1024 * 1024);
                Assert.Equal(highData, buf);
                dev.WriteAt(tailData, 128L * 1024 * 1024);
                dev.Sync();
            }

            // 2. Shrink past allocated 128 MiB block -> fail closed!
            Assert.Throws<InvalidOperationException>(() =>
                VhdxBlockDevice.Resize(path, 96UL * 1024 * 1024, enableWriteLog: false));

            // 3. Safe shrink to 144 MiB -> succeeds!
            var shrinkRep = VhdxBlockDevice.Resize(path, 144UL * 1024 * 1024, enableWriteLog: true);
            Assert.Equal(144L * 1024 * 1024, shrinkRep.NewVirtualSize);

            // 4. Grow to 300 GiB -> crosses 1 MiB BAT capacity (256 GiB @ 2 MiB blocks) -> BAT relocation!
            const ulong target300G = 300UL * 1024 * 1024 * 1024;
            var relocRep = VhdxBlockDevice.Resize(path, target300G, enableWriteLog: true);
            Assert.True(relocRep.BatRelocated);

            using (var dev = VhdxBlockDevice.Open(path, readOnly: false))
            {
                Assert.Equal((long)target300G, dev.Size);
                byte[] farMarker = Enumerable.Repeat((byte)0x7E, 4096).ToArray();
                long farOff = 280L * 1024 * 1024 * 1024;
                dev.WriteAt(farMarker, farOff);
                dev.Sync();
                byte[] got = new byte[4096];
                dev.ReadAt(got, farOff);
                Assert.Equal(farMarker, got);
            }
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void DegradedToleranceMatrix_AndEventLog()
    {
        // 1. RAID0 tolerates 0 missing devices.
        var r0 = MakeVolume(2, 64, BtrfsConstants.BlockGroupRaid0, BtrfsConstants.BlockGroupRaid1);
        Assert.Throws<BtrfsException>(() =>
        {
            using var ds = DeviceSet.FromDevices([r0[0]], allowDegraded: true);
            using var _ = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true });
        });

        // 2. RAID1 tolerates 1 missing: default RO + degraded_mount event; explicit degraded-rw allows writes.
        var r1 = MakeVolume(2, 64, BtrfsConstants.BlockGroupRaid1, BtrfsConstants.BlockGroupRaid1);
        byte[] payload = RandomNumberGenerator.GetBytes(64 * 1024);
        using (var ds = DeviceSet.FromDevices(r1))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/hello.bin", payload, 0x1A4);
        }

        // Non-degraded open fails closed.
        Assert.Throws<BtrfsException>(() => DeviceSet.FromDevices([r1[0]], allowDegraded: false));

        string evFile = Path.Combine(Path.GetTempPath(), $"btrfs-cs-deg-ev-{Guid.NewGuid():N}.jsonl");
        try
        {
            using (var ds = DeviceSet.FromDevices([r1[0]], allowDegraded: true))
            using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true, EventLog = new BtrfsEventLog(evFile) }))
            {
                Assert.True(fs.IsReadOnly);
                Assert.True(fs.Degraded);
                Assert.False(fs.DegradedRW);
                Assert.Equal(payload, fs.ReadFile("/hello.bin"));
                Assert.Throws<BtrfsException>(() => fs.WriteFile("/blocked.txt", "no"u8, 0x1A4));
                var chk = fs.Check(repair: false, checkData: true);
                Assert.Equal(0, chk.Remaining);
            }

            string logText = File.ReadAllText(evFile);
            Assert.Contains("\"event\":\"degraded_mount\"", logText);
            Assert.Contains("\"read_only\":true", logText);
            Assert.Contains("\"degraded_rw\":false", logText);
        }
        finally
        {
            try { File.Delete(evFile); } catch { }
        }

        // Degraded-RW writes to remaining healthy replica.
        byte[] rescued = "CSHARP_DEGRADED_RW_OK"u8.ToArray();
        using (var ds = DeviceSet.FromDevices([r1[0]], allowDegraded: true))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true, Degraded = true, DegradedRW = true }))
        {
            Assert.False(fs.IsReadOnly);
            Assert.True(fs.DegradedRW);
            fs.WriteFile("/rescued.txt", rescued, 0x1A4);
        }
        using (var ds = DeviceSet.FromDevices([r1[0]], allowDegraded: true))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true }))
        {
            Assert.Equal(rescued, fs.ReadFile("/rescued.txt"));
        }

        // 3. RAID1C3 tolerates 2 missing; RAID1C4 tolerates 3 missing; RAID10 tolerates 1 per group.
        var r1c3 = MakeVolume(3, 64, BtrfsConstants.BlockGroupRaid1C3, BtrfsConstants.BlockGroupRaid1C3);
        using (var ds = DeviceSet.FromDevices([r1c3[0]], allowDegraded: true))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true }))
            Assert.True(fs.Degraded);

        var r1c4 = MakeVolume(4, 64, BtrfsConstants.BlockGroupRaid1C4, BtrfsConstants.BlockGroupRaid1C4);
        using (var ds = DeviceSet.FromDevices([r1c4[0]], allowDegraded: true))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true }))
            Assert.True(fs.Degraded);

        var r10 = MakeVolume(4, 64, BtrfsConstants.BlockGroupRaid10, BtrfsConstants.BlockGroupRaid1);
        using (var ds = DeviceSet.FromDevices([r10[0], r10[1], r10[2]], allowDegraded: true))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true }))
            Assert.True(fs.Degraded);

        Assert.Throws<BtrfsException>(() =>
        {
            using var ds = DeviceSet.FromDevices([r10[0]], allowDegraded: true);
            using var _ = BtrfsFileSystem.Open(ds, new BtrfsOptions { Degraded = true });
        });
    }

    [Fact]
    public void OfflineResize_GrowAndShrinkAcross64MiBThreshold()
    {
        string dir = Path.Combine(Path.GetTempPath(), $"btrfs-cs-resize-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        try
        {
            string vp = Path.Combine(dir, "vol.vhdx");
            VhdxNative.Create(vp, 48UL * 1024 * 1024, fixedSize: false, overwrite: true);
            using (var vdev = VhdxBlockDevice.Open(vp, readOnly: false))
            {
                BtrfsMkfs.Format([vdev], new MkfsOptions
                {
                    DataProfile = 0,
                    HasDataProfile = true,
                    MetadataProfile = BtrfsConstants.BlockGroupDup,
                    HasMetadataProfile = true,
                });
            }

            // Grow VHDX 48M -> 128M -> resize max -> crosses 64 MiB backup SB!
            VhdxBlockDevice.Resize(vp, 128UL * 1024 * 1024, enableWriteLog: true);
            using var ds = DeviceSet.Open(vp, readOnly: false);
            using var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true });

            var grow = fs.ResizeDevice(0, "max");
            Assert.Equal(48UL * 1024 * 1024, grow.OldBytes);
            Assert.Equal(128UL * 1024 * 1024, grow.NewBytes);
            Assert.Equal(128UL * 1024 * 1024, grow.TotalBytes);

            byte[] sbBuf = new byte[BtrfsConstants.SuperblockSize];
            ds.Members[0].Device.ReadAt(sbBuf, BtrfsConstants.SuperblockOffset1);
            var backupSb = Superblock.Parse(sbBuf, (ulong)BtrfsConstants.SuperblockOffset1);
            Assert.Equal(128UL * 1024 * 1024, backupSb.TotalBytes);

            byte[] keep = RandomNumberGenerator.GetBytes(3 * 1024 * 1024);
            byte[] temp = RandomNumberGenerator.GetBytes(8 * 1024 * 1024);
            fs.WriteFile("/keep.bin", keep, 0x1A4);
            fs.WriteFile("/temp.bin", temp, 0x1A4);
            fs.Remove("/temp.bin");

            // Shrink back to 56 MiB (below 64 MiB -> evacuates high chunks & wipes 64 MiB backup SB!).
            var shrink = fs.ResizeDevice(0, "56M");
            Assert.Equal(56UL * 1024 * 1024, shrink.NewBytes);
            Assert.Equal(56UL * 1024 * 1024, shrink.TotalBytes);

            ds.Members[0].Device.ReadAt(sbBuf, BtrfsConstants.SuperblockOffset1);
            Assert.Throws<BtrfsException>(() => Superblock.Parse(sbBuf, (ulong)BtrfsConstants.SuperblockOffset1));

            var chk = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Remaining);
            Assert.Equal(keep, fs.ReadFile("/keep.bin"));
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void OfflineDeviceAddRemove_And3DiskRaid1MissingRescue()
    {
        // Part A: 2-disk RAID1 -> add 3rd disk -> remove devid=1 -> verify superblock wipe & healthy reopen.
        var devs = MakeVolume(2, 64, BtrfsConstants.BlockGroupRaid1, BtrfsConstants.BlockGroupRaid1);
        byte[] data = RandomNumberGenerator.GetBytes(256 * 1024);
        var dev3 = new MemoryBlockDevice(new byte[64 * 1024 * 1024], 4096, readOnly: false);
        byte[] ntfsBoot = new byte[512];
        "NTFS    "u8.CopyTo(ntfsBoot.AsSpan(3));
        dev3.WriteAt(ntfsBoot, 0);

        using (var ds = DeviceSet.FromDevices(devs))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/data.bin", data, 0x1A4);

            // Unconditionally reject re-adding an existing live member even with -force!
            Assert.Throws<BtrfsException>(() => fs.AddDevice(devs[0], "d1.img", force: true));
            byte[] d1Magic = new byte[8];
            devs[0].ReadAt(d1Magic, BtrfsConstants.SuperblockOffset0 + 0x40);
            Assert.True(d1Magic.AsSpan().SequenceEqual(BtrfsConstants.SuperblockMagic));

            // Reject existing signature without -force.
            Assert.Throws<BtrfsException>(() => fs.AddDevice(dev3, "d3.img", force: false));

            // Add with force=true.
            var addRep = fs.AddDevice(dev3, "d3.img", force: true);
            Assert.Equal(3UL, addRep.DevId);
            Assert.Equal(3UL, addRep.NumDevices);

            // Remove devid=1 (relocates SYSTEM + METADATA + DATA & wipes superblock magic).
            var rmRep = fs.RemoveDevice(1);
            Assert.Equal(2UL, rmRep.NumDevices);
            Assert.True(rmRep.SuperblocksWiped);
            Assert.True(rmRep.ChunksRelocated > 0);

            byte[] magic = new byte[8];
            devs[0].ReadAt(magic, BtrfsConstants.SuperblockOffset0 + 0x40);
            Assert.False(magic.AsSpan().SequenceEqual(BtrfsConstants.SuperblockMagic));

            // Cannot remove down to 1 device while RAID1 chunks exist.
            Assert.Throws<BtrfsException>(() => fs.RemoveDevice(2));
        }

        using (var ds2 = DeviceSet.FromDevices([devs[1], dev3]))
        using (var fs2 = BtrfsFileSystem.Open(ds2))
        {
            var chk = fs2.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Remaining);
            Assert.Equal(data, fs2.ReadFile("/data.bin"));
        }

        // Part B: 3-disk RAID1 -> lose disk 3 -> device remove missing -> healthy 2-disk RAID1!
        var d3 = MakeVolume(3, 64, BtrfsConstants.BlockGroupRaid1, BtrfsConstants.BlockGroupRaid1);
        byte[] critical = RandomNumberGenerator.GetBytes(512 * 1024);
        using (var ds = DeviceSet.FromDevices(d3))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/critical.bin", critical, 0x1A4);
        }

        using (var ds = DeviceSet.FromDevices([d3[0], d3[1]], allowDegraded: true))
        using (var fs = BtrfsFileSystem.Open(ds, new BtrfsOptions { SyncMode = true, Degraded = true, DegradedRW = true }))
        {
            var (targetId, isMissing) = fs.ResolveDeviceTarget("missing");
            Assert.Equal(3UL, targetId);
            Assert.True(isMissing);

            var rm = fs.RemoveDevice(targetId, isMissing);
            Assert.Equal(2UL, rm.NumDevices);
            Assert.False(rm.SuperblocksWiped);
        }

        using (var dsHealthy = DeviceSet.FromDevices([d3[0], d3[1]], allowDegraded: false))
        using (var fsHealthy = BtrfsFileSystem.Open(dsHealthy))
        {
            Assert.False(fsHealthy.Degraded);
            var chk = fsHealthy.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Remaining);
            Assert.Equal(critical, fsHealthy.ReadFile("/critical.bin"));
        }
    }
}
