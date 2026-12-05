using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

[CollectionDefinition("WslOracle", DisableParallelization = true)]
public sealed class WslOracleCollection;

[Collection("WslOracle")]
[Trait("Category", "WslOracle")]
public sealed class ReadWriteCowTests
{
    private sealed class VerifyManifest
    {
        [JsonPropertyName("exact")]
        public bool Exact { get; set; }

        [JsonPropertyName("entries")]
        public List<VerifyEntry> Entries { get; set; } = [];
    }

    private sealed class VerifyEntry
    {
        [JsonPropertyName("path")]
        public string Path { get; set; } = string.Empty;

        [JsonPropertyName("type")]
        public string Type { get; set; } = string.Empty;

        [JsonPropertyName("size")]
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public ulong? Size { get; set; }

        [JsonPropertyName("sha256")]
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public string? Sha256 { get; set; }

        [JsonPropertyName("target")]
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public string? Target { get; set; }
    }

    private static string CopyFixtureToTemp(string testTag, string fixtureName)
    {
        string dir = TestPaths.TempTestDir(testTag);
        string src = Path.Combine(TestPaths.FixturesDir, fixtureName);
        string dst = Path.Combine(dir, fixtureName);
        File.Copy(src, dst, overwrite: true);
        return dst;
    }

    private static string Sha256Hex(ReadOnlySpan<byte> data) =>
        Convert.ToHexStringLower(SHA256.HashData(data));

    private static byte[] DeterministicPayload(string seed, int length)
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

