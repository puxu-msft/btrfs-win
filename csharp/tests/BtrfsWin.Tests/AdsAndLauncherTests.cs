using System.Buffers.Binary;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Launcher;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

public sealed unsafe class AdsAndLauncherTests
{
    private static string CreateFreshImage(string dir, string name)
    {
        string path = Path.Combine(dir, name);
        var mkOpts = MkfsOptions.Default();
        mkOpts.Label = "ADSTEST";
        BtrfsMkfs.PrepareAndFormatPaths(
            [path],
            sizeBytes: 128UL * 1024 * 1024,
            useVhdx: false,
            vhdxFixed: false,
            force: true,
            mkOpts);
        return path;
    }

    [Fact]
    public void AdsInspectAndRoundTripMigration_PreservesReservedAndSkipsReadOnlySnapshot()
    {
        string dir = Path.Combine(Path.GetTempPath(), "btrfs-win-cs-ads-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(dir);
        try
        {
            string img = CreateFreshImage(dir, "ads_rt.img");
            using (var devs = DeviceSet.Open(img, readOnly: false))
            using (var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true }))
            {
                fs.WriteFile("/doc.txt", "hello"u8, 0x1A4);
                fs.SetXattr("/doc.txt", "user.ads.Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n"u8);
                fs.SetXattr("/doc.txt", "user.ads.EmptyStream", []);
                fs.SetXattr("/doc.txt", "user.DOSATTRIB", "0x22"u8);
                fs.SetXattr("/doc.txt", "user.EA", "ea-blob"u8);
                fs.SetXattr("/doc.txt", "user.reparse", "rp-blob"u8);
                fs.SetXattr("/doc.txt", "user.casesensitive", "1"u8);
                fs.SetXattr("/doc.txt", "security.NTACL", "acl-bytes"u8);

                fs.CreateSubvolume("/work");
                fs.WriteFile("/work/note.txt", "subvol-data"u8, 0x1A4);
                fs.SetXattr("/work/note.txt", "user.ads.Author", "alice"u8);
                fs.CreateSnapshot("/work", "/snap_ro", readOnly: true);

                var insp = fs.InspectAdsLayout();
                Assert.Equal(3, insp.SubvolumesScanned);
                Assert.Equal(2, insp.WritableSubvolumes);
                Assert.Equal(1, insp.ReadOnlySubvolumes);
                Assert.Equal(4, insp.DefaultStreams);
                Assert.Equal(0, insp.WinBtrfsStreams);
                Assert.Equal(4, insp.ReservedUserXattrs);
                Assert.Equal("default", insp.DetectedLayout);

                ulong genBefore = fs.Superblock.Generation;
                var dry = fs.MigrateAdsLayout(new AdsMigrateOptions
                {
                    TargetLayout = AdsLayout.WinBtrfs,
                    DryRun = true,
                    Conflict = AdsConflictPolicy.Error,
                });
                Assert.False(dry.Committed);
                Assert.Equal(3, dry.Migrated);
                Assert.Equal(1, dry.ReadOnlySubvolsSkipped);
                Assert.Equal(genBefore, fs.Superblock.Generation);

                var mig1 = fs.MigrateAdsLayout(new AdsMigrateOptions
                {
                    TargetLayout = AdsLayout.WinBtrfs,
                    DryRun = false,
                    Conflict = AdsConflictPolicy.Error,
                });
                Assert.True(mig1.Committed);
                Assert.Equal(3, mig1.Migrated);
                Assert.Equal(1, mig1.ReadOnlySubvolsSkipped);
                Assert.Equal(4, mig1.ReservedPreserved);

                Assert.Equal("[ZoneTransfer]\r\nZoneId=3\r\n", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.Zone.Identifier")));
                Assert.Empty(fs.GetXattr("/doc.txt", "user.EmptyStream"));
                Assert.Throws<BtrfsException>(() => fs.GetXattr("/doc.txt", "user.ads.Zone.Identifier"));
                Assert.Equal("0x22", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.DOSATTRIB")));
                Assert.Equal("ea-blob", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.EA")));
                Assert.Equal("rp-blob", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.reparse")));
                Assert.Equal("1", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.casesensitive")));
                Assert.Equal("acl-bytes", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "security.NTACL")));
                Assert.Equal("alice", Encoding.UTF8.GetString(fs.GetXattr("/work/note.txt", "user.Author")));
                // RO snapshot remains untouched!
                Assert.Equal("alice", Encoding.UTF8.GetString(fs.GetXattr("/snap_ro/note.txt", "user.ads.Author")));
                Assert.Throws<BtrfsException>(() => fs.GetXattr("/snap_ro/note.txt", "user.Author"));

                var mig2 = fs.MigrateAdsLayout(new AdsMigrateOptions
                {
                    TargetLayout = AdsLayout.Default,
                    DryRun = false,
                    Conflict = AdsConflictPolicy.Error,
                });
                Assert.True(mig2.Committed);
                Assert.Equal(3, mig2.Migrated);
                Assert.Equal("[ZoneTransfer]\r\nZoneId=3\r\n", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.ads.Zone.Identifier")));
                Assert.Equal("0x22", Encoding.UTF8.GetString(fs.GetXattr("/doc.txt", "user.DOSATTRIB")));
            }

            using (var roDevs = DeviceSet.Open(img, readOnly: true))
            using (var roFs = BtrfsFileSystem.Open(roDevs))
            {
                var chk = roFs.Check(repair: false, checkData: true);
                Assert.Equal(0, chk.Errors);
            }
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void AdsMigrateConflictPolicies_FailClosedAndProtectReservedKeys()
    {
        string dir = Path.Combine(Path.GetTempPath(), "btrfs-win-cs-adsc-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(dir);
        try
        {
            string img = CreateFreshImage(dir, "ads_conflict.img");
            using var devs = DeviceSet.Open(img, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });

            fs.WriteFile("/a.txt", "a"u8, 0x1A4);
            fs.WriteFile("/b.txt", "b"u8, 0x1A4);
            fs.SetXattr("/a.txt", "user.ads.Clean", "clean"u8);
            fs.SetXattr("/b.txt", "user.ads.Same", "same"u8);
            fs.SetXattr("/b.txt", "user.Same", "same"u8);
            fs.SetXattr("/b.txt", "user.ads.Diff", "from-default"u8);
            fs.SetXattr("/b.txt", "user.Diff", "from-winbtrfs"u8);

            Assert.Throws<BtrfsException>(() => fs.MigrateAdsLayout(new AdsMigrateOptions
            {
                TargetLayout = AdsLayout.WinBtrfs,
                Conflict = AdsConflictPolicy.Error,
            }));
            // Zero partial writes on fail-closed abort!
            Assert.Equal("clean", Encoding.UTF8.GetString(fs.GetXattr("/a.txt", "user.ads.Clean")));

            var skip = fs.MigrateAdsLayout(new AdsMigrateOptions
            {
                TargetLayout = AdsLayout.WinBtrfs,
                Conflict = AdsConflictPolicy.Skip,
            });
            Assert.Equal(1, skip.Migrated);
            Assert.Equal(1, skip.Deduplicated);
            Assert.Equal(1, skip.SkippedConflicts);
            Assert.Throws<BtrfsException>(() => fs.GetXattr("/b.txt", "user.ads.Same"));
            Assert.Equal("from-winbtrfs", Encoding.UTF8.GetString(fs.GetXattr("/b.txt", "user.Diff")));

            var ov = fs.MigrateAdsLayout(new AdsMigrateOptions
            {
                TargetLayout = AdsLayout.WinBtrfs,
                Conflict = AdsConflictPolicy.Overwrite,
            });
            Assert.Equal(1, ov.Overwritten);
            Assert.Equal("from-default", Encoding.UTF8.GetString(fs.GetXattr("/b.txt", "user.Diff")));
            Assert.Throws<BtrfsException>(() => fs.GetXattr("/b.txt", "user.ads.Diff"));

            // Reserved key must NEVER be overwritten even under Overwrite policy!
            fs.SetXattr("/a.txt", "user.DOSATTRIB", "0x20"u8);
            fs.SetXattr("/a.txt", "user.ads.DOSATTRIB", "evil"u8);
            var ex = Assert.Throws<BtrfsException>(() => fs.MigrateAdsLayout(new AdsMigrateOptions
            {
                TargetLayout = AdsLayout.WinBtrfs,
                Conflict = AdsConflictPolicy.Overwrite,
            }));
            Assert.Contains("reserved", ex.Message, StringComparison.OrdinalIgnoreCase);
            Assert.Equal("0x20", Encoding.UTF8.GetString(fs.GetXattr("/a.txt", "user.DOSATTRIB")));
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void WinFspHost_WinBtrfsAdsLayout_ProtectsReservedKeysAndIsolatesEaInUserEa()
    {
        string dir = Path.Combine(Path.GetTempPath(), "btrfs-win-cs-wbhost-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(dir);
        try
        {
            string img = CreateFreshImage(dir, "wb_host.img");
            using var devs = DeviceSet.Open(img, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            using var host = new WinFspHost(
                fs,
                devs.Members[0].Device,
                fs.Superblock.SectorSize,
                enableStreams: true,
                adsLayout: AdsLayout.WinBtrfs);

            fs.WriteFile("/f.txt", "body"u8, 0x1A4);
            fs.SetXattr("/f.txt", "user.DOSATTRIB", "0x22"u8);
            fs.SetXattr("/f.txt", "user.reparse", "rp"u8);
            fs.SetXattr("/f.txt", "user.casesensitive", "1"u8);
            fs.SetXattr("/f.txt", "user.ads.Legacy", "old"u8);

            // Opening/creating reserved keys as ADS must fail with StatusObjectNameInvalid.
            foreach (string bad in new[] { "DOSATTRIB", "dosattrib", "EA", "reparse", "casesensitive", "ads.Legacy" })
            {
                Assert.Equal(WinFspAbi.StatusObjectNameInvalid, host.HandleCreateEx($@"\f.txt:{bad}", 0, 0, [], out _));
                Assert.Equal(WinFspAbi.StatusObjectNameInvalid, host.HandleOpen($@"\f.txt:{bad}", 0, out _));
            }

            // Create and write WinBtrfs ADS -> stored in user.Zone.Identifier.
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleCreateEx(@"\f.txt:Zone.Identifier", 0, 0, [], out nint hStream));
            byte[] zoneBytes = Encoding.UTF8.GetBytes("[ZoneTransfer]\r\nZoneId=3\r\n");
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleOpen(@"\f.txt:zone.identifier", 0, out nint hStreamCi));
            Assert.Equal(hStream, hStreamCi);
            Assert.Contains("user.Zone.Identifier", fs.ListXattrs("/f.txt"));
            Assert.DoesNotContain("user.ads.Zone.Identifier", fs.ListXattrs("/f.txt"));

            // Set NT EA via HandleSetEa -> stored in user.EA, NOT user.AUTHOR, and NOT leaking into GetStreamInfo!
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleOpen(@"\f.txt", 0, out nint hFile));
            byte[] eaBuf = WinFspAbi.SerializeFullEaBuffer([("Author", "bob"u8.ToArray(), 0)]);
            FspFileInfo fiAfterEa = default;
            Assert.Equal(WinFspAbi.StatusSuccess, host.HandleSetEa(hFile, eaBuf, &fiAfterEa));
            Assert.Equal((uint)(5 + 6 + 3), fiAfterEa.EaSize);
            Assert.Contains("user.EA", fs.ListXattrs("/f.txt"));
            Assert.DoesNotContain("user.AUTHOR", fs.ListXattrs("/f.txt"));

            // Verify GetStreamInfo enumerates ONLY unnamed $DATA + Zone.Identifier (no DOSATTRIB/EA/reparse/casesensitive/ads.Legacy/AUTHOR)!
            byte[] sbuf = new byte[4096];
            uint sxfer = 0;
            fixed (byte* pSBuf = sbuf)
                Assert.Equal(WinFspAbi.StatusSuccess, host.HandleGetStreamInfo(hFile, pSBuf, (uint)sbuf.Length, &sxfer));
            var streamNames = new List<string>();
            int pos = 0;
            while (pos < sxfer)
            {
                ushort sz = BinaryPrimitives.ReadUInt16LittleEndian(sbuf.AsSpan(pos, 2));
                if (sz < 24) break;
                string sname = Encoding.Unicode.GetString(sbuf, pos + 24, sz - 24);
                streamNames.Add(sname);
                pos = (pos + sz + 7) & ~7;
            }
            Assert.Equal(["", "Zone.Identifier"], streamNames);

            // Verify LiveUpgradeMountConfig round-trips adsLayout cleanly.
            var cfg = new WinFspLiveUpgradeMountConfig
            {
                DeviceSpec = img,
                MountPoint = "Z:",
                EnableStreams = true,
                AdsLayout = "winbtrfs",
            };
            byte[] json = WinFspLiveUpgrade.SerializePayloadUtf8(new WinFspLiveUpgradeHandoffPayload { Config = cfg });
            var dec = WinFspLiveUpgrade.DeserializePayloadUtf8(json);
            Assert.Equal(AdsLayout.WinBtrfs, dec.Config.EffectiveAdsLayout);
            Assert.Equal(AdsLayout.WinBtrfs, dec.Config.ApplyOverrides(new WinFspLiveUpgradeHandoffRequest(), "Z:").EffectiveAdsLayout);

            _ = zoneBytes;
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
        }
    }

    private sealed class FakeLauncherBackend : ILauncherBackend
    {
        public bool Admin;
        public LauncherWinServiceStatus Svc = new() { Installed = true, State = "Running", StartType = "Automatic" };
        public Dictionary<string, LauncherServiceRecord> Records = new(StringComparer.OrdinalIgnoreCase);

        public bool IsAdmin() => Admin;
        public LauncherWinServiceStatus QueryLauncherService() => Svc;
        public LauncherServiceRecord ReadServiceRecord(string serviceName) =>
            Records.TryGetValue(serviceName, out var r)
                ? r
                : new LauncherServiceRecord { KeyPath = $"{LauncherManager.WinFspServicesFullRegPath}\\{serviceName}" };
        public void WriteServiceRecord(LauncherServiceRegConfig cfg) =>
            Records[cfg.ServiceName] = new LauncherServiceRecord
            {
                Registered = true,
                KeyPath = $"{LauncherManager.WinFspServicesFullRegPath}\\{cfg.ServiceName}",
                Executable = cfg.Executable,
                CommandLine = cfg.CommandLine,
                WorkDirectory = cfg.WorkDirectory,
                Security = cfg.Security,
                JobControl = cfg.JobControl,
                HasJobControl = true,
            };
        public bool DeleteServiceRecord(string serviceName) => Records.Remove(serviceName);
    }

    [Fact]
    public void LauncherManifestValidation_RegExportAndGuardrails()
    {
        byte[] validJson = """
        {
          "version": 1,
          "mounts": [
            {
              "name": "data-vol",
              "devices": "D:\\images\\data.vhdx",
              "subvol": "@data",
              "mountPoint": "m:\\",
              "compress": "zstd",
              "profile": "ssd",
              "postSbSync": "on-flush",
              "adsLayout": "winbtrfs",
              "vhdxLog": true,
              "acl": true,
              "caseSensitive": true,
              "metricsFile": "C:\\logs\\metrics.json",
              "eventLog": "C:\\logs\\events.jsonl",
              "controlPipe": "btrfs-win-data"
            },
            {
              "name": "ro-degraded",
              "devices": "D:\\images\\d1.img,D:\\images\\d2.img",
              "scanDir": "D:\\images",
              "unc": "\\\\btrfs-win\\ro-degraded",
              "readOnly": true,
              "degraded": true,
              "streams": false
            }
          ]
        }
        """u8.ToArray();

        var m = LauncherManifestParser.ParseAndValidate(validJson);
        Assert.Equal(1, m.Version);
        Assert.Equal(2, m.Mounts.Count);
        Assert.Equal("M:", m.Mounts[0].MountPoint);
        Assert.True(m.Mounts[0].Streams);
        Assert.Equal(AdsLayout.WinBtrfs, m.Mounts[0].AdsLayout);
        Assert.False(m.Mounts[1].Streams);
        Assert.Equal(@"\btrfs-win\ro-degraded", m.Mounts[1].Unc);

        var r1 = LauncherManifestParser.ResolveProfileSpec(m, "data-vol", "");
        Assert.Equal("M:", r1.EffectiveMount);
        Assert.Equal(string.Empty, r1.EffectiveUnc);

        var r2 = LauncherManifestParser.ResolveProfileSpec(m, @"\btrfs-win\DATA-VOL", "z:");
        Assert.Equal("Z:", r2.EffectiveMount);
        Assert.Equal(@"\btrfs-win\DATA-VOL", r2.EffectiveUnc);
        Assert.Equal("winbtrfs", r2.ToMountConfig().AdsLayout);

        // Strict fail-closed checks
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":2,"mounts":[{"name":"a","devices":"x.img"}]}"""u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":1,"mounts":[{"name":"a","devices":"x.img","unknownField":1}]}"""u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":1,"mounts":[{"name":"A","devices":"a.img"},{"name":"a","devices":"b.img"}]}"""u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":1,"mounts":[{"name":"a","devices":"C:\\dir\\..\\secret.img"}]}"""u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":1,"mounts":[{"name":"a","devices":"a.img","degraded":true}]}"""u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":1,"mounts":[{"name":"a","devices":"a.img","readOnly":true,"compress":"zstd"}]}"""u8));
        Assert.Throws<ArgumentException>(() => LauncherManifestParser.ParseAndValidate("""{"version":1,"mounts":[{"name":"a","devices":"a.img","readOnly":true,"vhdxLog":true}]}"""u8));

        // .reg export UTF-16LE BOM + escaping + no default Security weakening
        var regCfg = new LauncherServiceRegConfig
        {
            ServiceName = "btrfs-win",
            Executable = @"C:\Program Files\btrfs-win\btrfs-win-csharp.exe",
            ConfigPath = @"C:\ProgramData\btrfs-win\mounts.json",
            CommandLine = LauncherManager.BuildCommandLine(@"C:\ProgramData\btrfs-win\mounts.json"),
            JobControl = 1,
        };
        string regText = LauncherManager.ExportRegText(regCfg);
        Assert.StartsWith("Windows Registry Editor Version 5.00\r\n\r\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\WOW6432Node\\WinFsp\\Services\\btrfs-win]\r\n", regText);
        Assert.Contains("\"Executable\"=\"C:\\\\Program Files\\\\btrfs-win\\\\btrfs-win-csharp.exe\"", regText);
        Assert.Contains("\"CommandLine\"=\"launcher run -config \\\"C:\\\\ProgramData\\\\btrfs-win\\\\mounts.json\\\" %1 %2\"", regText);
        Assert.Contains("\"JobControl\"=dword:00000001", regText);
        Assert.DoesNotContain("\"Security\"", regText);
        byte[] u16 = LauncherManager.EncodeUtf16LeWithBom(regText);
        Assert.Equal(0xFF, u16[0]);
        Assert.Equal(0xFE, u16[1]);
        Assert.Equal(regText, Encoding.Unicode.GetString(u16, 2, u16.Length - 2));

        // Guardrails
        var fb = new FakeLauncherBackend { Admin = false };
        var mgr = new LauncherManager(fb);
        Assert.Throws<InvalidOperationException>(() => mgr.Register(regCfg, confirmed: false));
        Assert.Throws<UnauthorizedAccessException>(() => mgr.Register(regCfg, confirmed: true));
        fb.Admin = true;
        mgr.Register(regCfg, confirmed: true);
        Assert.True(mgr.Status("btrfs-win").Registry.Registered);
        Assert.Throws<InvalidOperationException>(() => mgr.Unregister("btrfs-win", confirmed: false));
        Assert.True(mgr.Unregister("btrfs-win", confirmed: true));
    }
}
