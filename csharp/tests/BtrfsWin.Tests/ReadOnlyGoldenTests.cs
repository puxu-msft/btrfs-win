using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using Xunit;

namespace BtrfsWin.Tests;

internal static class TestPaths
{
    public static string RepoRoot
    {
        get
        {
            string dir = AppContext.BaseDirectory;
            for (int i = 0; i < 10; i++)
            {
                if (File.Exists(Path.Combine(dir, "tests", "golden.ps1")) ||
                    File.Exists(Path.Combine(dir, "csharp", "btrfs-win-csharp.sln")))
                    return dir;
                string? parent = Directory.GetParent(dir)?.FullName;
                if (parent is null) break;
                dir = parent;
            }
            throw new DirectoryNotFoundException("Could not locate repo root containing tests\\golden.ps1 or csharp\\btrfs-win-csharp.sln");
        }
    }

    public static string FixturesDir
    {
        get
        {
            string dir = Path.Combine(RepoRoot, "tests", "fixtures");
            if (!File.Exists(Path.Combine(dir, "manifest.json")))
                throw new FileNotFoundException($"Golden fixtures not found at {dir}; run tests\\golden.ps1 -Action generate");
            return dir;
        }
    }

    public static string TempTestDir(string sub)
    {
        string dir = Path.Combine(RepoRoot, "tmp", "csharp-test", sub);
        Directory.CreateDirectory(dir);
        return dir;
    }
}

[Trait("Category", "WslOracle")]
public sealed class ReadOnlyGoldenTests
{
    private sealed class GoldenManifest
    {
        [JsonPropertyName("images")]
        public Dictionary<string, GoldenImage> Images { get; set; } = [];
    }

    private sealed class GoldenImage
    {
        [JsonPropertyName("file")]
        public string File { get; set; } = string.Empty;

        [JsonPropertyName("subvolumes")]
        public List<string> Subvolumes { get; set; } = [];

        [JsonPropertyName("entries")]
        public List<GoldenEntry> Entries { get; set; } = [];
    }

    private sealed class GoldenEntry
    {
        [JsonPropertyName("path")]
        public string Path { get; set; } = string.Empty;

        [JsonPropertyName("type")]
        public string Type { get; set; } = string.Empty;

        [JsonPropertyName("size")]
        public ulong Size { get; set; }

        [JsonPropertyName("sha256")]
        public string? Sha256 { get; set; }

        [JsonPropertyName("target")]
        public string? Target { get; set; }

        [JsonPropertyName("mode")]
        public uint Mode { get; set; }

        [JsonPropertyName("nlink")]
        public uint NLink { get; set; }

        [JsonPropertyName("ino")]
        public ulong Ino { get; set; }
    }

    public static IEnumerable<object[]> GoldenImageNames()
    {
        string manifestPath = Path.Combine(TestPaths.RepoRoot, "tests", "fixtures", "manifest.json");
        if (!File.Exists(manifestPath))
        {
            // Keep discovery safe on CI runners without generated fixtures when filtered out via Category!=WslOracle.
            yield return ["__fixtures_missing__"];
            yield break;
        }
        var manifest = JsonSerializer.Deserialize<GoldenManifest>(File.ReadAllText(manifestPath))!;
        foreach (string name in manifest.Images.Keys.Order())
            yield return [name];
    }

