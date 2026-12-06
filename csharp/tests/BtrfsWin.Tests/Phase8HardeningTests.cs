using System.Buffers.Binary;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class Phase8HardeningTests(ITestOutputHelper output)
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-p8", tag);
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

    private static string RunWslBash(string script, int timeoutMs = 120_000)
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
        proc.StandardInput.Write(script.Replace("\r\n", "\n"));
        proc.StandardInput.Close();
        var o = proc.StandardOutput.ReadToEndAsync();
        var e = proc.StandardError.ReadToEndAsync();
        Assert.True(proc.WaitForExit(timeoutMs), "WSL script timed out");
        string stdout = o.GetAwaiter().GetResult();
        string stderr = e.GetAwaiter().GetResult();
        Assert.True(proc.ExitCode == 0, $"WSL failed (exit={proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        return stdout;
    }

    private static string Sha256File(string path)
    {
        using var fs = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(fs));
    }

    private static byte[] CompressiblePayload(string tag, int length)
    {
        var buf = new byte[length];
        byte[] pat = Encoding.UTF8.GetBytes($"BTRFS_PHASE8_{tag}_COMPRESSIBLE_0123456789_ABCDEFGH\n");
        int pos = 0;
        for (int blk = 0; pos < length; blk++)
        {
            int take = Math.Min(pat.Length, length - pos);
            Buffer.BlockCopy(pat, 0, buf, pos, take);
            if (pos + 4 < length) buf[pos] = (byte)('A' + (blk % 26));
            pos += take;
        }
        return buf;
    }

    private static byte[] BuildEaBuffer(params (string Name, byte[] Value)[] entries)
    {
        using var ms = new MemoryStream();
        Span<byte> hdr = stackalloc byte[8];
        for (int i = 0; i < entries.Length; i++)
        {
            byte[] nameBytes = Encoding.ASCII.GetBytes(entries[i].Name);
            byte[] valBytes = entries[i].Value;
            int rawLen = 8 + nameBytes.Length + 1 + valBytes.Length;
            int alignedLen = (rawLen + 3) & ~3;
            uint nextOff = i == entries.Length - 1 ? 0u : (uint)alignedLen;

            BinaryPrimitives.WriteUInt32LittleEndian(hdr[0..4], nextOff);
            hdr[4] = 0;
            hdr[5] = (byte)nameBytes.Length;
            BinaryPrimitives.WriteUInt16LittleEndian(hdr[6..8], (ushort)valBytes.Length);
            ms.Write(hdr);
            ms.Write(nameBytes);
            ms.WriteByte(0);
            ms.Write(valBytes);
            if (i < entries.Length - 1)
            {
                for (int pad = rawLen; pad < alignedLen; pad++)
                    ms.WriteByte(0);
            }
        }
        return ms.ToArray();
    }

    private static List<(string Name, byte[] Value)> ParseEaBuffer(ReadOnlySpan<byte> buf)
    {
        var list = new List<(string Name, byte[] Value)>();
        if (buf.IsEmpty) return list;
        int off = 0;
        while (off + 8 <= buf.Length)
        {
            uint nextOff = BinaryPrimitives.ReadUInt32LittleEndian(buf.Slice(off, 4));
            byte nameLen = buf[off + 5];
            ushort valLen = BinaryPrimitives.ReadUInt16LittleEndian(buf.Slice(off + 6, 2));
            string name = Encoding.ASCII.GetString(buf.Slice(off + 8, nameLen));
            byte[] val = buf.Slice(off + 8 + nameLen + 1, valLen).ToArray();
            list.Add((name, val));
            if (nextOff == 0) break;
            off += (int)nextOff;
        }
        return list;
    }

    /// <summary>
    /// Helper that builds a 128 MiB DUP/DUP Btrfs image, populates files/dirs/subvols, then injects
    /// repairable corruptions across all 7 dimensions (backup SB, DUP tree replica, DUP data replica,
    /// DEV_ITEM.bytes_used, BLOCK_GROUP_ITEM.used, SB.bytes_used, FREE_SPACE_TREE, inode.nlink/nbytes/dir.size).
    /// </summary>
    private static (string ImgPath, byte[] ExpectedPayload) CreateTamperedCheckRepairImage(string dir)
    {
        string img = Path.Combine(dir, "check_repair.img");
        var mkOpts = MkfsOptions.Default();
        mkOpts.Label = "p8-check";
        mkOpts.DataProfile = BtrfsConstants.BlockGroupDup;
        mkOpts.HasDataProfile = true;
        mkOpts.MetadataProfile = BtrfsConstants.BlockGroupDup;
        mkOpts.HasMetadataProfile = true;
        BtrfsMkfs.PrepareAndFormatPaths([img], 128UL * 1024 * 1024, false, false, true, mkOpts);

        byte[] payload = CompressiblePayload("CHECK_DATA", 64 * 1024);
        ulong fileIno, dirIno, dataLogical;
        ulong fsRootBytenr, chunkRootBytenr, extentRootBytenr, fstRootBytenr;
        ulong firstBgStart;

        using (var devs = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.Mkdir("/docs", 0x1ED);
            fs.WriteFile("/docs/data.bin", payload, 0x1A4);
            fs.Link("/docs/data.bin", "/docs/data_link.bin");
            fs.CreateSubvolume("/sv1");
            fs.WriteFile("/sv1/sub.txt", "subvol-ok"u8, 0x1A4);

            // Clean image MUST report 0 errors across all 7 dimensions!
            var cleanRep = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, cleanRep.Errors);
            Assert.Equal(0, cleanRep.Remaining);

            var snap = fs.CurrentSnapshot();
            fileIno = fs.Stat("/docs/data.bin").Ino;
            dirIno = fs.Stat("/docs").Ino;
            fsRootBytenr = snap.Subvols[BtrfsConstants.FsTreeObjectId].Bytenr;
            chunkRootBytenr = snap.Sb.ChunkRoot;
            extentRootBytenr = snap.ExtentRoot.Bytenr;
            fstRootBytenr = snap.FreeSpaceRoot.Bytenr;
            firstBgStart = fs.BlockGroups()[0].Start;

            // Find data extent logical address of /docs/data.bin.
            dataLogical = 0;
            fs.ScanRangeSnap(
                snap,
                fsRootBytenr,
                new DiskKey(fileIno, BtrfsConstants.ExtentDataKey, 0),
                new DiskKey(fileIno, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
                it =>
                {
                    var fe = FileExtent.Parse(it.Key.Offset, it.Span);
                    if (fe.Type == BtrfsConstants.FileExtentReg && fe.DiskBytenr != 0)
                    {
                        dataLogical = fe.DiskBytenr;
                        return false;
                    }
                    return true;
                });
            Assert.NotEqual(0UL, dataLogical);

            // Tamper metadata values in-place (with valid tree/SB checksums) to test Dimensions 2, 4, 5, 7!
            int nodeSize = (int)snap.Sb.NodeSize;
            ushort csumType = snap.Sb.CsumType;

            void MutateLeaf(ulong treeBytenr, Action<TreeNode> edit)
            {
                var node = fs.ReadNodeSnap(snap, treeBytenr).Clone();
                edit(node);
                byte[] raw = node.MarshalAndFreeze(nodeSize, csumType);
                snap.ChunksMap.WriteLogical(devs, treeBytenr, raw);
            }

            // Dim 2: Tamper DEV_ITEM.bytes_used in CHUNK_TREE.
            MutateLeaf(chunkRootBytenr, n =>
            {
                for (int i = 0; i < n.Items.Count; i++)
                {
                    if (n.Items[i].Key.Type == BtrfsConstants.DevItemKey)
                    {
                        var di = DevItem.Parse(n.Items[i].Span);
                        di.BytesUsed += 4096 * 17;
                        byte[] b = new byte[BtrfsConstants.DevItemSize];
                        di.WriteTo(b);
                        n.Items[i] = new LeafItem(n.Items[i].Key, b);
                        break;
                    }
                }
            });

            // Dim 4: Tamper BLOCK_GROUP_ITEM.used in EXTENT_TREE.
            MutateLeaf(extentRootBytenr, n =>
            {
                for (int i = 0; i < n.Items.Count; i++)
                {
                    if (n.Items[i].Key.Type == BtrfsConstants.BlockGroupItemKey && n.Items[i].Key.ObjectId == firstBgStart)
                    {
                        var bg = BlockGroupItem.Parse(n.Items[i].Key, n.Items[i].Span);
                        bg.Used += 4096;
                        n.Items[i] = new LeafItem(n.Items[i].Key, bg.Marshal());
                        break;
                    }
                }
            });

            // Dim 5: Tamper FREE_SPACE_INFO.ExtentCount in FREE_SPACE_TREE.
            MutateLeaf(fstRootBytenr, n =>
            {
                for (int i = 0; i < n.Items.Count; i++)
                {
                    if (n.Items[i].Key.Type == BtrfsConstants.FreeSpaceInfoKey && n.Items[i].Key.ObjectId == firstBgStart)
                    {
                        n.Items[i] = new LeafItem(n.Items[i].Key, new FreeSpaceInfo(999, 0).Marshal());
                        break;
                    }
                }
            });

            // Dim 7: Tamper file inode.nlink, file inode.nbytes, and dir inode.size in FS_TREE.
            MutateLeaf(fsRootBytenr, n =>
            {
                for (int i = 0; i < n.Items.Count; i++)
                {
                    if (n.Items[i].Key.Type != BtrfsConstants.InodeItemKey) continue;
                    if (n.Items[i].Key.ObjectId == fileIno)
                    {
                        var inoItem = InodeItem.Parse(n.Items[i].Span);
                        inoItem.NLink = 7;
                        inoItem.NBytes = 12345;
                        n.Items[i] = new LeafItem(n.Items[i].Key, inoItem.Marshal());
                    }
                    else if (n.Items[i].Key.ObjectId == dirIno)
                    {
                        var inoItem = InodeItem.Parse(n.Items[i].Span);
                        inoItem.Size = 9999;
                        n.Items[i] = new LeafItem(n.Items[i].Key, inoItem.Marshal());
                    }
                }
            });

            // Dim 4 (SB bytes_used): Tamper primary SB bytes_used (valid CRC), and Dim 1: corrupt backup SB at 0x4000000!
            var badSb = snap.Sb.Clone();
            badSb.BytesUsed += 8192;
            byte[] rawPrimary = badSb.Marshal((ulong)BtrfsConstants.SuperblockOffset0);
            devs.Members[0].Device.WriteAt(rawPrimary, BtrfsConstants.SuperblockOffset0);
            // Corrupt backup superblock at 0x4000000 (invalid magic/csum).
            byte[] garbageSb = new byte[BtrfsConstants.SuperblockSize];
            Array.Fill(garbageSb, (byte)0x55);
            devs.Members[0].Device.WriteAt(garbageSb, BtrfsConstants.SuperblockOffset1);

            // Dim 3: Corrupt replica #1 (second copy) of DUP FS_TREE root block.
            Span<PhysicalLocation> metaReps = stackalloc PhysicalLocation[4];
            int mCnt = ChunkMap.MapStripeSegment(snap.ChunksMap.FindChunk(fsRootBytenr, snap.Sb.NodeSize), fsRootBytenr, snap.Sb.NodeSize, metaReps, out _);
            Assert.Equal(2, mCnt);
            byte[] flip = new byte[1];
            devs.GetDevice(metaReps[1].DevId).ReadAt(flip, metaReps[1].PhysOffset + 64);
            flip[0] ^= 0xFF;
            devs.GetDevice(metaReps[1].DevId).WriteAt(flip, metaReps[1].PhysOffset + 64);

            // Dim 6: Corrupt replica #1 (second copy) of DUP data extent of /docs/data.bin.
            Span<PhysicalLocation> dataReps = stackalloc PhysicalLocation[4];
            int dCnt = ChunkMap.MapStripeSegment(snap.ChunksMap.FindChunk(dataLogical, 4096), dataLogical, 4096, dataReps, out _);
            Assert.Equal(2, dCnt);
            devs.GetDevice(dataReps[1].DevId).ReadAt(flip, dataReps[1].PhysOffset + 100);
            flip[0] ^= 0xAA;
            devs.GetDevice(dataReps[1].DevId).WriteAt(flip, dataReps[1].PhysOffset + 100);

            devs.SyncAll();
        }

        return (img, payload);
    }

    [Fact]
    public void CheckAndRepair_7Dimensions_DetectsAndFixesAllRepairableIssues_Offline()
    {
        string dir = TempDir("check_repair_offline");
        var (img, expectedPayload) = CreateTamperedCheckRepairImage(dir);

        // 1. Read-only check detects ALL 9 injected errors across Dimensions 1..7 and changes nothing.
        string hashBefore = Sha256File(img);
        using (var devs = DeviceSet.Open(img, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            var roRep = fs.Check(repair: false, checkData: true);
            output.WriteLine($"RO check: errors={roRep.Errors} repaired={roRep.Repaired} remaining={roRep.Remaining}");
            foreach (var f in roRep.Findings)
                output.WriteLine($"  [dim{f.Dimension}:{f.Category}] {f.Message}");

            Assert.True(roRep.Errors >= 9, $"Expected >= 9 errors across all 7 dimensions, got {roRep.Errors}");
            Assert.Equal(0, roRep.Repaired);
            Assert.Equal(roRep.Errors, roRep.Remaining);
            Assert.Contains(roRep.Findings, f => f.Dimension == 1 && f.Category == "superblock");
            Assert.Contains(roRep.Findings, f => f.Dimension == 2 && f.Category == "dev_item");
            Assert.Contains(roRep.Findings, f => f.Dimension == 3 && f.Category == "tree_block");
            Assert.Contains(roRep.Findings, f => f.Dimension == 4 && f.Category == "block_group");
            Assert.Contains(roRep.Findings, f => f.Dimension == 4 && f.Category == "superblock");
            Assert.Contains(roRep.Findings, f => f.Dimension == 5 && f.Category == "free_space_tree");
            Assert.Contains(roRep.Findings, f => f.Dimension == 6 && f.Category == "data_csum");
            Assert.Contains(roRep.Findings, f => f.Dimension == 7 && f.Category == "inode_nlink");
            Assert.Contains(roRep.Findings, f => f.Dimension == 7 && f.Category == "inode_nbytes");
            Assert.Contains(roRep.Findings, f => f.Dimension == 7 && f.Category == "dir_size");
        }
        Assert.Equal(hashBefore, Sha256File(img));

        // 2. Repair mode fixes all repairable errors cleanly (remaining == 0).
        using (var devs = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            var rep = fs.Check(repair: true, checkData: true);
            output.WriteLine($"Repair: errors={rep.Errors} repaired={rep.Repaired} remaining={rep.Remaining}");
            Assert.True(rep.Repaired >= 9);
            Assert.Equal(0, rep.Remaining);
        }

        // 3. Post-repair check MUST report 0 errors across all 7 dimensions, and data reads byte-for-byte!
        using (var devs = DeviceSet.Open(img, readOnly: true))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            var post = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, post.Errors);
            Assert.Equal(0, post.Remaining);
            Assert.Equal(expectedPayload, fs.ReadFile("/docs/data.bin"));
            Assert.Equal(2u, fs.Stat("/docs/data.bin").NLink);
            Assert.Equal((ulong)expectedPayload.Length, fs.Stat("/docs/data.bin").NBytes);
            _ = fs.Verify();
        }

        // 4. Unrepairable corruption (corrupt BOTH replicas of a data sector) -> Remaining > 0 even with repair=true!
        string singleImg = Path.Combine(dir, "unrepairable.img");
        BtrfsMkfs.PrepareAndFormatPaths([singleImg], 64UL * 1024 * 1024, false, false, true, MkfsOptions.Default());
        using (var devs = DeviceSet.Open(singleImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/only_copy.bin", new byte[16384], 0x1A4);
            var snap = fs.CurrentSnapshot();
            ulong ino = fs.Stat("/only_copy.bin").Ino;
            ulong extLog = 0;
            fs.ScanRangeSnap(snap, snap.Subvols[BtrfsConstants.FsTreeObjectId].Bytenr,
                new DiskKey(ino, BtrfsConstants.ExtentDataKey, 0),
                new DiskKey(ino, BtrfsConstants.ExtentDataKey, ulong.MaxValue),
                it => { var fe = FileExtent.Parse(it.Key.Offset, it.Span); if (fe.DiskBytenr != 0) { extLog = fe.DiskBytenr; return false; } return true; });
            Assert.NotEqual(0UL, extLog);
            Span<PhysicalLocation> loc = stackalloc PhysicalLocation[4];
            int nLoc = ChunkMap.MapStripeSegment(snap.ChunksMap.FindChunk(extLog, 4096), extLog, 4096, loc, out _);
            Assert.Equal(1, nLoc);
            devs.GetDevice(loc[0].DevId).WriteAt([0x42], loc[0].PhysOffset);
            devs.SyncAll();
        }
        using (var devs = DeviceSet.Open(singleImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            var unrep = fs.Check(repair: true, checkData: true);
            Assert.True(unrep.Errors >= 1);
            Assert.True(unrep.Remaining >= 1);
        }
    }

    [Fact]
    public unsafe void GracefulReadOnlyDegradation_UnknownCompatRo_CorruptLogRoot_And_RejectUnknownIncompat()
    {
        string dir = TempDir("ro_degradation");
        string baseImg = Path.Combine(dir, "base.img");
        BtrfsMkfs.PrepareAndFormatPaths([baseImg], 64UL * 1024 * 1024, false, false, true, MkfsOptions.Default());
        using (var d = DeviceSet.Open(baseImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(d, new BtrfsOptions { SyncMode = true }))
            fs.WriteFile("/readme.txt", "readable-in-ro-degraded"u8, 0x1A4);

        static void PatchAllSuperblocks(string imgPath, Action<Superblock> mutate)
        {
            using var dev = FileBlockDevice.Open(imgPath, readOnly: false);
            var sb = BtrfsFileSystem.ReadBestSuperblock(dev);
            mutate(sb);
            foreach (long off in BtrfsConstants.SuperblockOffsets)
            {
                if (off + BtrfsConstants.SuperblockSize <= dev.Size)
                    dev.WriteAt(sb.Marshal((ulong)off), off);
            }
            dev.Sync();
        }

        // Case 1: Unknown CompatRoFlags (bit 50) -> graceful forced RO degradation (NOT rejected!)
        string compatRoImg = Path.Combine(dir, "unknown_compat_ro.img");
        File.Copy(baseImg, compatRoImg);
        PatchAllSuperblocks(compatRoImg, sb => sb.CompatRoFlags |= 1UL << 50);
        string hashCompatRo = Sha256File(compatRoImg);

        using (var dev = FileBlockDevice.Open(compatRoImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            Assert.True(fs.IsReadOnly);
            Assert.True(fs.ReadOnlyForced);
            Assert.Contains("compat_ro_flags", fs.ReadOnlyReason, StringComparison.OrdinalIgnoreCase);
            Assert.Equal("readable-in-ro-degraded", Encoding.UTF8.GetString(fs.ReadFile("/readme.txt")));

            var ex = Assert.Throws<BtrfsException>(() => fs.WriteFile("/blocked.txt", "no"u8));
            Assert.Equal(BtrfsErrorKind.ReadOnlyFs, ex.Kind);
            var exChk = Assert.Throws<BtrfsException>(() => fs.Check(repair: true));
            Assert.Equal(BtrfsErrorKind.ReadOnlyFs, exChk.Kind);

            // WinFsp host also automatically degrades to STATUS_MEDIA_WRITE_PROTECTED!
            using var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize);
            Assert.Equal(WinFspAbi.StatusMediaWriteProtected, host.HandleCreateEx(@"\blocked.txt", 0, 0, ReadOnlySpan<byte>.Empty, out _));
        }
        Assert.Equal(hashCompatRo, Sha256File(compatRoImg));

        // Case 2: Corrupt / unreplayable log_root -> graceful forced RO degradation without touching disk!
        string corruptLogImg = Path.Combine(dir, "corrupt_log_root.img");
        File.Copy(baseImg, corruptLogImg);
        PatchAllSuperblocks(corruptLogImg, sb =>
        {
            sb.LogRoot = 0xDEADBEEF0000UL; // Unmapped / corrupt log_root logical address
            sb.LogRootTransId = sb.Generation + 1;
        });
        string hashCorruptLog = Sha256File(corruptLogImg);

        using (var dev = FileBlockDevice.Open(corruptLogImg, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            Assert.True(fs.IsReadOnly);
            Assert.True(fs.ReadOnlyForced);
            Assert.Contains("log_root", fs.ReadOnlyReason, StringComparison.OrdinalIgnoreCase);
            Assert.Equal("readable-in-ro-degraded", Encoding.UTF8.GetString(fs.ReadFile("/readme.txt")));
            var ex = Assert.Throws<BtrfsException>(() => fs.Mkdir("/nope", 0x1ED));
            Assert.Equal(BtrfsErrorKind.ReadOnlyFs, ex.Kind);
        }
        Assert.Equal(hashCorruptLog, Sha256File(corruptLogImg));

        // Case 3: Unknown IncompatFlags (bit 55) -> MUST still be rejected!
        string incompatImg = Path.Combine(dir, "unknown_incompat.img");
        File.Copy(baseImg, incompatImg);
        PatchAllSuperblocks(incompatImg, sb => sb.IncompatFlags |= 1UL << 55);
        using (var dev = FileBlockDevice.Open(incompatImg, readOnly: true))
        {
            var ex = Assert.Throws<BtrfsException>(() => BtrfsFileSystem.Open(dev));
            Assert.Equal(BtrfsErrorKind.Unsupported, ex.Kind);
        }
    }

    [Fact]
    public unsafe void WinFsp_GetEaSetEa_CreateEx_UserDosAttrib_SambaNdr_And_HideDotFiles_Offline()
    {
        var mem = new byte[32 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true });

        // 1. Verify Samba NDR v3 & v4 + WinBtrfs hex user.DOSATTRIB parsing directly!
        Assert.True(WinFspAbi.TryParseDosAttrib("0x26"u8, out uint hexAttr));
        Assert.Equal(0x26u, hexAttr);
        Assert.True(WinFspAbi.TryParseDosAttrib("0x22\0"u8, out uint hexNulAttr));
        Assert.Equal(0x22u, hexNulAttr);

        // Samba NDR v4 binary layout: ""\0 + 1B align pad (2B) + u16(4) + u32(4) + u32(valid_flags=1) + u32(attrib=0x26) + u64(itime) + u64(ctime)
        byte[] ndrV4 = new byte[32];
        BinaryPrimitives.WriteUInt16LittleEndian(ndrV4.AsSpan(2, 2), 4);
        BinaryPrimitives.WriteUInt32LittleEndian(ndrV4.AsSpan(4, 4), 4);
        BinaryPrimitives.WriteUInt32LittleEndian(ndrV4.AsSpan(8, 4), 0x1u);
        BinaryPrimitives.WriteUInt32LittleEndian(ndrV4.AsSpan(12, 4), 0x26u);
        Assert.True(WinFspAbi.TryParseDosAttrib(ndrV4, out uint ndr4Attr));
        Assert.Equal(0x26u, ndr4Attr);

        // Samba NDR v3 binary layout with "0x27\0" prefix (5B -> aligned to 6) + u16(3) + u32(3) + u32(valid=1) + u32(attrib=0x27)
        byte[] ndrV3 = new byte[48];
        "0x27\0"u8.CopyTo(ndrV3);
        BinaryPrimitives.WriteUInt16LittleEndian(ndrV3.AsSpan(6, 2), 3);
        BinaryPrimitives.WriteUInt32LittleEndian(ndrV3.AsSpan(8, 4), 3);
        BinaryPrimitives.WriteUInt32LittleEndian(ndrV3.AsSpan(12, 4), 0x1u);
        BinaryPrimitives.WriteUInt32LittleEndian(ndrV3.AsSpan(16, 4), 0x27u);
        Assert.True(WinFspAbi.TryParseDosAttrib(ndrV3, out uint ndr3Attr));
        Assert.Equal(0x27u, ndr3Attr);

        // Pre-create a file with a Samba NDR v4 user.DOSATTRIB and a Linux lowercase xattr user.linuxtag!
        fs.WriteFile("/from_samba.txt", "samba"u8, 0x1A4);
        fs.SetXattr("/from_samba.txt", "user.DOSATTRIB", ndrV4);
        fs.SetXattr("/from_samba.txt", "user.linuxtag", "v1"u8);

        // Pre-create a dotfile to test -hide-dot-files OFF (default) vs ON!
        fs.WriteFile("/.gitignore", "*.tmp\n"u8, 0x1A4);

        using (var hostDefault = new WinFspHost(fs, dev, fs.Superblock.SectorSize, hideDotFiles: false))
        {
            // Default mount: dotfile is NOT hidden!
            var dotFi = fs.Stat("/.gitignore");
            nint hDot = hostDefault.AllocHandle("/.gitignore", dotFi);
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.GetFileInfoForTest(hDot, out var fspDot));
            Assert.Equal(0u, fspDot.FileAttributes & WinFspAbi.FileAttributeHidden);
            Assert.Equal(0u, fspDot.EaSize);
            hostDefault.FreeHandle(hDot);

            // Samba NDR v4 file reports HIDDEN|SYSTEM|ARCHIVE (0x26) and EaSize for user.linuxtag only (hiding user.DOSATTRIB)!
            var smbFi = fs.Stat("/from_samba.txt");
            nint hSmb = hostDefault.AllocHandle("/from_samba.txt", smbFi);
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.GetFileInfoForTest(hSmb, out var fspSmb));
            Assert.Equal(0x26u, fspSmb.FileAttributes & WinFspAbi.DosAttribPersistMask);
            Assert.Equal((uint)(5 + "linuxtag".Length + "v1".Length), fspSmb.EaSize);

            // GetEa returns linuxtag and hides user.DOSATTRIB!
            byte[] eaOut = new byte[4096];
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.GetEaForTest(hSmb, eaOut, out uint eaBytes));
            var parsedEas = ParseEaBuffer(eaOut.AsSpan(0, (int)eaBytes));
            Assert.Single(parsedEas);
            Assert.Equal("linuxtag", parsedEas[0].Name);
            Assert.Equal("v1"u8.ToArray(), parsedEas[0].Value);

            // SetEa: case-insensitively update LINUXTAG -> updates user.linuxtag, add new foo -> stored as user.FOO!
            byte[] setBuf = BuildEaBuffer(("LINUXTAG", "v2"u8.ToArray()), ("foo", "barval"u8.ToArray()));
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.SetEaForTest(hSmb, setBuf, out var afterSetFi));
            uint expectedEaSz = (uint)((5 + "linuxtag".Length + 2) + (5 + "FOO".Length + 6));
            Assert.Equal(expectedEaSz, afterSetFi.EaSize);
            Assert.Equal("v2"u8.ToArray(), fs.GetXattr("/from_samba.txt", "user.linuxtag"));
            Assert.Equal("barval"u8.ToArray(), fs.GetXattr("/from_samba.txt", "user.FOO"));

            // SetEa with EaValueLength == 0 deletes the EA (case-insensitively)!
            byte[] delBuf = BuildEaBuffer(("Foo", []), ("linuxtag", []));
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.SetEaForTest(hSmb, delBuf, out var afterDelFi));
            Assert.Equal(0u, afterDelFi.EaSize);
            Assert.DoesNotContain("user.FOO", fs.ListXattrs("/from_samba.txt"));
            Assert.DoesNotContain("user.linuxtag", fs.ListXattrs("/from_samba.txt"));

            // Attempting to write DOSATTRIB through SetEa is rejected!
            byte[] badDosEa = BuildEaBuffer(("dosattrib", "0x0"u8.ToArray()));
            Assert.Equal(WinFspAbi.StatusInvalidEaName, hostDefault.SetEaForTest(hSmb, badDosEa, out _));

            // CreateEx with initial EA + HIDDEN|SYSTEM|ARCHIVE attributes!
            byte[] createEa = BuildEaBuffer(("MyTag", "hello-ea"u8.ToArray()));
            uint createAttrs = WinFspAbi.FileAttributeHidden | WinFspAbi.FileAttributeSystem | WinFspAbi.FileAttributeArchive;
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.HandleCreateEx(@"\created_ex.txt", 0, createAttrs, createEa, out nint hNew));
            Assert.Equal("hello-ea"u8.ToArray(), fs.GetXattr("/created_ex.txt", "user.MYTAG"));
            Assert.Equal("0x26", Encoding.ASCII.GetString(fs.GetXattr("/created_ex.txt", "user.DOSATTRIB")));

            // GetEa with tiny buffer returns STATUS_BUFFER_OVERFLOW!
            byte[] tinyBuf = new byte[8];
            Assert.Equal(WinFspAbi.StatusBufferOverflow, hostDefault.GetEaForTest(hNew, tinyBuf, out _));

            // SetBasicInfo: toggle READONLY ON -> updates user.DOSATTRIB ("0x27") AND clears POSIX write bits!
            uint roAttrs = createAttrs | WinFspAbi.FileAttributeReadOnly;
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.SetBasicInfoForTest(hNew, roAttrs, out var roInfo));
            Assert.Equal(0x27u, roInfo.FileAttributes & WinFspAbi.DosAttribPersistMask);
            Assert.Equal("0x27", Encoding.ASCII.GetString(fs.GetXattr("/created_ex.txt", "user.DOSATTRIB")));
            Assert.Equal(0u, fs.Stat("/created_ex.txt").Mode & 0x92u);

            // Toggle READONLY OFF -> restores POSIX owner-write bit (0200) and updates user.DOSATTRIB ("0x26")!
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.SetBasicInfoForTest(hNew, createAttrs, out var rwInfo));
            Assert.Equal(0x26u, rwInfo.FileAttributes & WinFspAbi.DosAttribPersistMask);
            Assert.Equal("0x26", Encoding.ASCII.GetString(fs.GetXattr("/created_ex.txt", "user.DOSATTRIB")));
            Assert.NotEqual(0u, fs.Stat("/created_ex.txt").Mode & 0x80u);

            // Plain file creation without special DOS flags does NOT write user.DOSATTRIB (zero overhead hot path!).
            Assert.Equal(WinFspAbi.StatusSuccess, hostDefault.HandleCreateEx(@"\plain.txt", 0, WinFspAbi.FileAttributeArchive, ReadOnlySpan<byte>.Empty, out nint hPlain));
            Assert.Empty(fs.ListXattrs("/plain.txt"));
            hostDefault.FreeHandle(hPlain);
            hostDefault.FreeHandle(hNew);
            hostDefault.FreeHandle(hSmb);
        }

        // Enabled -hide-dot-files: dotfile gets FILE_ATTRIBUTE_HIDDEN, while "." and ".." do NOT!
        using (var hostHideDots = new WinFspHost(fs, dev, fs.Superblock.SectorSize, hideDotFiles: true))
        {
            var dotFi = fs.Stat("/.gitignore");
            nint hDot = hostHideDots.AllocHandle("/.gitignore", dotFi);
            Assert.Equal(WinFspAbi.StatusSuccess, hostHideDots.GetFileInfoForTest(hDot, out var fspDot));
            Assert.NotEqual(0u, fspDot.FileAttributes & WinFspAbi.FileAttributeHidden);
            hostHideDots.FreeHandle(hDot);

            FspFileInfo dotDir = default;
            WinFspAbi.FillFileInfo(ref dotDir, fs.Stat("/") with { Name = "." }, fs.Superblock.SectorSize, hideDotFiles: true);
            Assert.Equal(0u, dotDir.FileAttributes & WinFspAbi.FileAttributeHidden);
            FspFileInfo dotDotDir = default;
            WinFspAbi.FillFileInfo(ref dotDotDir, fs.Stat("/") with { Name = ".." }, fs.Superblock.SectorSize, hideDotFiles: true);
            Assert.Equal(0u, dotDotDir.FileAttributes & WinFspAbi.FileAttributeHidden);
        }
    }

    [Fact]
    public void LargeSectors_16KAnd64K_NativeMkfs_ReadWriteCompressVerityCheck_Offline()
    {
        string dir = TempDir("large_sectors_offline");
        foreach (var (ss, ns, explicitNode) in new (uint, uint, bool)[]
        {
            (16384u, 16384u, true),
            (16384u, 65536u, true),
            (65536u, 0u, false), // auto-bumps NodeSize to 65536!
        })
        {
            string img = Path.Combine(dir, $"s{ss}_n{ns}.img");
            var opts = MkfsOptions.Default();
            opts.Label = $"ls-{ss}";
            opts.SectorSize = ss;
            if (explicitNode)
            {
                opts.NodeSize = ns;
                opts.HasNodeSize = true;
            }
            var rep = BtrfsMkfs.PrepareAndFormatPaths([img], 128UL * 1024 * 1024, false, false, true, opts);
            Assert.Equal(ss, rep.SectorSize);
            Assert.Equal(explicitNode ? ns : ss, rep.NodeSize);

            byte[] inlineData = "small-inline-data"u8.ToArray();
            byte[] bigUncomp = new byte[256 * 1024 + 137];
            new Random((int)ss).NextBytes(bigUncomp);
            byte[] comp128k = CompressiblePayload($"S{ss}", 128 * 1024);

            using var devs = DeviceSet.Open(img, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            fs.WriteFile("/inline.txt", inlineData, 0x1A4);
            fs.WriteFile("/big.bin", bigUncomp, 0x1A4);
            fs.WriteFile("/zstd.txt", comp128k, 0x1A4, compression: BtrfsConstants.CompressZstd);
            fs.WriteFile("/zlib.txt", comp128k, 0x1A4, compression: BtrfsConstants.CompressZlib);
            fs.WriteFile("/lzo.txt", comp128k, 0x1A4, compression: BtrfsConstants.CompressLzo);
            fs.CloneFile("/zstd.txt", "/zstd_clone.txt");
            string digest = fs.EnableVerity("/zstd_clone.txt");
            Assert.Equal(digest, fs.MeasureVerity("/zstd_clone.txt"));
            fs.CreateSubvolume("/sv_big");
            fs.WriteFile("/sv_big/nested.bin", comp128k, 0x1A4, compression: BtrfsConstants.CompressZstd);
            fs.CreateSnapshot("/sv_big", "/sv_big_snap", readOnly: true);

            Assert.Equal(inlineData, fs.ReadFile("/inline.txt"));
            Assert.Equal(bigUncomp, fs.ReadFile("/big.bin"));
            Assert.Equal(comp128k, fs.ReadFile("/zstd.txt"));
            Assert.Equal(comp128k, fs.ReadFile("/zlib.txt"));
            Assert.Equal(comp128k, fs.ReadFile("/lzo.txt"));
            Assert.Equal(comp128k, fs.ReadFile("/zstd_clone.txt"));
            Assert.Equal(comp128k, fs.ReadFile("/sv_big_snap/nested.bin"));

            var chk = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Errors);
            Assert.Equal(0, chk.Remaining);
            _ = fs.Verify();
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void LargeSectors_16KAnd64K_BidirectionalWsl2_MkfsAndBtrfsCheck_ZeroErrors()
    {
        string dir = TempDir("large_sectors_wsl");
        byte[] compData = CompressiblePayload("WSL_LS", 256 * 1024);
        byte[] rawData = new byte[192 * 1024 + 55];
        new Random(2026).NextBytes(rawData);

        foreach (uint ss in new uint[] { 16384u, 65536u })
        {
            // Direction A: C# native mkfs -> C# RW (regular + zstd + zlib + lzo + subvol + reflink) -> WSL2 btrfs check!
            string csImg = Path.Combine(dir, $"cs_mkfs_{ss}.img");
            var opts = MkfsOptions.Default();
            opts.Label = $"cs-{ss}";
            opts.SectorSize = ss;
            opts.NodeSize = ss;
            opts.HasNodeSize = true;
            BtrfsMkfs.PrepareAndFormatPaths([csImg], 128UL * 1024 * 1024, false, false, true, opts);

            using (var devs = DeviceSet.Open(csImg, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
            {
                fs.WriteFile("/raw.bin", rawData, 0x1A4);
                fs.WriteFile("/zstd.txt", compData, 0x1A4, compression: BtrfsConstants.CompressZstd);
                fs.WriteFile("/zlib.txt", compData, 0x1A4, compression: BtrfsConstants.CompressZlib);
                fs.WriteFile("/lzo.txt", compData, 0x1A4, compression: BtrfsConstants.CompressLzo);
                fs.CloneFile("/zstd.txt", "/zstd_clone.txt");
                fs.CreateSubvolume("/sv_a");
                fs.WriteFile("/sv_a/f.txt", compData, 0x1A4, compression: BtrfsConstants.CompressZstd);
                Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
            }

            // Direction B: WSL2 mkfs.btrfs -s <ss> -n <ss> -> C# RW -> C# check + WSL2 btrfs check!
            string linImg = Path.Combine(dir, $"linux_mkfs_{ss}.img");
            RunWslBash($$"""
                set -e
                btrfs check --readonly --check-data-csum "{{ToWslPath(csImg)}}"
                truncate -s 128M "{{ToWslPath(linImg)}}"
                mkfs.btrfs -q -s {{ss}} -n {{ss}} -L "lin-{{ss}}" "{{ToWslPath(linImg)}}"
                """);

            using (var devs = DeviceSet.Open(linImg, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
            {
                Assert.Equal(ss, fs.Superblock.SectorSize);
                Assert.Equal(ss, fs.Superblock.NodeSize);
                fs.WriteFile("/from_cs_raw.bin", rawData, 0x1A4);
                fs.WriteFile("/from_cs_zstd.txt", compData, 0x1A4, compression: BtrfsConstants.CompressZstd);
                fs.WriteFile("/from_cs_lzo.txt", compData, 0x1A4, compression: BtrfsConstants.CompressLzo);
                fs.CreateSubvolume("/sv_lin");
                fs.WriteFile("/sv_lin/hello.txt", "large-sector-ok"u8, 0x1A4);

                Assert.Equal(rawData, fs.ReadFile("/from_cs_raw.bin"));
                Assert.Equal(compData, fs.ReadFile("/from_cs_zstd.txt"));
                Assert.Equal(compData, fs.ReadFile("/from_cs_lzo.txt"));
                Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
            }

            string outTxt = RunWslBash($"set -e\nbtrfs check --readonly --check-data-csum \"{ToWslPath(linImg)}\"\n");
            output.WriteLine($"WSL2 check linux_mkfs_{ss}: {outTxt.Trim()}");
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void CheckRepair_RepairedImage_PassesWsl2BtrfsCheck_ZeroErrors()
    {
        string dir = TempDir("check_repair_wsl");
        var (img, _) = CreateTamperedCheckRepairImage(dir);

        using (var devs = DeviceSet.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            var rep = fs.Check(repair: true, checkData: true);
            Assert.True(rep.Repaired >= 9);
            Assert.Equal(0, rep.Remaining);
        }

        string outTxt = RunWslBash($"set -e\nbtrfs check --readonly --check-data-csum \"{ToWslPath(img)}\"\n");
        output.WriteLine(outTxt);
        Assert.Contains("no error found", outTxt);
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Check_ZeroErrors_OnCleanGoldenFixtures()
    {
        // Verify our 7-dimension pure-managed check produces 0 false positives on all real Linux-generated golden fixtures!
        string fixturesDir = TestPaths.FixturesDir;
        int checkedCount = 0;
        foreach (string path in Directory.GetFiles(fixturesDir, "*.img").OrderBy(p => p, StringComparer.OrdinalIgnoreCase))
        {
            string name = Path.GetFileName(path);
            if (name.Contains("corrupt", StringComparison.OrdinalIgnoreCase))
                continue;
            checkedCount++;
            using var devs = DeviceSet.Open(path, readOnly: true);
            using var fs = BtrfsFileSystem.Open(devs);
            var rep = fs.Check(repair: false, checkData: true);
            if (rep.Errors != 0)
            {
                output.WriteLine($"Fixture {name} reported {rep.Errors} errors:");
                foreach (var f in rep.Findings)
                    output.WriteLine($"  [dim{f.Dimension}:{f.Category}] {f.Message}");
            }
            Assert.Equal(0, rep.Errors);
            Assert.Equal(0, rep.Remaining);
        }
        Assert.True(checkedCount >= 10, $"Expected at least 10 golden fixtures, only checked {checkedCount}");
    }
}
