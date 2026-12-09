using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Web;
using BtrfsWin.Core.WinFsp;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class Phase9WinFspFullTests(ITestOutputHelper output)
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-p9", tag);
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

    /// <summary>
    /// Writes a spec-compliant Protective MBR + primary GPT header + GPT partition entry array onto a file.
    /// </summary>
    private static void WriteGptDiskImage(string path, long totalBytes, params (string Name, long StartByte, long LengthBytes)[] parts)
    {
        const int lbaSize = 512;
        const int numEntries = 128;
        const int entrySize = 128;
        ulong totalLbas = (ulong)(totalBytes / lbaSize);

        using var fs = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite);
        fs.SetLength(totalBytes);

        // Protective MBR at LBA 0
        byte[] mbr = new byte[512];
        mbr[446 + 4] = 0xEE;
        BinaryPrimitives.WriteUInt32LittleEndian(mbr.AsSpan(446 + 8, 4), 1u);
        BinaryPrimitives.WriteUInt32LittleEndian(mbr.AsSpan(446 + 12, 4), (uint)Math.Min(totalLbas - 1, uint.MaxValue));
        mbr[510] = 0x55;
        mbr[511] = 0xAA;
        fs.Position = 0;
        fs.Write(mbr);

        // GPT Partition Entries at LBA 2..33
        byte[] entries = new byte[numEntries * entrySize];
        Guid linuxFsGuid = new("0FC63DAF-8483-4772-8E79-3D69D8477DE4");
        for (int i = 0; i < parts.Length; i++)
        {
            Span<byte> ent = entries.AsSpan(i * entrySize, entrySize);
            linuxFsGuid.TryWriteBytes(ent.Slice(0, 16));
            Guid.NewGuid().TryWriteBytes(ent.Slice(16, 16));
            ulong firstLba = (ulong)(parts[i].StartByte / lbaSize);
            ulong lastLba = (ulong)((parts[i].StartByte + parts[i].LengthBytes) / lbaSize - 1);
            BinaryPrimitives.WriteUInt64LittleEndian(ent.Slice(32, 8), firstLba);
            BinaryPrimitives.WriteUInt64LittleEndian(ent.Slice(40, 8), lastLba);
            byte[] nameBytes = Encoding.Unicode.GetBytes(parts[i].Name);
            nameBytes.AsSpan(0, Math.Min(nameBytes.Length, 72)).CopyTo(ent.Slice(56, 72));
        }
        uint entriesCrc = PartitionTable.ComputeCrc32Ieee(entries);

        // Primary GPT Header at LBA 1
        byte[] hdr = new byte[512];
        "EFI PART"u8.CopyTo(hdr.AsSpan(0, 8));
        BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(8, 4), 0x00010000u); // revision 1.0
        BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(12, 4), 92u);        // header size
        BinaryPrimitives.WriteUInt64LittleEndian(hdr.AsSpan(24, 8), 1UL);        // my LBA
        BinaryPrimitives.WriteUInt64LittleEndian(hdr.AsSpan(32, 8), totalLbas - 1); // backup LBA
        BinaryPrimitives.WriteUInt64LittleEndian(hdr.AsSpan(40, 8), 34UL);       // first usable LBA
        BinaryPrimitives.WriteUInt64LittleEndian(hdr.AsSpan(48, 8), totalLbas - 34); // last usable LBA
        Guid.NewGuid().TryWriteBytes(hdr.AsSpan(56, 16));                        // disk GUID
        BinaryPrimitives.WriteUInt64LittleEndian(hdr.AsSpan(72, 8), 2UL);        // entries LBA
        BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(80, 4), numEntries);
        BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(84, 4), entrySize);
        BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(88, 4), entriesCrc);
        uint hdrCrc = PartitionTable.ComputeCrc32Ieee(hdr.AsSpan(0, 92));
        BinaryPrimitives.WriteUInt32LittleEndian(hdr.AsSpan(16, 4), hdrCrc);

        fs.Position = lbaSize;
        fs.Write(hdr);
        fs.Position = 2 * lbaSize;
        fs.Write(entries);
        fs.Flush();
    }

    private static void WriteMbrDiskImage(string path, long totalBytes, params (byte PartType, long StartByte, long LengthBytes)[] parts)
    {
        using var fs = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite);
        fs.SetLength(totalBytes);

        byte[] mbr = new byte[512];
        for (int i = 0; i < parts.Length; i++)
        {
            Span<byte> ent = mbr.AsSpan(446 + i * 16, 16);
            ent[4] = parts[i].PartType;
            BinaryPrimitives.WriteUInt32LittleEndian(ent.Slice(8, 4), (uint)(parts[i].StartByte / 512));
            BinaryPrimitives.WriteUInt32LittleEndian(ent.Slice(12, 4), (uint)(parts[i].LengthBytes / 512));
        }
        mbr[510] = 0x55;
        mbr[511] = 0xAA;
        fs.Position = 0;
        fs.Write(mbr);
        fs.Flush();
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

    [Fact]
    public void PartitionTable_GptAndMbr_ProbeAutoSelectAndExplicitPartSlice_Offline()
    {
        string dir = TempDir("part_table_offline");

        // 1. GPT disk with Part 1 (non-Btrfs, 2 MiB) + Part 2 (Btrfs, 64 MiB).
        string gptImg = Path.Combine(dir, "gpt_single.img");
        const long mb = 1024 * 1024;
        WriteGptDiskImage(gptImg, 70 * mb,
            ("efi-pad", 1 * mb, 2 * mb),
            ("btrfs-main", 4 * mb, 64 * mb));

        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(gptImg, readOnly: false))
        using (var slice2 = new PartitionSliceBlockDevice(raw, 4 * mb, 64 * mb, ownsInner: false))
        {
            var opts = MkfsOptions.Default();
            opts.Label = "gpt-p2";
            BtrfsMkfs.Format([slice2], opts);
            using var fs = BtrfsFileSystem.Open(slice2, new BtrfsOptions { SyncMode = true });
            fs.WriteFile("/hello.txt", "from-gpt-part2"u8, 0x1A4);
        }

        // Probe sees GPT + 2 partitions, Part 2 identified as Btrfs with exact label & FSID.
        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(gptImg, readOnly: true))
        {
            var probe = PartitionTable.Probe(raw);
            Assert.Equal("gpt", probe.Scheme);
            Assert.Equal(2, probe.Partitions.Count);
            Assert.False(probe.Partitions[0].IsBtrfs);
            Assert.Equal("efi-pad", probe.Partitions[0].Name);
            Assert.True(probe.Partitions[1].IsBtrfs);
            Assert.Equal(2, probe.Partitions[1].Index);
            Assert.Equal(4 * mb, probe.Partitions[1].StartOffset);
            Assert.Equal(64 * mb, probe.Partitions[1].Length);
            Assert.Equal("btrfs-main", probe.Partitions[1].Name);
            Assert.Equal("gpt-p2", probe.Partitions[1].Label);
            Assert.False(string.IsNullOrEmpty(probe.Partitions[1].Fsid));
        }

        // part == 0 auto-detects the unique Btrfs partition (Part 2) and supports RW + check!
        using (var devs = DeviceSet.Open(gptImg, readOnly: false, part: 0))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.Equal("gpt-p2", fs.Superblock.LabelString);
            Assert.Equal("from-gpt-part2", Encoding.UTF8.GetString(fs.ReadFile("/hello.txt")));
            fs.WriteFile("/added.txt", "auto-rw-ok"u8, 0x1A4);
            Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
        }

        // Explicit -part 2 works; -part 99 fails with NotFound!
        using (var devs = DeviceSet.Open(gptImg, readOnly: true, part: 2))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            Assert.Equal("auto-rw-ok", Encoding.UTF8.GetString(fs.ReadFile("/added.txt")));
        }
        Assert.Throws<BtrfsException>(() => DeviceSet.Open(gptImg, readOnly: true, part: 99));

        // 2. GPT disk with TWO Btrfs partitions -> auto (part=0) rejects ambiguously; -part 1 and -part 2 work independently!
        string gptDual = Path.Combine(dir, "gpt_dual.img");
        WriteGptDiskImage(gptDual, 134 * mb,
            ("btrfs-one", 1 * mb, 64 * mb),
            ("btrfs-two", 66 * mb, 64 * mb));
        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(gptDual, readOnly: false))
        {
            using (var s1 = new PartitionSliceBlockDevice(raw, 1 * mb, 64 * mb, ownsInner: false))
            {
                var o1 = MkfsOptions.Default(); o1.Label = "vol-one";
                BtrfsMkfs.Format([s1], o1);
            }
            using (var s2 = new PartitionSliceBlockDevice(raw, 66 * mb, 64 * mb, ownsInner: false))
            {
                var o2 = MkfsOptions.Default(); o2.Label = "vol-two";
                BtrfsMkfs.Format([s2], o2);
            }
        }
        var ambigEx = Assert.Throws<BtrfsException>(() => DeviceSet.Open(gptDual, readOnly: true, part: 0));
        Assert.Contains("-part", ambigEx.Message, StringComparison.OrdinalIgnoreCase);

        using (var d1 = DeviceSet.Open(gptDual, readOnly: true, part: 1))
        using (var f1 = BtrfsFileSystem.Open(d1))
            Assert.Equal("vol-one", f1.Superblock.LabelString);

        using (var d2 = DeviceSet.Open(gptDual, readOnly: true, part: 2))
        using (var f2 = BtrfsFileSystem.Open(d2))
            Assert.Equal("vol-two", f2.Superblock.LabelString);

        // 3. MBR disk image with Part 1 (FAT32) + Part 2 (Linux 0x83 Btrfs)
        string mbrImg = Path.Combine(dir, "mbr_single.img");
        WriteMbrDiskImage(mbrImg, 70 * mb,
            (0x0C, 1 * mb, 2 * mb),
            (0x83, 4 * mb, 64 * mb));
        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(mbrImg, readOnly: false))
        using (var s2 = new PartitionSliceBlockDevice(raw, 4 * mb, 64 * mb, ownsInner: false))
        {
            var opts = MkfsOptions.Default(); opts.Label = "mbr-p2";
            BtrfsMkfs.Format([s2], opts);
            using var fs = BtrfsFileSystem.Open(s2, new BtrfsOptions { SyncMode = true });
            fs.WriteFile("/mbr.txt", "hello-mbr"u8, 0x1A4);
        }
        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(mbrImg, readOnly: true))
        {
            var probe = PartitionTable.Probe(raw);
            Assert.Equal("mbr", probe.Scheme);
            Assert.Equal(2, probe.Partitions.Count);
            Assert.False(probe.Partitions[0].IsBtrfs);
            Assert.True(probe.Partitions[1].IsBtrfs);
            Assert.Equal("mbr-p2", probe.Partitions[1].Label);
        }
        using (var devs = DeviceSet.Open(mbrImg, readOnly: true, part: 0))
        using (var fs = BtrfsFileSystem.Open(devs))
            Assert.Equal("hello-mbr", Encoding.UTF8.GetString(fs.ReadFile("/mbr.txt")));
    }

    [Fact]
    public unsafe void WinFsp_SymlinkReparse_DirInfoByName_SetDelete_SetVolumeLabel_OverwriteEx_Subvol_CaseSensitive_Offline()
    {
        var mem = new byte[64 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        var mkOpts = MkfsOptions.Default();
        mkOpts.Label = "initial-lbl";
        BtrfsMkfs.Format([dev], mkOpts);

        // Verify UNC prefix normalization helper
        Assert.Equal(@"\btrfs\share", WinFspAbi.NormalizeUncPrefix(@"\btrfs\share"));
        Assert.Equal(@"\btrfs\share", WinFspAbi.NormalizeUncPrefix(@"\\btrfs\share\"));
        Assert.Throws<ArgumentException>(() => WinFspAbi.NormalizeUncPrefix(@"\onlyone"));

        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true }))
        {
            fs.Mkdir("/docs", 0x1ED);
            fs.WriteFile("/docs/target.txt", "target-body"u8, 0x1A4);
            fs.CreateSubvolume("/@work");
            fs.WriteFile("/@work/task.txt", "subvol-work-body"u8, 0x1A4);

            using var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize, mountDriveLetter: "Z:");

            // 1. SetVolumeLabel atomically updates Btrfs Superblock Label across all mirrors!
            Assert.Equal(WinFspAbi.StatusSuccess, host.SetVolumeLabelForTest("PHASE9_VOL", out var viAfter));
            Assert.Equal("PHASE9_VOL", fs.Superblock.LabelString);
            string gotLbl = new string((char*)viAfter.VolumeLabel, 0, viAfter.VolumeLabelLength / 2);
            Assert.Equal("PHASE9_VOL", gotLbl);

            // 2. GetDirInfoByName (O(1) single-file lookup, case-insensitive by default)
            Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\docs", WinFspAbi.FileDirectoryFile, out nint hDocs, out _));
            Assert.Equal(WinFspAbi.StatusSuccess, host.GetDirInfoByNameForTest(hDocs, "TARGET.TXT", out string matchedName, out var childInfo));
            Assert.Equal("target.txt", matchedName);
            Assert.Equal((ulong)"target-body".Length, childInfo.FileSize);
            Assert.Equal(WinFspAbi.StatusObjectNameNotFound, host.GetDirInfoByNameForTest(hDocs, "missing.txt", out _, out _));

            // 3. SetDelete: non-empty dir -> DIRECTORY_NOT_EMPTY; mount root -> ACCESS_DENIED; deleteFile=false -> SUCCESS
            Assert.Equal(WinFspAbi.StatusDirectoryNotEmpty, host.SetDeleteForTest(hDocs, true));
            Assert.Equal(WinFspAbi.StatusSuccess, host.SetDeleteForTest(hDocs, false));
            Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\", WinFspAbi.FileDirectoryFile, out nint hRoot, out _));
            Assert.Equal(WinFspAbi.StatusAccessDenied, host.SetDeleteForTest(hRoot, true));
            host.FreeHandle(hRoot);
            host.FreeHandle(hDocs);

            // 4. OverwriteEx: truncates + atomically replaces user EAs while preserving user.DOSATTRIB!
            byte[] ea1 = BuildEaBuffer(("OLDKEY", "v1"u8.ToArray()));
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateEx(@"\ow.txt", 0, WinFspAbi.FileAttributeHidden | WinFspAbi.FileAttributeArchive, ea1, out nint hOw));
            Assert.Equal(WinFspAbi.StatusSuccess, host.WriteForTest(hOw, "1234567890"u8, 0, false, out _, out _));
            byte[] ea2 = BuildEaBuffer(("NEWKEY", "v2"u8.ToArray()));
            Assert.Equal(WinFspAbi.StatusSuccess, host.OverwriteExForTest(hOw, WinFspAbi.FileAttributeHidden | WinFspAbi.FileAttributeArchive, true, ea2, out var owInfo));
            Assert.Equal(0UL, owInfo.FileSize);
            Assert.Equal((uint)(5 + "NEWKEY".Length + 2), owInfo.EaSize);
            Assert.Equal("v2"u8.ToArray(), fs.GetXattr("/ow.txt", "user.NEWKEY"));
            Assert.DoesNotContain("user.OLDKEY", fs.ListXattrs("/ow.txt"));
            Assert.Contains("user.DOSATTRIB", fs.ListXattrs("/ow.txt"));
            host.FreeHandle(hOw);

            // 5. Native Symlink Reparse Points (mklink file + mklink /D directory + resolve + delete)
            // 5a. File symlink via Create placeholder + SetReparsePoint (exact Windows mklink workflow)
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateEx(@"\docs\link_rel.txt", 0, 0, ReadOnlySpan<byte>.Empty, out nint hLink));
            byte[] rpSet = WinFspAbi.BuildSymlinkReparseData("target.txt");
            Assert.Equal(WinFspAbi.StatusSuccess, host.SetReparsePointForTest(hLink, rpSet));
            Assert.Equal("target.txt", fs.ReadLink("/docs/link_rel.txt"));

            Assert.Equal(WinFspAbi.StatusSuccess, host.GetFileInfoForTest(hLink, out var linkFi));
            Assert.NotEqual(0u, linkFi.FileAttributes & WinFspAbi.FileAttributeReparsePoint);
            Assert.Equal(WinFspAbi.IoReparseTagSymlink, linkFi.ReparseTag);
            Assert.Equal(0UL, linkFi.FileSize);

            Assert.Equal(WinFspAbi.StatusSuccess, host.GetReparsePointForTest(hLink, out byte[] rpGot));
            Assert.Equal(WinFspAbi.StatusSuccess, WinFspAbi.TryParseSymlinkReparseData(rpGot, "Z:", out string roundTripped));
            Assert.Equal("target.txt", roundTripped);

            // ResolveReparsePoints resolves relative symlink to \docs\target.txt!
            Assert.Equal(WinFspAbi.StatusReparse, host.ResolveReparsePointsForTest(@"\docs\link_rel.txt", resolveLast: true, out var ios, out byte[] resolvedUtf16));
            Assert.Equal(WinFspAbi.StatusReparse, ios.Status);
            Assert.Equal((nuint)WinFspAbi.IoReparse, ios.Information);
            Assert.Equal(@"\docs\target.txt", Encoding.Unicode.GetString(resolvedUtf16));

            // DeleteReparsePoint converts symlink back into a regular empty file!
            Assert.Equal(WinFspAbi.StatusSuccess, host.DeleteReparsePointForTest(hLink, rpGot));
            Assert.Equal(WinFspAbi.StatusSuccess, host.GetFileInfoForTest(hLink, out var unlinkedRpFi));
            Assert.Equal(0u, unlinkedRpFi.FileAttributes & WinFspAbi.FileAttributeReparsePoint);
            Assert.Equal(WinFspAbi.StatusNotAReparsePoint, host.GetReparsePointForTest(hLink, out _));
            host.FreeHandle(hLink);

            // 5b. Directory symlink (mklink /D \dirlink Z:\docs) -> POSIX "/docs", traversal via GetSecurityByName -> STATUS_REPARSE!
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateEx(@"\dirlink", WinFspAbi.FileDirectoryFile, WinFspAbi.FileAttributeDirectory, ReadOnlySpan<byte>.Empty, out nint hDirLink));
            byte[] absWinRp = WinFspAbi.BuildSymlinkReparseData("Z:\\docs");
            Assert.Equal(WinFspAbi.StatusSuccess, host.SetReparsePointForTest(hDirLink, absWinRp));
            Assert.Equal("/docs", fs.ReadLink("/dirlink"));
            Assert.Equal(WinFspAbi.StatusSuccess, host.GetFileInfoForTest(hDirLink, out var dirLinkFi));
            Assert.NotEqual(0u, dirLinkFi.FileAttributes & WinFspAbi.FileAttributeReparsePoint);
            Assert.NotEqual(0u, dirLinkFi.FileAttributes & WinFspAbi.FileAttributeDirectory);
            host.FreeHandle(hDirLink);

            Assert.Equal(WinFspAbi.StatusReparse, host.GetSecurityByNameForTest(@"\dirlink\target.txt", out uint rpIdx, out _));
            Assert.Equal(0u, rpIdx);
            Assert.Equal(WinFspAbi.StatusReparse, host.ResolveReparsePointsForTest(@"\dirlink\target.txt", resolveLast: false, out var dirIos, out byte[] dirResolved));
            Assert.Equal((nuint)WinFspAbi.IoReparse, dirIos.Information);
            Assert.Equal(@"\docs\target.txt", Encoding.Unicode.GetString(dirResolved));

            // 6. Subvolume mount root (-subvol @work and by numeric ID)
            using (var subHost = new WinFspHost(fs, dev, fs.Superblock.SectorSize, subvol: "@work"))
            {
                Assert.Equal(WinFspAbi.StatusSuccess, subHost.OpenForTest(@"\task.txt", 0, out nint hTask, out _));
                byte[] buf = new byte[64];
                Assert.Equal(WinFspAbi.StatusSuccess, subHost.ReadForTest(hTask, buf, 0, out uint nRead));
                Assert.Equal("subvol-work-body", Encoding.UTF8.GetString(buf, 0, (int)nRead));
                subHost.FreeHandle(hTask);

                // Root files outside @work are NOT visible under the subvolume mount!
                Assert.Equal(WinFspAbi.StatusObjectPathNotFound, subHost.OpenForTest(@"\docs\target.txt", 0, out _, out _));

                // Mounted subvolume root cannot be deleted!
                Assert.Equal(WinFspAbi.StatusSuccess, subHost.OpenForTest(@"\", WinFspAbi.FileDirectoryFile, out nint hSubRoot, out _));
                Assert.Equal(WinFspAbi.StatusAccessDenied, subHost.SetDeleteForTest(hSubRoot, true));
                subHost.FreeHandle(hSubRoot);
            }

            // 7. Case-sensitive mount (-case-sensitive)
            using (var csHost = new WinFspHost(fs, dev, fs.Superblock.SectorSize, caseSensitive: true))
            {
                Assert.Equal(WinFspAbi.StatusSuccess, csHost.HandleCreateEx(@"\CaseFile.txt", 0, 0, ReadOnlySpan<byte>.Empty, out nint hUpper));
                Assert.Equal(WinFspAbi.StatusSuccess, csHost.HandleCreateEx(@"\casefile.txt", 0, 0, ReadOnlySpan<byte>.Empty, out nint hLower));
                Assert.NotEqual(hUpper, hLower);
                csHost.FreeHandle(hUpper);
                csHost.FreeHandle(hLower);

                Assert.Equal(WinFspAbi.StatusSuccess, csHost.OpenForTest(@"\", WinFspAbi.FileDirectoryFile, out nint hCsRoot, out _));
                Assert.Equal(WinFspAbi.StatusObjectNameNotFound, csHost.GetDirInfoByNameForTest(hCsRoot, "CASEFILE.TXT", out _, out _));
                Assert.Equal(WinFspAbi.StatusSuccess, csHost.GetDirInfoByNameForTest(hCsRoot, "CaseFile.txt", out string exactName, out _));
                Assert.Equal("CaseFile.txt", exactName);
                csHost.FreeHandle(hCsRoot);
            }
        }

        // Verify volume label persisted cleanly across reopen!
        using (var fsReopen = BtrfsFileSystem.Open(dev))
        {
            Assert.Equal("PHASE9_VOL", fsReopen.Superblock.LabelString);
            Assert.Equal(0, fsReopen.Check(repair: false, checkData: true).Errors);
        }
    }

    [Fact]
    public unsafe void WinFsp_OptInStreams_And_OptInPersistentAcl_Offline()
    {
        var mem = new byte[32 * 1024 * 1024];
        using var dev = new MemoryBlockDevice(mem, 512, readOnly: false);
        BtrfsMkfs.Format([dev], MkfsOptions.Default());

        using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true });
        fs.WriteFile("/doc.txt", "main-content"u8, 0x1A4);

        // 1. Default mount (enableStreams=true, enableAcl=false): native ADS enabled by default, ACL still opt-in!
        using (var defHost = new WinFspHost(fs, dev, fs.Superblock.SectorSize))
        {
            // ACL remains opt-in (default off) with ZERO security.NTACL side effects.
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.OpenForTest(@"\doc.txt", 0, out nint hDoc, out _));
            byte[] customSd = WinFspApi.BuildSecurityDescriptorFromSddl("O:BAG:BAD:P(A;;FA;;;BA)");
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.SetSecurityForTest(hDoc, 0x4u /* DACL */, customSd));
            Assert.DoesNotContain(WinFspAbi.NtAclXattrName, fs.ListXattrs("/doc.txt"));

            // Metrics config reports enable_streams = true
            using (var mJson = JsonDocument.Parse(BtrfsMetrics.SerializeSnapshotJson(fs, winFsp: defHost.Metrics, config: defHost.BuildMetricsConfigSnapshot())))
            {
                Assert.True(mJson.RootElement.GetProperty("config").GetProperty("enable_streams").GetBoolean());
            }

            // Main file unnamed $DATA stream syntax (\doc.txt::$DATA) opens the main file seamlessly.
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.OpenForTest(@"\doc.txt::$DATA", 0, out nint hMainData, out var mainDataFi));
            Assert.Equal((ulong)"main-content".Length, mainDataFi.FileSize);
            defHost.FreeHandle(hMainData);

            // Attach a regular EA on the main file & create :Zone.Identifier + :SmartScreen streams by default.
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.SetEaForTest(hDoc, BuildEaBuffer(("TAG", "ok"u8.ToArray())), out _));

            Assert.Equal(WinFspAbi.StatusSuccess, defHost.HandleCreateEx(@"\doc.txt:Zone.Identifier", 0, 0, ReadOnlySpan<byte>.Empty, out nint hZone));
            byte[] zonePayload = "[ZoneTransfer]\r\nZoneId=3\r\n"u8.ToArray();
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.WriteForTest(hZone, zonePayload, 0, false, out uint nWritten, out var zoneFi));
            Assert.Equal((uint)zonePayload.Length, nWritten);
            Assert.Equal((ulong)zonePayload.Length, zoneFi.FileSize);

            Assert.Equal(WinFspAbi.StatusSuccess, defHost.HandleCreateEx(@"\doc.txt:SmartScreen", 0, 0, ReadOnlySpan<byte>.Empty, out nint hSmart));
            byte[] smartPayload = "Anaheim"u8.ToArray();
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.WriteForTest(hSmart, smartPayload, 0, false, out uint nSmart, out _));
            Assert.Equal((uint)smartPayload.Length, nSmart);

            // Overwrite stream truncates stream without disturbing main file or sibling streams.
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.OverwriteExForTest(hSmart, 0, false, ReadOnlySpan<byte>.Empty, out var smartOvFi));
            Assert.Equal(0UL, smartOvFi.FileSize);
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.WriteForTest(hSmart, "SmartOK"u8, 0, false, out _, out _));

            // Oversized ADS exceeding single Btrfs xattr capacity fails cleanly with StatusDiskFull.
            byte[] hugeAds = new byte[fs.Superblock.NodeSize];
            Assert.Equal(WinFspAbi.StatusDiskFull, defHost.WriteForTest(hSmart, hugeAds, 0, false, out _, out _));
            defHost.FreeHandle(hSmart);

            // Case-insensitive reopen via :zone.identifier:$DATA reads back exact bytes!
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.OpenForTest(@"\doc.txt:zone.identifier:$DATA", 0, out nint hZone2, out _));
            byte[] readBuf = new byte[128];
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.ReadForTest(hZone2, readBuf, 0, out uint nRead));
            Assert.Equal(zonePayload, readBuf[..(int)nRead]);
            defHost.FreeHandle(hZone2);

            // Underlying Btrfs xattrs are user.ads.*, completely hidden from GetEa & EaSize!
            Assert.Equal(zonePayload, fs.GetXattr("/doc.txt", "user.ads.Zone.Identifier"));
            Assert.Equal("SmartOK"u8.ToArray(), fs.GetXattr("/doc.txt", "user.ads.SmartScreen"));
            byte[] eaBuf = new byte[4096];
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.GetEaForTest(hDoc, eaBuf, out uint eaBytes));
            var eas = ParseEaBuffer(eaBuf.AsSpan(0, (int)eaBytes));
            Assert.Single(eas);
            Assert.Equal("TAG", eas[0].Name);
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.GetFileInfoForTest(hDoc, out var mainFi));
            Assert.Equal((uint)(5 + "TAG".Length + 2), mainFi.EaSize);

            // GetStreamInfo enumerates "" (main), "Zone.Identifier", and "SmartScreen"
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.GetStreamInfoForTest(hDoc, out var streams));
            Assert.Contains(streams, s => s.Name == string.Empty && s.Size == (ulong)"main-content".Length);
            Assert.Contains(streams, s => s.Name == "Zone.Identifier" && s.Size == (ulong)zonePayload.Length);
            Assert.Contains(streams, s => s.Name == "SmartScreen" && s.Size == 7UL);

            // Directory ADS: GetStreamInfo omits unnamed $DATA on directories and only lists named ADS streams.
            fs.Mkdir("/adsdir", 0x1ED);
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.HandleCreateEx(@"\adsdir:DirTag", 0, 0, ReadOnlySpan<byte>.Empty, out nint hDirStream));
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.WriteForTest(hDirStream, "dir-meta"u8, 0, false, out _, out _));
            // SetBasicInfo on a stream handle must NOT strip host directory write permissions or return host dir size.
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.SetBasicInfoForTest(hDirStream, WinFspAbi.FileAttributeReadOnly, out var dirStreamBasicFi));
            Assert.Equal(8UL, dirStreamBasicFi.FileSize);
            Assert.Equal(0u, dirStreamBasicFi.FileAttributes & WinFspAbi.FileAttributeDirectory);
            Assert.Equal(0x1EDu, fs.Stat("/adsdir").Mode & 0x0FFFu);
            Assert.DoesNotContain(WinFspAbi.DosAttribXattrName, fs.ListXattrs("/adsdir"));

            Assert.Equal(WinFspAbi.StatusSuccess, defHost.OpenForTest(@"\adsdir", WinFspAbi.FileDirectoryFile, out nint hDir, out _));
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.GetStreamInfoForTest(hDir, out var dirStreams));
            Assert.DoesNotContain(dirStreams, s => s.Name == string.Empty);
            Assert.Contains(dirStreams, s => s.Name == "DirTag" && s.Size == 8UL);
            defHost.FreeHandle(hDirStream);
            defHost.FreeHandle(hDir);

            // Creating a named stream on a non-existent base file in an existing parent auto-creates empty base file (NTFS semantics).
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.HandleCreateEx(@"\fresh_ads.txt:Zone.Identifier", 0, 0, ReadOnlySpan<byte>.Empty, out nint hFreshAds));
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.WriteForTest(hFreshAds, "ZoneId=3"u8, 0, false, out _, out _));
            defHost.FreeHandle(hFreshAds);
            Assert.Empty(fs.ReadFile("/fresh_ads.txt"));
            Assert.Equal("ZoneId=3"u8.ToArray(), fs.GetXattr("/fresh_ads.txt", "user.ads.Zone.Identifier"));

            // Deleting one stream removes ONLY user.ads.Zone.Identifier; main file and :SmartScreen remain intact!
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.SetDeleteForTest(hZone, true));
            defHost.HandleCleanupDelete(hZone);
            defHost.FreeHandle(hZone);
            Assert.DoesNotContain("user.ads.Zone.Identifier", fs.ListXattrs("/doc.txt"));
            Assert.Contains("user.ads.SmartScreen", fs.ListXattrs("/doc.txt"));
            Assert.Equal("main-content", Encoding.UTF8.GetString(fs.ReadFile("/doc.txt")));
            defHost.FreeHandle(hDoc);

            // Deleting a host file removes all attached user.ads.* streams cleanly (0 check errors).
            fs.WriteFile("/delhost.exe", "mz-body"u8, 0x1A4);
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.HandleCreateEx(@"\delhost.exe:Zone.Identifier", 0, 0, ReadOnlySpan<byte>.Empty, out nint hDelAds));
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.WriteForTest(hDelAds, "ZoneId=3"u8, 0, false, out _, out _));
            defHost.FreeHandle(hDelAds);
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.OpenForTest(@"\delhost.exe", 0, out nint hDelMain, out _));
            Assert.Equal(WinFspAbi.StatusSuccess, defHost.SetDeleteForTest(hDelMain, true));
            defHost.HandleCleanupDelete(hDelMain);
            defHost.FreeHandle(hDelMain);
            Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
        }

        // 2. Explicit opt-out (-no-streams / enableStreams: false): rejects ADS cleanly and reports enable_streams = false!
        using (var noStreamsHost = new WinFspHost(fs, dev, fs.Superblock.SectorSize, enableStreams: false))
        {
            Assert.Equal(WinFspAbi.StatusObjectNameInvalid, noStreamsHost.HandleCreateEx(@"\doc.txt:BlockedStream", 0, 0, ReadOnlySpan<byte>.Empty, out _));
            Assert.Equal(WinFspAbi.StatusObjectNameInvalid, noStreamsHost.OpenForTest(@"\doc.txt:SmartScreen", 0, out _, out _));
            Assert.Equal(WinFspAbi.StatusSuccess, noStreamsHost.OpenForTest(@"\doc.txt", 0, out nint hDocOff, out _));
            Assert.Equal(WinFspAbi.StatusInvalidDeviceRequest, noStreamsHost.GetStreamInfoForTest(hDocOff, out _));
            noStreamsHost.FreeHandle(hDocOff);

            using var mJsonOff = JsonDocument.Parse(BtrfsMetrics.SerializeSnapshotJson(fs, winFsp: noStreamsHost.Metrics, config: noStreamsHost.BuildMetricsConfigSnapshot()));
            Assert.False(mJsonOff.RootElement.GetProperty("config").GetProperty("enable_streams").GetBoolean());
        }

        // 3. Opt-in -acl (persistent self-relative SD in security.NTACL)
        using (var aclHost = new WinFspHost(fs, dev, fs.Superblock.SectorSize, enableAcl: true))
        {
            byte[] sdAdminOnly = WinFspApi.BuildSecurityDescriptorFromSddl("O:BAG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)");
            byte[] sdDaclUpdate = WinFspApi.BuildSecurityDescriptorFromSddl("D:P(A;;FR;;;WD)");

            // File without security.NTACL falls back to default SD
            Assert.Equal(WinFspAbi.StatusSuccess, aclHost.OpenForTest(@"\doc.txt", 0, out nint hDoc, out _));
            Assert.Equal(WinFspAbi.StatusSuccess, aclHost.GetSecurityForTest(hDoc, out byte[] defSdOut));
            Assert.NotEmpty(defSdOut);
            aclHost.FreeHandle(hDoc);

            // CreateEx with explicit initial SD persists security.NTACL
            Assert.Equal(WinFspAbi.StatusSuccess, aclHost.CreateExWithSecurityForTest(@"\secret.txt", 0, 0, sdAdminOnly, ReadOnlySpan<byte>.Empty, out nint hSec));
            Assert.Equal(sdAdminOnly, fs.GetXattr("/secret.txt", WinFspAbi.NtAclXattrName));
            Assert.Equal(WinFspAbi.StatusSuccess, aclHost.GetSecurityForTest(hSec, out byte[] gotSd));
            Assert.Equal(sdAdminOnly, gotSd);

            // SetSecurity merges DACL into security.NTACL and persists!
            Assert.Equal(WinFspAbi.StatusSuccess, aclHost.SetSecurityForTest(hSec, 0x00000004u /* DACL_SECURITY_INFORMATION */, sdDaclUpdate));
            byte[] updatedSd = fs.GetXattr("/secret.txt", WinFspAbi.NtAclXattrName);
            Assert.NotEqual(sdAdminOnly, updatedSd);
            Assert.Equal(WinFspAbi.StatusSuccess, aclHost.GetSecurityByNameForTest(@"\secret.txt", out _, out byte[] byNameSd));
            Assert.Equal(updatedSd, byNameSd);
            aclHost.FreeHandle(hSec);
        }
    }

    [Fact]
    public async Task WebApi_ProbePartitions_OpsCheck_And_ExtendedMountOptions_Offline()
    {
        string dir = TempDir("web_p9_offline");
        const long mb = 1024 * 1024;

        // 1. GPT disk with Btrfs on partition 2 for POST /api/v1/volumes/probe
        string gptImg = Path.Combine(dir, "disk_gpt.img");
        WriteGptDiskImage(gptImg, 70 * mb,
            ("reserved", 1 * mb, 2 * mb),
            ("data-btrfs", 4 * mb, 64 * mb));
        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(gptImg, readOnly: false))
        using (var s2 = new PartitionSliceBlockDevice(raw, 4 * mb, 64 * mb, ownsInner: false))
        {
            var opts = MkfsOptions.Default(); opts.Label = "probe-lbl";
            BtrfsMkfs.Format([s2], opts);
        }

        // 2. Standalone Btrfs image for POST /api/v1/volumes/{id}/ops/check
        string volImg = Path.Combine(dir, "vol_check.img");
        BtrfsMkfs.PrepareAndFormatPaths([volImg], 64UL * 1024 * 1024, false, false, true, MkfsOptions.Default());

        // 3. Verify MountManager CLI argument builder for all Phase 9 options (and defaults!)
        var defaultMountArgs = MountManager.BuildMountCliArgs(
            new CreateMountRequest(), [volImg], "Z:", "none", "vol", null, null, "r.ready", "s.stop");
        Assert.DoesNotContain("-streams", defaultMountArgs);
        Assert.DoesNotContain("-no-streams", defaultMountArgs);
        Assert.DoesNotContain("-acl", defaultMountArgs);
        Assert.DoesNotContain("-case-sensitive", defaultMountArgs);
        Assert.DoesNotContain("-hide-dot-files", defaultMountArgs);
        Assert.DoesNotContain("-unc", defaultMountArgs);
        Assert.DoesNotContain("-subvol", defaultMountArgs);
        Assert.DoesNotContain("-part", defaultMountArgs);

        var noStreamsMountArgs = MountManager.BuildMountCliArgs(
            new CreateMountRequest { EnableStreams = false }, [volImg], "Z:", "none", "vol", null, null, "r.ready", "s.stop");
        Assert.Contains("-no-streams", noStreamsMountArgs);
        Assert.DoesNotContain("-streams", noStreamsMountArgs);

        var fullMountArgs = MountManager.BuildMountCliArgs(
            new CreateMountRequest
            {
                ReadOnly = true,
                UncPrefix = @"\btrfs\demo",
                Subvol = "@work",
                Part = 2,
                HideDotFiles = true,
                CaseSensitive = true,
                EnableStreams = true,
                EnableAcl = true,
            },
            [gptImg],
            string.Empty,
            "zstd",
            "demo",
            @"\btrfs\demo",
            "@work",
            "r.ready",
            "s.stop");
        Assert.Contains("-unc", fullMountArgs);
        Assert.Contains(@"\btrfs\demo", fullMountArgs);
        Assert.Contains("-subvol", fullMountArgs);
        Assert.Contains("@work", fullMountArgs);
        Assert.Contains("-part", fullMountArgs);
        Assert.Contains("2", fullMountArgs);
        Assert.Contains("-hide-dot-files", fullMountArgs);
        Assert.Contains("-case-sensitive", fullMountArgs);
        Assert.DoesNotContain("-no-streams", fullMountArgs);
        Assert.Contains("-acl", fullMountArgs);
        Assert.Equal(gptImg, fullMountArgs[^1]); // UNC-only omits trailing mountpoint!

        string stateFile = Path.Combine(dir, "state.json");
        using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = stateFile,
        });
        cp.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

        // POST /api/v1/volumes/probe
        var probeResp = await http.PostAsJsonAsync("/api/v1/volumes/probe", new { path = gptImg });
        Assert.Equal(HttpStatusCode.OK, probeResp.StatusCode);
        using var probeJson = JsonDocument.Parse(await probeResp.Content.ReadAsStringAsync());
        Assert.Equal("gpt", probeJson.RootElement.GetProperty("scheme").GetString());
        var partsArr = probeJson.RootElement.GetProperty("partitions");
        Assert.Equal(2, partsArr.GetArrayLength());
        Assert.False(partsArr[0].GetProperty("isBtrfs").GetBoolean());
        Assert.True(partsArr[1].GetProperty("isBtrfs").GetBoolean());
        Assert.Equal(2, partsArr[1].GetProperty("index").GetInt32());
        Assert.Equal(4 * mb, partsArr[1].GetProperty("startOffset").GetInt64());
        Assert.Equal(64 * mb, partsArr[1].GetProperty("length").GetInt64());
        Assert.Equal("data-btrfs", partsArr[1].GetProperty("name").GetString());
        Assert.Equal("probe-lbl", partsArr[1].GetProperty("label").GetString());
        Assert.False(string.IsNullOrEmpty(partsArr[1].GetProperty("fsid").GetString()));

        // Register volImg and run POST /api/v1/volumes/{id}/ops/check
        var regResp = await http.PostAsJsonAsync("/api/v1/volumes/register", new { path = volImg, name = "check-vol" });
        Assert.Equal(HttpStatusCode.OK, regResp.StatusCode);
        using var regJson = JsonDocument.Parse(await regResp.Content.ReadAsStringAsync());
        string volId = regJson.RootElement.GetProperty("volumes")[0].GetProperty("id").GetString()!;

        var chkResp = await http.PostAsJsonAsync($"/api/v1/volumes/{volId}/ops/check", new { repair = false, data = true, engine = "csharp" });
        Assert.Equal(HttpStatusCode.OK, chkResp.StatusCode);
        using var chkJson = JsonDocument.Parse(await chkResp.Content.ReadAsStringAsync());
        Assert.True(chkJson.RootElement.GetProperty("ok").GetBoolean());
        Assert.Equal(0, chkJson.RootElement.GetProperty("errors").GetInt32());
        Assert.Equal(0, chkJson.RootElement.GetProperty("remaining").GetInt32());
        Assert.Contains("check: errors=0", chkJson.RootElement.GetProperty("output").GetString());
        Assert.True(chkJson.RootElement.GetProperty("durationMs").GetInt64() >= 0);

        // Mounted volume blocks ops/check with repair=true (409 VOLUME_MOUNTED)
        cp.Mounts.RegisterSimulatedMountForTest(volId, [volImg], "Y:");
        var conflictResp = await http.PostAsJsonAsync($"/api/v1/volumes/{volId}/ops/check", new { repair = true, data = true });
        Assert.Equal(HttpStatusCode.Conflict, conflictResp.StatusCode);
        using var errJson = JsonDocument.Parse(await conflictResp.Content.ReadAsStringAsync());
        Assert.Equal("VOLUME_MOUNTED", errJson.RootElement.GetProperty("code").GetString());
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void GptPartitionSlice_NativeWriteAndCheck_PassesWsl2BtrfsCheck_ZeroErrors()
    {
        string dir = TempDir("gpt_wsl_oracle");
        const long mb = 1024 * 1024;
        string gptImg = Path.Combine(dir, "gpt_disk.img");
        WriteGptDiskImage(gptImg, 72 * mb,
            ("efi-system", 1 * mb, 2 * mb),
            ("btrfs-root", 4 * mb, 64 * mb));

        using (var raw = BlockDeviceFactory.OpenRawUnpartitioned(gptImg, readOnly: false))
        using (var s2 = new PartitionSliceBlockDevice(raw, 4 * mb, 64 * mb, ownsInner: false))
        {
            var opts = MkfsOptions.Default();
            opts.Label = "wsl-gpt";
            BtrfsMkfs.Format([s2], opts);
        }

        // Write files, subvols, symlinks, xattrs, and update volume label through -part 2 slice!
        using (var devs = DeviceSet.Open(gptImg, readOnly: false, part: 2))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.Mkdir("/app", 0x1ED);
            fs.WriteFile("/app/config.json", "{\"phase\":9}"u8, 0x1A4);
            fs.Symlink("config.json", "/app/current.json");
            fs.CreateSubvolume("/@work");
            fs.WriteFile("/@work/notes.txt", "gpt-slice-ok"u8, 0x1A4);
            fs.SetVolumeLabel("wsl-gpt-v2");
            Assert.Equal(0, fs.Check(repair: false, checkData: true).Errors);
        }

        // Extract exact partition 2 slice in WSL2 and run real Linux btrfs check --readonly --check-data-csum!
        string extractedPart = Path.Combine(dir, "part2_extracted.img");
        string outTxt = RunWslBash($"""
            set -e
            dd if="{ToWslPath(gptImg)}" of="{ToWslPath(extractedPart)}" bs=1M skip=4 count=64 status=none
            btrfs check --readonly --check-data-csum "{ToWslPath(extractedPart)}"
            btrfs filesystem label "{ToWslPath(extractedPart)}"
            """);
        output.WriteLine(outTxt);
        Assert.Contains("no error found", outTxt);
        Assert.Contains("wsl-gpt-v2", outTxt);
    }
}
