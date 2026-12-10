using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.Web;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

[Collection("WslOracle")]
public sealed class Phase7WebControlPlaneTests(ITestOutputHelper output)
{
    private static string TempDir(string tag)
    {
        string dir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-p7", tag);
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

    private static void RunWslCheck(params string[] imgPaths)
    {
        var sb = new StringBuilder();
        sb.AppendLine("set -e");
        foreach (string img in imgPaths)
            sb.AppendLine($"btrfs check --readonly --check-data-csum \"{ToWslPath(img)}\"");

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
        proc.StandardInput.Write(sb.ToString().Replace("\r\n", "\n"));
        proc.StandardInput.Close();
        var outTask = proc.StandardOutput.ReadToEndAsync();
        var errTask = proc.StandardError.ReadToEndAsync();
        Assert.True(proc.WaitForExit(60_000), "WSL btrfs check timed out");
        string stdout = outTask.GetAwaiter().GetResult();
        string stderr = errTask.GetAwaiter().GetResult();
        Assert.True(proc.ExitCode == 0, $"btrfs check failed:\n{stdout}\n{stderr}");
    }

    private static StringContent JsonBody(string json) =>
        new(json, Encoding.UTF8, "application/json");

    [Fact]
    [Trait("Category", "WslOracle")]
    public async Task WebControlPlane_FullRestApiV1_EndToEnd_And_WslVerified()
    {
        string dir = TempDir("api_e2e");
        string scanDir = Path.Combine(dir, "scan");
        Directory.CreateDirectory(scanDir);
        string srcImg = Path.Combine(scanDir, "vol_src.img");
        string dstImg = Path.Combine(dir, "vol_dst.img");
        File.Copy(Path.Combine(TestPaths.FixturesDir, "rw_base_default.img"), srcImg, overwrite: true);
        File.Copy(Path.Combine(TestPaths.FixturesDir, "rw_base_default.img"), dstImg, overwrite: true);
        File.WriteAllText(Path.Combine(scanDir, "ignore_me.txt"), "not a btrfs image");

        string stateFile = Path.Combine(dir, "state.json");

        using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = stateFile,
            EngineSearchRoot = TestPaths.RepoRoot,
        });
        cp.Start();

        using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

        // 1. Minimal root JSON health check (no embedded static HTML) + CORS preflight
        using (var healthResp = await http.GetAsync("/"))
        {
            Assert.Equal(HttpStatusCode.OK, healthResp.StatusCode);
            string txt = await healthResp.Content.ReadAsStringAsync();
            using var doc = JsonDocument.Parse(txt);
            Assert.Equal("btrfs-win-api", doc.RootElement.GetProperty("service").GetString());
            Assert.Equal("csharp", doc.RootElement.GetProperty("controlPlane").GetString());
        }
        using (var optReq = new HttpRequestMessage(HttpMethod.Options, "/api/v1/system"))
        using (var optResp = await http.SendAsync(optReq))
        {
            Assert.Equal(HttpStatusCode.NoContent, optResp.StatusCode);
            Assert.True(optResp.Headers.Contains("Access-Control-Allow-Origin"));
        }

        // 2. GET /api/v1/system & GET /api/v1/disks
        using (var sysResp = await http.GetAsync("/api/v1/system"))
        {
            Assert.Equal(HttpStatusCode.OK, sysResp.StatusCode);
            var sys = JsonSerializer.Deserialize(await sysResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.SystemInfoResponse)!;
            Assert.Equal("csharp", sys.ControlPlane);
            Assert.Equal(3, sys.Engines.Count);
            Assert.Contains(sys.Engines, e => e.Name == "csharp" && e.Available && e.ActiveIsa.Count > 0 && e.SupportsMkfs);
            Assert.NotEmpty(sys.FreeDriveLetters);
            output.WriteLine($"System: winfsp={sys.WinFspInstalled}({sys.WinFspVersion}) freeDrives={sys.FreeDriveLetters.Count} engines={string.Join(',', sys.Engines.Select(e => $"{e.Name}:{e.Available}/mkfs={e.SupportsMkfs}"))}");
        }
        using (var diskResp = await http.GetAsync("/api/v1/disks"))
        {
            Assert.Equal(HttpStatusCode.OK, diskResp.StatusCode);
            var disks = JsonSerializer.Deserialize(await diskResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DisksResponse)!;
            Assert.NotEmpty(disks.Disks);
            Assert.Contains(disks.Disks, d => d.IsSystem || d.IsBoot);
        }

