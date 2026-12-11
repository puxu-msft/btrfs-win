using System.Buffers.Binary;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Launcher;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class UidMapAndCaseSensitivityTests
{
    private static (BtrfsFileSystem Fs, MemoryBlockDevice Dev) CreateMemFs()
    {
        var dev = new MemoryBlockDevice(new byte[128 * 1024 * 1024]);
        var opts = MkfsOptions.Default();
        opts.Label = "cs-uid-test";
        BtrfsMkfs.Format([dev], opts);
        var fs = BtrfsFileSystem.Open(dev);
        return (fs, dev);
    }

    [Fact]
    public void WindowsSid_StrictValidationAndBinaryRoundTrip()
    {
        string[] valid =
        [
            "S-1-1-0",
            "S-1-5-18",
            "S-1-5-32-544",
            "S-1-5-21-3623811015-3361044348-30300820-1013",
            "S-1-0x100000000-42",
            "S-1-5-1-2-3-4-5-6-7-8-9-10-11-12-13-14-15",
        ];
        foreach (string s in valid)
        {
            var sid = WindowsSid.Parse(s);
            Assert.True(WindowsSid.TryDecodeBinary(sid.Binary, out var decoded, out int n));
            Assert.Equal(sid.Binary.Length, n);
            Assert.Equal(sid.Canonical, decoded!.Canonical);
        }

        string[] invalid =
        [
            "",
            " S-1-5-18",
            "s-1-5-18",
            "S-2-5-18",
            "S-1-5",
            "S-1-05-18",
            "S-1-5-018",
            "S-1-5-4294967296",
            "S-1-5-1-2-3-4-5-6-7-8-9-10-11-12-13-14-15-16",
        ];
        foreach (string s in invalid)
            Assert.Throws<ArgumentException>(() => WindowsSid.Parse(s));
    }

    [Fact]
    public unsafe void UidMap_JsonAndTomlParity_Overrides_AndFailClosed()
    {
        string tmp = Path.Combine(Path.GetTempPath(), $"btrfs_uidmap_{Guid.NewGuid():N}");
        Directory.CreateDirectory(tmp);
        try
        {
            string jsonPath = Path.Combine(tmp, "map.json");
            string tomlPath = Path.Combine(tmp, "map.toml");
            File.WriteAllText(jsonPath, """
            {
              "version": 1,
              "default_uid": 65534,
              "default_gid": 65534,
              "users": [
                { "sid": "S-1-5-21-100-200-300-1001", "uid": 1000, "gid": 1000 },
                { "sid": "S-1-5-18", "uid": 0 }
              ],
              "groups": [
                { "sid": "S-1-5-32-544", "gid": 0 },
                { "sid": "S-1-5-21-100-200-300-513", "gid": 1000 }
              ]
            }
            """);
            File.WriteAllText(tomlPath, """
            # v1 map
            version = 1
            default_uid = 65534
            default_gid = 65534

            [[users]]
            sid = "S-1-5-21-100-200-300-1001"
            uid = 1000
            gid = 1000

            [[users]]
            sid = 'S-1-5-18'
            uid = 0

            [[groups]]
            sid = "S-1-5-32-544"
            gid = 0

            [[groups]]
            sid = "S-1-5-21-100-200-300-513"
            gid = 1000
            """);

            var mJson = WinFspUidMap.Load(jsonPath, null, null)!;
            var mToml = WinFspUidMap.Load(tomlPath, null, null)!;
            var alice = WindowsSid.Parse("S-1-5-21-100-200-300-1001");
            var admins = WindowsSid.Parse("S-1-5-32-544");
            var unknown = WindowsSid.Parse("S-1-5-21-999-999-999-2000");

            foreach (var m in new[] { mJson, mToml })
            {
                Assert.True(m.FileConfigured);
                Assert.Equal(2, m.UserCount);
                Assert.Equal(2, m.GroupCount);
                Assert.Equal((1000u, 0u), m.ResolveForCreate(alice, admins));
                Assert.Equal((1000u, 1000u), m.ResolveForCreate(alice, unknown));
                Assert.Equal((65534u, 65534u), m.ResolveForCreate(unknown, unknown));

                Assert.True(m.TrySynthesizeSdForInode(1000, 1000, out byte[] sd));
                Assert.True(WinFspSecurityDescriptorCodec.TryExtractParties(sd, out var o, out var g));
                Assert.Equal("S-1-5-21-100-200-300-1001", o!.Canonical);
                Assert.Equal("S-1-5-21-100-200-300-513", g!.Canonical);
                if (OperatingSystem.IsWindows())
                {
                    fixed (byte* p = sd)
                        Assert.True(WinFspApi.IsValidSecurityDescriptor(p));
                }
            }

            var mOverride = WinFspUidMap.Load(tomlPath, 2000u, 2001u)!;
            Assert.Equal((2000u, 2001u), mOverride.ResolveForCreate(unknown, unknown));
            Assert.Null(WinFspUidMap.Load("", null, null));

            // Fail-closed invalid inputs
            Assert.Throws<ArgumentException>(() => WinFspUidMap.ParseJson("{\"version\":1,\"extra\":1}"u8));
            Assert.Throws<ArgumentException>(() => WinFspUidMap.Build(WinFspUidMap.ParseJson("{\"version\":2}"u8), null, null, true));
            Assert.Throws<ArgumentException>(() => WinFspUidMap.Build(WinFspUidMap.ParseJson("{\"version\":1,\"users\":[{\"sid\":\"S-1-5-18\",\"uid\":1},{\"sid\":\"S-1-5-19\",\"uid\":1}]}"u8), null, null, true));
            Assert.Throws<ArgumentException>(() => WinFspUidMap.ParseToml("version = 1\n[users]\nsid = \"S-1-5-18\"\nuid = 0\n"u8));
            Assert.Throws<ArgumentException>(() => WinFspUidMap.ParseToml("version = 1\n[[users]]\nsid = \"S-1-5-18\"\nuid = -1\n"u8));
        }
        finally
        {
            if (Directory.Exists(tmp)) Directory.Delete(tmp, true);
        }
    }

    [Fact]
    public unsafe void WinFspHost_BidirectionalUidMap_AclPrecedence_AndPerDirCaseSensitivity()
    {
        var (fs, dev) = CreateMemFs();
        using var _dev = dev;
        using var _fs = fs;

        var uidMap = WinFspUidMap.Build(
            new UidMapFileDto
            {
                Version = 1,
                DefaultUid = 5000,
                DefaultGid = 5001,
                Users = [new UidMapUserDto { Sid = "S-1-5-21-1-2-3-1001", Uid = 1000, Gid = 1000 }],
                Groups = [new UidMapGroupDto { Sid = "S-1-5-21-1-2-3-513", Gid = 1000 }],
            },
            null,
            null,
            fileConfigured: true)!;

        using var host = new WinFspHost(fs, dev, fs.Superblock.SectorSize, enableAcl: true, uidMap: uidMap);

        // 1. Windows -> Linux on create (mapped SID & fallback default)
        var aliceSd = WinFspSecurityDescriptorCodec.SynthesizeSelfRelativeSd(
            WindowsSid.Parse("S-1-5-21-1-2-3-1001"),
            WindowsSid.Parse("S-1-5-21-1-2-3-513"));
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateExCore(@"\alice.txt", 0, WinFspAbi.FileAttributeArchive, aliceSd, [], false, out nint hAlice));
        var aliceStat = fs.Stat("/alice.txt");
        Assert.Equal(1000u, aliceStat.Uid);
        Assert.Equal(1000u, aliceStat.Gid);
        host.FreeHandle(hAlice);

        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateExCore(@"\fallback.txt", 0, WinFspAbi.FileAttributeArchive, null, [], false, out nint hFb));
        var fbStat = fs.Stat("/fallback.txt");
        Assert.Equal(5000u, fbStat.Uid);
        Assert.Equal(5001u, fbStat.Gid);
        host.FreeHandle(hFb);

        // 2. Linux -> Windows reverse SD synthesis when security.NTACL is absent, plus WFS-05 fail-closed on corrupt NTACL
        fs.CreateEntryWithXattrsAtomicInSubvol(fs.DefaultSubvolId, "/linux_owned.txt", 0x1A4, false, null, null, out _, uid: 1000, gid: 1000);
        byte[] sdBuf = new byte[512];
        nuint sdLen = (nuint)sdBuf.Length;
        fixed (byte* pSd = sdBuf)
        {
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleGetSecurityByName(0, null, @"\linux_owned.txt", null, pSd, &sdLen));
        }
        Assert.True(WinFspSecurityDescriptorCodec.TryExtractParties(sdBuf.AsSpan(0, (int)sdLen), out var synOwner, out var synGroup));
        Assert.Equal("S-1-5-21-1-2-3-1001", synOwner!.Canonical);
        Assert.Equal("S-1-5-21-1-2-3-513", synGroup!.Canonical);

        var loStat = fs.Stat("/linux_owned.txt");
        fs.ApplyXattrChangesByIno(loStat.SubvolId, loStat.Ino, [(WinFspAbi.NtAclXattrName, Encoding.ASCII.GetBytes("corrupt-ntacl"))]);
        Assert.Throws<BtrfsException>(() =>
        {
            nuint len2 = (nuint)sdBuf.Length;
            fixed (byte* pSd2 = sdBuf)
            {
                _ = host.HandleGetSecurityByName(0, null, @"\linux_owned.txt", null, pSd2, &len2);
            }
        });

        // 3. Per-directory case sensitivity via IOCTL & FS API + DirCaseCache + EA/ADS hiding
        fs.Mkdir("/cs");
        fs.Mkdir("/normal");
        fs.CreateFile("/normal/Hello.txt");

        // Regular file -> StatusNotADirectory
        Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\alice.txt", 0, out nint hFile, out _));
        byte[] ioBuf = new byte[4];
        Assert.Equal(WinFspAbi.StatusNotADirectory, host.HandleControl(hFile, WinFspAbi.IoctlBtrfsGetCaseSensitive, [], ioBuf, out _));
        host.FreeHandle(hFile);

        // Non-empty dir -> StatusDirectoryNotEmpty
        Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\normal", WinFspAbi.FileDirectoryFile, out nint hNorm, out _));
        BinaryPrimitives.WriteUInt32LittleEndian(ioBuf, WinFspAbi.FileCsFlagCaseSensitiveDir);
        Assert.Throws<BtrfsException>(() => host.HandleControl(hNorm, WinFspAbi.IoctlBtrfsSetCaseSensitive, ioBuf, [], out _));
        host.FreeHandle(hNorm);

        // Empty /cs dir -> enable succeeds via IOCTL, persists user.casesensitive = "1", hidden from ADS & EA
        Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\cs", WinFspAbi.FileDirectoryFile, out nint hCs, out _));
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleControl(hCs, WinFspAbi.IoctlBtrfsSetCaseSensitive, ioBuf, [], out _));
        byte[] outBuf = new byte[4];
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleControl(hCs, WinFspAbi.IoctlBtrfsGetCaseSensitive, [], outBuf, out uint gotLen));
        Assert.Equal(4u, gotLen);
        Assert.Equal(WinFspAbi.FileCsFlagCaseSensitiveDir, BinaryPrimitives.ReadUInt32LittleEndian(outBuf));
        Assert.Equal("1"u8.ToArray(), fs.GetXattr("/cs", AdsLayoutHelpers.XattrWinBtrfsCaseSensitive));

        var csStat = fs.Stat("/cs");
        fs.ReadInodeXattrSummaryByIno(csStat.SubvolId, csStat.Ino, false, out _, out uint eaSzDefault, AdsLayout.Default);
        fs.ReadInodeXattrSummaryByIno(csStat.SubvolId, csStat.Ino, false, out _, out uint eaSzWb, AdsLayout.WinBtrfs);
        Assert.Equal(0u, eaSzDefault);
        Assert.Equal(0u, eaSzWb);

        // Create sibling Alpha.txt and alpha.txt in /cs; verify /normal stays case-insensitive and /cs is case-sensitive!
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateExCore(@"\cs\Alpha.txt", 0, WinFspAbi.FileAttributeArchive, null, [], false, out nint hA));
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateExCore(@"\cs\alpha.txt", 0, WinFspAbi.FileAttributeArchive, null, [], false, out nint ha));
        host.FreeHandle(hA);
        host.FreeHandle(ha);

        Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\NORMAL\hello.TXT", 0, out nint hNormOpen, out _));
        host.FreeHandle(hNormOpen);
        Assert.Equal(WinFspAbi.StatusObjectNameNotFound, host.OpenForTest(@"\cs\ALPHA.TXT", 0, out _, out _));

        // Disabling /cs while Alpha.txt and alpha.txt collide fails closed!
        BinaryPrimitives.WriteUInt32LittleEndian(ioBuf, 0);
        Assert.Throws<BtrfsException>(() => host.HandleControl(hCs, WinFspAbi.IoctlBtrfsSetCaseSensitive, ioBuf, [], out _));

        // Remove collision -> disabling succeeds -> /cs/ALPHA.TXT now resolves to /cs/Alpha.txt!
        fs.Remove("/cs/alpha.txt");
        Assert.Equal(WinFspAbi.StatusSuccess, host.HandleControl(hCs, WinFspAbi.IoctlBtrfsSetCaseSensitive, ioBuf, [], out _));
        host.FreeHandle(hCs);

        Assert.Equal(WinFspAbi.StatusSuccess, host.OpenForTest(@"\cs\ALPHA.TXT", 0, out nint hAfterDisable, out _));
        host.FreeHandle(hAfterDisable);
    }

    [Fact]
    public void LauncherManifest_UidGidUidMap_ValidationAndPropagation()
    {
        byte[] raw = Encoding.UTF8.GetBytes("""
        {
          "version": 1,
          "mounts": [
            {
              "name": "mapped",
              "devices": "E:\\data\\disk.vhdx",
              "mountPoint": "Z:",
              "uid": 1000,
              "gid": 1001,
              "uidMap": "C:\\ProgramData\\btrfs-win\\uid-map.toml"
            }
          ]
        }
        """);
        var manifest = LauncherManifestParser.ParseAndValidate(raw);
        var resolved = LauncherManifestParser.ResolveProfileSpec(manifest, "mapped", null);
        var cfg = resolved.ToMountConfig();
        Assert.Equal(1000u, cfg.DefaultUid);
        Assert.Equal(1001u, cfg.DefaultGid);
        Assert.Equal(@"C:\ProgramData\btrfs-win\uid-map.toml", cfg.UidMapPath);

        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate(
            "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"uidMap\":\"C:\\\\x.yaml\"}]}"u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate(
            "{\"version\":1,\"mounts\":[{\"name\":\"a\",\"devices\":\"a.img\",\"uidMap\":\"..\\\\x.json\"}]}"u8));
    }
}
