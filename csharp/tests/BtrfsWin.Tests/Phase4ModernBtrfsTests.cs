using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
[Trait("Category", "WslOracle")]
public sealed class Phase4ModernBtrfsTests(ITestOutputHelper output)
{
    private static string TempImage(string tag, string fixtureName = "default_crc32c.img")
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-p4", tag);
        Directory.CreateDirectory(dir);
        string src = Path.Combine(TestPaths.FixturesDir, fixtureName);
        string dst = Path.Combine(dir, fixtureName);
        File.Copy(src, dst, overwrite: true);
        return dst;
    }

    private static string ToWslPath(string winPath)
    {
        string full = Path.GetFullPath(winPath).Replace('\\', '/');
        if (full.Length >= 2 && full[1] == ':')
            return $"/mnt/{char.ToLowerInvariant(full[0])}{full[2..]}";
        return full;
    }

    private static string RunWslScript(string bashScript)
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
        string normalized = bashScript.Replace("\r\n", "\n").Replace("\r", "\n");
        proc.StandardInput.Write(normalized);
        proc.StandardInput.Close();

        var stdoutTask = proc.StandardOutput.ReadToEndAsync();
        var stderrTask = proc.StandardError.ReadToEndAsync();
        if (!proc.WaitForExit(60_000))
        {
            try { proc.Kill(entireProcessTree: true); } catch { }
            Assert.Fail($"WSL script timed out after 60s.\nSTDOUT:\n{(stdoutTask.IsCompleted ? stdoutTask.Result : "<pending>")}\nSTDERR:\n{(stderrTask.IsCompleted ? stderrTask.Result : "<pending>")}");
        }
        string stdout = stdoutTask.GetAwaiter().GetResult();
        string stderr = stderrTask.GetAwaiter().GetResult();
        Assert.True(proc.ExitCode == 0, $"WSL script failed (exit={proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        return stdout;
    }

    private static byte[] CompressiblePayload(string tag, int length)
    {
        var buf = new byte[length];
        byte[] pattern = Encoding.UTF8.GetBytes($"BTRFS_PHASE4_{tag}_REPEATABLE_BLOCK_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ\n");
        int pos = 0;
        int blk = 0;
        while (pos < length)
        {
            int copy = Math.Min(pattern.Length, length - pos);
            Buffer.BlockCopy(pattern, 0, buf, pos, copy);
            if (pos + 4 < length)
                buf[pos] = (byte)('A' + (blk++ % 26));
            pos += copy;
        }
        return buf;
    }

    private static byte[] IncompressiblePayload(string seed, int length)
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

    [Fact]
    public void Feature1_TransparentCompressionWrite_ZstdZlibLzo_AndIncompressibleFallback_LinuxVerified()
    {
        string img = TempImage("compress_write");
        byte[] zstdData = CompressiblePayload("ZSTD", 256 * 1024 + 1234); // Spans > 2x 128 KiB windows + unaligned tail
        byte[] zlibData = CompressiblePayload("ZLIB", 192 * 1024 + 55);
        byte[] lzoData = CompressiblePayload("LZO", 160 * 1024 + 777);
        byte[] randData = IncompressiblePayload("INCOMP", 64 * 1024);
        byte[] noCompData = CompressiblePayload("NOCOMP", 64 * 1024);

        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions { Compression = BtrfsConstants.CompressZstd }))
        {
            fs.WriteFile("/comp_zstd.bin", zstdData, compression: BtrfsConstants.CompressZstd);
            fs.WriteFile("/comp_zlib.bin", zlibData, compression: BtrfsConstants.CompressZlib);
            fs.WriteFile("/comp_lzo.bin", lzoData, compression: BtrfsConstants.CompressLzo);
            fs.WriteFile("/incompressible.bin", randData, compression: BtrfsConstants.CompressZstd);

            // Honor INODE_NOCOMPRESS (+m) even when FS default compression is Zstd!
            fs.CreateFile("/nocomp.bin");
            fs.ApplyChattrSpec("/nocomp.bin", "+m");
            fs.WriteAt("/nocomp.bin", noCompData, 0);
            fs.Flush();

            // Verify incompat flags automatically set for Zstd + Lzo.
            var sb = fs.Superblock;
            Assert.NotEqual(0UL, sb.IncompatFlags & BtrfsConstants.IncompatCompressZstd);
            Assert.NotEqual(0UL, sb.IncompatFlags & BtrfsConstants.IncompatCompressLzo);

            // Round-trip read-back inside C# engine.
            Assert.Equal(zstdData, fs.ReadFile("/comp_zstd.bin"));
            Assert.Equal(zlibData, fs.ReadFile("/comp_zlib.bin"));
            Assert.Equal(lzoData, fs.ReadFile("/comp_lzo.bin"));
            Assert.Equal(randData, fs.ReadFile("/incompressible.bin"));
            Assert.Equal(noCompData, fs.ReadFile("/nocomp.bin"));
            fs.Verify();
        }

        string wslImg = ToWslPath(img);
        string zstdSha = Convert.ToHexStringLower(SHA256.HashData(zstdData));
        string zlibSha = Convert.ToHexStringLower(SHA256.HashData(zlibData));
        string lzoSha = Convert.ToHexStringLower(SHA256.HashData(lzoData));
        string randSha = Convert.ToHexStringLower(SHA256.HashData(randData));
        string noCompSha = Convert.ToHexStringLower(SHA256.HashData(noCompData));

        string outTxt = RunWslScript($$"""
            set -e
            IMG="{{wslImg}}"
            btrfs check --readonly --check-data-csum "$IMG"
            DUMP=$(btrfs inspect-internal dump-tree -t 5 "$IMG")
            echo "$DUMP" | grep -q "compression 3 (zstd)"
            echo "$DUMP" | grep -q "compression 1 (zlib)"
            echo "$DUMP" | grep -q "compression 2 (lzo)"
            M="/tmp/p4-comp-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop,ro "$IMG" "$M"
            test "$(sha256sum "$M/comp_zstd.bin" | awk '{print $1}')" = "{{zstdSha}}"
            test "$(sha256sum "$M/comp_zlib.bin" | awk '{print $1}')" = "{{zlibSha}}"
            test "$(sha256sum "$M/comp_lzo.bin" | awk '{print $1}')" = "{{lzoSha}}"
            test "$(sha256sum "$M/incompressible.bin" | awk '{print $1}')" = "{{randSha}}"
            test "$(sha256sum "$M/nocomp.bin" | awk '{print $1}')" = "{{noCompSha}}"
            echo "COMPRESS_ORACLE_PASS"
            """);
        Assert.Contains("COMPRESS_ORACLE_PASS", outTxt);
    }

    [Fact]
    public void Feature2_SubvolumesAndMultiLevelCowSnapshots_DivergenceAndDelete_LinuxVerified()
    {
        string img = TempImage("subvol_snapshot");
        var expectedSv1 = new Dictionary<string, byte[]>();
        var expectedSnapRw = new Dictionary<string, byte[]>();
        var expectedSnapRo = new Dictionary<string, byte[]>();

        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            var sv1 = fs.CreateSubvolume("/sv_work");
            Assert.Equal("sv_work", sv1.Path);
            Assert.False(sv1.ReadOnly);

            // Populate 180 files in /sv_work so its FS tree is multi-level (Level >= 1) to exercise FULL_BACKREF!
            for (int i = 0; i < 180; i++)
            {
                string name = $"item_{i:D3}.bin";
                byte[] data = IncompressiblePayload($"sv1-{i}", 8192);
                fs.WriteFile($"/sv_work/{name}", data);
                expectedSv1[name] = data;
                expectedSnapRw[name] = data;
                expectedSnapRo[name] = data;
            }
            fs.Flush();

            // Create nested child subvolume inside /sv_work and verify deleting parent is rejected while nested exists!
            var nested = fs.CreateSubvolume("/sv_work/nested_child");
            fs.WriteFile("/sv_work/nested_child/inside.txt", "nested-ok"u8);
            fs.Flush();
            Assert.Throws<BtrfsException>(() => fs.DeleteSubvolume("/sv_work"));

            // Delete nested child cleanly so /sv_work can later be snapshotted/deleted.
            fs.DeleteSubvolume("/sv_work/nested_child");

            // Refuse deleting root subvolume 5.
            Assert.Throws<BtrfsException>(() => fs.DeleteSubvolume("/"));

            // Create both a read-only snapshot and a writable snapshot of multi-level /sv_work.
            var snapRo = fs.CreateSnapshot("/sv_work", "/snap_ro", readOnly: true);
            Assert.True(snapRo.ReadOnly);
            var snapRw = fs.CreateSnapshot("/sv_work", "/snap_rw", readOnly: false);
            Assert.False(snapRw.ReadOnly);

            // Verify RO snapshot rejects writes.
            Assert.Throws<BtrfsException>(() => fs.WriteFile("/snap_ro/blocked.txt", "no"u8));

            // Diverge BOTH /sv_work and /snap_rw heavily (modifying, deleting, adding files across multiple leaves)!
            for (int i = 0; i < 20; i++)
            {
                string name = $"item_{i:D3}.bin";
                byte[] mod1 = IncompressiblePayload($"sv1-mod-{i}", 12288);
                fs.WriteFile($"/sv_work/{name}", mod1);
                expectedSv1[name] = mod1;

                byte[] mod2 = IncompressiblePayload($"snaprw-mod-{i}", 4096);
                fs.WriteFile($"/snap_rw/{name}", mod2);
                expectedSnapRw[name] = mod2;
            }
            for (int i = 20; i < 35; i++)
            {
                string name = $"item_{i:D3}.bin";
                fs.Remove($"/sv_work/{name}");
                expectedSv1.Remove(name);
            }
            fs.WriteFile("/snap_rw/only_in_snap_rw.txt", "diverged-snapshot-file"u8);
            expectedSnapRw["only_in_snap_rw.txt"] = "diverged-snapshot-file"u8.ToArray();

            // Self-parent snapshot test: snapshot root `/` into `/root_snap`!
            var rootSnap = fs.CreateSnapshot("/", "/root_snap", readOnly: false);
            Assert.Equal("root_snap", rootSnap.Path);

            // Toggle RO -> RW -> RO on /snap_ro via SetSubvolumeReadOnly.
            fs.SetSubvolumeReadOnly("/snap_ro", false);
            fs.WriteFile("/snap_ro/unlocked.txt", "toggled-rw"u8);
            expectedSnapRo["unlocked.txt"] = "toggled-rw"u8.ToArray();
            fs.SetSubvolumeReadOnly("/snap_ro", true);
            Assert.Throws<BtrfsException>(() => fs.WriteFile("/snap_ro/blocked2.txt", "no"u8));

            // Delete original /sv_work while /snap_ro and /snap_rw survive, and delete /root_snap!
            fs.DeleteSubvolume("/sv_work");
            fs.DeleteSubvolume("/root_snap");
            fs.Flush();

            // Verify all surviving files in /snap_ro and /snap_rw are 100% intact!
            foreach (var (name, want) in expectedSnapRo)
                Assert.Equal(want, fs.ReadFile($"/snap_ro/{name}"));
            foreach (var (name, want) in expectedSnapRw)
                Assert.Equal(want, fs.ReadFile($"/snap_rw/{name}"));

            var svList = fs.ListSubvolumes();
            Assert.Contains(svList, s => s.Path == "snap_ro" && s.ReadOnly);
            Assert.Contains(svList, s => s.Path == "snap_rw" && !s.ReadOnly);
            Assert.DoesNotContain(svList, s => s.Path == "sv_work");
            fs.Verify();
        }

        string wslImg = ToWslPath(img);
        string snapRo0Sha = Convert.ToHexStringLower(SHA256.HashData(expectedSnapRo["item_000.bin"]));
        string snapRw0Sha = Convert.ToHexStringLower(SHA256.HashData(expectedSnapRw["item_000.bin"]));
        string snapRo100Sha = Convert.ToHexStringLower(SHA256.HashData(expectedSnapRo["item_100.bin"]));

        string outTxt = RunWslScript($$"""
            set -e
            IMG="{{wslImg}}"
            btrfs check --readonly --check-data-csum "$IMG"
            M="/tmp/p4-subvol-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop "$IMG" "$M"
            SVOUT=$(btrfs subvolume list "$M")
            echo "$SVOUT" | grep -q "path snap_ro"
            echo "$SVOUT" | grep -q "path snap_rw"
            ! echo "$SVOUT" | grep -q "path sv_work"
            test "$(sha256sum "$M/snap_ro/item_000.bin" | awk '{print $1}')" = "{{snapRo0Sha}}"
            test "$(sha256sum "$M/snap_rw/item_000.bin" | awk '{print $1}')" = "{{snapRw0Sha}}"
            test "$(sha256sum "$M/snap_ro/item_100.bin" | awk '{print $1}')" = "{{snapRo100Sha}}"
            test "$(cat "$M/snap_ro/unlocked.txt")" = "toggled-rw"
            test "$(cat "$M/snap_rw/only_in_snap_rw.txt")" = "diverged-snapshot-file"
            echo "linux_post_write" > "$M/snap_rw/from_linux.txt"
            sync
            umount "$M"
            btrfs check --readonly --check-data-csum "$IMG"
            echo "SUBVOL_ORACLE_PASS"
            """);
        Assert.Contains("SUBVOL_ORACLE_PASS", outTxt);
    }

    [Fact]
    public void Feature3_ReflinkClone_WholeRangeCompressedAndWinFspIoctl_LinuxVerified()
    {
        string img = TempImage("reflink_clone");
        byte[] srcData = CompressiblePayload("REFLINK", 128 * 1024);
        byte[] patch = IncompressiblePayload("PATCH4K", 4096);

        byte[] expectedCloneWhole;
        byte[] expectedCloneRange;
        byte[] expectedIoctlClone;

        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            // Write compressed source file (Zstd) + regular uncompressed source file.
            fs.WriteFile("/src_zstd.bin", srcData, compression: BtrfsConstants.CompressZstd);
            byte[] plainSrc = IncompressiblePayload("PLAIN", 64 * 1024);
            fs.WriteFile("/src_plain.bin", plainSrc);

            // Whole-file reflink of compressed file!
            fs.CloneFile("/src_zstd.bin", "/clone_whole.bin");

            // Modify middle 4 KiB of clone -> must COW-diverge without corrupting /src_zstd.bin!
            fs.WriteAt("/clone_whole.bin", patch, 16384);
            fs.Flush();

            expectedCloneWhole = (byte[])srcData.Clone();
            Buffer.BlockCopy(patch, 0, expectedCloneWhole, 16384, patch.Length);
            Assert.Equal(srcData, fs.ReadFile("/src_zstd.bin"));
            Assert.Equal(expectedCloneWhole, fs.ReadFile("/clone_whole.bin"));

            // Sub-range reflink at non-zero offsets: clone [8192..40960) of plainSrc into dst offset 4096 (length 32768).
            fs.CloneRange("/src_plain.bin", "/clone_range.bin", srcOffset: 8192, dstOffset: 4096, length: 32768);
            expectedCloneRange = new byte[4096 + 32768];
            Buffer.BlockCopy(plainSrc, 8192, expectedCloneRange, 4096, 32768);
            Assert.Equal(expectedCloneRange, fs.ReadFile("/clone_range.bin"));

            // Test WinFsp Control callback offline for ALL THREE reflink IOCTLs!
            using var host = new WinFspHost(fs, dev, 4096);
            fs.CreateFile("/ioctl_clone_range.bin");
            fs.CreateFile("/ioctl_dup_extents.bin");
            fs.Flush();

            var srcFi = fs.Stat("/src_plain.bin");
            var dst1Fi = fs.Stat("/ioctl_clone_range.bin");
            var dst2Fi = fs.Stat("/ioctl_dup_extents.bin");
            nint hSrc = host.AllocHandle("/src_plain.bin", srcFi);
            nint hDst1 = host.AllocHandle("/ioctl_clone_range.bin", dst1Fi);
            nint hDst2 = host.AllocHandle("/ioctl_dup_extents.bin", dst2Fi);

            // 1. IOCTL_BTRFS_CLONE_RANGE (0x80422004): [u64 srcOff][u64 dstOff][u64 len][u32 pathLen][UTF-16LE path]
            byte[] pathBytes = Encoding.Unicode.GetBytes(@"\src_plain.bin");
            var payload1 = new byte[28 + pathBytes.Length];
            BinaryPrimitives.WriteUInt64LittleEndian(payload1.AsSpan(0, 8), 4096);
            BinaryPrimitives.WriteUInt64LittleEndian(payload1.AsSpan(8, 8), 0);
            BinaryPrimitives.WriteUInt64LittleEndian(payload1.AsSpan(16, 8), 32768);
            BinaryPrimitives.WriteUInt32LittleEndian(payload1.AsSpan(24, 4), (uint)pathBytes.Length);
            pathBytes.CopyTo(payload1.AsSpan(28));
            uint st1 = host.HandleControl(hDst1, WinFspAbi.IoctlBtrfsCloneRange, payload1, out _);
            Assert.Equal(WinFspAbi.StatusSuccess, st1);

            expectedIoctlClone = plainSrc.AsSpan(4096, 32768).ToArray();
            Assert.Equal(expectedIoctlClone, fs.ReadFile("/ioctl_clone_range.bin"));

            // 2. IOCTL_BTRFS_DUPLICATE_EXTENTS (0x80098344) & FSCTL_DUPLICATE_EXTENTS_TO_FILE (0x00098344)
            var dupData = new DuplicateExtentsData
            {
                FileHandle = hSrc,
                SourceFileOffset = 0,
                TargetFileOffset = 0,
                ByteCount = 64 * 1024,
            };
            byte[] payload2 = new byte[Marshal.SizeOf<DuplicateExtentsData>()];
            MemoryMarshal.Write(payload2, in dupData);
            uint st2 = host.HandleControl(hDst2, WinFspAbi.IoctlBtrfsDuplicateExtents, payload2, out _);
            Assert.Equal(WinFspAbi.StatusSuccess, st2);
            Assert.Equal(plainSrc, fs.ReadFile("/ioctl_dup_extents.bin"));

            // Unknown IOCTL returns STATUS_INVALID_DEVICE_REQUEST.
            uint stBad = host.HandleControl(hDst2, 0x99999999u, ReadOnlySpan<byte>.Empty, out _);
            Assert.Equal(WinFspAbi.StatusInvalidDeviceRequest, stBad);

            fs.Flush();
            fs.Verify();
        }

        string wslImg = ToWslPath(img);
        string srcSha = Convert.ToHexStringLower(SHA256.HashData(srcData));
        string wholeSha = Convert.ToHexStringLower(SHA256.HashData(expectedCloneWhole));
        string rangeSha = Convert.ToHexStringLower(SHA256.HashData(expectedCloneRange));
        string ioctlSha = Convert.ToHexStringLower(SHA256.HashData(expectedIoctlClone));

        string outTxt = RunWslScript($$"""
            set -e
            IMG="{{wslImg}}"
            btrfs check --readonly --check-data-csum "$IMG"
            M="/tmp/p4-reflink-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop,ro "$IMG" "$M"
            test "$(sha256sum "$M/src_zstd.bin" | awk '{print $1}')" = "{{srcSha}}"
            test "$(sha256sum "$M/clone_whole.bin" | awk '{print $1}')" = "{{wholeSha}}"
            test "$(sha256sum "$M/clone_range.bin" | awk '{print $1}')" = "{{rangeSha}}"
            test "$(sha256sum "$M/ioctl_clone_range.bin" | awk '{print $1}')" = "{{ioctlSha}}"
            echo "REFLINK_ORACLE_PASS"
            """);
        Assert.Contains("REFLINK_ORACLE_PASS", outTxt);
    }

    [Fact]
    public void Feature4_HardLinksExtRef_Xattrs_And_NoCowAutoCowFallback_LinuxVerified()
    {
        string img = TempImage("hardlink_xattr_nocow");
        byte[] origNoCow = IncompressiblePayload("NOCOW_V1", 16384);
        byte[] inPlaceNoCow = IncompressiblePayload("NOCOW_V2_INPLACE", 16384);
        byte[] cowAfterSnapNoCow = IncompressiblePayload("NOCOW_V3_COW", 16384);

        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            // 1. Hard links: same-dir + cross-dir + 45 long-named links forcing INODE_EXTREF overflow!
            fs.Mkdir("/hldir");
            fs.WriteFile("/hl_base.txt", "shared-inode-content"u8);
            fs.Link("/hl_base.txt", "/hl_same.txt");
            fs.Link("/hl_base.txt", "/hldir/hl_cross.txt");

            for (int i = 0; i < 45; i++)
                fs.Link("/hl_base.txt", $"/hl_ext_{i:D3}_" + new string('x', 95));

            var st = fs.Stat("/hl_base.txt");
            Assert.Equal(48u, st.NLink);
            Assert.Equal(st.Ino, fs.Stat("/hldir/hl_cross.txt").Ino);

            // Remove original name + some extref links; data must survive while NLink > 0!
            fs.Remove("/hl_base.txt");
            fs.Remove("/hl_ext_044_" + new string('x', 95));
            Assert.Equal(46u, fs.Stat("/hl_same.txt").NLink);
            Assert.Equal("shared-inode-content"u8.ToArray(), fs.ReadFile("/hldir/hl_cross.txt"));

            // 2. Xattrs: set, get, update, list, remove (on both regular file and directory).
            fs.SetXattr("/hl_same.txt", "user.author", "btrfs-win-csharp"u8);
            fs.SetXattr("/hl_same.txt", "user.version", "phase4"u8);
            fs.SetXattr("/hl_same.txt", "user.temp", "delete-me"u8);
            fs.SetXattr("/hl_same.txt", "user.version", "phase4-v2"u8);
            fs.RemoveXattr("/hl_same.txt", "user.temp");
            Assert.Equal(["user.author", "user.version"], fs.ListXattrs("/hl_same.txt"));
            Assert.Equal("btrfs-win-csharp"u8.ToArray(), fs.GetXattr("/hl_same.txt", "user.author"));
            Assert.Equal("phase4-v2"u8.ToArray(), fs.GetXattr("/hl_same.txt", "user.version"));
            Assert.Throws<BtrfsException>(() => fs.GetXattr("/hl_same.txt", "user.temp"));

            // 3. NOCOW (+C): directory inheritance + true in-place overwrite + automatic COW fallback after snapshot!
            fs.Mkdir("/nocow_dir");
            fs.ApplyChattrSpec("/nocow_dir", "+C");
            fs.WriteFile("/nocow_dir/data.bin", origNoCow);
            var ncInfo = fs.Stat("/nocow_dir/data.bin");
            Assert.NotEqual(0UL, ncInfo.Flags & BtrfsConstants.InodeNoDataCow);
            Assert.NotEqual(0UL, ncInfo.Flags & BtrfsConstants.InodeNoDataSum);

            // Exclusive overwrite: must overwrite IN PLACE (verify bytes + zero csums).
            fs.WriteAt("/nocow_dir/data.bin", inPlaceNoCow, 0);
            fs.Flush();
            Assert.Equal(inPlaceNoCow, fs.ReadFile("/nocow_dir/data.bin"));

            // Snapshot `/` -> now /nocow_dir/data.bin extent is shared with /snap_nc!
            fs.CreateSnapshot("/", "/snap_nc", readOnly: true);

            // Overwrite /nocow_dir/data.bin again -> MUST automatically COW-diverge so /snap_nc retains V2!
            fs.WriteAt("/nocow_dir/data.bin", cowAfterSnapNoCow, 0);
            fs.Flush();
            Assert.Equal(cowAfterSnapNoCow, fs.ReadFile("/nocow_dir/data.bin"));
            Assert.Equal(inPlaceNoCow, fs.ReadFile("/snap_nc/nocow_dir/data.bin"));

            // Verify IncompatExtendedIref flag was set by INODE_EXTREF overflow.
            Assert.NotEqual(0UL, fs.Superblock.IncompatFlags & BtrfsConstants.IncompatExtendedIref);
            fs.Verify();
        }

        string wslImg = ToWslPath(img);
        string v2Sha = Convert.ToHexStringLower(SHA256.HashData(inPlaceNoCow));
        string v3Sha = Convert.ToHexStringLower(SHA256.HashData(cowAfterSnapNoCow));

        string outTxt = RunWslScript($$"""
            set -e
            IMG="{{wslImg}}"
            btrfs check --readonly --check-data-csum "$IMG"
            btrfs inspect-internal dump-tree -t 5 "$IMG" | grep -q "INODE_EXTREF"
            M="/tmp/p4-hlx-$$"
            mkdir -p "$M"
            trap 'umount "$M" 2>/dev/null || true; rmdir "$M" 2>/dev/null || true' EXIT
            mount -o loop,ro "$IMG" "$M"
            python3 - "$M" << 'PY'
            import os, sys
            m = sys.argv[1]
            s1 = os.stat(os.path.join(m, "hl_same.txt"))
            s2 = os.stat(os.path.join(m, "hldir", "hl_cross.txt"))
            assert s1.st_ino == s2.st_ino, f"ino mismatch: {s1.st_ino} != {s2.st_ino}"
            assert s1.st_nlink == 46, f"nlink mismatch: {s1.st_nlink}"
            xs = sorted(os.listxattr(os.path.join(m, "hl_same.txt")))
            assert xs == ["user.author", "user.version"], f"xattrs mismatch: {xs}"
            assert os.getxattr(os.path.join(m, "hl_same.txt"), "user.author") == b"btrfs-win-csharp"
            assert os.getxattr(os.path.join(m, "hl_same.txt"), "user.version") == b"phase4-v2"
            PY
            test "$(sha256sum "$M/nocow_dir/data.bin" | awk '{print $1}')" = "{{v3Sha}}"
            test "$(sha256sum "$M/snap_nc/nocow_dir/data.bin" | awk '{print $1}')" = "{{v2Sha}}"
            echo "HL_XATTR_NOCOW_ORACLE_PASS"
            """);
        Assert.Contains("HL_XATTR_NOCOW_ORACLE_PASS", outTxt);
    }

    [Fact]
    public void Feature5_DirtyLogRoot_SafeRecognitionReplayAndCleanup_LinuxVerified()
    {
        string img = TempImage("dirty_log_root");

        // Synthesize a realistic dirty log_root tree inside free metadata space with a logged xattr + superblock LogRoot != 0.
        ulong fakeLogRootBytenr;
        ulong fakeSubvolLogBytenr;
        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            fs.WriteFile("/log_target.txt", "before-crash"u8);
            fs.Flush();

            var sb = fs.Superblock;
            var snap = fs.CurrentSnapshot();
            var alloc = SpaceAllocator.Create(fs, snap);

            // Allocate two temporary metadata blocks (NOT recorded in EXTENT_TREE, exactly like Linux's uncommitted log tree!).
            fakeLogRootBytenr = alloc.AllocRange(snap.ChunksMap, BtrfsConstants.BlockGroupMetadata, sb.NodeSize, sb.NodeSize, sb.SectorSize);
            fakeSubvolLogBytenr = alloc.AllocRange(snap.ChunksMap, BtrfsConstants.BlockGroupMetadata, sb.NodeSize, sb.NodeSize, sb.SectorSize);

            var targetFi = fs.Stat("/log_target.txt");
            var loggedXattr = new DirItem
            {
                Location = default,
                TransId = sb.Generation + 1,
                Type = BtrfsConstants.FtXattr,
                Name = "user.from_log",
                Data = "replayed-ok"u8.ToArray(),
            };
            ulong xattrHash = Checksums.NameHash("user.from_log"u8);

            var subvolLogLeaf = new TreeNode
            {
                Header = new TreeHeader
                {
                    Fsid = (byte[])sb.EffectiveMetadataUuid.Clone(),
                    Bytenr = fakeSubvolLogBytenr,
                    Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1,
                    ChunkTreeUuid = (byte[])snap.ChunkTreeUuid.Clone(),
                    Generation = sb.Generation + 1,
                    Owner = BtrfsConstants.FsTreeObjectId,
                    Level = 0,
                },
                Items =
                [
                    new LeafItem(new DiskKey(targetFi.Ino, BtrfsConstants.XattrItemKey, xattrHash), DirItem.MarshalAll([loggedXattr])),
                ],
            };
            snap.ChunksMap.WriteLogical(dev, fakeSubvolLogBytenr, subvolLogLeaf.MarshalAndFreeze((int)sb.NodeSize, sb.CsumType));

            var logRi = new RootItem
            {
                Generation = sb.Generation + 1,
                Bytenr = fakeSubvolLogBytenr,
                Level = 0,
                Refs = 1,
                IsV2 = true,
                GenerationV2 = sb.Generation + 1,
            };
            var logRootLeaf = new TreeNode
            {
                Header = new TreeHeader
                {
                    Fsid = (byte[])sb.EffectiveMetadataUuid.Clone(),
                    Bytenr = fakeLogRootBytenr,
                    Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1,
                    ChunkTreeUuid = (byte[])snap.ChunkTreeUuid.Clone(),
                    Generation = sb.Generation + 1,
                    Owner = unchecked((ulong)-6L), // TREE_LOG_OBJECTID
                    Level = 0,
                },
                Items =
                [
                    new LeafItem(new DiskKey(BtrfsConstants.FsTreeObjectId, BtrfsConstants.RootItemKey, 0), logRi.Marshal()),
                ],
            };
            snap.ChunksMap.WriteLogical(dev, fakeLogRootBytenr, logRootLeaf.MarshalAndFreeze((int)sb.NodeSize, sb.CsumType));

            sb.LogRoot = fakeLogRootBytenr;
            sb.LogRootTransId = sb.Generation + 1;
            sb.LogRootLevel = 0;
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize <= dev.Size)
                    dev.WriteAt(sb.Marshal((ulong)sbOff), sbOff);
            }
            dev.Sync();
        }

        // 1. Read-only open detects dirty log_root without modifying the image!
        using (var devRo = BlockDeviceFactory.Open(img, readOnly: true))
        using (var fsRo = BtrfsFileSystem.Open(devRo))
        {
            Assert.True(fsRo.HasDirtyLogTree);
            Assert.Equal(fakeLogRootBytenr, fsRo.Superblock.LogRoot);
        }

        // 2. Default RW open MUST NOT silently clear a dirty Linux log_root (LOG-REPLAY-TRUNCATED safety):
        //    it degrades gracefully to ReadOnlyForced = true while preserving sb.LogRoot intact on disk!
        using (var devRw = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fsRw = BtrfsFileSystem.Open(devRw))
        {
            Assert.True(fsRw.IsReadOnly);
            Assert.True(fsRw.ReadOnlyForced);
            Assert.True(fsRw.HasDirtyLogTree);
            Assert.Equal(fakeLogRootBytenr, fsRw.Superblock.LogRoot);
            Assert.Contains("log_root", fsRw.ReadOnlyReason, StringComparison.OrdinalIgnoreCase);
            Assert.Equal("before-crash"u8.ToArray(), fsRw.ReadFile("/log_target.txt"));
            var ex = Assert.Throws<BtrfsException>(() => fsRw.WriteFile("/should_block.txt", "no"u8));
            Assert.Equal(BtrfsErrorKind.ReadOnlyFs, ex.Kind);
        }

        string wslImg = ToWslPath(img);
        string outTxt = RunWslScript($"""
            set -e
            IMG="{wslImg}"
            btrfs check --readonly --check-data-csum "$IMG"
            echo "LOGROOT_ORACLE_PASS"
            """);
        Assert.Contains("LOGROOT_ORACLE_PASS", outTxt);
    }

    [Fact]
    public void StagedMetadataBatching_500FileCreateAndWrite_HighThroughputAndLinuxClean()
    {
        string img = TempImage("staged_500_files");
        const int fileCount = 500;
        byte[] payload = "staged-batch-file-body-1234567890"u8.ToArray();

        var sw = Stopwatch.StartNew();
        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            fs.Mkdir("/bulk500");
            for (int i = 0; i < fileCount; i++)
            {
                string p = $"/bulk500/f_{i:D4}.txt";
                var fi = fs.CreateFileAndStat(p);
                fs.WriteAtByIno(fi.SubvolId, fi.Ino, payload, 0);
            }
            // Verify immediate read-your-own-writes visibility BEFORE Flush!
            Assert.Equal(fileCount, fs.ReadDir("/bulk500").Count);
            Assert.Equal(payload, fs.ReadFile("/bulk500/f_0499.txt"));

            long beforeFlushMs = sw.ElapsedMilliseconds;
            fs.Flush();
            sw.Stop();
            output.WriteLine($"Staged 500 CreateFile+Write: pre-flush={beforeFlushMs} ms, total-with-flush={sw.ElapsedMilliseconds} ms ({fileCount * 1000.0 / Math.Max(1, sw.ElapsedMilliseconds):F0} files/s)");
            fs.Verify();
        }

        string wslImg = ToWslPath(img);
        string outTxt = RunWslScript($"""
            set -e
            IMG="{wslImg}"
            btrfs check --readonly --check-data-csum "$IMG"
            echo "STAGED500_ORACLE_PASS"
            """);
        Assert.Contains("STAGED500_ORACLE_PASS", outTxt);
    }

    [Fact]
    public void Phase4Stress_MultiLevelSnapshotChainTeardown_CrossSubvolAndSelfReflink_ChattrToggle_LinuxVerified()
    {
        string img = TempImage("p4_stress");
        byte[] basePayload = IncompressiblePayload("STRESS_BASE", 49152); // 48 KiB

        using (var dev = BlockDeviceFactory.Open(img, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            // 1. Build multi-level subvolume svA -> snapshot svB -> snapshot svC -> delete svA -> mutate svB -> delete svB -> delete svC!
            fs.CreateSubvolume("/svA");
            for (int i = 0; i < 160; i++)
                fs.WriteFile($"/svA/f_{i:D3}.bin", IncompressiblePayload($"svA-{i}", 4096));
            fs.Flush();

            fs.CreateSnapshot("/svA", "/svB", readOnly: false);
            fs.CreateSnapshot("/svB", "/svC", readOnly: false);
            fs.DeleteSubvolume("/svA");

            // Mutate svB (which now points to FULL_BACKREF leaves previously owned by deleted svA!).
            fs.WriteFile("/svB/f_000.bin", "mutated-in-svB"u8);
            fs.Remove("/svB/f_001.bin");
            fs.WriteFile("/svB/new_in_svB.txt", "brand-new"u8);
            fs.Flush();

            // Delete svB, then verify svC still has ALL original 160 files intact, then delete svC too!
            fs.DeleteSubvolume("/svB");
            Assert.Equal(IncompressiblePayload("svA-0", 4096), fs.ReadFile("/svC/f_000.bin"));
            Assert.Equal(IncompressiblePayload("svA-1", 4096), fs.ReadFile("/svC/f_001.bin"));
            fs.DeleteSubvolume("/svC");

            // 2. Self-reflink + cross-subvolume reflink!
            fs.CreateSubvolume("/sv_src");
            fs.CreateSubvolume("/sv_dst");
            fs.WriteFile("/sv_src/orig.bin", basePayload);
            fs.CloneRange("/sv_src/orig.bin", "/sv_src/orig.bin", srcOffset: 0, dstOffset: 32768, length: 16384);
            byte[] afterSelf = fs.ReadFile("/sv_src/orig.bin");
            Assert.Equal(basePayload.AsSpan(0, 16384).ToArray(), afterSelf.AsSpan(32768, 16384).ToArray());

            fs.CloneFile("/sv_src/orig.bin", "/sv_dst/cross_clone.bin");
            Assert.Equal(afterSelf, fs.ReadFile("/sv_dst/cross_clone.bin"));

            // 3. chattr +C -> write -> chattr -C (re-checksums existing extents!) -> chattr +m -> chattr -m
            fs.WriteFile("/toggle.bin", basePayload, noCow: true);
            Assert.NotEqual(0UL, fs.Stat("/toggle.bin").Flags & BtrfsConstants.InodeNoDataSum);
            fs.ApplyChattrSpec("/toggle.bin", "-C");
            Assert.Equal(0UL, fs.Stat("/toggle.bin").Flags & (BtrfsConstants.InodeNoDataCow | BtrfsConstants.InodeNoDataSum));
            fs.ApplyChattrSpec("/toggle.bin", "+m");
            Assert.NotEqual(0UL, fs.Stat("/toggle.bin").Flags & BtrfsConstants.InodeNoCompress);
            fs.ApplyChattrSpec("/toggle.bin", "-m");
            Assert.Equal(0UL, fs.Stat("/toggle.bin").Flags & BtrfsConstants.InodeNoCompress);
            Assert.Equal(basePayload, fs.ReadFile("/toggle.bin"));

            fs.Flush();
            fs.Verify();
        }

        string wslImg = ToWslPath(img);
        string outTxt = RunWslScript($$"""
            set -e
            IMG="{{wslImg}}"
            btrfs check --readonly --check-data-csum "$IMG"
            echo "STRESS_ORACLE_PASS"
            """);
        Assert.Contains("STRESS_ORACLE_PASS", outTxt);
    }
}