    [Theory]
    [MemberData(nameof(GoldenImageNames))]
    public void ReadOnlyGoldenFixture_MatchesLinuxKernelManifest(string imageName)
    {
        string dir = TestPaths.FixturesDir;
        var manifest = JsonSerializer.Deserialize<GoldenManifest>(File.ReadAllText(Path.Combine(dir, "manifest.json")))!;
        var spec = manifest.Images[imageName];
        string imgPath = Path.Combine(dir, spec.File);

        using var dev = BlockDeviceFactory.Open(imgPath, readOnly: true);
        using var fs = BtrfsFileSystem.Open(dev);

        // 1. Full Verify() across all roots, tree blocks, CSUM_TREE, and compressed extents
        var rep = fs.Verify();
        Assert.True(rep.TreeBlocksChecked > 0);
        Assert.True(rep.RootsChecked > 0);

        // 2. StatFS & BlockGroups
        var stfs = fs.StatFS();
        Assert.True(stfs.TotalBytes > 0 && stfs.SectorSize > 0 && stfs.NodeSize > 0);
        var bgs = fs.BlockGroups();
        Assert.NotEmpty(bgs);

        // 3. Subvolume list matches Linux btrfs subvolume list count
        var svs = fs.ListSubvolumes();
        Assert.Equal(spec.Subvolumes.Count, svs.Count);

        // 4. Recursive ReadDir walk must match manifest exact path set
        var actualPaths = new HashSet<string>(StringComparer.Ordinal);
        void Walk(string rel)
        {
            string p = "/" + rel;
            foreach (var e in fs.ReadDir(p))
            {
                string child = string.IsNullOrEmpty(rel) ? e.Name : $"{rel}/{e.Name}";
                actualPaths.Add(child);
                if (e.FileType == BtrfsConstants.FtDir || e.IsSubvol)
                    Walk(child);
            }
        }
        Walk(string.Empty);

        var expectedPaths = new HashSet<string>(StringComparer.Ordinal);
        foreach (var ent in spec.Entries)
        {
            expectedPaths.Add(ent.Path);
            Assert.Contains(ent.Path, actualPaths);

            var fi = fs.Stat("/" + ent.Path);
            switch (ent.Type)
            {
                case "dir":
                    Assert.True(fi.IsDir, $"{ent.Path}: expected dir");
                    break;
                case "symlink":
                    Assert.True(fi.IsSymlink, $"{ent.Path}: expected symlink");
                    Assert.Equal(ent.Target, fs.ReadLink("/" + ent.Path));
                    break;
                case "file":
                    Assert.True(fi.IsRegular, $"{ent.Path}: expected regular file");
                    Assert.Equal(ent.Size, fi.Size);
                    if (ent.NLink > 0)
                        Assert.Equal(ent.NLink, fi.NLink);

                    byte[] data = fs.ReadFile("/" + ent.Path);
                    Assert.Equal((long)ent.Size, data.LongLength);
                    string sha = Convert.ToHexStringLower(SHA256.HashData(data));
                    Assert.Equal(ent.Sha256, sha);

                    // Unaligned mid-file ReadAt test
                    if (data.Length >= 10000)
                    {
                        var slice = new byte[5000];
                        int n = fs.ReadAt("/" + ent.Path, slice, 4093, out _);
                        Assert.Equal(data.AsSpan(4093, n).ToArray(), slice.AsSpan(0, n).ToArray());
                    }
                    break;
            }
        }

        Assert.Equal(expectedPaths, actualPaths);
    }

    [Fact]
    public void DupMirrorRecovery_AndBackupSuperblockFallback()
    {
        byte[] raw = File.ReadAllBytes(Path.Combine(TestPaths.FixturesDir, "default_crc32c.img"));
        using var mem = new MemoryBlockDevice(raw, 512, readOnly: false);
        using var fs = BtrfsFileSystem.Open(mem);

        // 1. Corrupt primary superblock magic -> fallback to 64 MiB backup superblock
        var saved = new byte[16];
        mem.ReadAt(saved, BtrfsConstants.SuperblockOffset0 + 0x40);
        mem.WriteAt(new byte[16], BtrfsConstants.SuperblockOffset0 + 0x40);

        using (var fs2 = BtrfsFileSystem.Open(mem))
        {
            Assert.Equal((ulong)BtrfsConstants.SuperblockOffset1, fs2.Superblock.Bytenr);
        }
        mem.WriteAt(saved, BtrfsConstants.SuperblockOffset0 + 0x40);

        // 2. Corrupt DUP metadata stripe 0 of root tree -> failover to stripe 1
        var sb = fs.Superblock;
        var cm = new ChunkMap(sb.DevItem.DevId);
        foreach (var c in fs.Chunks) cm.Add(c);
        long[] offsets = cm.MapPhysical(sb.Root, sb.NodeSize);
        if (offsets.Length == 2)
        {
            var orig = new byte[64];
            mem.ReadAt(orig, offsets[0] + 128);
            var bad = orig.Select(b => (byte)(b ^ 0xFF)).ToArray();
            mem.WriteAt(bad, offsets[0] + 128);

            // Read-only open fails over to stripe 1 without modifying stripe 0
            using (var memRo = new MemoryBlockDevice(raw, 512, readOnly: true))
            using (var fsRo = BtrfsFileSystem.Open(memRo))
            {
                Assert.NotEmpty(fsRo.ReadFile("/small.txt"));
            }

            // Read-write open fails over AND self-heals stripe 0 from stripe 1!
            using (var fs3 = BtrfsFileSystem.Open(mem))
            {
                Assert.NotEmpty(fs3.ReadFile("/small.txt"));
                Assert.True(fs3.SelfHealedBlocks >= 1);
            }

            // Corrupt BOTH stripes -> must fail with checksum error
            mem.WriteAt(bad, offsets[0] + 128);
            mem.WriteAt(bad, offsets[1] + 128);
            Assert.Throws<BtrfsException>(() => BtrfsFileSystem.Open(mem));
        }
    }

    [Fact]
    public void UnsupportedChunkProfile_ThrowsUnsupportedProfile()
    {
        var cm = new ChunkMap(1);
        cm.Add(new ChunkItem
        {
            Logical = 0x1000000,
            Length = 0x1000000,
            Type = BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupRaid5,
            NumStripes = 3,
            Stripes = [new Stripe { DevId = 1 }, new Stripe { DevId = 2 }, new Stripe { DevId = 3 }],
        });
        var ex = Assert.Throws<BtrfsException>(() => cm.MapPhysical(0x1000000, 4096));
        Assert.Equal(BtrfsErrorKind.UnsupportedProfile, ex.Kind);
    }
}
