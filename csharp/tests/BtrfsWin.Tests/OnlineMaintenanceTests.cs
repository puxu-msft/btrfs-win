using System.Buffers.Binary;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Web;
using BtrfsWin.Core.WinFsp;
using Xunit;

namespace BtrfsWin.Tests;

public sealed class OnlineMaintenanceTests
{
    private static string CreateSeededDupImage(string dir)
    {
        string path = Path.Combine(dir, "online_maint_cs.img");
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.None))
            fs.SetLength(96L * 1024 * 1024);

        using (var dev = FileBlockDevice.Open(path, readOnly: false))
        {
            var mkOpts = MkfsOptions.Default();
            mkOpts.DataProfile = BtrfsConstants.BlockGroupDup;
            mkOpts.HasDataProfile = true;
            mkOpts.MetadataProfile = BtrfsConstants.BlockGroupDup;
            mkOpts.HasMetadataProfile = true;
            BtrfsMkfs.Format([dev], mkOpts);

            using var btrfs = BtrfsFileSystem.Open(dev, new BtrfsOptions { SyncMode = true });
            byte[] payload = new byte[64 * 1024];
            for (int i = 0; i < payload.Length; i++)
                payload[i] = (byte)((i * 31 + 7) & 0xFF);
            for (int f = 0; f < 6; f++)
                btrfs.WriteFile($"/seed_{f}.bin", payload, 0x1A4);
            btrfs.Flush();
        }
        return path;
    }

    private static MaintenanceStatus WaitMaintIdle(BtrfsFileSystem fs, string filterType)
    {
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (DateTime.UtcNow < deadline)
        {
            var st = fs.Maintenance.Status(filterType);
            if (st.State != OnlineMaintenanceManager.StateRunning)
                return st;
            Thread.Sleep(15);
        }
        throw new TimeoutException($"Timed out waiting for maintenance {filterType}");
    }

    [Fact]
    public unsafe void WinBtrfsIoctl_ReadOnlyFailClosedAndLiveTrigger()
    {
        string dir = Path.Combine(Path.GetTempPath(), "btrfs_cs_maint_" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(dir);
        try
        {
            string imgPath = CreateSeededDupImage(dir);
            string evPath = Path.Combine(dir, "events.jsonl");
            var evLog = new BtrfsEventLog(evPath);

            byte[] balIn = new byte[WinBtrfsIoctl.SizeofBtrfsStartBalance];
            BinaryPrimitives.WriteUInt64LittleEndian(balIn.AsSpan(0, 8), WinBtrfsIoctl.BtrfsBalanceOptsEnabled | WinBtrfsIoctl.BtrfsBalanceOptsUsage);
            balIn[77] = 100;

            // 1. Read-only mount rejects write/repair IOCTLs with STATUS_MEDIA_WRITE_PROTECTED.
            using (var roDev = FileBlockDevice.Open(imgPath, readOnly: true))
            using (var roFs = BtrfsFileSystem.Open(roDev, new BtrfsOptions { EventLog = evLog }))
            using (var roHost = new WinFspHost(roFs, roDev, 4096))
            {
                Assert.Equal(WinFspAbi.StatusSuccess, roHost.HandleOpen(@"\seed_0.bin", 0, out nint rwH, grantedAccess: WinFspAbi.GenericAll));
                foreach (uint code in new[] { WinBtrfsIoctl.FsctlBtrfsStartBalance, WinBtrfsIoctl.IoctlBtrfsStartBalance })
                    Assert.Equal(WinFspAbi.StatusMediaWriteProtected, roHost.HandleControl(rwH, code, balIn, Span<byte>.Empty, out _));
                foreach (uint code in new[] { WinBtrfsIoctl.FsctlBtrfsStartScrub, WinBtrfsIoctl.IoctlBtrfsStartScrub })
                    Assert.Equal(WinFspAbi.StatusMediaWriteProtected, roHost.HandleControl(rwH, code, ReadOnlySpan<byte>.Empty, Span<byte>.Empty, out _));
                foreach (uint code in new[] { WinBtrfsIoctl.FsctlFileLevelTrim, WinBtrfsIoctl.IoctlBtrfsDiscard })
                    Assert.Equal(WinFspAbi.StatusMediaWriteProtected, roHost.HandleControl(rwH, code, ReadOnlySpan<byte>.Empty, Span<byte>.Empty, out _));

                // Read-only scrub flag IS permitted on RO mount.
                byte[] roFlag = new byte[4];
                BinaryPrimitives.WriteUInt32LittleEndian(roFlag, WinBtrfsIoctl.BtrfsScrubFlagReadOnly);
                Assert.Equal(WinFspAbi.StatusSuccess, roHost.HandleControl(rwH, WinBtrfsIoctl.IoctlBtrfsStartScrub, roFlag, Span<byte>.Empty, out _));
                var roScrub = WaitMaintIdle(roFs, OnlineMaintenanceManager.TypeScrub);
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, roScrub.State);
            }

            // 2. RW mount with read-only handle rejects write/repair IOCTLs with STATUS_ACCESS_DENIED (WFS-06).
            using (var rwDev = FileBlockDevice.Open(imgPath, readOnly: false))
            using (var rwFs = BtrfsFileSystem.Open(rwDev, new BtrfsOptions { EventLog = evLog }))
            using (var rwHost = new WinFspHost(rwFs, rwDev, 4096))
            {
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleOpen(@"\", 0, out nint roHandle, grantedAccess: WinFspAbi.FileReadData | WinFspAbi.GenericRead));
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleOpen(@"\seed_0.bin", 0, out nint rwHandle, grantedAccess: WinFspAbi.FileReadData | WinFspAbi.FileWriteData | WinFspAbi.GenericWrite));

                foreach (uint code in new[] { WinBtrfsIoctl.FsctlBtrfsStartBalance, WinBtrfsIoctl.IoctlBtrfsStartBalance })
                    Assert.Equal(WinFspAbi.StatusAccessDenied, rwHost.HandleControl(roHandle, code, balIn, Span<byte>.Empty, out _));
                foreach (uint code in new[] { WinBtrfsIoctl.FsctlBtrfsStartScrub, WinBtrfsIoctl.IoctlBtrfsStartScrub })
                    Assert.Equal(WinFspAbi.StatusAccessDenied, rwHost.HandleControl(roHandle, code, ReadOnlySpan<byte>.Empty, Span<byte>.Empty, out _));
                foreach (uint code in new[] { WinBtrfsIoctl.FsctlFileLevelTrim, WinBtrfsIoctl.IoctlBtrfsDiscard })
                    Assert.Equal(WinFspAbi.StatusAccessDenied, rwHost.HandleControl(roHandle, code, ReadOnlySpan<byte>.Empty, Span<byte>.Empty, out _));

                // 3. Trigger real WinBtrfs scrub -> QUERY_SCRUB, balance (DUP -> single) -> QUERY_BALANCE, FILE_LEVEL_TRIM!
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleControl(rwHandle, WinBtrfsIoctl.FsctlBtrfsStartScrub, ReadOnlySpan<byte>.Empty, Span<byte>.Empty, out _));
                var scSt = WaitMaintIdle(rwFs, OnlineMaintenanceManager.TypeScrub);
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, scSt.State);
                Assert.True(scSt.Scrub is { TreeBlocksChecked: > 0 });

                byte[] qScrub = new byte[WinBtrfsIoctl.SizeofBtrfsQueryScrub];
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleControl(roHandle, WinBtrfsIoctl.FsctlBtrfsQueryScrub, ReadOnlySpan<byte>.Empty, qScrub, out uint scBytes));
                Assert.Equal((uint)WinBtrfsIoctl.SizeofBtrfsQueryScrub, scBytes);
                Assert.Equal(WinBtrfsIoctl.BtrfsScrubStopped, BinaryPrimitives.ReadUInt32LittleEndian(qScrub.AsSpan(0, 4)));
                Assert.True(BinaryPrimitives.ReadUInt64LittleEndian(qScrub.AsSpan(40, 8)) > 0);

                byte[] balConv = new byte[WinBtrfsIoctl.SizeofBtrfsStartBalance];
                BinaryPrimitives.WriteUInt64LittleEndian(balConv.AsSpan(0, 8), WinBtrfsIoctl.BtrfsBalanceOptsEnabled | WinBtrfsIoctl.BtrfsBalanceOptsConvert);
                BinaryPrimitives.WriteUInt64LittleEndian(balConv.AsSpan(80, 8), WinBtrfsIoctl.BtrfsAvailAllocBitSingle);
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleControl(rwHandle, WinBtrfsIoctl.IoctlBtrfsStartBalance, balConv, Span<byte>.Empty, out _));
                var balSt = WaitMaintIdle(rwFs, OnlineMaintenanceManager.TypeBalance);
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, balSt.State);
                Assert.True(balSt.Balance is { DataChunksRelocated: > 0 });

                byte[] qBal = new byte[WinBtrfsIoctl.SizeofBtrfsQueryBalance];
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleControl(roHandle, WinBtrfsIoctl.FsctlBtrfsQueryBalance, ReadOnlySpan<byte>.Empty, qBal, out uint balBytes));
                Assert.Equal((uint)WinBtrfsIoctl.SizeofBtrfsQueryBalance, balBytes);
                Assert.Equal(WinBtrfsIoctl.BtrfsAvailAllocBitSingle, BinaryPrimitives.ReadUInt64LittleEndian(qBal.AsSpan(32 + 80, 8)));

                byte[] trimIn = new byte[WinBtrfsIoctl.SizeofFileLevelTrimHeader + WinBtrfsIoctl.SizeofFileLevelTrimRange];
                BinaryPrimitives.WriteUInt32LittleEndian(trimIn.AsSpan(4, 4), 1);
                BinaryPrimitives.WriteUInt64LittleEndian(trimIn.AsSpan(16, 8), 65536);
                byte[] trimOut = new byte[WinBtrfsIoctl.SizeofFileLevelTrimOutput];
                Assert.Equal(WinFspAbi.StatusSuccess, rwHost.HandleControl(rwHandle, WinBtrfsIoctl.IoctlBtrfsDiscard, trimIn, trimOut, out uint trimBytes));
                Assert.Equal((uint)WinBtrfsIoctl.SizeofFileLevelTrimOutput, trimBytes);
                Assert.Equal(1u, BinaryPrimitives.ReadUInt32LittleEndian(trimOut));

                // Verify metrics.json & events.jsonl
                byte[] mJson = BtrfsMetrics.SerializeSnapshotJson(rwFs);
                using var doc = JsonDocument.Parse(mJson);
                var mSec = doc.RootElement.GetProperty("maintenance");
                Assert.True(mSec.GetProperty("scrub_runs").GetInt64() >= 1);
                Assert.True(mSec.GetProperty("balance_runs").GetInt64() >= 1);
                Assert.True(mSec.GetProperty("discard_runs").GetInt64() >= 1);
                Assert.True(mSec.GetProperty("ioctl_denied").GetInt64() >= 6);

                string evText = File.ReadAllText(evPath);
                Assert.Contains("\"maintenance_started\"", evText);
                Assert.Contains("\"maintenance_completed\"", evText);
                Assert.Contains("\"maintenance_rejected\"", evText);

                var chk = rwFs.Check(repair: false, checkData: true);
                Assert.Equal(0, chk.Remaining);
            }
        }
        finally
        {
            try { Directory.Delete(dir, true); } catch { }
        }
    }

    [Fact]
    public async Task ControlPipeOnlineMaintenance_ConcurrentWritesAndPreCancel()
    {
        string dir = Path.Combine(Path.GetTempPath(), "btrfs_cs_pipe_" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(dir);
        try
        {
            string imgPath = CreateSeededDupImage(dir);
            using var dev = FileBlockDevice.Open(imgPath, readOnly: false);
            using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions());

            // Pre-cancelled control methods return Cancelled cleanly.
            using var preCts = new CancellationTokenSource();
            preCts.Cancel();
            Assert.Throws<BtrfsException>(() => fs.ScrubWithControl(false, preCts.Token, null));
            Assert.Throws<BtrfsException>(() => fs.BalanceWithControl(new BalanceOptions { DataConvertProfile = 0 }, preCts.Token, null));
            Assert.Throws<BtrfsException>(() => fs.DiscardFreeSpaceWithControl(preCts.Token, null));

            string pipeName = "btrfs-win-cs-maint-" + Guid.NewGuid().ToString("N")[..10];
            using var srvCts = new CancellationTokenSource();
            var srvTask = Task.Run(() =>
            {
                while (!srvCts.IsCancellationRequested)
                {
                    try
                    {
                        using var srv = WinFspLiveUpgrade.CreateControlPipeServer(pipeName);
                        srv.WaitForConnectionAsync(srvCts.Token).GetAwaiter().GetResult();
                        string? msg = WinFspLiveUpgrade.ReadFrame(srv);
                        if (msg is null) continue;
                        int tab = msg.IndexOf('\t');
                        string cmd = tab >= 0 ? msg[..tab] : msg;
                        string arg = tab >= 0 ? msg[(tab + 1)..] : string.Empty;
                        if (WinFspMaintenancePipe.TryHandleControlCommand(fs, cmd, arg, out string reply))
                            WinFspLiveUpgrade.WriteFrame(srv, reply);
                    }
                    catch (OperationCanceledException) { break; }
                    catch { Thread.Sleep(10); }
                }
            });

            // Concurrent background writers while online scrub, balance, and discard execute via control pipe!
            Exception? writeEx = null;
            using var writerCts = new CancellationTokenSource();
            var writerTask = Task.Run(() =>
            {
                byte[] buf = new byte[16 * 1024];
                Array.Fill(buf, (byte)0x5A);
                int idx = 0;
                while (!writerCts.IsCancellationRequested)
                {
                    try
                    {
                        fs.WriteFile($"/live_{idx++ % 10}.bin", buf, 0x1A4);
                        Thread.Sleep(5);
                    }
                    catch (Exception ex)
                    {
                        writeEx ??= ex;
                        return;
                    }
                }
            });

            try
            {
                var sc = WinFspMaintenancePipe.RunViaPipe(pipeName, new MaintenanceStartRequest { Type = "scrub", Repair = true }, TimeSpan.FromSeconds(30));
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, sc.State);

                var bal = WinFspMaintenancePipe.RunViaPipe(pipeName, new MaintenanceStartRequest { Type = "balance", Dconvert = "single" }, TimeSpan.FromSeconds(30));
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, bal.State);

                var disc = WinFspMaintenancePipe.RunViaPipe(pipeName, new MaintenanceStartRequest { Type = "discard" }, TimeSpan.FromSeconds(30));
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, disc.State);

                var q = WinFspMaintenancePipe.SendStatus(pipeName, "balance");
                Assert.Equal(OnlineMaintenanceManager.StateCompleted, q.State);

                Assert.Throws<MaintenancePipeException>(() => WinFspMaintenancePipe.SendCancel(pipeName, "balance"));
            }
            finally
            {
                writerCts.Cancel();
                await writerTask.WaitAsync(TimeSpan.FromSeconds(10));
                srvCts.Cancel();
                await srvTask.WaitAsync(TimeSpan.FromSeconds(5));
            }

            Assert.Null(writeEx);
            fs.Flush();
            var chk = fs.Check(repair: false, checkData: true);
            Assert.Equal(0, chk.Remaining);
        }
        finally
        {
            try { Directory.Delete(dir, true); } catch { }
        }
    }

    [Fact]
    public async Task WebControlPlane_RoutesMountedScrubBalanceDiscardToControlPipe()
    {
        string dir = Path.Combine(Path.GetTempPath(), "btrfs_cs_webmaint_" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(dir);
        try
        {
            string imgPath = CreateSeededDupImage(dir);
            using var dev = FileBlockDevice.Open(imgPath, readOnly: false);
            using var fs = BtrfsFileSystem.Open(dev, new BtrfsOptions());

            string pipeName = "btrfs-win-cs-webmaint-" + Guid.NewGuid().ToString("N")[..10];
            using var srvCts = new CancellationTokenSource();
            var srvTask = Task.Run(() =>
            {
                while (!srvCts.IsCancellationRequested)
                {
                    try
                    {
                        using var srv = WinFspLiveUpgrade.CreateControlPipeServer(pipeName);
                        srv.WaitForConnectionAsync(srvCts.Token).GetAwaiter().GetResult();
                        string? msg = WinFspLiveUpgrade.ReadFrame(srv);
                        if (msg is null) continue;
                        int tab = msg.IndexOf('\t');
                        string cmd = tab >= 0 ? msg[..tab] : msg;
                        string arg = tab >= 0 ? msg[(tab + 1)..] : string.Empty;
                        if (WinFspMaintenancePipe.TryHandleControlCommand(fs, cmd, arg, out string reply))
                            WinFspLiveUpgrade.WriteFrame(srv, reply);
                    }
                    catch (OperationCanceledException) { break; }
                    catch { Thread.Sleep(10); }
                }
            });

            using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
            {
                ListenAddr = "127.0.0.1:0",
                StateFilePath = Path.Combine(dir, "state.json"),
            });
            cp.Start();
            using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

            try
            {
                using var regResp = await http.PostAsync("/api/v1/volumes/register",
                    new StringContent(JsonSerializer.Serialize(new { name = "web-online", devices = new[] { imgPath } }), Encoding.UTF8, "application/json"));
                Assert.Equal(HttpStatusCode.OK, regResp.StatusCode);
                using var regDoc = JsonDocument.Parse(await regResp.Content.ReadAsStringAsync());
                string volId = regDoc.RootElement.GetProperty("volumes")[0].GetProperty("id").GetString()!;

                cp.Mounts.RegisterSimulatedMountForTest(volId, [imgPath], "Y:", readOnly: false, controlPipe: pipeName);

                // 1. Mounted scrub -repair -> 200 OK (online=true), NOT 409 VOLUME_MOUNTED!
                using (var r = await http.PostAsync($"/api/v1/volumes/{volId}/ops/scrub",
                    new StringContent("""{"repair":true}""", Encoding.UTF8, "application/json")))
                {
                    Assert.Equal(HttpStatusCode.OK, r.StatusCode);
                    using var doc = JsonDocument.Parse(await r.Content.ReadAsStringAsync());
                    Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                    Assert.True(doc.RootElement.GetProperty("online").GetBoolean());
                }

                // 2. Mounted balance (-dconvert single) -> 200 OK (online=true)!
                using (var r = await http.PostAsync($"/api/v1/volumes/{volId}/ops/balance",
                    new StringContent("""{"dconvert":"single"}""", Encoding.UTF8, "application/json")))
                {
                    Assert.Equal(HttpStatusCode.OK, r.StatusCode);
                    using var doc = JsonDocument.Parse(await r.Content.ReadAsStringAsync());
                    Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                    Assert.True(doc.RootElement.GetProperty("online").GetBoolean());
                    Assert.True(doc.RootElement.GetProperty("dataChunksRelocated").GetInt32() > 0);
                }

                // 3. Mounted discard -> 200 OK (online=true)!
                using (var r = await http.PostAsync($"/api/v1/volumes/{volId}/ops/discard",
                    new StringContent("{}", Encoding.UTF8, "application/json")))
                {
                    Assert.Equal(HttpStatusCode.OK, r.StatusCode);
                    using var doc = JsonDocument.Parse(await r.Content.ReadAsStringAsync());
                    Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
                    Assert.True(doc.RootElement.GetProperty("online").GetBoolean());
                }

                // 4. GET /ops/maintenance returns live completed balance status!
                using (var r = await http.GetAsync($"/api/v1/volumes/{volId}/ops/maintenance?type=balance"))
                {
                    Assert.Equal(HttpStatusCode.OK, r.StatusCode);
                    using var doc = JsonDocument.Parse(await r.Content.ReadAsStringAsync());
                    Assert.Equal("completed", doc.RootElement.GetProperty("state").GetString());
                    Assert.Equal("balance", doc.RootElement.GetProperty("type").GetString());
                }

                // 5. POST /ops/maintenance/cancel when idle returns 409 MAINTENANCE_NOT_RUNNING!
                using (var r = await http.PostAsync($"/api/v1/volumes/{volId}/ops/maintenance/cancel",
                    new StringContent("""{"type":"balance"}""", Encoding.UTF8, "application/json")))
                {
                    Assert.Equal(HttpStatusCode.Conflict, r.StatusCode);
                    using var doc = JsonDocument.Parse(await r.Content.ReadAsStringAsync());
                    Assert.Equal("MAINTENANCE_NOT_RUNNING", doc.RootElement.GetProperty("code").GetString());
                }
            }
            finally
            {
                srvCts.Cancel();
                await srvTask.WaitAsync(TimeSpan.FromSeconds(5));
            }
        }
        finally
        {
            try { Directory.Delete(dir, true); } catch { }
        }
    }
}