        // 3. Register volumes: always returns { volumes: [...] } matching web/src/api/client.ts
        string srcVolId;
        using (var reg1 = await http.PostAsync("/api/v1/volumes/register", JsonBody(JsonSerializer.Serialize(new RegisterVolumeRequest { Name = "src-vol", ScanDir = scanDir }, BtrfsWebJsonContext.Default.RegisterVolumeRequest))))
        {
            Assert.Equal(HttpStatusCode.OK, reg1.StatusCode);
            var res = JsonSerializer.Deserialize(await reg1.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VolumesListResponse)!;
            Assert.Single(res.Volumes);
            Assert.Equal("src-vol", res.Volumes[0].Name);
            Assert.False(string.IsNullOrEmpty(res.Volumes[0].Fsid));
            srcVolId = res.Volumes[0].Id;
        }
        string dstVolId;
        using (var reg2 = await http.PostAsync("/api/v1/volumes/register", JsonBody(JsonSerializer.Serialize(new RegisterVolumeRequest { Name = "dst-vol", Devices = [dstImg] }, BtrfsWebJsonContext.Default.RegisterVolumeRequest))))
        {
            Assert.Equal(HttpStatusCode.OK, reg2.StatusCode);
            var res = JsonSerializer.Deserialize(await reg2.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VolumesListResponse)!;
            Assert.Single(res.Volumes);
            dstVolId = res.Volumes[0].Id;
        }
        Assert.True(File.Exists(stateFile));

        // 4. GET /api/v1/volumes/{id}/inspect
        using (var inspResp = await http.GetAsync($"/api/v1/volumes/{srcVolId}/inspect"))
        {
            Assert.Equal(HttpStatusCode.OK, inspResp.StatusCode);
            var insp = JsonSerializer.Deserialize(await inspResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VolumeInspectResponse)!;
            Assert.Equal("csharp", insp.Engine);
            Assert.NotEmpty(insp.Superblock.Features);
            Assert.NotEmpty(insp.Chunks);
            Assert.NotEmpty(insp.Chunks[0].Stripes);
            Assert.NotEmpty(insp.BlockGroups);
            Assert.Equal(5UL, insp.DefaultSubvolId);
        }

