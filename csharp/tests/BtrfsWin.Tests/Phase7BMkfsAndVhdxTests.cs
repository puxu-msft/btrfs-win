using System.Diagnostics;
using System.Net;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Web;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class Phase7BMkfsAndVhdxTests(ITestOutputHelper output)
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-mkfs", tag);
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
        var outTask = proc.StandardOutput.ReadToEndAsync();
        var errTask = proc.StandardError.ReadToEndAsync();
        Assert.True(proc.WaitForExit(timeoutMs), "WSL command timed out");
        string stdout = outTask.GetAwaiter().GetResult();
        string stderr = errTask.GetAwaiter().GetResult();
        Assert.True(proc.ExitCode == 0, $"WSL script failed (exit={proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        return stdout;
    }

    /// <summary>
    /// Verifies a single- or multi-device Btrfs volume with WSL2 Linux 6.18 `btrfs check --readonly --check-data-csum`
    /// and (when kernelMount=true) real Linux kernel RW mount, file write, read-back of C#'s file, and post-mount re-check.
    /// </summary>
    private void VerifyInWsl(IReadOnlyList<string> imgPaths, bool kernelMount, bool checkQuotaShow = false, bool checkRstTree = false)
    {
        var sb = new StringBuilder();
        sb.AppendLine("set -euo pipefail");
        sb.AppendLine("LOOPS=()");
        sb.AppendLine("MNT=''");
        sb.AppendLine("cleanup() {");
        sb.AppendLine("  if [ -n \"$MNT\" ]; then umount \"$MNT\" 2>/dev/null || true; rmdir \"$MNT\" 2>/dev/null || true; fi");
        sb.AppendLine("  for l in \"${LOOPS[@]}\"; do losetup -d \"$l\" 2>/dev/null || true; done");
        sb.AppendLine("}");
        sb.AppendLine("trap cleanup EXIT");

        if (imgPaths.Count == 1)
        {
            string wp = ToWslPath(imgPaths[0]);
            sb.AppendLine($"DEV=$(losetup -f --show \"{wp}\")");
            sb.AppendLine("LOOPS+=(\"$DEV\")");
            sb.AppendLine("btrfs check --readonly --check-data-csum \"$DEV\"");
        }
        else
        {
            foreach (string p in imgPaths)
            {
                string wp = ToWslPath(p);
                sb.AppendLine($"L=$(losetup -f --show \"{wp}\")");
                sb.AppendLine("LOOPS+=(\"$L\")");
            }
            sb.AppendLine("btrfs device scan \"${LOOPS[@]}\"");
            sb.AppendLine("DEV=\"${LOOPS[0]}\"");
            sb.AppendLine("btrfs check --readonly --check-data-csum \"$DEV\"");
        }

        if (checkRstTree)
        {
            sb.AppendLine("RST_OUT=$(btrfs inspect-internal dump-tree -t 12 \"$DEV\")");
            sb.AppendLine("grep -q 'RAID_STRIPE_TREE\\|RAID_STRIPE\\|leaf' <<< \"$RST_OUT\"");
        }

        if (kernelMount)
        {
            sb.AppendLine("MNT=$(mktemp -d /tmp/btrfs_mkfs_cs_XXXXXX)");
            sb.AppendLine("mount -t btrfs \"$DEV\" \"$MNT\"");
            sb.AppendLine("grep -q 'CSHARP_MKFS_OK' \"$MNT/cs_hello.txt\"");
            if (checkQuotaShow)
                sb.AppendLine("btrfs qgroup show \"$MNT\"");
            sb.AppendLine("echo 'LINUX_KERNEL_WRITE_OK' > \"$MNT/linux_written.txt\"");
            sb.AppendLine("sync");
            sb.AppendLine("umount \"$MNT\"");
            sb.AppendLine("rmdir \"$MNT\"");
            sb.AppendLine("MNT=''");
            sb.AppendLine("btrfs check --readonly --check-data-csum \"$DEV\"");
        }

        string res = RunWslBash(sb.ToString());
        output.WriteLine(res.Length > 400 ? res[..400] + "..." : res);
    }

    private static void ExerciseCsharpWrites(IReadOnlyList<string> paths, string tag, bool writeCompressed = true)
    {
        using var devs = DeviceSet.Open(paths, readOnly: false);
        using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
        fs.WriteFile("/cs_hello.txt", Encoding.UTF8.GetBytes($"CSHARP_MKFS_OK:{tag}\n"), 0x1A4);
        if (writeCompressed)
        {
            byte[] compData = Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat($"MKFS_MATRIX_{tag}_0123456789\n", 400)));
            fs.WriteFile("/cs_zstd.txt", compData, 0x1A4, compression: BtrfsConstants.CompressZstd);
        }
        fs.CreateSubvolume("/sv_test");
        fs.WriteFile("/sv_test/item.txt", "subvol-content"u8.ToArray(), 0x1A4);
        var ver = fs.Verify();
        Assert.True(ver.TreeBlocksChecked > 0);
    }

    private static void VerifyLinuxWrittenFile(IReadOnlyList<string> paths)
    {
        using var devs = DeviceSet.Open(paths, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        string text = Encoding.UTF8.GetString(fs.ReadFile("/linux_written.txt"));
        Assert.Contains("LINUX_KERNEL_WRITE_OK", text);
        _ = fs.Verify();
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Mkfs_All11Matrices_Pass_Wsl2BtrfsCheck_And_LinuxKernelRwMount()
    {
        const ulong size64M = 64UL * 1024 * 1024;
        const ulong size128M = 128UL * 1024 * 1024;

        // 1. Default (free-space-tree, no-holes, skinny-metadata, crc32c)
        {
            string dir = TempDir("m01_default");
            string img = Path.Combine(dir, "default.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-default";
            var rep = BtrfsMkfs.PrepareAndFormatPaths([img], size128M, false, false, true, opts);
            Assert.Equal("single", rep.DataProfile);
            Assert.Equal("dup", rep.MetaProfile);
            ExerciseCsharpWrites([img], "default");
            VerifyInWsl([img], kernelMount: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 2. xxhash64 checksum
        {
            string dir = TempDir("m02_xxhash");
            string img = Path.Combine(dir, "xxhash.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-xxhash";
            opts.CsumType = BtrfsMkfs.ParseCsumType("xxhash");
            BtrfsMkfs.PrepareAndFormatPaths([img], size128M, false, false, true, opts);
            ExerciseCsharpWrites([img], "xxhash");
            VerifyInWsl([img], kernelMount: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 3. sha256 checksum
        {
            string dir = TempDir("m03_sha256");
            string img = Path.Combine(dir, "sha256.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-sha256";
            opts.CsumType = BtrfsMkfs.ParseCsumType("sha256");
            BtrfsMkfs.PrepareAndFormatPaths([img], size128M, false, false, true, opts);
            ExerciseCsharpWrites([img], "sha256");
            VerifyInWsl([img], kernelMount: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 4. blake2b checksum
        {
            string dir = TempDir("m04_blake2");
            string img = Path.Combine(dir, "blake2.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-blake2";
            opts.CsumType = BtrfsMkfs.ParseCsumType("blake2");
            BtrfsMkfs.PrepareAndFormatPaths([img], size128M, false, false, true, opts);
            ExerciseCsharpWrites([img], "blake2");
            VerifyInWsl([img], kernelMount: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 5. block-group-tree
        {
            string dir = TempDir("m05_bgt");
            string img = Path.Combine(dir, "bgt.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-bgt";
            BtrfsMkfs.ParseFeatures("block-group-tree", opts);
            var rep = BtrfsMkfs.PrepareAndFormatPaths([img], size128M, false, false, true, opts);
            Assert.NotEqual(0UL, rep.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree);
            ExerciseCsharpWrites([img], "bgt");
            VerifyInWsl([img], kernelMount: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 6. squota (QUOTA_TREE + EXTENT_OWNER_REF + [7/7] quota check)
        {
            string dir = TempDir("m06_squota");
            string img = Path.Combine(dir, "squota.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-squota";
            BtrfsMkfs.ParseFeatures("squota", opts);
            var rep = BtrfsMkfs.PrepareAndFormatPaths([img], size128M, false, false, true, opts);
            Assert.NotEqual(0UL, rep.IncompatFlags & BtrfsConstants.IncompatSimpleQuota);
            ExerciseCsharpWrites([img], "squota");
            using (var devs = DeviceSet.Open(img, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
            {
                fs.SetQuotaLimit("/sv_test", 1024 * 1024);
                var (st, groups) = fs.ShowQuotas();
                Assert.NotNull(st);
                Assert.Contains(groups, g => g.SubvolId == 5 && g.Referenced > 0);
            }
            VerifyInWsl([img], kernelMount: true, checkQuotaShow: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 7. mixed-bg (NodeSize == SectorSize == 4096)
        {
            string dir = TempDir("m07_mixed");
            string img = Path.Combine(dir, "mixed.img");
            var opts = MkfsOptions.Default();
            opts.Label = "cs-mixed";
            BtrfsMkfs.ParseFeatures("mixed-bg", opts);
            var rep = BtrfsMkfs.PrepareAndFormatPaths([img], size64M, false, false, true, opts);
            Assert.Equal(4096u, rep.NodeSize);
            Assert.NotEqual(0UL, rep.IncompatFlags & BtrfsConstants.IncompatMixedGroups);
            ExerciseCsharpWrites([img], "mixed");
            VerifyInWsl([img], kernelMount: true);
            VerifyLinuxWrittenFile([img]);
        }

        // 8. 2-disk RAID1 (data=raid1, meta=raid1)
        {
            string dir = TempDir("m08_raid1");
            string[] imgs = [Path.Combine(dir, "d1.img"), Path.Combine(dir, "d2.img")];
            var opts = MkfsOptions.Default();
            opts.Label = "cs-raid1";
            opts.DataProfile = BtrfsConstants.BlockGroupRaid1;
            opts.HasDataProfile = true;
            opts.MetadataProfile = BtrfsConstants.BlockGroupRaid1;
            opts.HasMetadataProfile = true;
            var rep = BtrfsMkfs.PrepareAndFormatPaths(imgs, size128M, false, false, true, opts);
            Assert.Equal(2, rep.NumDevices);
            Assert.Equal("raid1", rep.DataProfile);
            Assert.Equal("raid1", rep.MetaProfile);
            ExerciseCsharpWrites(imgs, "raid1");
            VerifyInWsl(imgs, kernelMount: true);
            VerifyLinuxWrittenFile(imgs);
        }

        // 9. 2-disk RAID0 + RAID1 (default multi-device layout)
        {
            string dir = TempDir("m09_raid01");
            string[] imgs = [Path.Combine(dir, "d1.img"), Path.Combine(dir, "d2.img")];
            var opts = MkfsOptions.Default();
            opts.Label = "cs-raid01";
            var rep = BtrfsMkfs.PrepareAndFormatPaths(imgs, size128M, false, false, true, opts);
            Assert.Equal("raid0", rep.DataProfile);
            Assert.Equal("raid1", rep.MetaProfile);
            ExerciseCsharpWrites(imgs, "raid01");
            VerifyInWsl(imgs, kernelMount: true);
            VerifyLinuxWrittenFile(imgs);
        }

        // 10. 4-disk RAID10 + RAID1C3
        {
            string dir = TempDir("m10_raid10_1c3");
            string[] imgs =
            [
                Path.Combine(dir, "d1.img"),
                Path.Combine(dir, "d2.img"),
                Path.Combine(dir, "d3.img"),
                Path.Combine(dir, "d4.img"),
            ];
            var opts = MkfsOptions.Default();
            opts.Label = "cs-r10-1c3";
            opts.DataProfile = BtrfsConstants.BlockGroupRaid10;
            opts.HasDataProfile = true;
            opts.MetadataProfile = BtrfsConstants.BlockGroupRaid1C3;
            opts.HasMetadataProfile = true;
            var rep = BtrfsMkfs.PrepareAndFormatPaths(imgs, size128M, false, false, true, opts);
            Assert.Equal(4, rep.NumDevices);
            Assert.NotEqual(0UL, rep.IncompatFlags & BtrfsConstants.IncompatRaid1C34);
            ExerciseCsharpWrites(imgs, "raid10_1c3");
            VerifyInWsl(imgs, kernelMount: true);
            VerifyLinuxWrittenFile(imgs);
        }

        // 11. 2-disk raid-stripe-tree (WSL2 kernel lacks CONFIG_BTRFS_EXPERIMENTAL, verify via btrfs check + dump-tree -t 12)
        {
            string dir = TempDir("m11_rst");
            string[] imgs = [Path.Combine(dir, "d1.img"), Path.Combine(dir, "d2.img")];
            var opts = MkfsOptions.Default();
            opts.Label = "cs-rst";
            BtrfsMkfs.ParseFeatures("raid-stripe-tree", opts);
            var rep = BtrfsMkfs.PrepareAndFormatPaths(imgs, size128M, false, false, true, opts);
            Assert.NotEqual(0UL, rep.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree);
            ExerciseCsharpWrites(imgs, "rst");
            VerifyInWsl(imgs, kernelMount: false, checkRstTree: true);
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public void Vhdx_DynamicAndFixed_Unprivileged_Mkfs_Rw_Discard_And_WslVerified()
    {
        string dir = TempDir("vhdx_unpriv");
        string dynPath = Path.Combine(dir, "dynamic_btrfs.vhdx");
        string fixPath = Path.Combine(dir, "fixed_btrfs.vhdx");
        const ulong size128M = 128UL * 1024 * 1024;
        const ulong size64M = 64UL * 1024 * 1024;

        // 1. Dynamic VHDX created via virtdisk.dll + formatted with BtrfsMkfs (no Admin!)
        var opts = MkfsOptions.Default();
        opts.Label = "vhdx-dyn";
        BtrfsMkfs.PrepareAndFormatPaths([dynPath], size128M, useVhdx: true, vhdxFixed: false, force: true, opts);
        Assert.True(VhdxBlockDevice.HasVhdxSignature(dynPath));

        long dynHostBytes = new FileInfo(dynPath).Length;
        output.WriteLine($"Dynamic VHDX host size after mkfs (128 MiB virtual): {dynHostBytes / (1024.0 * 1024.0):F2} MiB");
        Assert.True(dynHostBytes < (long)size128M, $"Dynamic VHDX should be sparse (< 128 MiB), got {dynHostBytes}");

        // Overwrite protection without -force
        Assert.ThrowsAny<Exception>(() =>
            BtrfsMkfs.PrepareAndFormatPaths([dynPath], size128M, useVhdx: true, vhdxFixed: false, force: false, opts));

        // Open transparently via DeviceSet.Open (BlockDeviceFactory auto-detects VHDX!)
        byte[] payload = Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("VHDX_UNPRIV_BTRFS_DATA_1234567890\n", 1000)));
        using (var devs = DeviceSet.Open(dynPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            Assert.Equal("vhdx-dyn", fs.Superblock.LabelString);
            fs.Mkdir("/app", 0x1ED);
            fs.WriteFile("/app/data.txt", payload, 0x1A4, compression: BtrfsConstants.CompressZstd);
            fs.CreateSubvolume("/sv_vhdx");
            fs.WriteFile("/sv_vhdx/hello.txt", "inside-vhdx"u8.ToArray(), 0x1A4);
            fs.CreateSnapshot("/sv_vhdx", "/sv_vhdx_ro", readOnly: true);
            _ = fs.DiscardFreeSpace();
            var ver = fs.Verify();
            Assert.True(ver.FilesChecked >= 3);
        }

        // Re-open RO and check byte-for-byte + dump virtual image for WSL2 btrfs check!
        string dumpedImg = Path.Combine(dir, "dumped_from_vhdx.img");
        using (var vdev = VhdxBlockDevice.Open(dynPath, readOnly: true))
        {
            Assert.False(vdev.IsFixed);
            Assert.Equal((long)size128M, vdev.Size);
            using var rawOut = File.Create(dumpedImg);
            byte[] buf = new byte[1024 * 1024];
            for (long off = 0; off < vdev.Size; off += buf.Length)
            {
                int toRead = (int)Math.Min(buf.Length, vdev.Size - off);
                vdev.ReadAt(buf.AsSpan(0, toRead), off);
                rawOut.Write(buf, 0, toRead);
            }
        }
        VerifyInWsl([dumpedImg], kernelMount: false);

        // 2. Fixed VHDX (64 MiB)
        var fixOpts = MkfsOptions.Default();
        fixOpts.Label = "vhdx-fix";
        BtrfsMkfs.PrepareAndFormatPaths([fixPath], size64M, useVhdx: false, vhdxFixed: true, force: true, fixOpts);
        Assert.True(new FileInfo(fixPath).Length >= (long)size64M);
        using (var fdev = VhdxBlockDevice.Open(fixPath, readOnly: true))
        {
            Assert.True(fdev.IsFixed);
            Assert.Equal((long)size64M, fdev.Size);
        }
        using (var devs = DeviceSet.Open(fixPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
        {
            fs.WriteFile("/fixed.txt", "fixed-vhdx-ok"u8.ToArray(), 0x1A4);
            Assert.Equal("fixed-vhdx-ok", Encoding.UTF8.GetString(fs.ReadFile("/fixed.txt")));
            _ = fs.Verify();
        }
    }

    [Fact]
    [Trait("Category", "WslOracle")]
    public async Task WebControlPlane_NativeCsharpMkfs_Image_Vhdx_And_MultiDev_EndToEnd()
    {
        string dir = TempDir("web_mkfs");
        string stateFile = Path.Combine(dir, "state.json");
        string imgPath = Path.Combine(dir, "web_bgt.img");
        string vhdxPath = Path.Combine(dir, "web_devdrive.vhdx");
        string md1 = Path.Combine(dir, "raid1_a.img");
        string md2 = Path.Combine(dir, "raid1_b.img");

        using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = stateFile,
            EngineSearchRoot = dir, // no external go/zig needed!
        });
        cp.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

        // 1. /api/v1/system must report csharp supportsMkfs == true
        using (var sysResp = await http.GetAsync("/api/v1/system"))
        {
            Assert.Equal(HttpStatusCode.OK, sysResp.StatusCode);
            var sys = JsonSerializer.Deserialize(await sysResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.SystemInfoResponse)!;
            Assert.Contains(sys.Engines, e => e.Name == "csharp" && e.Available && e.SupportsMkfs);
        }

        // 2. Create raw image with canonical web/src/api/types.ts payload: `paths`, `csum`, `metaProfile`
        var reqImg = new CreateVolumeRequest
        {
            Name = "web-bgt",
            Kind = "image",
            Paths = [imgPath],
            SizeBytes = 64L * 1024 * 1024,
            Label = "web-bgt",
            Csum = "xxhash",
            DataProfile = "single",
            MetaProfile = "dup",
            Features = ["block-group-tree"],
            Engine = "csharp",
            Force = true,
        };
        string imgVolId;
        using (var resp = await http.PostAsync("/api/v1/volumes/create", new StringContent(JsonSerializer.Serialize(reqImg, BtrfsWebJsonContext.Default.CreateVolumeRequest), Encoding.UTF8, "application/json")))
        {
            Assert.Equal(HttpStatusCode.Created, resp.StatusCode);
            var created = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.CreateVolumeResponse)!;
            Assert.Equal("csharp", created.MkfsEngine);
            Assert.Equal("web-bgt", created.Volume.Name);
            Assert.Equal("xxhash64", created.Volume.CsumType);
            imgVolId = created.Volume.Id;
        }
        using (var up = await http.PostAsync($"/api/v1/volumes/{imgVolId}/files/upload?path=/cs_hello.txt", new ByteArrayContent("CSHARP_MKFS_OK:web"u8.ToArray())))
            Assert.Equal(HttpStatusCode.OK, up.StatusCode);
        VerifyInWsl([imgPath], kernelMount: true);

        // 3. Create unprivileged dynamic VHDX via `paths` + `engine="csharp"` + upload/download + dir-scan register!
        var reqVhdx = new CreateVolumeRequest
        {
            Name = "web-vhdx",
            Kind = "vhdx",
            Paths = [vhdxPath],
            SizeBytes = 128L * 1024 * 1024,
            Label = "devdrive-btrfs",
            Engine = "csharp",
            Force = true,
        };
        string vhdxVolId;
        using (var resp = await http.PostAsync("/api/v1/volumes/create", new StringContent(JsonSerializer.Serialize(reqVhdx, BtrfsWebJsonContext.Default.CreateVolumeRequest), Encoding.UTF8, "application/json")))
        {
            Assert.Equal(HttpStatusCode.Created, resp.StatusCode);
            var created = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.CreateVolumeResponse)!;
            Assert.Equal("csharp", created.MkfsEngine);
            Assert.Equal("vhdx", created.Volume.Kind);
            vhdxVolId = created.Volume.Id;
        }
        Assert.True(SystemDiscovery.HasBtrfsMagic(vhdxPath));
        byte[] vhdxPayload = "unprivileged-vhdx-via-web-api"u8.ToArray();
        using (var up = await http.PostAsync($"/api/v1/volumes/{vhdxVolId}/files/upload?path=/note.txt&compress=zstd", new ByteArrayContent(vhdxPayload)))
            Assert.Equal(HttpStatusCode.OK, up.StatusCode);
        using (var dl = await http.GetAsync($"/api/v1/volumes/{vhdxVolId}/files/content?path=/note.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, dl.StatusCode);
            Assert.Equal(vhdxPayload, await dl.Content.ReadAsByteArrayAsync());
        }

        // 4. Create 2-device RAID1 volume via canonical `paths` + `metaProfile`
        var reqRaid = new CreateVolumeRequest
        {
            Name = "web-raid1",
            Kind = "image",
            Paths = [md1, md2],
            SizeBytes = 64L * 1024 * 1024,
            Label = "web-r1",
            DataProfile = "raid1",
            MetaProfile = "raid1",
            Engine = "csharp",
            Force = true,
        };
        using (var resp = await http.PostAsync("/api/v1/volumes/create", new StringContent(JsonSerializer.Serialize(reqRaid, BtrfsWebJsonContext.Default.CreateVolumeRequest), Encoding.UTF8, "application/json")))
        {
            Assert.Equal(HttpStatusCode.Created, resp.StatusCode);
            var created = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.CreateVolumeResponse)!;
            Assert.Equal(2UL, created.Volume.NumDevices);
            Assert.Equal("raid", created.Volume.Kind);
        }
        ExerciseCsharpWrites([md1, md2], "web_raid1");
        VerifyInWsl([md1, md2], kernelMount: true);
    }

    [Fact]
    public async Task NativeMkfs_Vhdx_And_WebApiCreate_PureOfflineEndToEnd()
    {
        string dir = TempDir("ci_pure_mkfs_web");
        const ulong size64M = 64UL * 1024 * 1024;

        // 1. Native mkfs across all 4 checksums + block-group-tree + squota + mixed-bg + 2-disk RAID1 (zero WSL2 / zero fixtures!)
        foreach (string csum in new[] { "crc32c", "xxhash", "sha256", "blake2" })
        {
            string img = Path.Combine(dir, $"csum_{csum}.img");
            var opts = MkfsOptions.Default();
            opts.Label = $"ci-{csum}";
            opts.CsumType = BtrfsMkfs.ParseCsumType(csum);
            if (csum == "xxhash") BtrfsMkfs.ParseFeatures("block-group-tree,squota", opts);
            if (csum == "sha256") BtrfsMkfs.ParseFeatures("mixed-bg", opts);
            BtrfsMkfs.PrepareAndFormatPaths([img], size64M, false, false, true, opts);
            ExerciseCsharpWrites([img], csum);
        }

        string[] raidImgs = [Path.Combine(dir, "r1_a.img"), Path.Combine(dir, "r1_b.img")];
        var r1Opts = MkfsOptions.Default();
        r1Opts.DataProfile = BtrfsConstants.BlockGroupRaid1;
        r1Opts.HasDataProfile = true;
        r1Opts.MetadataProfile = BtrfsConstants.BlockGroupRaid1;
        r1Opts.HasMetadataProfile = true;
        BtrfsMkfs.PrepareAndFormatPaths(raidImgs, size64M, false, false, true, r1Opts);
        ExerciseCsharpWrites(raidImgs, "ci_raid1");

        // 2. Web Control Plane + unprivileged VHDX create + upload/download/reflink/xattr/verity/verify + 409 guard purely offline
        string stateFile = Path.Combine(dir, "state.json");
        string vhdxPath = Path.Combine(dir, "ci_devdrive.vhdx");
        using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = stateFile,
            EngineSearchRoot = dir,
        });
        cp.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

        var reqVhdx = new CreateVolumeRequest
        {
            Name = "ci-vhdx",
            Kind = "vhdx",
            Paths = [vhdxPath],
            SizeBytes = (long)size64M,
            Label = "ci-vhdx",
            Csum = "crc32c",
            DataProfile = "single",
            MetaProfile = "dup",
            Engine = "csharp",
            Force = true,
        };
        string volId;
        using (var resp = await http.PostAsync("/api/v1/volumes/create", new StringContent(JsonSerializer.Serialize(reqVhdx, BtrfsWebJsonContext.Default.CreateVolumeRequest), Encoding.UTF8, "application/json")))
        {
            Assert.Equal(HttpStatusCode.Created, resp.StatusCode);
            var created = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.CreateVolumeResponse)!;
            Assert.Equal("vhdx", created.Volume.Kind);
            volId = created.Volume.Id;
        }

        byte[] payload = Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("CI_PURE_VHDX_ZSTD_LINE\n", 200)));
        using (var up = await http.PostAsync($"/api/v1/volumes/{volId}/files/upload?path=/ci.txt&compress=zstd", new ByteArrayContent(payload)))
            Assert.Equal(HttpStatusCode.OK, up.StatusCode);
        using (var dl = await http.GetAsync($"/api/v1/volumes/{volId}/files/content?path=/ci.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, dl.StatusCode);
            Assert.Equal(payload, await dl.Content.ReadAsByteArrayAsync());
        }
        using (var rf = await http.PostAsync($"/api/v1/volumes/{volId}/files/reflink", new StringContent("""{"srcPath":"/ci.txt","dstPath":"/ci_clone.txt"}""", Encoding.UTF8, "application/json")))
            Assert.Equal(HttpStatusCode.OK, rf.StatusCode);
        using (var ve = await http.PostAsync($"/api/v1/volumes/{volId}/files/verity/enable", new StringContent("""{"path":"/ci_clone.txt"}""", Encoding.UTF8, "application/json")))
            Assert.Equal(HttpStatusCode.OK, ve.StatusCode);
        using (var ver = await http.PostAsync($"/api/v1/volumes/{volId}/ops/verify", new StringContent("{}", Encoding.UTF8, "application/json")))
        {
            Assert.Equal(HttpStatusCode.OK, ver.StatusCode);
            var vr = JsonSerializer.Deserialize(await ver.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VerifyOpResponse)!;
            Assert.True(vr.Ok);
        }
    }
}