    private static void VerifyWithLinuxOracle(string imgPath, VerifyManifest? manifest, bool rwProbe)
    {
        string scriptPath = Path.Combine(TestPaths.RepoRoot, "tests", "golden.ps1");
        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("-NoProfile");
        psi.ArgumentList.Add("-ExecutionPolicy");
        psi.ArgumentList.Add("Bypass");
        psi.ArgumentList.Add("-File");
        psi.ArgumentList.Add(scriptPath);
        psi.ArgumentList.Add("-Action");
        psi.ArgumentList.Add("verify");
        psi.ArgumentList.Add("-ImagePath");
        psi.ArgumentList.Add(Path.GetFullPath(imgPath));

        if (manifest is not null)
        {
            string mPath = Path.Combine(Path.GetDirectoryName(imgPath)!, Path.GetFileNameWithoutExtension(imgPath) + "_expected.json");
            string json = JsonSerializer.Serialize(manifest, new JsonSerializerOptions { WriteIndented = true });
            File.WriteAllText(mPath, json, new UTF8Encoding(false));
            psi.ArgumentList.Add("-ManifestPath");
            psi.ArgumentList.Add(Path.GetFullPath(mPath));
        }
        if (rwProbe)
        {
            psi.ArgumentList.Add("-RwProbe");
        }

        using var proc = Process.Start(psi) ?? throw new InvalidOperationException("Failed to start powershell.exe");
        string stdout = proc.StandardOutput.ReadToEnd();
        string stderr = proc.StandardError.ReadToEnd();
        proc.WaitForExit();

        if (proc.ExitCode != 0)
        {
            Assert.Fail($"Linux btrfs oracle verification FAILED for {imgPath} (exit={proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        }
        Assert.Contains("VERIFY_PASS", stdout);
    }

    [Theory]
    [InlineData("default_fst", "rw_base_default.img", "initial readme\n")]
    [InlineData("block_group_tree", "rw_base_bgt.img", "initial bgt readme\n")]
    [InlineData("classic_v1", "rw_base_classic.img", "initial classic readme\n")]
    public void CowReadWrite_AllLayouts_PassLinuxBtrfsCheckAndRwProbe(string layoutName, string fixture, string initText)
    {
        string imgPath = CopyFixtureToTemp($"rw_{layoutName}", fixture);

        byte[] smallData = "hello from C# COW engine!\n"u8.ToArray();
        byte[] largeData = DeterministicPayload($"large_{layoutName}", 256 * 1024 + 123);
        byte[] patch = DeterministicPayload("patch_mid", 7000);
        int patchOff = 65536 + 500;
        byte[] expectedLarge = (byte[])largeData.Clone();
        Buffer.BlockCopy(patch, 0, expectedLarge, patchOff, patch.Length);

        byte[] promoData = DeterministicPayload("promo", 5000);
        byte[] expectedPromo = [.."tiny"u8.ToArray(), ..promoData];

        byte[] sparseHead = DeterministicPayload("sp_head", 4096);
        byte[] sparseMid = DeterministicPayload("sp_mid", 8192);
        byte[] expectedSparse = new byte[204800];
        Buffer.BlockCopy(sparseHead, 0, expectedSparse, 0, sparseHead.Length);
        Buffer.BlockCopy(sparseMid, 0, expectedSparse, 131072, sparseMid.Length);

        byte[] truncSrc = Enumerable.Repeat((byte)'A', 20000).ToArray();
        byte[] expectedTrunc = new byte[12000];
        Buffer.BlockCopy(truncSrc, 0, expectedTrunc, 0, 5000);

        byte[] expectedInit = Encoding.UTF8.GetBytes(initText + "APPENDED\n");
        var fixedTime = new DateTime(2026, 6, 15, 12, 30, 0, DateTimeKind.Utc);

        using (var dev = BlockDeviceFactory.Open(imgPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            // 1. Empty, inline, large files
            fs.CreateFile("/empty_new.txt", 0x1A4);
            fs.WriteFile("/inline_new.txt", smallData, 0x1A4);
            fs.WriteFile("/large.bin", largeData, 0x1A4);

            // 2. Partial unaligned mid-file overwrite
            fs.WriteAt("/large.bin", patch, patchOff);

            // 3. Inline -> regular promotion
            fs.WriteFile("/promoted.bin", "tiny"u8, 0x1A4);
            fs.WriteAt("/promoted.bin", promoData, 4);

            // 4. Sparse file with holes + truncate grow
            fs.CreateFile("/sparse_cow.bin", 0x1A4);
            fs.WriteAt("/sparse_cow.bin", sparseHead, 0);
            fs.WriteAt("/sparse_cow.bin", sparseMid, 131072);
            fs.Truncate("/sparse_cow.bin", 204800);

            // 5. Truncate shrink mid-sector + re-grow
            fs.WriteFile("/trunc_test.bin", truncSrc, 0x1A4);
            fs.Truncate("/trunc_test.bin", 5000);
            fs.Truncate("/trunc_test.bin", 12000);

            // 6. Nested mkdir + non-empty delete failure
            fs.Mkdir("/work", 0x1ED);
            fs.Mkdir("/work/sub", 0x1ED);
            fs.WriteFile("/work/sub/temp.txt", "temporary"u8, 0x1A4);
            var ex = Assert.Throws<BtrfsException>(() => fs.Remove("/work/sub"));
            Assert.Equal(BtrfsErrorKind.NotEmpty, ex.Kind);

            // 7. Cross-dir rename with overwrite + same-dir rename + empty dir delete
            fs.WriteFile("/work/victim.txt", "old victim payload"u8, 0x1A4);
            fs.Rename("/work/sub/temp.txt", "/work/victim.txt");
            fs.Rename("/work/victim.txt", "/work/renamed.txt");
            fs.Remove("/work/sub");

            // 8. Append to Linux-created file + remove existing dir/child
            fs.WriteAt("/init.txt", "APPENDED\n"u8, Encoding.UTF8.GetByteCount(initText));
            fs.Remove("/existing_dir/child.txt");
            fs.Remove("/existing_dir");

            // 9. Symlink, Chmod, SetTimes, and Unicode dir/file (verifies UTF-8 i_size accounting)
            fs.Symlink("work/renamed.txt", "/link_to_renamed");
            fs.Chmod("/inline_new.txt", 0x180); // 0600
            fs.SetTimes("/inline_new.txt", fixedTime, fixedTime, fixedTime);
            fs.Mkdir("/中文目录", 0x1ED);
            fs.WriteFile("/中文目录/测试.txt", "Windows Unicode 文件内容"u8, 0x1A4);
        }

        // Reopen RO and verify from C#
        using (var roDev = BlockDeviceFactory.Open(imgPath, readOnly: true))
        using (var roFs = BtrfsFileSystem.Open(roDev))
        {
            roFs.Verify();
            var st = roFs.Stat("/inline_new.txt");
            Assert.Equal(0x180u, st.Mode & 0x1FFu);
            Assert.Equal(fixedTime, st.MTime);
        }

        var manifest = new VerifyManifest
        {
            Exact = true,
            Entries =
            [
                new VerifyEntry { Path = "empty_new.txt", Type = "file", Size = 0, Sha256 = Sha256Hex([]) },
                new VerifyEntry { Path = "init.txt", Type = "file", Size = (ulong)expectedInit.Length, Sha256 = Sha256Hex(expectedInit) },
                new VerifyEntry { Path = "inline_new.txt", Type = "file", Size = (ulong)smallData.Length, Sha256 = Sha256Hex(smallData) },
                new VerifyEntry { Path = "large.bin", Type = "file", Size = (ulong)expectedLarge.Length, Sha256 = Sha256Hex(expectedLarge) },
                new VerifyEntry { Path = "link_to_renamed", Type = "symlink", Target = "work/renamed.txt" },
                new VerifyEntry { Path = "promoted.bin", Type = "file", Size = (ulong)expectedPromo.Length, Sha256 = Sha256Hex(expectedPromo) },
                new VerifyEntry { Path = "sparse_cow.bin", Type = "file", Size = (ulong)expectedSparse.Length, Sha256 = Sha256Hex(expectedSparse) },
                new VerifyEntry { Path = "trunc_test.bin", Type = "file", Size = (ulong)expectedTrunc.Length, Sha256 = Sha256Hex(expectedTrunc) },
                new VerifyEntry { Path = "work", Type = "dir" },
                new VerifyEntry { Path = "work/renamed.txt", Type = "file", Size = 9, Sha256 = Sha256Hex("temporary"u8) },
                new VerifyEntry { Path = "中文目录", Type = "dir" },
                new VerifyEntry { Path = "中文目录/测试.txt", Type = "file", Size = (ulong)Encoding.UTF8.GetByteCount("Windows Unicode 文件内容"), Sha256 = Sha256Hex("Windows Unicode 文件内容"u8) },
            ],
        };
        VerifyWithLinuxOracle(imgPath, manifest, rwProbe: true);
    }

    [Fact]
    public void CowBTreeSplitMerge_And10MiBDynamicChunkAlloc_PassLinuxOracle()
    {
        string imgPath = CopyFixtureToTemp("rw_split_chunk", "rw_base_default.img");
        byte[] bigData = DeterministicPayload("big_10m_cs", 10 * 1024 * 1024);

        using (var dev = BlockDeviceFactory.Open(imgPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            // 220 files to force multi-level B-tree splits
            fs.Mkdir("/stress", 0x1ED);
            for (int i = 0; i < 220; i++)
            {
                string name = $"/stress/item_{i:D4}.txt";
                byte[] payload = Encoding.UTF8.GetBytes($"payload-{i:D4}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx");
                fs.WriteFile(name, payload, 0x1A4);
            }

            // Delete 200 files to exercise sibling merge and root collapse
            for (int i = 0; i < 200; i++)
                fs.Remove($"/stress/item_{i:D4}.txt");

            // 10 MiB file exceeds initial 8 MiB DATA chunk -> forces dynamic DATA chunk allocation
            int chunksBefore = fs.Chunks.Length;
            fs.WriteFile("/big_10m.bin", bigData, 0x1A4);
            Assert.True(fs.Chunks.Length > chunksBefore, $"Expected dynamic chunk allocation (before={chunksBefore}, after={fs.Chunks.Length})");

            fs.Verify();
        }

        var entries = new List<VerifyEntry>
        {
            new() { Path = "big_10m.bin", Type = "file", Size = (ulong)bigData.Length, Sha256 = Sha256Hex(bigData) },
            new() { Path = "existing_dir", Type = "dir" },
            new() { Path = "existing_dir/child.txt", Type = "file", Size = 15, Sha256 = Sha256Hex("existing child\n"u8) },
            new() { Path = "init.txt", Type = "file", Size = 15, Sha256 = Sha256Hex("initial readme\n"u8) },
            new() { Path = "stress", Type = "dir" },
        };
        for (int i = 200; i < 220; i++)
        {
            byte[] p = Encoding.UTF8.GetBytes($"payload-{i:D4}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx");
            entries.Add(new VerifyEntry { Path = $"stress/item_{i:D4}.txt", Type = "file", Size = (ulong)p.Length, Sha256 = Sha256Hex(p) });
        }

        VerifyWithLinuxOracle(imgPath, new VerifyManifest { Exact = true, Entries = entries }, rwProbe: true);
    }

    [Theory]
    [InlineData("csum_xxhash.img")]
    [InlineData("csum_sha256.img")]
    [InlineData("csum_blake2.img")]
    public void CowAllChecksums_WriteAndHardlinkUnlink_PassLinuxOracle(string csumFixture)
    {
        string imgPath = CopyFixtureToTemp($"rw_{Path.GetFileNameWithoutExtension(csumFixture)}", csumFixture);
        byte[] payload = DeterministicPayload($"csum_write_{csumFixture}", 64 * 1024);

        using (var dev = BlockDeviceFactory.Open(imgPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            fs.WriteFile("/cs_written.bin", payload, 0x1A4);
            fs.Remove("/hard_b.txt");
            fs.Verify();
        }

        var manifest = new VerifyManifest
        {
            Exact = false,
            Entries =
            [
                new VerifyEntry { Path = "cs_written.bin", Type = "file", Size = (ulong)payload.Length, Sha256 = Sha256Hex(payload) },
                new VerifyEntry { Path = "hard_a.txt", Type = "file", Size = 30, Sha256 = Sha256Hex("shared inode hardlink content\n"u8) },
            ],
        };
        VerifyWithLinuxOracle(imgPath, manifest, rwProbe: true);
    }

    [Fact]
    public void CowCompressedFiles_PartialOverwriteZlibZstdLzo_PassLinuxOracle()
    {
        string imgPath = CopyFixtureToTemp("rw_compressed_cow", "compressed.img");
        var entries = new List<VerifyEntry>();

        using (var dev = BlockDeviceFactory.Open(imgPath, readOnly: false))
        using (var fs = BtrfsFileSystem.Open(dev))
        {
            foreach (string algo in new[] { "zlib", "zstd", "lzo" })
            {
                string p = $"/{algo}/large_text.txt";
                byte[] orig = fs.ReadFile(p);
                byte[] patch = DeterministicPayload($"comp_patch_cs_{algo}", 10000);
                fs.WriteAt(p, patch, 20000);

                byte[] expected = (byte[])orig.Clone();
                Buffer.BlockCopy(patch, 0, expected, 20000, patch.Length);
                entries.Add(new VerifyEntry
                {
                    Path = $"{algo}/large_text.txt",
                    Type = "file",
                    Size = (ulong)expected.Length,
                    Sha256 = Sha256Hex(expected),
                });
            }
            fs.Verify();
        }

        VerifyWithLinuxOracle(imgPath, new VerifyManifest { Exact = false, Entries = entries }, rwProbe: true);
    }
}
