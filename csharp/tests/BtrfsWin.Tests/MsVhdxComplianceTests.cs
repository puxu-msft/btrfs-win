using System.Buffers.Binary;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class MsVhdxComplianceTests(ITestOutputHelper output)
{
    private const long OneMiB = 1024L * 1024L;

    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-msvhdx", tag);
        if (Directory.Exists(dir))
            Directory.Delete(dir, recursive: true);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static string Sha256File(string path)
    {
        using var fs = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(fs));
    }

    private static string ToWslPath(string winPath)
    {
        string full = Path.GetFullPath(winPath).Replace('\\', '/');
        if (full.Length >= 2 && full[1] == ':')
            return $"/mnt/{char.ToLowerInvariant(full[0])}{full[2..]}";
        return full;
    }

    private static void RunWslBtrfsCheck(string rawImgPath)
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
        proc.StandardInput.Write($"set -e\nbtrfs check --readonly --check-data-csum \"{ToWslPath(rawImgPath)}\"\n");
        proc.StandardInput.Close();
        var o = proc.StandardOutput.ReadToEndAsync();
        var e = proc.StandardError.ReadToEndAsync();
        Assert.True(proc.WaitForExit(90_000), "WSL btrfs check timed out");
        Assert.True(proc.ExitCode == 0, $"btrfs check failed:\n{o.GetAwaiter().GetResult()}\n{e.GetAwaiter().GetResult()}");
    }

    private static void DumpVhdxToRawImage(string vhdxPath, string outRawPath)
    {
        using var dev = VhdxBlockDevice.Open(vhdxPath, readOnly: true);
        using var fout = File.Create(outRawPath);
        byte[] buf = new byte[1024 * 1024];
        for (long off = 0; off < dev.Size; off += buf.Length)
        {
            int n = (int)Math.Min(buf.Length, dev.Size - off);
            dev.ReadAt(buf.AsSpan(0, n), off);
            fout.Write(buf, 0, n);
        }
    }

    private static void PatchHeader(string path, long hdrOff, Action<byte[]> mutate)
    {
        using var fs = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite);
        byte[] buf = new byte[4096];
        fs.Position = hdrOff;
        fs.ReadExactly(buf);
        mutate(buf);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), 0);
        uint crc = Checksums.Crc32c(buf);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), crc);
        fs.Position = hdrOff;
        fs.Write(buf);
        fs.Flush(true);
    }

    private static void InjectRegionEntry(string path, long regOff, Guid guid, long fileOff, uint len, uint required)
    {
        using var fs = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite);
        byte[] buf = new byte[65536];
        fs.Position = regOff;
        fs.ReadExactly(buf);
        uint count = BinaryPrimitives.ReadUInt32LittleEndian(buf.AsSpan(8, 4));
        int slot = 16 + (int)(count * 32);
        guid.TryWriteBytes(buf.AsSpan(slot, 16));
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(slot + 16, 8), (ulong)fileOff);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(slot + 24, 4), len);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(slot + 28, 4), required);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(8, 4), count + 1);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), 0);
        uint crc = Checksums.Crc32c(buf);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), crc);
        fs.Position = regOff;
        fs.Write(buf);
        fs.Flush(true);
    }

    private static long FindMetadataRegionOffset(string path)
    {
        ReadOnlySpan<byte> metaGuid =
        [
            0x06, 0xa2, 0x7c, 0x8b, 0x90, 0x47, 0x9a, 0x4b,
            0xb8, 0xfe, 0x57, 0x5f, 0x05, 0x0f, 0x88, 0x6e,
        ];
        using var fs = File.OpenRead(path);
        byte[] reg = new byte[65536];
        fs.Position = 0x30000;
        fs.ReadExactly(reg);
        uint count = BinaryPrimitives.ReadUInt32LittleEndian(reg.AsSpan(8, 4));
        for (uint i = 0; i < count; i++)
        {
            int b = 16 + (int)(i * 32);
            if (reg.AsSpan(b, 16).SequenceEqual(metaGuid))
                return (long)BinaryPrimitives.ReadUInt64LittleEndian(reg.AsSpan(b + 16, 8));
        }
        throw new InvalidOperationException("Metadata region not found");
    }

    private static long FindBatRegionOffset(string path)
    {
        ReadOnlySpan<byte> batGuid =
        [
            0x66, 0x77, 0xc2, 0x2d, 0x23, 0xf6, 0x00, 0x42,
            0x9d, 0x64, 0x11, 0x5e, 0x9b, 0xfd, 0x4a, 0x08,
        ];
        using var fs = File.OpenRead(path);
        byte[] reg = new byte[65536];
        fs.Position = 0x30000;
        fs.ReadExactly(reg);
        uint count = BinaryPrimitives.ReadUInt32LittleEndian(reg.AsSpan(8, 4));
        for (uint i = 0; i < count; i++)
        {
            int b = 16 + (int)(i * 32);
            if (reg.AsSpan(b, 16).SequenceEqual(batGuid))
                return (long)BinaryPrimitives.ReadUInt64LittleEndian(reg.AsSpan(b + 16, 8));
        }
        throw new InvalidOperationException("BAT region not found");
    }

    private static void InjectMetadataItem(string path, Guid itemId, uint flags)
    {
        long metaOff = FindMetadataRegionOffset(path);
        using var fs = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite);
        byte[] buf = new byte[65536];
        fs.Position = metaOff;
        fs.ReadExactly(buf);
        ushort count = BinaryPrimitives.ReadUInt16LittleEndian(buf.AsSpan(10, 2));
        int slot = 32 + count * 32;
        itemId.TryWriteBytes(buf.AsSpan(slot, 16));
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(slot + 16, 4), 0); // Offset 0 for 0-len optional/required item
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(slot + 20, 4), 0); // Length
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(slot + 24, 4), flags);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(10, 2), (ushort)(count + 1));
        fs.Position = metaOff;
        fs.Write(buf);
        fs.Flush(true);
    }

    [Fact]
    public void StrictValidation_HeaderVersion_RegionRequired_MetadataRequired()
    {
        string dir = TempDir("strict_validation");
        string baseVhdx = Path.Combine(dir, "base.vhdx");
        VhdxNative.Create(baseVhdx, 32UL * (ulong)OneMiB, fixedSize: false, overwrite: true);

        // 1. Both headers have Version = 2 (valid CRC) -> MUST reject!
        string badVer = Path.Combine(dir, "bad_version.vhdx");
        File.Copy(baseVhdx, badVer);
        PatchHeader(badVer, 0x10000, b => BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(66, 2), 2));
        PatchHeader(badVer, 0x20000, b => BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(66, 2), 2));
        Assert.Throws<IOException>(() => VhdxBlockDevice.Open(badVer, readOnly: true));

        // 2. Only Header 1 has Version = 2, Header 2 still Version = 1 -> falls back cleanly to Header 2!
        string oneBadVer = Path.Combine(dir, "one_bad_version.vhdx");
        File.Copy(baseVhdx, oneBadVer);
        PatchHeader(oneBadVer, 0x10000, b => BinaryPrimitives.WriteUInt16LittleEndian(b.AsSpan(66, 2), 2));
        using (var d = VhdxBlockDevice.Open(oneBadVer, readOnly: true))
            Assert.Equal(32L * OneMiB, d.Size);

        // 3. Unknown Region with Required=1 -> MUST reject!
        string reqReg = Path.Combine(dir, "unknown_req_region.vhdx");
        File.Copy(baseVhdx, reqReg);
        InjectRegionEntry(reqReg, 0x30000, Guid.NewGuid(), 0, 0, required: 1);
        Assert.Throws<NotSupportedException>(() => VhdxBlockDevice.Open(reqReg, readOnly: true));

        // 4. Unknown Region with Required=0 -> accepted!
        string optReg = Path.Combine(dir, "unknown_opt_region.vhdx");
        File.Copy(baseVhdx, optReg);
        InjectRegionEntry(optReg, 0x30000, Guid.NewGuid(), 0, 0, required: 0);
        InjectRegionEntry(optReg, 0x40000, Guid.NewGuid(), 0, 0, required: 0);
        using (var d = VhdxBlockDevice.Open(optReg, readOnly: true))
            Assert.Equal(32L * OneMiB, d.Size);

        // 5. Unknown Metadata Item with IsRequired (0x4) -> MUST reject!
        string reqMeta = Path.Combine(dir, "unknown_req_meta.vhdx");
        File.Copy(baseVhdx, reqMeta);
        InjectMetadataItem(reqMeta, Guid.NewGuid(), flags: 0x4);
        Assert.Throws<NotSupportedException>(() => VhdxBlockDevice.Open(reqMeta, readOnly: true));

        // 6. Unknown Metadata Item with IsRequired=0 -> accepted!
        string optMeta = Path.Combine(dir, "unknown_opt_meta.vhdx");
        File.Copy(baseVhdx, optMeta);
        InjectMetadataItem(optMeta, Guid.NewGuid(), flags: 0x0);
        using (var d = VhdxBlockDevice.Open(optMeta, readOnly: true))
            Assert.Equal(32L * OneMiB, d.Size);
    }

    [Fact]
    public void FirstWrite_RotatesFileAndDataWriteGuids_Once_AndUpdatesBothHeaders()
    {
        string dir = TempDir("guid_rotation");
        string vhdx = Path.Combine(dir, "rot.vhdx");
        VhdxNative.Create(vhdx, 32UL * (ulong)OneMiB, fixedSize: false, overwrite: true);

        Guid initFileGuid, initDataGuid;
        ulong initSeq;
        string hashBefore;
        using (var ro = VhdxBlockDevice.Open(vhdx, readOnly: true))
        {
            initFileGuid = ro.FileWriteGuid;
            initDataGuid = ro.DataWriteGuid;
            initSeq = ro.HeaderSequenceNumber;
        }
        hashBefore = Sha256File(vhdx);

        // RW open with read-only activity MUST NOT rotate GUIDs or modify file!
        using (var rwReadOnly = VhdxBlockDevice.Open(vhdx, readOnly: false))
        {
            byte[] buf = new byte[4096];
            rwReadOnly.ReadAt(buf, 0);
            Assert.Equal(initFileGuid, rwReadOnly.FileWriteGuid);
            Assert.Equal(initDataGuid, rwReadOnly.DataWriteGuid);
        }
        Assert.Equal(hashBefore, Sha256File(vhdx));

        // First real write rotates BOTH FileWriteGuid and DataWriteGuid, second write does NOT re-rotate!
        Guid afterFirstFileGuid, afterFirstDataGuid;
        ulong afterFirstSeq;
        using (var rw = VhdxBlockDevice.Open(vhdx, readOnly: false))
        {
            rw.WriteAt("FIRST_WRITE_PAYLOAD"u8, 4096);
            afterFirstFileGuid = rw.FileWriteGuid;
            afterFirstDataGuid = rw.DataWriteGuid;
            afterFirstSeq = rw.HeaderSequenceNumber;

            Assert.NotEqual(initFileGuid, afterFirstFileGuid);
            Assert.NotEqual(initDataGuid, afterFirstDataGuid);
            Assert.True(afterFirstSeq > initSeq);

            // Second write in same handle keeps same GUIDs (zero hot-path rotation!)
            rw.WriteAt("SECOND_WRITE_PAYLOAD"u8, 8192);
            Assert.Equal(afterFirstFileGuid, rw.FileWriteGuid);
            Assert.Equal(afterFirstDataGuid, rw.DataWriteGuid);
            Assert.Equal(afterFirstSeq, rw.HeaderSequenceNumber);
            rw.Sync();
        }

        // Verify BOTH 0x10000 and 0x20000 on disk have valid CRC32C and the new GUIDs!
        using (var fs = File.OpenRead(vhdx))
        {
            byte[] h = new byte[4096];
            foreach (long off in new long[] { 0x10000, 0x20000 })
            {
                fs.Position = off;
                fs.ReadExactly(h);
                uint storedCrc = BinaryPrimitives.ReadUInt32LittleEndian(h.AsSpan(4, 4));
                BinaryPrimitives.WriteUInt32LittleEndian(h.AsSpan(4, 4), 0);
                Assert.Equal(storedCrc, Checksums.Crc32c(h));
                Assert.Equal(afterFirstFileGuid, new Guid(h.AsSpan(16, 16)));
                Assert.Equal(afterFirstDataGuid, new Guid(h.AsSpan(32, 16)));
            }
        }
    }

    [Fact]
    public void DirtyLogReplay_CircularWrapAround_DescAndZero_RoOverlay_And_RwCommit()
    {
        string dir = TempDir("log_replay");
        string vhdx = Path.Combine(dir, "dirty.vhdx");
        VhdxNative.Create(vhdx, 32UL * (ulong)OneMiB, fixedSize: false, overwrite: true);

        // Seed block 0 (2 MiB) with non-zero bytes so physical block exists.
        byte[] seed = new byte[4096 * 4];
        Array.Fill(seed, (byte)0xAA);
        using (var rw = VhdxBlockDevice.Open(vhdx, readOnly: false))
        {
            rw.WriteAt(seed, 0);
            rw.Sync();
        }

        // Read block 0 physical offset and active LogOffset/LogLength from disk.
        long batOff = FindBatRegionOffset(vhdx);
        long blk0PhysOff;
        ulong logOff;
        uint logLen;
        long fileLen;
        using (var fs = File.OpenRead(vhdx))
        {
            fileLen = fs.Length;
            byte[] eb = new byte[8];
            fs.Position = batOff;
            fs.ReadExactly(eb);
            ulong bat0 = BinaryPrimitives.ReadUInt64LittleEndian(eb);
            Assert.Equal(6UL, bat0 & 0x7UL);
            blk0PhysOff = (long)((bat0 >> 20) << 20);

            byte[] h = new byte[4096];
            fs.Position = 0x10000;
            fs.ReadExactly(h);
            logLen = BinaryPrimitives.ReadUInt32LittleEndian(h.AsSpan(68, 4));
            logOff = BinaryPrimitives.ReadUInt64LittleEndian(h.AsSpan(72, 8));
            Assert.True(logLen >= OneMiB && logOff >= (ulong)OneMiB);
        }

        // Craft a 2-entry active circular log sequence that WRAPS AROUND the end of the 1 MiB log buffer:
        // Entry 1 (seq=10) at tail = logLen - 4096 (wraps to offset 0 for its data sector):
        //   - Data descriptor updating sector 0 of block 0 with 0x55 pattern (verifying Leading/Trailing bytes restoration!)
        // Entry 2 (seq=11) at offset 4096 (Tail = logLen - 4096):
        //   - Zero descriptor zeroing sectors 2..3 (8 KiB) of block 0!
        byte[] logGuid = Guid.NewGuid().ToByteArray();
        byte[] sector0New = new byte[4096];
        for (int i = 0; i < 4096; i++) sector0New[i] = (byte)((i * 31 + 7) & 0xFF);

        uint tailOff = logLen - 4096;
        byte[] e1 = VhdxLog.BuildLogEntry(
            tailOffset: tailOff,
            sequenceNumber: 10,
            logGuid: logGuid,
            flushedFileOffset: (ulong)fileLen,
            lastFileOffset: (ulong)fileLen,
            dataUpdates: [((ulong)blk0PhysOff, sector0New)]);
        Assert.Equal(8192, e1.Length);

        byte[] e2 = VhdxLog.BuildLogEntry(
            tailOffset: tailOff,
            sequenceNumber: 11,
            logGuid: logGuid,
            flushedFileOffset: (ulong)fileLen,
            lastFileOffset: (ulong)fileLen,
            dataUpdates: [],
            zeroUpdates: [((ulong)(blk0PhysOff + 8192), 8192UL)]);
        Assert.Equal(4096, e2.Length);

        using (var fs = new FileStream(vhdx, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite))
        {
            // Write Entry 1 wrapped across end of log (4 KiB at tailOff, 4 KiB at 0)
            fs.Position = (long)(logOff + tailOff);
            fs.Write(e1, 0, 4096);
            fs.Position = (long)logOff;
            fs.Write(e1, 4096, 4096);
            // Write Entry 2 at offset 4096
            fs.Position = (long)(logOff + 4096);
            fs.Write(e2, 0, 4096);
            fs.Flush(true);
        }

        // Set non-zero LogGuid on both headers.
        PatchHeader(vhdx, 0x10000, h => { logGuid.CopyTo(h, 48); BinaryPrimitives.WriteUInt16LittleEndian(h.AsSpan(64, 2), 0); });
        PatchHeader(vhdx, 0x20000, h => { logGuid.CopyTo(h, 48); BinaryPrimitives.WriteUInt16LittleEndian(h.AsSpan(64, 2), 0); });

        // 1. RO Open MUST NOT modify host file at all, yet reads replayed data & zeros via overlay!
        string dirtyHash = Sha256File(vhdx);
        using (var ro = VhdxBlockDevice.Open(vhdx, readOnly: true))
        {
            Assert.Equal(2, ro.ReplayedLogEntries);
            byte[] got = new byte[16384];
            ro.ReadAt(got, 0);
            Assert.Equal(sector0New, got[..4096]);                 // replayed Data Descriptor (incl. Leading8 & Trailing4!)
            Assert.All(got[4096..8192], b => Assert.Equal(0xAA, b)); // untouched sector 1
            Assert.All(got[8192..16384], b => Assert.Equal(0x00, b)); // replayed Zero Descriptor
        }
        Assert.Equal(dirtyHash, Sha256File(vhdx));

        // 2. Corrupt log (LogGuid != 0 on a file with zeroed log region) MUST fail to open!
        string corruptLog = Path.Combine(dir, "corrupt_log.vhdx");
        File.Copy(vhdx, corruptLog);
        using (var fs = new FileStream(corruptLog, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite))
        {
            fs.Position = (long)logOff;
            fs.Write(new byte[logLen]);
            fs.Flush(true);
        }
        Assert.Throws<IOException>(() => VhdxBlockDevice.Open(corruptLog, readOnly: true));

        // 3. RW Open replays log to disk, clears LogGuid, and persists permanently!
        using (var rw = VhdxBlockDevice.Open(vhdx, readOnly: false))
        {
            Assert.Equal(2, rw.ReplayedLogEntries);
            byte[] got = new byte[16384];
            rw.ReadAt(got, 0);
            Assert.Equal(sector0New, got[..4096]);
            Assert.All(got[4096..8192], b => Assert.Equal(0xAA, b));
            Assert.All(got[8192..16384], b => Assert.Equal(0x00, b));
        }

        // Subsequent RO open sees clean LogGuid (ReplayedLogEntries == 0) AND persisted data!
        using (var roAfter = VhdxBlockDevice.Open(vhdx, readOnly: true))
        {
            Assert.Equal(0, roAfter.ReplayedLogEntries);
            byte[] got = new byte[16384];
            roAfter.ReadAt(got, 0);
            Assert.Equal(sector0New, got[..4096]);
            Assert.All(got[4096..8192], b => Assert.Equal(0xAA, b));
            Assert.All(got[8192..16384], b => Assert.Equal(0x00, b));
        }
    }

    [Fact]
    public void DifferencingChain_BtrfsReadWrite_SectorBitmap_LinkageGuard_And_ImmutableParent()
    {
        string dir = TempDir("diff_chain");
        string parentVhdx = Path.Combine(dir, "parent.vhdx");
        string child1 = Path.Combine(dir, "child1.avhdx");
        string child2 = Path.Combine(dir, "child2.avhdx");

        // 1. Format parent VHDX with Btrfs and write base files spanning > 2 MiB (multiple payload blocks).
        var mkOpts = MkfsOptions.Default();
        mkOpts.Label = "diff-parent";
        BtrfsMkfs.PrepareAndFormatPaths([parentVhdx], 128UL * (ulong)OneMiB, useVhdx: true, vhdxFixed: false, force: true, mkOpts);

        byte[] largeBase = new byte[3 * 1024 * 1024];
        new Random(12345).NextBytes(largeBase);
        using (var devs = DeviceSet.Open(parentVhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/base.txt", "PARENT_IMMUTABLE_DATA"u8.ToArray(), 0x1A4);
            fs.WriteFile("/large.bin", largeBase, 0x1A4);
            _ = fs.Verify();
        }
        string parentHashBefore = Sha256File(parentVhdx);

        // 2. Create child1.avhdx differencing disk via virtdisk.dll (unprivileged!)
        VhdxNative.CreateDifferencing(parentVhdx, child1, overwrite: true);
        Assert.True(VhdxBlockDevice.IsVhdxPath(child1));

        // 3. Test ParentLinkage guard on a separate copy where parent's DataWriteGuid changes!
        string brokenParent = Path.Combine(dir, "broken_parent.vhdx");
        string brokenChild = Path.Combine(dir, "broken_child.avhdx");
        File.Copy(parentVhdx, brokenParent);
        VhdxNative.CreateDifferencing(brokenParent, brokenChild, overwrite: true);
        using (var mutateParent = VhdxBlockDevice.Open(brokenParent, readOnly: false))
        {
            // Mutate parent -> rotates parent's DataWriteGuid -> invalidates child linkage!
            mutateParent.WriteAt("BREAK_LINKAGE"u8, 120L * OneMiB);
        }
        Assert.Throws<IOException>(() => VhdxBlockDevice.Open(brokenChild, readOnly: true));

        // 4. Open child1.avhdx transparently via DeviceSet.Open (Btrfs RW on differencing disk!)
        byte[] childOverlayFile = Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("CHILD1_ZSTD_DIFF_LINE\n", 500)));
        using (var devs = DeviceSet.Open(child1, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.Equal("PARENT_IMMUTABLE_DATA", Encoding.UTF8.GetString(fs.ReadFile("/base.txt")));
            Assert.Equal(largeBase, fs.ReadFile("/large.bin"));

            fs.WriteFile("/child1.txt", childOverlayFile, 0x1A4, compression: BtrfsConstants.CompressZstd);
            fs.WriteFile("/base.txt", "OVERRIDDEN_IN_CHILD1"u8.ToArray(), 0x1A4);
            fs.CreateSubvolume("/sv_child1");
            fs.WriteFile("/sv_child1/info.txt", "from-child1"u8.ToArray(), 0x1A4);
            _ = fs.Verify();
        }

        // Parent MUST be 100% untouched byte-for-byte!
        Assert.Equal(parentHashBefore, Sha256File(parentVhdx));

        // 5. Create 2nd-level child2.avhdx (3-level chain: parent -> child1 -> child2) + verify both ancestors stay untouched!
        string child1HashBefore = Sha256File(child1);
        VhdxNative.CreateDifferencing(child1, child2, overwrite: true);
        using (var devs = DeviceSet.Open(child2, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.Equal("OVERRIDDEN_IN_CHILD1", Encoding.UTF8.GetString(fs.ReadFile("/base.txt")));
            Assert.Equal(childOverlayFile, fs.ReadFile("/child1.txt"));
            Assert.Equal(largeBase, fs.ReadFile("/large.bin"));
            fs.WriteFile("/child2.txt", "GRANDCHILD_OK"u8.ToArray(), 0x1A4);
            _ = fs.Verify();
        }
        Assert.Equal(parentHashBefore, Sha256File(parentVhdx));
        Assert.Equal(child1HashBefore, Sha256File(child1));

        // 6. Sub-sector unaligned write test on a raw differencing VHDX (tests Sector Bitmap + edge sector RMW from parent!)
        string rawParent = Path.Combine(dir, "raw_parent.vhdx");
        string rawChild = Path.Combine(dir, "raw_child.avhdx");
        VhdxNative.Create(rawParent, 16UL * (ulong)OneMiB, fixedSize: false, overwrite: true);
        byte[] expected = new byte[4096];
        for (int i = 0; i < expected.Length; i++) expected[i] = (byte)(0x40 + (i % 64));
        using (var p = VhdxBlockDevice.Open(rawParent, readOnly: false))
            p.WriteAt(expected, 0);

        VhdxNative.CreateDifferencing(rawParent, rawChild, overwrite: true);
        byte[] patch = [0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE];
        using (var c = VhdxBlockDevice.Open(rawChild, readOnly: false))
        {
            // Write unaligned 6 bytes crossing a 512-byte sector boundary (offset 509..515)!
            c.WriteAt(patch, 509);
            c.Sync();
        }
        Buffer.BlockCopy(patch, 0, expected, 509, patch.Length);

        using (var cRo = VhdxBlockDevice.Open(rawChild, readOnly: true))
        {
            byte[] got = new byte[4096];
            cRo.ReadAt(got, 0);
            Assert.Equal(expected, got);
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void DifferencingChain_Wsl2BtrfsCheck_ZeroErrors()
    {
        string dir = TempDir("diff_chain_wsl");
        string parentVhdx = Path.Combine(dir, "parent.vhdx");
        string child1 = Path.Combine(dir, "child1.avhdx");
        BtrfsMkfs.PrepareAndFormatPaths([parentVhdx], 64UL * (ulong)OneMiB, useVhdx: true, vhdxFixed: false, force: true, MkfsOptions.Default());
        using (var devs = DeviceSet.Open(parentVhdx, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
            fs.WriteFile("/base.txt", "BASE"u8.ToArray(), 0x1A4);

        VhdxNative.CreateDifferencing(parentVhdx, child1, overwrite: true);
        using (var devs = DeviceSet.Open(child1, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/child.txt", Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("CHILD_WSL_CHECK\n", 300))), 0x1A4, compression: BtrfsConstants.CompressZstd);
            fs.CreateSubvolume("/sv_child");
            fs.WriteFile("/sv_child/a.txt", "ok"u8.ToArray(), 0x1A4);
        }

        string rawDump = Path.Combine(dir, "child1_dumped.img");
        DumpVhdxToRawImage(child1, rawDump);
        RunWslBtrfsCheck(rawDump);
    }

    [Fact]
    public void DiscardSparse_And_Compact_PhysicallyShrinksFile_PreservingDataAndLinkage()
    {
        string dir = TempDir("discard_compact");
        string vhdx = Path.Combine(dir, "shrink.vhdx");
        VhdxNative.Create(vhdx, 64UL * (ulong)OneMiB, fixedSize: false, overwrite: true);

        byte[] blkPattern = new byte[2 * OneMiB];
        var blockHashes = new Dictionary<int, string>();
        using (var rw = VhdxBlockDevice.Open(vhdx, readOnly: false))
        {
            Assert.Equal(2UL * (ulong)OneMiB, rw.BlockSize);
            // Allocate 10 distinct 2 MiB blocks -> ~20 MiB of payload blocks.
            for (int b = 0; b < 10; b++)
            {
                Array.Fill(blkPattern, (byte)(0x10 + b));
                BinaryPrimitives.WriteInt32LittleEndian(blkPattern, b);
                rw.WriteAt(blkPattern, b * 2L * OneMiB);
                blockHashes[b] = Convert.ToHexString(SHA256.HashData(blkPattern));
            }
            rw.Sync();

            // Discard 5 middle/early blocks (1, 2, 3, 5, 6) -> BAT_STATE_ZERO + OS sparse hole-punch!
            Assert.True(rw.Discard(1 * 2L * OneMiB, 3 * 2L * OneMiB));
            Assert.True(rw.Discard(5 * 2L * OneMiB, 2 * 2L * OneMiB));

            // Overwrite block 4 with all zeros (remains FullyPresent until Compact prunes it!)
            Array.Clear(blkPattern);
            rw.WriteAt(blkPattern, 4 * 2L * OneMiB);
            rw.Sync();
        }

        // Normal VHDX MUST NOT gain FileAttributes.SparseFile during Discard so Windows Mount-DiskImage / virtdisk.dll works immediately!
        bool isSparseAfterDiscard = (File.GetAttributes(vhdx) & FileAttributes.SparseFile) != 0;
        Assert.False(isSparseAfterDiscard, "Discard must not set FileAttributes.SparseFile on a non-sparse VHDX (prevents 0xC03A001A in Mount-DiskImage/virtdisk.dll)");

        // Verify Windows virtdisk.dll accepts the VHDX IMMEDIATELY after Discard (before Compact) AND stays valid after Compact!
        string childRightAfterDiscard = Path.Combine(dir, "child_after_discard.avhdx");
        VhdxNative.CreateDifferencing(vhdx, childRightAfterDiscard, overwrite: true);

        Guid dataGuidBefore;
        Guid fileGuidBefore;
        using (var ro = VhdxBlockDevice.Open(vhdx, readOnly: true))
        {
            dataGuidBefore = ro.DataWriteGuid;
            fileGuidBefore = ro.FileWriteGuid;
        }

        long sizeBefore = new FileInfo(vhdx).Length;
        var report = VhdxBlockDevice.Compact(vhdx);
        long sizeAfter = new FileInfo(vhdx).Length;
        bool isSparseAfterCompact = (File.GetAttributes(vhdx) & FileAttributes.SparseFile) != 0;

        output.WriteLine($"Compact report: old={report.OldFileBytes / (1024.0 * 1024.0):F2} MiB -> new={report.NewFileBytes / (1024.0 * 1024.0):F2} MiB reclaimed={report.BytesReclaimed / (1024.0 * 1024.0):F2} MiB zeroFreed={report.ZeroBlocksFreed} relocated={report.BlocksRelocated} sparseAfterDiscard={isSparseAfterDiscard} sparseAfterCompact={isSparseAfterCompact}");

        Assert.Equal(sizeBefore, report.OldFileBytes);
        Assert.Equal(sizeAfter, report.NewFileBytes);
        Assert.True(report.ZeroBlocksFreed >= 1);
        Assert.True(report.BlocksRelocated >= 1);
        Assert.True(report.BytesReclaimed >= 12L * OneMiB, $"Expected >= 12 MiB reclaimed, got {report.BytesReclaimed}");
        Assert.True(sizeAfter < sizeBefore);
        Assert.False(isSparseAfterCompact);

        // Verify DataWriteGuid preserved while FileWriteGuid rotated, and child created BEFORE Compact STILL links & reads cleanly!
        using (var ro = VhdxBlockDevice.Open(vhdx, readOnly: true))
        {
            Assert.Equal(dataGuidBefore, ro.DataWriteGuid);
            Assert.NotEqual(fileGuidBefore, ro.FileWriteGuid);

            byte[] check = new byte[2 * OneMiB];
            for (int b = 0; b < 10; b++)
            {
                ro.ReadAt(check, b * 2L * OneMiB);
                if (b is 1 or 2 or 3 or 4 or 5 or 6)
                {
                    Assert.True(CpuCapabilities.IsAllZero(check), $"Block {b} should read as zeros after discard/compact");
                }
                else
                {
                    Assert.Equal(blockHashes[b], Convert.ToHexString(SHA256.HashData(check)));
                }
            }
        }

        using (var childRo = VhdxBlockDevice.Open(childRightAfterDiscard, readOnly: true))
        {
            byte[] check = new byte[2 * OneMiB];
            childRo.ReadAt(check, 9 * 2L * OneMiB);
            Assert.Equal(blockHashes[9], Convert.ToHexString(SHA256.HashData(check)));
        }

        // Verify Windows virtdisk.dll also accepts the compacted VHDX as a differencing parent!
        string childAfterCompact = Path.Combine(dir, "child_after_compact.avhdx");
        VhdxNative.CreateDifferencing(vhdx, childAfterCompact, overwrite: true);
        using (var childRo = VhdxBlockDevice.Open(childAfterCompact, readOnly: true))
        {
            byte[] check = new byte[2 * OneMiB];
            childRo.ReadAt(check, 9 * 2L * OneMiB);
            Assert.Equal(blockHashes[9], Convert.ToHexString(SHA256.HashData(check)));
        }

        // Verify Compact on a non-sparse parent with an existing child PRESERVES DataWriteGuid so child linkage stays valid!
        string linkedParent = Path.Combine(dir, "linked_parent.vhdx");
        string linkedChild = Path.Combine(dir, "linked_child.avhdx");
        VhdxNative.Create(linkedParent, 16UL * (ulong)OneMiB, fixedSize: false, overwrite: true);
        byte[] b0Data = new byte[2 * OneMiB];
        byte[] b2Data = new byte[2 * OneMiB];
        Array.Fill(b0Data, (byte)0x33);
        Array.Fill(b2Data, (byte)0x77);
        using (var lp = VhdxBlockDevice.Open(linkedParent, readOnly: false))
        {
            lp.WriteAt(b0Data, 0);
            lp.WriteAt(b0Data, 2L * OneMiB);
            lp.WriteAt(b2Data, 4L * OneMiB);
            // Zero block 1 in place so Compact can prune & relocate block 2 without changing DataWriteGuid later.
            lp.WriteAt(new byte[2 * OneMiB], 2L * OneMiB);
            lp.Sync();
        }
        VhdxNative.CreateDifferencing(linkedParent, linkedChild, overwrite: true);
        var linkedRep = VhdxBlockDevice.Compact(linkedParent);
        Assert.Equal(1, linkedRep.ZeroBlocksFreed);
        Assert.True(linkedRep.BytesReclaimed >= 2L * OneMiB);
        using (var lcRo = VhdxBlockDevice.Open(linkedChild, readOnly: true))
        {
            byte[] check = new byte[2 * OneMiB];
            lcRo.ReadAt(check, 4L * OneMiB);
            Assert.Equal(b2Data, check);
        }
    }

    [Fact]
    public void OptInWriteLog_CrashReplay_And_ThroughputBenchmark()
    {
        string dir = TempDir("write_log_bench");

        // --- Part 1: Crash replay with real EnableWriteLog=true ---
        string crashVhdx = Path.Combine(dir, "logged_crash.vhdx");
        VhdxNative.Create(crashVhdx, 32UL * (ulong)OneMiB, fixedSize: false, overwrite: true);

        byte[] block3Data = new byte[4096];
        for (int i = 0; i < block3Data.Length; i++) block3Data[i] = (byte)(0xC0 ^ (i & 0x3F));

        using (var rw = VhdxBlockDevice.Open(crashVhdx, readOnly: false, new VhdxOpenOptions { EnableWriteLog = true }))
        {
            Assert.True(rw.WriteLogEnabled);
            rw.LeaveLogDirtyOnDisposeForTest = true;
            rw.WriteAt("BLK0_OK"u8, 0);
            rw.WriteAt(block3Data, 3 * 2L * OneMiB);
        }

        // Simulate power loss RIGHT AFTER log entry flush and BEFORE in-place BAT write for block 3:
        // Zero out block 3's BAT entry directly on disk while leaving the active VHDX log + Header.LogGuid intact!
        long batOff = FindBatRegionOffset(crashVhdx);
        using (var fs = new FileStream(crashVhdx, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite))
        {
            fs.Position = batOff + 3 * 8;
            fs.Write(new byte[8]);
            fs.Flush(true);
        }

        // RO open replays the journaled BAT update in-memory (without modifying file) and recovers block3Data!
        using (var ro = VhdxBlockDevice.Open(crashVhdx, readOnly: true))
        {
            Assert.True(ro.ReplayedLogEntries >= 1);
            byte[] got = new byte[4096];
            ro.ReadAt(got, 3 * 2L * OneMiB);
            Assert.Equal(block3Data, got);
        }

        // RW open replays the journaled BAT update to disk, clears LogGuid, and persists permanently!
        using (var rwRec = VhdxBlockDevice.Open(crashVhdx, readOnly: false))
        {
            Assert.True(rwRec.ReplayedLogEntries >= 1);
            byte[] got = new byte[4096];
            rwRec.ReadAt(got, 3 * 2L * OneMiB);
            Assert.Equal(block3Data, got);
        }

        using (var roClean = VhdxBlockDevice.Open(crashVhdx, readOnly: true))
        {
            Assert.Equal(0, roClean.ReplayedLogEntries);
            byte[] got = new byte[4096];
            roClean.ReadAt(got, 3 * 2L * OneMiB);
            Assert.Equal(block3Data, got);
        }

        // --- Part 2: Microbenchmark: Default (no write-log) vs Opt-in (-vhdx-log) ---
        const int numBlocks = 16; // 32 MiB sequential allocation + 4 KiB random-block allocations
        byte[] chunk64K = new byte[64 * 1024];
        new Random(77).NextBytes(chunk64K);

        static (double AllocMs, double AllocMBps, double OverwriteMs, double OverwriteMBps) BenchMode(
            string path, bool enableLog, int blocks, byte[] payload64K)
        {
            VhdxNative.Create(path, 64UL * (ulong)OneMiB, fixedSize: false, overwrite: true);
            using var dev = VhdxBlockDevice.Open(path, readOnly: false, new VhdxOpenOptions { EnableWriteLog = enableLog });

            // Phase A: Fresh block allocations (writes 64 KiB into each of `blocks` new 2 MiB blocks -> triggers BAT alloc on every write!)
            var swAlloc = Stopwatch.StartNew();
            for (int i = 0; i < blocks; i++)
                dev.WriteAt(payload64K, i * 2L * OneMiB);
            dev.Sync();
            swAlloc.Stop();

            // Phase B: Overwriting already-allocated blocks (32 MiB total in 64 KiB chunks)
            int totalChunks = (blocks * 2 * 1024 * 1024) / payload64K.Length;
            var swOw = Stopwatch.StartNew();
            for (int c = 0; c < totalChunks; c++)
                dev.WriteAt(payload64K, (long)c * payload64K.Length);
            dev.Sync();
            swOw.Stop();

            double allocBytesMiB = (blocks * payload64K.Length) / (1024.0 * 1024.0);
            double owBytesMiB = (totalChunks * (double)payload64K.Length) / (1024.0 * 1024.0);
            return (
                swAlloc.Elapsed.TotalMilliseconds,
                allocBytesMiB / Math.Max(0.0001, swAlloc.Elapsed.TotalSeconds),
                swOw.Elapsed.TotalMilliseconds,
                owBytesMiB / Math.Max(0.0001, swOw.Elapsed.TotalSeconds));
        }

        var noLog = BenchMode(Path.Combine(dir, "bench_nolog.vhdx"), enableLog: false, numBlocks, chunk64K);
        var withLog = BenchMode(Path.Combine(dir, "bench_log.vhdx"), enableLog: true, numBlocks, chunk64K);

        // Phase C: Differencing child partial-block writes (32 x 4 KiB updates to distinct sectors -> updates Sector Bitmap!)
        string diffParent = Path.Combine(dir, "bench_diff_parent.vhdx");
        VhdxNative.Create(diffParent, 32UL * (ulong)OneMiB, fixedSize: false, overwrite: true);
        using (var p = VhdxBlockDevice.Open(diffParent, readOnly: false))
            p.WriteAt(chunk64K, 0);

        static double BenchDiffSb(string parent, string child, bool enableLog)
        {
            VhdxNative.CreateDifferencing(parent, child, overwrite: true);
            byte[] sec4K = new byte[4096];
            Array.Fill(sec4K, (byte)0x5A);
            using var dev = VhdxBlockDevice.Open(child, readOnly: false, new VhdxOpenOptions { EnableWriteLog = enableLog });
            var sw = Stopwatch.StartNew();
            for (int i = 0; i < 32; i++)
                dev.WriteAt(sec4K, i * 8192L);
            dev.Sync();
            sw.Stop();
            return sw.Elapsed.TotalMilliseconds;
        }

        double diffNoLogMs = BenchDiffSb(diffParent, Path.Combine(dir, "bench_diff_nolog.avhdx"), enableLog: false);
        double diffWithLogMs = BenchDiffSb(diffParent, Path.Combine(dir, "bench_diff_log.avhdx"), enableLog: true);

        output.WriteLine($"[VHDX Bench - Default (no log)]  BAT-Alloc(16x64K): {noLog.AllocMs:F1} ms ({noLog.AllocMBps:F1} MB/s) | Overwrite(32 MiB): {noLog.OverwriteMs:F1} ms ({noLog.OverwriteMBps:F1} MB/s) | Diff-SB(32x4K): {diffNoLogMs:F1} ms");
        output.WriteLine($"[VHDX Bench - Opt-in (-vhdx-log)] BAT-Alloc(16x64K): {withLog.AllocMs:F1} ms ({withLog.AllocMBps:F1} MB/s) | Overwrite(32 MiB): {withLog.OverwriteMs:F1} ms ({withLog.OverwriteMBps:F1} MB/s) | Diff-SB(32x4K): {diffWithLogMs:F1} ms");
    }
}
