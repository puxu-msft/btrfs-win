using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class Raid56Tests
{
    private static byte NaiveGfMul(byte a, byte b)
    {
        byte r = 0;
        for (int i = 0; i < 8; i++)
        {
            if ((b & 1) != 0) r ^= a;
            bool hi = (a & 0x80) != 0;
            a <<= 1;
            if (hi) a ^= 0x1d;
            b >>= 1;
        }
        return r;
    }

    private static byte[] MakePattern(string seed, int len)
    {
        var buf = new byte[len];
        byte[] sb = Encoding.UTF8.GetBytes(seed);
        uint h = 2166136261u;
        foreach (byte c in sb) h = (h ^ c) * 16777619u;
        for (int i = 0; i < len; i++)
        {
            h ^= h << 13;
            h ^= h >> 17;
            h ^= h << 5;
            buf[i] = (byte)(h ^ (uint)i);
        }
        return buf;
    }

    private static (ulong Logical, ulong Length) FindFirstDataExtent(BtrfsFileSystem fs, string path)
    {
        var fi = fs.Stat(path);
        var snap = fs.CurrentSnapshot();
        ulong root = snap.Subvols[fi.SubvolId].Bytenr;
        ulong foundLogical = 0, foundLen = 0;
        fs.ScanRangeSnap(
            snap,
            root,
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

    private static MemoryBlockDevice[] MakeDisks(int count, int sizeMiB)
    {
        var arr = new MemoryBlockDevice[count];
        for (int i = 0; i < count; i++)
            arr[i] = new MemoryBlockDevice(new byte[sizeMiB * 1024 * 1024]);
        return arr;
    }

    [Fact]
    public void Gf256_TablesAndInverse_MatchNaive()
    {
        for (int a = 0; a < 256; a++)
        {
            for (int b = 0; b < 256; b++)
                Assert.Equal(NaiveGfMul((byte)a, (byte)b), Raid56.GfMul((byte)a, (byte)b));
        }
        Assert.Equal(0, Raid56.GfInv(0));
        for (int a = 1; a < 256; a++)
            Assert.Equal(1, Raid56.GfMul((byte)a, Raid56.GfInv((byte)a)));
        for (int p = 0; p < 255; p++)
            Assert.Equal(1, Raid56.GfMul(Raid56.GfExp(p), Raid56.GfExp(-p)));
    }

    [Fact]
    public void Raid56_FullErasureMatrix_2To6Disks()
    {
        var rng = new Random(42);
        int[] sizes = [1, 7, 15, 64, 4096, 4099, 65536];

        // RAID5 (2..6 disks)
        for (int total = 2; total <= 6; total++)
        {
            int nrData = total - 1;
            foreach (int sz in sizes)
            {
                var data = new byte[nrData][];
                for (int j = 0; j < nrData; j++)
                {
                    data[j] = new byte[sz];
                    rng.NextBytes(data[j]);
                }
                var p = new byte[sz];
                Raid56.GenRaid5Parity(data, sz, p);

                for (int fail = 0; fail <= nrData; fail++)
                {
                    var opt = new byte[]?[nrData];
                    for (int j = 0; j < nrData; j++) opt[j] = j == fail ? null : data[j];
                    var got = new byte[sz];
                    Raid56.RecoverRaid5Single(opt, p, sz, fail, got);
                    Assert.Equal(fail < nrData ? data[fail] : p, got);
                }
            }
        }

        // RAID6 (3..6 disks) — check exact Linux 6.18 Q formula + ALL single & dual erasure pairs!
        for (int total = 3; total <= 6; total++)
        {
            int nrData = total - 2;
            int slotP = nrData;
            int slotQ = nrData + 1;
            foreach (int sz in sizes)
            {
                var data = new byte[nrData][];
                for (int j = 0; j < nrData; j++)
                {
                    data[j] = new byte[sz];
                    rng.NextBytes(data[j]);
                }
                var p = new byte[sz];
                var q = new byte[sz];
                Raid56.GenRaid6Parity(data, sz, p, q);

                if (sz <= 4099)
                {
                    for (int i = 0; i < sz; i++)
                    {
                        byte wp = 0, wq = 0;
                        for (int j = 0; j < nrData; j++)
                        {
                            wp ^= data[j][i];
                            wq ^= NaiveGfMul(data[j][i], Raid56.GfExp(j));
                        }
                        Assert.Equal(wp, p[i]);
                        Assert.Equal(wq, q[i]);
                    }
                }

                for (int a = 0; a <= slotQ; a++)
                {
                    for (int b = 0; b <= slotQ; b++)
                    {
                        if (a == b) continue;
                        var opt = new byte[]?[nrData];
                        for (int j = 0; j < nrData; j++) opt[j] = (j == a || j == b) ? null : data[j];
                        byte[] wantA = a == slotP ? p : a == slotQ ? q : data[a];
                        byte[] wantB = b == slotP ? p : b == slotQ ? q : data[b];
                        var gotA = new byte[sz];
                        var gotB = new byte[sz];
                        Raid56.RecoverRaid6Dual(
                            opt,
                            (a == slotP || b == slotP) ? ReadOnlySpan<byte>.Empty : p,
                            (a == slotQ || b == slotQ) ? ReadOnlySpan<byte>.Empty : q,
                            sz, a, b, gotA, gotB);
                        Assert.Equal(wantA, gotA);
                        Assert.Equal(wantB, gotB);
                    }
                }
            }
        }
    }

    [Fact]
    public void Raid56_MultiRotationGeometry_And_FailClosedConstraints()
    {
        var ch = new ChunkItem
        {
            Logical = 0x1000000,
            Length = 20UL * 3UL * 65536UL,
            StripeLen = 65536,
            Type = BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupRaid6,
            NumStripes = 5,
            SubStripes = 1,
            Stripes =
            [
                new Stripe { DevId = 1, Offset = 0x100000 },
                new Stripe { DevId = 2, Offset = 0x200000 },
                new Stripe { DevId = 3, Offset = 0x300000 },
                new Stripe { DevId = 4, Offset = 0x400000 },
                new Stripe { DevId = 5, Offset = 0x500000 },
            ],
        };

        for (ulong sn = 0; sn < 15; sn++)
        {
            var rfs = Raid56.MapFullStripe(ch, sn);
            int rot = (int)(sn % 5);
            for (int j = 0; j < 3; j++)
            {
                int wantIdx = (rot + j) % 5;
                Assert.Equal(wantIdx, rfs.Data[j].StripeIdx);
                Assert.Equal((long)(ch.Stripes[wantIdx].Offset + sn * 65536UL), rfs.Data[j].PhysOff);
            }
            Assert.Equal((rot + 3) % 5, rfs.P.StripeIdx);
            Assert.Equal((rot + 4) % 5, rfs.Q.StripeIdx);
        }

        // Fail-closed: RAID5 + RST must be rejected by mkfs.
        var disks = MakeDisks(3, 64);
        var opts = new MkfsOptions
        {
            HasDataProfile = true,
            DataProfile = BtrfsConstants.BlockGroupRaid5,
            HasMetadataProfile = true,
            MetadataProfile = BtrfsConstants.BlockGroupRaid5,
            RaidStripeTree = true,
        };
        Assert.Throws<ArgumentException>(() => BtrfsMkfs.Format(disks, opts));

        // Min device checks.
        Assert.Throws<ArgumentException>(() => BtrfsMkfs.Format(MakeDisks(1, 64), new MkfsOptions { HasDataProfile = true, DataProfile = BtrfsConstants.BlockGroupRaid5 }));
        Assert.Throws<ArgumentException>(() => BtrfsMkfs.Format(MakeDisks(2, 64), new MkfsOptions { HasDataProfile = true, DataProfile = BtrfsConstants.BlockGroupRaid6 }));
    }

    [Fact]
    public void Raid5_3Disk_ReadWrite_Degraded_ScrubAndParityRepair()
    {
        var disks = MakeDisks(3, 96);
        var rep = BtrfsMkfs.Format(disks, new MkfsOptions
        {
            Label = "cs-r5",
            HasDataProfile = true,
            DataProfile = BtrfsConstants.BlockGroupRaid5,
            HasMetadataProfile = true,
            MetadataProfile = BtrfsConstants.BlockGroupRaid5,
        });
        Assert.True((rep.IncompatFlags & BtrfsConstants.IncompatRaid56) != 0);

        byte[] bigData = MakePattern("cs-r5-big", 768 * 1024);
        byte[] smallData = MakePattern("cs-r5-small", 12 * 1024);

        Raid56Slice firstDataSlice;
        Raid56FullStripe dataFs0;
        Raid56Slice rootSlice;

        using (var ds = DeviceSet.FromDevices(disks))
        using (var fs = BtrfsFileSystem.Open(ds))
        {
            fs.WriteFile("/big.bin", bigData);
            fs.WriteFile("/small.bin", smallData);
            fs.Flush();

            Assert.True(Volatile.Read(ref fs.Metrics.Raid56FullStripeWrites) > 0);
            var chk = fs.Check(checkData: true);
            Assert.Equal(0, chk.Errors);
            var sc = fs.Scrub(repair: false);
            Assert.Equal(0, sc.TotalErrors);

            var (extLog, extLen) = FindFirstDataExtent(fs, "/big.bin");
            var dataCh = fs.Chunks.First(c => extLog >= c.Logical && extLog < c.Logical + c.Length);
            var slices = Raid56.SplitSlices(dataCh, extLog, extLen);
            firstDataSlice = slices[0];
            dataFs0 = Raid56.MapFullStripe(dataCh, firstDataSlice.StripeNr);

            ulong rootAddr = fs.Superblock.Root;
            var metaCh = fs.Chunks.First(c => rootAddr >= c.Logical && rootAddr < c.Logical + c.Length);
            rootSlice = Raid56.SplitSlices(metaCh, rootAddr, fs.Superblock.NodeSize)[0];
        }

        // 1. Degraded RO with 1 missing disk (disk 2 missing).
        using (var degDs = DeviceSet.FromDevices([disks[0], disks[2]], allowDegraded: true))
        using (var degFs = BtrfsFileSystem.Open(degDs, new BtrfsOptions { Degraded = true }))
        {
            Assert.True(degFs.ReadOnly);
            Assert.True(degFs.Degraded);
            Assert.Equal(bigData, degFs.ReadFile("/big.bin"));
            Assert.Equal(smallData, degFs.ReadFile("/small.bin"));
            Assert.Equal(0, degFs.Check(checkData: true).Errors);
        }

        // 2. Degraded with 2 missing disks MUST fail closed!
        Assert.Throws<BtrfsException>(() =>
        {
            using var badDs = DeviceSet.FromDevices([disks[0]], allowDegraded: true);
            using var _ = BtrfsFileSystem.Open(badDs, new BtrfsOptions { Degraded = true });
        });

        void Corrupt(ulong devId, long physOff, int len)
        {
            var buf = new byte[len];
            disks[(int)(devId - 1)].ReadAt(buf, physOff);
            for (int i = 0; i < buf.Length; i++) buf[i] ^= 0xA5;
            disks[(int)(devId - 1)].WriteAt(buf, physOff);
        }

        // 3. Corrupt data + metadata and verify RO scrub detects BOTH -> RW scrub -repair fixes BOTH -> 0 errors!
        Corrupt(firstDataSlice.Target.DevId, firstDataSlice.Target.PhysOffset, 4096);
        Corrupt(rootSlice.Target.DevId, rootSlice.Target.PhysOffset + 64, 128);

        var roCopy = disks.Select(d =>
        {
            var buf = new byte[d.Size];
            d.ReadAt(buf, 0);
            return new MemoryBlockDevice(buf, readOnly: true);
        }).ToArray();
        using (var roDs = DeviceSet.FromDevices(roCopy))
        using (var roFs = BtrfsFileSystem.Open(roDs))
        {
            var scBad = roFs.Scrub(repair: false);
            Assert.True(scBad.DataErrors > 0 && scBad.MetadataErrors > 0,
                $"Expected data & meta errors, got data={scBad.DataErrors} meta={scBad.MetadataErrors}");
            // Live RO read still succeeds via RAID5 parity rebuild!
            Assert.Equal(bigData, roFs.ReadFile("/big.bin"));
        }

        using (var ds = DeviceSet.FromDevices(disks))
        using (var fs = BtrfsFileSystem.Open(ds))
        {
            // Re-corrupt rootSlice after Open (Open's read-time self-heal repairs root on writable open)
            // so Scrub(repair: true) exercises explicit metadata+data repair too.
            Corrupt(rootSlice.Target.DevId, rootSlice.Target.PhysOffset + 64, 128);
            var scBad2 = fs.Scrub(repair: false);
            Assert.True(scBad2.DataErrors > 0 && scBad2.MetadataErrors > 0);
            var scRep = fs.Scrub(repair: true);
            Assert.Equal(0, scRep.UnrepairableCount);
            Assert.True(scRep.RepairedCount >= 2);
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);

            // Pure P parity corruption -> detect & repair!
            Corrupt(dataFs0.P.DevId, dataFs0.P.PhysOff + (long)firstDataSlice.InStripeOff, 4096);
            var scP = fs.Scrub(repair: false);
            Assert.True(scP.ParityErrors > 0 && scP.DataErrors == 0);
            var scPRep = fs.Scrub(repair: true);
            Assert.True(scPRep.ParityRepaired > 0 && scPRep.UnrepairableCount == 0);
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);
            Assert.Equal(0, fs.Check(checkData: true).Errors);
        }
    }

    [Fact]
    public void Raid6_4Disk_DualFailure_Balance_Discard_Resize_And_RemoveMissing()
    {
        var disks = MakeDisks(4, 96);
        BtrfsMkfs.Format(disks, new MkfsOptions
        {
            Label = "cs-r6",
            HasDataProfile = true,
            DataProfile = BtrfsConstants.BlockGroupRaid1,
            HasMetadataProfile = true,
            MetadataProfile = BtrfsConstants.BlockGroupRaid1,
        });

        byte[] bigData = MakePattern("cs-r6-big", 1024 * 1024);
        byte[] extraData = MakePattern("cs-r6-extra", 24 * 1024);

        Raid56FullStripe rfs0, rfs1, rfs2, rfs3;
        using (var ds = DeviceSet.FromDevices(disks))
        using (var fs = BtrfsFileSystem.Open(ds))
        {
            fs.WriteFile("/r6.bin", bigData);
            fs.WriteFile("/tmp.bin", extraData);
            fs.Flush();

            // Convert RAID1 -> RAID5 -> RAID6 via Balance!
            fs.Balance(new BalanceOptions { DataConvertProfile = BtrfsConstants.BlockGroupRaid5, MetadataConvertProfile = BtrfsConstants.BlockGroupRaid5 });
            Assert.True((fs.Superblock.IncompatFlags & BtrfsConstants.IncompatRaid56) != 0);
            Assert.Equal(0, fs.Check(checkData: true).Errors);

            fs.Balance(new BalanceOptions { DataConvertProfile = BtrfsConstants.BlockGroupRaid6, MetadataConvertProfile = BtrfsConstants.BlockGroupRaid6 });
            fs.Remove("/tmp.bin");
            fs.Flush();
            fs.DiscardFreeSpace();
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);

            // Resize shrink & grow on RAID6 member!
            fs.ResizeDevice(1, "64M");
            fs.ResizeDevice(1, "max");
            Assert.Equal(0, fs.Check(checkData: true).Errors);

            var (extLog, _) = FindFirstDataExtent(fs, "/r6.bin");
            var dataCh = fs.Chunks.First(c => extLog >= c.Logical && extLog < c.Logical + c.Length);
            ulong fullLen = (ulong)Raid56.DataStripes(dataCh) * dataCh.StripeLen;
            ulong firstCovered = SpaceAllocator.AlignUp(extLog - dataCh.Logical, fullLen) / fullLen;
            rfs0 = Raid56.MapFullStripe(dataCh, firstCovered);
            rfs1 = Raid56.MapFullStripe(dataCh, firstCovered + 1);
            rfs2 = Raid56.MapFullStripe(dataCh, firstCovered + 2);
            rfs3 = Raid56.MapFullStripe(dataCh, firstCovered + 3);
        }

        // 1. Degraded RO with 2 missing disks!
        using (var deg2 = DeviceSet.FromDevices([disks[0], disks[2]], allowDegraded: true))
        using (var dfs = BtrfsFileSystem.Open(deg2, new BtrfsOptions { Degraded = true }))
        {
            Assert.Equal(bigData, dfs.ReadFile("/r6.bin"));
            Assert.Equal(0, dfs.Check(checkData: true).Errors);
        }

        void Corrupt(Raid56StripeLoc loc)
        {
            var b = new byte[4096];
            disks[(int)(loc.DevId - 1)].ReadAt(b, loc.PhysOff);
            for (int i = 0; i < b.Length; i++) b[i] ^= 0x5C;
            disks[(int)(loc.DevId - 1)].WriteAt(b, loc.PhysOff);
        }

        // 2. Inject ALL FOUR dual-fault classes simultaneously (Data+Data, Data+P, Data+Q, P+Q)!
        Corrupt(rfs0.Data[0]); Corrupt(rfs0.Data[1]);
        Corrupt(rfs1.Data[0]); Corrupt(rfs1.P);
        Corrupt(rfs2.Data[1]); Corrupt(rfs2.Q);
        Corrupt(rfs3.P);       Corrupt(rfs3.Q);

        var roDisks = disks.Select(d =>
        {
            var copy = new byte[d.Size];
            d.ReadAt(copy, 0);
            return new MemoryBlockDevice(copy, readOnly: true);
        }).ToArray();
        using (var ds = DeviceSet.FromDevices(roDisks))
        using (var fs = BtrfsFileSystem.Open(ds))
        {
            Assert.Equal(bigData, fs.ReadFile("/r6.bin"));
        }

        using (var ds = DeviceSet.FromDevices(disks))
        using (var fs = BtrfsFileSystem.Open(ds))
        {
            var scBad = fs.Scrub(repair: false);
            Assert.True(scBad.DataErrors >= 4 && scBad.ParityErrors >= 4);
            var scRep = fs.Scrub(repair: true);
            Assert.Equal(0, scRep.UnrepairableCount);
            Assert.Equal(0, fs.Scrub(repair: false).TotalErrors);
        }

        // 3. Degraded-RW with 1 missing disk -> write new file -> device remove missing (4 -> 3 healthy RAID6)!
        using (var degRwDs = DeviceSet.FromDevices([disks[0], disks[1], disks[2]], allowDegraded: true))
        using (var degRwFs = BtrfsFileSystem.Open(degRwDs, new BtrfsOptions { Degraded = true, DegradedRW = true }))
        {
            degRwFs.WriteFile("/rescued.bin", extraData);
            degRwFs.Flush();
            var (targetId, isMissing) = degRwFs.ResolveDeviceTarget("missing");
            Assert.True(isMissing);
            Assert.Equal(4UL, targetId);
            var rmRep = degRwFs.RemoveDevice(targetId, isMissing);
            Assert.Equal(3UL, rmRep.NumDevices);
            Assert.Throws<BtrfsException>(() => degRwFs.RemoveDevice(3, isMissing: false));
        }

        // Re-open 3 surviving disks non-degraded!
        using (var h3Ds = DeviceSet.FromDevices([disks[0], disks[1], disks[2]]))
        using (var h3Fs = BtrfsFileSystem.Open(h3Ds))
        {
            Assert.False(h3Fs.Degraded);
            Assert.Equal(bigData, h3Fs.ReadFile("/r6.bin"));
            Assert.Equal(extraData, h3Fs.ReadFile("/rescued.bin"));
            Assert.Equal(0, h3Fs.Check(checkData: true).Errors);
        }
    }
}