        // 5. Files: mkdir, raw upload (zstd compressed), multipart upload, list, download, reflink, xattr, chattr, verity, delete
        using (var mk = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/mkdir", JsonBody("""{"path":"/docs"}""")))
            Assert.Equal(HttpStatusCode.Created, mk.StatusCode);

        byte[] zstdPayload = Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("WEB_CONTROL_PLANE_ZSTD_LINE_0123456789\n", 1500)));
        using (var upRaw = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/upload?path=/docs/report.txt&compress=zstd", new ByteArrayContent(zstdPayload)))
        {
            Assert.Equal(HttpStatusCode.OK, upRaw.StatusCode);
            var u = JsonSerializer.Deserialize(await upRaw.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.UploadFileResponse)!;
            Assert.Equal(zstdPayload.Length, u.BytesWritten);
            Assert.Equal("zstd", u.Compress);
        }

        byte[] mpPayload = "multipart-upload-body-ok"u8.ToArray();
        using (var form = new MultipartFormDataContent())
        {
            form.Add(new StringContent("/docs/from_mp.txt"), "path");
            var fileContent = new ByteArrayContent(mpPayload);
            fileContent.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
            form.Add(fileContent, "file", "from_mp.txt");
            using var upMp = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/upload", form);
            Assert.Equal(HttpStatusCode.OK, upMp.StatusCode);
        }

        using (var dl = await http.GetAsync($"/api/v1/volumes/{srcVolId}/files/content?path=/docs/report.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, dl.StatusCode);
            Assert.Equal(zstdPayload, await dl.Content.ReadAsByteArrayAsync());
        }
        using (var dlMp = await http.GetAsync($"/api/v1/volumes/{srcVolId}/files/content?path=/docs/from_mp.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, dlMp.StatusCode);
            Assert.Equal(mpPayload, await dlMp.Content.ReadAsByteArrayAsync());
        }

        // Reflink
        using (var rf = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/reflink", JsonBody("""{"srcPath":"/docs/report.txt","dstPath":"/docs/report_clone.txt"}""")))
            Assert.Equal(HttpStatusCode.OK, rf.StatusCode);

        // Xattr PUT / GET / DELETE
        using (var xs = await http.PutAsync($"/api/v1/volumes/{srcVolId}/files/xattr", JsonBody("""{"path":"/docs/report.txt","name":"user.env","value":"phase7"}""")))
            Assert.Equal(HttpStatusCode.OK, xs.StatusCode);
        using (var xs2 = await http.PutAsync($"/api/v1/volumes/{srcVolId}/files/xattr", JsonBody("""{"path":"/docs/report.txt","name":"user.drop","value":"tmp"}""")))
            Assert.Equal(HttpStatusCode.OK, xs2.StatusCode);
        using (var xd = await http.DeleteAsync($"/api/v1/volumes/{srcVolId}/files/xattr?path=/docs/report.txt&name=user.drop"))
            Assert.Equal(HttpStatusCode.OK, xd.StatusCode);
        using (var xg = await http.GetAsync($"/api/v1/volumes/{srcVolId}/files/xattr?path=/docs/report.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, xg.StatusCode);
            var xr = JsonSerializer.Deserialize(await xg.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.XattrsResponse)!;
            Assert.Single(xr.Xattrs);
            Assert.Equal("user.env", xr.Xattrs[0].Name);
            Assert.Equal("phase7", xr.Xattrs[0].Value);
        }

        // Chattr +m using canonical `flag` field from web/src/api/client.ts
        using (var ch = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/chattr", JsonBody("""{"path":"/docs/from_mp.txt","flag":"+m"}""")))
            Assert.Equal(HttpStatusCode.OK, ch.StatusCode);

        // Verity enable & measure
        string digest;
        using (var ve = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/verity/enable", JsonBody("""{"path":"/docs/report_clone.txt"}""")))
        {
            Assert.Equal(HttpStatusCode.OK, ve.StatusCode);
            var vr = JsonSerializer.Deserialize(await ve.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VerityResponse)!;
            Assert.StartsWith("sha256:", vr.Digest);
            digest = vr.Digest;
        }
        using (var vm = await http.GetAsync($"/api/v1/volumes/{srcVolId}/files/verity/measure?path=/docs/report_clone.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, vm.StatusCode);
            var vr = JsonSerializer.Deserialize(await vm.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VerityResponse)!;
            Assert.Equal(digest, vr.Digest);
        }

        // File list + delete
        using (var lsResp = await http.GetAsync($"/api/v1/volumes/{srcVolId}/files?path=/docs"))
        {
            Assert.Equal(HttpStatusCode.OK, lsResp.StatusCode);
            var fl = JsonSerializer.Deserialize(await lsResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.FileListResponse)!;
            Assert.Equal(3, fl.Entries.Count);
            Assert.Contains(fl.Entries, e => e.Name == "report_clone.txt" && e.Verity);
            Assert.Contains(fl.Entries, e => e.Name == "from_mp.txt" && e.NoCompress);
        }
        using (var rm = await http.DeleteAsync($"/api/v1/volumes/{srcVolId}/files?path=/docs/from_mp.txt"))
            Assert.Equal(HttpStatusCode.OK, rm.StatusCode);

        // 6. Quotas: enable -simple, set limit, show
        using (var qe = await http.PostAsync($"/api/v1/volumes/{srcVolId}/quota/enable", JsonBody("""{"simple":true}""")))
            Assert.Equal(HttpStatusCode.OK, qe.StatusCode);

        // 7. Subvolumes & snapshots + default subvol + send/receive!
        using (var svC = await http.PostAsync($"/api/v1/volumes/{srcVolId}/subvols", JsonBody("""{"path":"/sv_app"}""")))
            Assert.Equal(HttpStatusCode.Created, svC.StatusCode);
        using (var ql = await http.PutAsync($"/api/v1/volumes/{srcVolId}/quota/limit", JsonBody("""{"subvolPath":"/sv_app","maxReferenced":1048576}""")))
            Assert.Equal(HttpStatusCode.OK, ql.StatusCode);
        using (var qg = await http.GetAsync($"/api/v1/volumes/{srcVolId}/quota"))
        {
            string qRaw = await qg.Content.ReadAsStringAsync();
            Assert.Contains("\"qgroupid\":", qRaw);
            var qr = JsonSerializer.Deserialize(qRaw, BtrfsWebJsonContext.Default.QuotaResponse)!;
            Assert.True(qr.Enabled);
            Assert.Equal("simple", qr.Mode);
            Assert.Contains(qr.Groups, g => g.Path == "sv_app" && g.MaxReferenced == 1048576UL);
        }

        using (var upSv = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/upload?path=/sv_app/payload.txt&compress=zstd", new ByteArrayContent(zstdPayload)))
            Assert.Equal(HttpStatusCode.OK, upSv.StatusCode);

        using (var sn = await http.PostAsync($"/api/v1/volumes/{srcVolId}/snapshots", JsonBody("""{"srcPath":"/sv_app","dstPath":"/sv_snap1","readOnly":true}""")))
            Assert.Equal(HttpStatusCode.Created, sn.StatusCode);

        // Toggle RO -> RW -> RO
        using (var roOff = await http.PatchAsync($"/api/v1/volumes/{srcVolId}/subvols/ro", JsonBody("""{"path":"/sv_snap1","readOnly":false}""")))
            Assert.Equal(HttpStatusCode.OK, roOff.StatusCode);
        using (var roOn = await http.PatchAsync($"/api/v1/volumes/{srcVolId}/subvols/ro", JsonBody("""{"path":"/sv_snap1","readOnly":true}""")))
            Assert.Equal(HttpStatusCode.OK, roOn.StatusCode);

        // Send v2 compressed via outFile JSON mode (web/src/api/client.ts contract) -> Receive via inFile JSON mode!
        string streamFile = Path.Combine(dir, "sv_snap1.stream");
        using (var snd = await http.PostAsync($"/api/v1/volumes/{srcVolId}/send", JsonBody(JsonSerializer.Serialize(new SendRequest
        {
            SubvolPath = "/sv_snap1",
            Proto = 2,
            Compressed = true,
            OutFile = streamFile,
        }, BtrfsWebJsonContext.Default.SendRequest))))
        {
            Assert.Equal(HttpStatusCode.OK, snd.StatusCode);
            var sr = JsonSerializer.Deserialize(await snd.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.SendFileResponse)!;
            Assert.True(sr.Ok);
            Assert.True(sr.SizeBytes > 100);
            Assert.True(File.Exists(streamFile));
        }
        using (var rcv = await http.PostAsync($"/api/v1/volumes/{dstVolId}/receive", JsonBody(JsonSerializer.Serialize(new ReceiveRequest
        {
            TargetDir = "/",
            InFile = streamFile,
        }, BtrfsWebJsonContext.Default.ReceiveRequest))))
        {
            Assert.Equal(HttpStatusCode.OK, rcv.StatusCode);
            var rr = JsonSerializer.Deserialize(await rcv.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ReceiveOpResponse)!;
            Assert.True(rr.Ok);
            Assert.Equal("/sv_snap1", rr.SubvolPath);
            Assert.True(rr.EncodedWritesApplied >= 1);
            Assert.False(string.IsNullOrEmpty(rr.Output));
        }
        using (var dlDst = await http.GetAsync($"/api/v1/volumes/{dstVolId}/files/content?path=/sv_snap1/payload.txt"))
        {
            Assert.Equal(HttpStatusCode.OK, dlDst.StatusCode);
            Assert.Equal(zstdPayload, await dlDst.Content.ReadAsByteArrayAsync());
        }

        // Default subvol set & list on dstVolId
        using (var setDef = await http.PutAsync($"/api/v1/volumes/{dstVolId}/subvols/default", JsonBody("""{"target":"/sv_snap1"}""")))
        {
            Assert.Equal(HttpStatusCode.OK, setDef.StatusCode);
            var dr = JsonSerializer.Deserialize(await setDef.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DefaultSubvolResponse)!;
            Assert.NotEqual(5UL, dr.DefaultSubvolId);
        }
        using (var resetDef = await http.PutAsync($"/api/v1/volumes/{dstVolId}/subvols/default", JsonBody("""{"target":"5"}""")))
            Assert.Equal(HttpStatusCode.OK, resetDef.StatusCode);

        // Delete a scratch subvolume using JSON body (matching web/src/api/client.ts)
        using (var svTmp = await http.PostAsync($"/api/v1/volumes/{dstVolId}/subvols", JsonBody("""{"path":"/sv_tmp"}""")))
            Assert.Equal(HttpStatusCode.Created, svTmp.StatusCode);
        using (var delReq = new HttpRequestMessage(HttpMethod.Delete, $"/api/v1/volumes/{dstVolId}/subvols") { Content = JsonBody("""{"path":"/sv_tmp"}""") })
        using (var svDel = await http.SendAsync(delReq))
            Assert.Equal(HttpStatusCode.OK, svDel.StatusCode);

        // 8. Maintenance ops: verify, scrub, balance, discard — all must return OpResult { ok, output, durationMs }
        using (var ver = await http.PostAsync($"/api/v1/volumes/{srcVolId}/ops/verify", JsonBody("""{}""")))
        {
            Assert.Equal(HttpStatusCode.OK, ver.StatusCode);
            string raw = await ver.Content.ReadAsStringAsync();
            Assert.Contains("\"durationMs\":", raw);
            var vr = JsonSerializer.Deserialize(raw, BtrfsWebJsonContext.Default.VerifyOpResponse)!;
            Assert.True(vr.Ok);
            Assert.False(string.IsNullOrEmpty(vr.Output));
            Assert.True(vr.DurationMs >= 0);
        }
        using (var scr = await http.PostAsync($"/api/v1/volumes/{srcVolId}/ops/scrub", JsonBody("""{"repair":false}""")))
        {
            Assert.Equal(HttpStatusCode.OK, scr.StatusCode);
            var sr = JsonSerializer.Deserialize(await scr.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ScrubOpResponse)!;
            Assert.True(sr.Ok);
            Assert.False(string.IsNullOrEmpty(sr.Output));
            Assert.True(sr.DurationMs >= 0);
        }
        using (var bal = await http.PostAsync($"/api/v1/volumes/{dstVolId}/ops/balance", JsonBody("""{"dconvert":"dup","dusage":100}""")))
        {
            Assert.Equal(HttpStatusCode.OK, bal.StatusCode);
            var br = JsonSerializer.Deserialize(await bal.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.BalanceOpResponse)!;
            Assert.True(br.Ok);
            Assert.False(string.IsNullOrEmpty(br.Output));
            Assert.True(br.DurationMs >= 0);
            Assert.True(br.DataChunksRelocated >= 1);
        }
        using (var disc = await http.PostAsync($"/api/v1/volumes/{dstVolId}/ops/discard", JsonBody("""{}""")))
        {
            Assert.Equal(HttpStatusCode.OK, disc.StatusCode);
            var dr = JsonSerializer.Deserialize(await disc.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DiscardOpResponse)!;
            Assert.True(dr.Ok);
            Assert.False(string.IsNullOrEmpty(dr.Output));
            Assert.True(dr.DurationMs >= 0);
            Assert.True(dr.RangesDiscarded > 0);
        }

        // 9. Strict 409 Conflict (VOLUME_MOUNTED) protection while volume is mounted!
        string simMountId = cp.Mounts.RegisterSimulatedMountForTest(srcVolId, [srcImg], "Z:");
        using (var volsResp = await http.GetAsync("/api/v1/volumes"))
        {
            var vl = JsonSerializer.Deserialize(await volsResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VolumesListResponse)!;
            Assert.Contains(vl.Volumes, v => v.Id == srcVolId && v.Mounted && v.MountPoint == "Z:");
        }
        using (var conflictResp = await http.PostAsync($"/api/v1/volumes/{srcVolId}/files/mkdir", JsonBody("""{"path":"/blocked"}""")))
        {
            Assert.Equal(HttpStatusCode.Conflict, conflictResp.StatusCode);
            var err = JsonSerializer.Deserialize(await conflictResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
            Assert.Equal("VOLUME_MOUNTED", err.Code);
        }
        using (var conflictDel = await http.DeleteAsync($"/api/v1/volumes/{srcVolId}"))
        {
            Assert.Equal(HttpStatusCode.Conflict, conflictDel.StatusCode);
            var err = JsonSerializer.Deserialize(await conflictDel.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
            Assert.Equal("VOLUME_MOUNTED", err.Code);
        }
        using (var unmountResp = await http.DeleteAsync($"/api/v1/mounts/{simMountId}"))
            Assert.Equal(HttpStatusCode.OK, unmountResp.StatusCode);

        // 10. Jobs history check (matches web/src/api/types.ts JobRecord: action, status: "ok", time, durationMs)
        using (var jobsResp = await http.GetAsync("/api/v1/jobs"))
        {
            Assert.Equal(HttpStatusCode.OK, jobsResp.StatusCode);
            var jl = JsonSerializer.Deserialize(await jobsResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.JobsListResponse)!;
            Assert.True(jl.Jobs.Count >= 8);
            Assert.Contains(jl.Jobs, j => j.Action == "send" && j.Status == "ok");
            Assert.Contains(jl.Jobs, j => j.Action == "receive" && j.Status == "ok");
            Assert.Contains(jl.Jobs, j => j.Action == "balance" && j.Status == "ok");
        }

        // 11. Unregister volume without deleting backing image file
        using (var delVol = await http.DeleteAsync($"/api/v1/volumes/{dstVolId}?deleteFiles=false"))
        {
            Assert.Equal(HttpStatusCode.OK, delVol.StatusCode);
            var dr = JsonSerializer.Deserialize(await delVol.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DeleteVolumeResponse)!;
            Assert.True(dr.Ok);
            Assert.True(dr.Deleted);
            Assert.False(dr.FilesDeleted);
            Assert.True(File.Exists(dstImg));
        }

        // 12. Verify both images modified through the Web API pass WSL2 `btrfs check --readonly --check-data-csum` with 0 errors!
        RunWslCheck(srcImg, dstImg);
    }

    [Fact]
    public void SystemDiscovery_Parses_Zig_Go_Csharp_IsaLists_Correctly()
    {
        // Zig space-separated `cpu_features:` format
        string zigOut = "hash_backend: oss\ncodec_backend: oss\ncpu_features: SSE2 SSSE3 SSE4.1 SSE4.2 PCLMULQDQ AVX AVX2 BMI2\n";
        var zigIsa = SystemDiscovery.ParseIsaListFromBackends(zigOut);
        Assert.Equal(["SSE2", "SSSE3", "SSE4.1", "SSE4.2", "PCLMULQDQ", "AVX", "AVX2", "BMI2"], zigIsa);

        // Go bracketed/comma-separated format
        string goOut = "BuildProfile: oss\nCPUFeatures: [SSE4.2, PCLMULQDQ, AVX2, AVX512F]\n";
        var goIsa = SystemDiscovery.ParseIsaListFromBackends(goOut);
        Assert.Equal(["SSE4.2", "PCLMULQDQ", "AVX2", "AVX512F"], goIsa);

        // C# ActiveISA comma-separated format
        string csOut = "HashBackend: oss\nActiveISA: SSE4.2(x64), PCLMULQDQ, POPCNT, AVX2\n";
        var csIsa = SystemDiscovery.ParseIsaListFromBackends(csOut);
        Assert.Equal(["SSE4.2(x64)", "PCLMULQDQ", "POPCNT", "AVX2"], csIsa);
    }

    [Fact]
    public async Task WebControlPlane_QuotaEnforcement_Persistence_DeleteFiles_And_CreateGuards()
    {
        string dir = TempDir("api_edge_cases");
        string img = Path.Combine(dir, "quota_vol.img");
        BtrfsMkfs.PrepareAndFormatPaths([img], 64UL * 1024 * 1024, useVhdx: false, vhdxFixed: false, force: true, MkfsOptions.Default());
        string stateFile = Path.Combine(dir, "state.json");

        string volId;
        using (var cp1 = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = stateFile,
            EngineSearchRoot = dir, // empty search root -> no external mkfs binary
        }))
        {
            cp1.Start();
            using var http1 = new HttpClient { BaseAddress = new Uri($"http://{cp1.BoundAddress}") };

            using (var reg = await http1.PostAsync("/api/v1/volumes/register", JsonBody(JsonSerializer.Serialize(new RegisterVolumeRequest { Name = "persist-vol", Devices = [img] }, BtrfsWebJsonContext.Default.RegisterVolumeRequest))))
            {
                Assert.Equal(HttpStatusCode.OK, reg.StatusCode);
                var res = JsonSerializer.Deserialize(await reg.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VolumesListResponse)!;
                Assert.Single(res.Volumes);
                volId = res.Volumes[0].Id;
            }

            // Enable simple quota and cap /sv_cap to 32 KiB
            using (var qe = await http1.PostAsync($"/api/v1/volumes/{volId}/quota/enable", JsonBody("""{"simple":true}""")))
                Assert.Equal(HttpStatusCode.OK, qe.StatusCode);
            using (var sv = await http1.PostAsync($"/api/v1/volumes/{volId}/subvols", JsonBody("""{"path":"/sv_cap"}""")))
                Assert.Equal(HttpStatusCode.Created, sv.StatusCode);
            using (var ql = await http1.PutAsync($"/api/v1/volumes/{volId}/quota/limit", JsonBody("""{"subvol":"/sv_cap","maxRefBytes":32768}""")))
                Assert.Equal(HttpStatusCode.OK, ql.StatusCode);

            // Upload 128 KiB uncompressed into /sv_cap -> must be rejected by quota!
            byte[] over = new byte[128 * 1024];
            new Random(42).NextBytes(over);
            using (var upOver = await http1.PostAsync($"/api/v1/volumes/{volId}/files/upload?path=/sv_cap/too_big.bin", new ByteArrayContent(over)))
            {
                Assert.True((int)upOver.StatusCode >= 400);
            }

            // GET /subvols returns both root 5 and /sv_cap
            using (var svList = await http1.GetAsync($"/api/v1/volumes/{volId}/subvols"))
            {
                Assert.Equal(HttpStatusCode.OK, svList.StatusCode);
                var sl = JsonSerializer.Deserialize(await svList.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.SubvolsResponse)!;
                Assert.Contains(sl.Subvols, s => s.Path == "sv_cap");
            }

            // Create guard: system disk returns 403 SYSTEM_DISK_PROTECTED (when a system disk is detected)
            using (var dResp = await http1.GetAsync("/api/v1/disks"))
            {
                var disks = JsonSerializer.Deserialize(await dResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DisksResponse)!;
                var sysDisk = disks.Disks.FirstOrDefault(d => d.IsSystem || d.IsBoot);
                if (sysDisk is not null)
                {
                    var createSys = new CreateVolumeRequest { Kind = "raw", Path = sysDisk.DevicePath, SizeMiB = 64 };
                    using var cResp = await http1.PostAsync("/api/v1/volumes/create", JsonBody(JsonSerializer.Serialize(createSys, BtrfsWebJsonContext.Default.CreateVolumeRequest)));
                    Assert.Equal(HttpStatusCode.Forbidden, cResp.StatusCode);
                    var err = JsonSerializer.Deserialize(await cResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                    Assert.Equal("SYSTEM_DISK_PROTECTED", err.Code);
                }
            }
        }

        // Reload state in a fresh control plane instance -> volume must persist!
        using (var cp2 = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = stateFile,
            EngineSearchRoot = dir,
        }))
        {
            cp2.Start();
            using var http2 = new HttpClient { BaseAddress = new Uri($"http://{cp2.BoundAddress}") };

            using (var volsResp = await http2.GetAsync("/api/v1/volumes"))
            {
                var vl = JsonSerializer.Deserialize(await volsResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.VolumesListResponse)!;
                Assert.Contains(vl.Volumes, v => v.Id == volId && v.Name == "persist-vol");
            }

            // DELETE with deleteFiles=true removes backing image file
            using (var del = await http2.DeleteAsync($"/api/v1/volumes/{volId}?deleteFiles=true"))
            {
                Assert.Equal(HttpStatusCode.OK, del.StatusCode);
                var dr = JsonSerializer.Deserialize(await del.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DeleteVolumeResponse)!;
                Assert.True(dr.Deleted);
                Assert.True(dr.FilesDeleted);
            }
            Assert.False(File.Exists(img));
        }
    }

    [Fact]
    public async Task SystemDiskDiscovery_NativeIoctlFallbackAndFailClosedGuard_NeverFabricatesDisk0OrFailsOpen()
    {
        // 1. Native Win32 IOCTL_STORAGE_GET_DEVICE_NUMBER must resolve the real OS system disk on Windows,
        //    and EnumerateDisksFallback() must report that exact real disk number (never hardcoded PhysicalDrive0).
        if (OperatingSystem.IsWindows())
        {
            Assert.True(SystemDiscovery.TryGetSystemDiskNumber(out int realSysDisk));
            Assert.True(realSysDisk >= 0);
            var fbLive = SystemDiscovery.EnumerateDisksFallback();
            var sysEntry = Assert.Single(fbLive, d => d.IsSystem);
            Assert.Equal(realSysDisk, sysEntry.Number);
            Assert.Equal($@"\\.\PhysicalDrive{realSysDisk}", sysEntry.DevicePath);
        }

        // 2. Fallback with system disk = PhysicalDrive1 reports PhysicalDrive1 (NOT fabricated PhysicalDrive0);
        //    fallback when system disk cannot be queried returns empty (never fabricates PhysicalDrive0).
        var fbDisk1 = SystemDiscovery.EnumerateDisksFallback(forcedSystemDiskNumber: 1);
        var sys1 = Assert.Single(fbDisk1, d => d.IsSystem);
        Assert.Equal(1, sys1.Number);
        Assert.Equal(@"\\.\PhysicalDrive1", sys1.DevicePath);
        Assert.Empty(SystemDiscovery.EnumerateDisksFallback(forcedSystemDiskNumber: -1));

        // 3. Fail-closed guard when PowerShell/CIM probe fails/times out (OS system disk = PhysicalDrive1):
        //    - Target PhysicalDrive1 / Harddisk1Partition2 -> 403 SYSTEM_DISK_PROTECTED (via native IOCTL guard)
        //    - Target PhysicalDrive0 (non-system disk) -> 403 SYSTEM_DISK_UNVERIFIED (NEVER fail-open!)
        //    Always attach a destructive-format tripwire so even a future guard regression can never touch a host disk.
        int formatAttempted = 0;
        Action<IReadOnlyList<string>> formatTripwire = targets =>
        {
            Interlocked.Increment(ref formatAttempted);
            throw new InvalidOperationException($"Destructive format guard bypassed for: {string.Join(',', targets)}");
        };

        string dir = TempDir("sysdisk_failclosed");
        using (var cpNoPs = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = Path.Combine(dir, "state1.json"),
            EngineSearchRoot = dir,
            SystemDiskNumberOverride = () => 1,
            AuthoritativeDiskProbeOverride = () => (false, []),
            OnBeforeDestructiveFormatForTest = formatTripwire,
        }))
        {
            cpNoPs.Start();
            using var http = new HttpClient { BaseAddress = new Uri($"http://{cpNoPs.BoundAddress}") };

            foreach (string target in new[] { @"\\.\PhysicalDrive1", @"\\.\Harddisk1Partition2" })
            {
                var req = new CreateVolumeRequest { Kind = "physical", Path = target, Force = true };
                using var resp = await http.PostAsync("/api/v1/volumes/create", JsonBody(JsonSerializer.Serialize(req, BtrfsWebJsonContext.Default.CreateVolumeRequest)));
                Assert.Equal(HttpStatusCode.Forbidden, resp.StatusCode);
                var err = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                Assert.Equal("SYSTEM_DISK_PROTECTED", err.Code);
            }

            var nonSysReq = new CreateVolumeRequest { Kind = "physical", Path = @"\\.\PhysicalDrive0", Force = true };
            using (var resp0 = await http.PostAsync("/api/v1/volumes/create", JsonBody(JsonSerializer.Serialize(nonSysReq, BtrfsWebJsonContext.Default.CreateVolumeRequest))))
            {
                Assert.Equal(HttpStatusCode.Forbidden, resp0.StatusCode);
                var err0 = JsonSerializer.Deserialize(await resp0.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                Assert.Equal("SYSTEM_DISK_UNVERIFIED", err0.Code);
            }
        }

        // 4. Even if PowerShell returns an inventory that omits IsSystem/IsBoot on PhysicalDrive1,
        //    native OS system disk number still unconditionally rejects PhysicalDrive1 with 403 SYSTEM_DISK_PROTECTED!
        using (var cpOverride = new BtrfsControlPlane(new WebControlPlaneOptions
        {
            ListenAddr = "127.0.0.1:0",
            StateFilePath = Path.Combine(dir, "state2.json"),
            EngineSearchRoot = dir,
            SystemDiskNumberOverride = () => 1,
            AuthoritativeDiskProbeOverride = () => (true,
            [
                new PhysicalDiskDto { Number = 0, DevicePath = @"\\.\PhysicalDrive0", IsSystem = false, IsBoot = false, Partitions = [] },
                new PhysicalDiskDto { Number = 1, DevicePath = @"\\.\PhysicalDrive1", IsSystem = false, IsBoot = false, Partitions = [] },
            ]),
            OnBeforeDestructiveFormatForTest = formatTripwire,
        }))
        {
            cpOverride.Start();
            using var http = new HttpClient { BaseAddress = new Uri($"http://{cpOverride.BoundAddress}") };
            var req = new CreateVolumeRequest { Kind = "physical", Path = @"\\.\PhysicalDrive1", Force = true };
            using var resp = await http.PostAsync("/api/v1/volumes/create", JsonBody(JsonSerializer.Serialize(req, BtrfsWebJsonContext.Default.CreateVolumeRequest)));
            Assert.Equal(HttpStatusCode.Forbidden, resp.StatusCode);
            var err = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
            Assert.Equal("SYSTEM_DISK_PROTECTED", err.Code);
        }

        Assert.Equal(0, Volatile.Read(ref formatAttempted));
    }
}
