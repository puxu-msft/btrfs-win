using System.Diagnostics;
using System.Net;
using System.Text;
using System.Text.Json;
using BtrfsWin.Core.Web;
using Xunit;
using Xunit.Abstractions;

namespace BtrfsWin.Tests;

public sealed class Phase7CDefenderTests(ITestOutputHelper output)
{
    private sealed class MockDefenderExecutor : IDefenderExecutor
    {
        public bool IsWindows { get; set; } = true;
        public bool Admin { get; set; }
        public bool Available { get; set; } = true;
        public bool AntivirusEnabled { get; set; } = true;
        public bool RealTimeProtectionEnabled { get; set; } = true;
        public bool TamperProtected { get; set; } = true;
        public List<string> Paths { get; } = [];
        public List<string> Processes { get; } = [];
        public int AddCalls { get; private set; }
        public int RemoveCalls { get; private set; }

        public bool IsAdministrator() => Admin;

        public DefenderStatusDto QueryStatus(bool isAdmin) => new()
        {
            Available = Available,
            IsAdmin = isAdmin,
            AntivirusEnabled = AntivirusEnabled,
            RealTimeProtectionEnabled = RealTimeProtectionEnabled,
            TamperProtected = TamperProtected,
            CanManage = Available && isAdmin,
            ExclusionPaths = [.. Paths],
            ExclusionProcesses = [.. Processes],
        };

        public void AddExclusion(string kind, string target)
        {
            AddCalls++;
            var list = kind == "process" ? Processes : Paths;
            if (!list.Contains(target, StringComparer.OrdinalIgnoreCase))
                list.Add(target);
        }

        public void RemoveExclusion(string kind, string target)
        {
            RemoveCalls++;
            var list = kind == "process" ? Processes : Paths;
            list.RemoveAll(x => string.Equals(x, target, StringComparison.OrdinalIgnoreCase));
        }
    }

    private static StringContent JsonBody(string json) =>
        new(json, Encoding.UTF8, "application/json");

    [Theory]
    [InlineData(@"C:\")]
    [InlineData(@"C:")]
    [InlineData(@"c:\")]
    [InlineData(@"\")]
    [InlineData(@"/")]
    [InlineData(@"%SystemDrive%\")]
    [InlineData(@"%SystemDrive%")]
    [InlineData(@"%SystemRoot%")]
    [InlineData(@"%SystemRoot%\System32")]
    [InlineData(@"C:\Windows")]
    [InlineData(@"C:\Windows\")]
    [InlineData(@"C:\Windows*")]
    [InlineData(@"C:\Windows\System32")]
    [InlineData(@"C:\Program Files")]
    [InlineData(@"C:\Program Files*")]
    [InlineData(@"C:\Program Files\Common Files")]
    [InlineData(@"C:\Program Files (x86)")]
    [InlineData(@"C:\Program Files (x86)\Foo")]
    [InlineData(@"C:\Windows\..\")]
    [InlineData(@"\\?\C:\Windows")]
    [InlineData(@"\\server\share")]
    [InlineData(@"C:\Users")]
    [InlineData(@"C:\ProgramData")]
    [InlineData(@"relative\dir")]
    [InlineData(@"Z:\dir*")]
    [InlineData(@"Z:\dir?")]
    [InlineData("")]
    [InlineData("   ")]
    public void UnsafePathTargets_AreRejected_WithUnsafeTargetCode(string unsafePath)
    {
        var ex = Assert.Throws<DefenderOperationException>(() =>
            WindowsDefenderManager.ValidateAndNormalizeTarget("add", "path", unsafePath));
        Assert.Equal(400, ex.StatusCode);
        Assert.Equal("UNSAFE_TARGET", ex.Code);
    }

    [Theory]
    [InlineData("cmd.exe")]
    [InlineData("powershell.exe")]
    [InlineData("pwsh.exe")]
    [InlineData("svchost.exe")]
    [InlineData("lsass.exe")]
    [InlineData("MsMpEng.exe")]
    [InlineData(@"C:\Windows\System32\cmd.exe")]
    [InlineData("btrfs*.exe")]
    [InlineData("bad\r\nproc.exe")]
    public void UnsafeProcessTargets_AreRejected_WithUnsafeTargetCode(string unsafeProc)
    {
        var ex = Assert.Throws<DefenderOperationException>(() =>
            WindowsDefenderManager.ValidateAndNormalizeTarget("add", "process", unsafeProc));
        Assert.Equal(400, ex.StatusCode);
        Assert.Equal("UNSAFE_TARGET", ex.Code);
    }

    [Theory]
    [InlineData(@"Z:\", @"Z:\")]
    [InlineData(@"Z:", @"Z:\")]
    [InlineData(@"F:\src\btrfs-win\tmp\", @"F:\src\btrfs-win\tmp")]
    [InlineData(@"C:\Users\alice\btrfs-vols", @"C:\Users\alice\btrfs-vols")]
    public void SafePathTargets_AreAccepted_AndNormalized(string input, string expected)
    {
        string normalized = WindowsDefenderManager.ValidateAndNormalizeTarget("add", "path", input);
        Assert.Equal(expected, normalized, ignoreCase: true);
    }

    [Fact]
    public void PowerShellEscaping_AndEncodedCommand_PreventInjection()
    {
        string tricky = @"Z:\O'Brien'; Start-Process calc.exe #";
        string escaped = WindowsDefenderManager.EscapePsSingleQuoted(tricky);
        Assert.Equal(@"'Z:\O''Brien''; Start-Process calc.exe #'", escaped);

        string script = $"Add-MpPreference -ExclusionPath {escaped}";
        string encoded = WindowsDefenderManager.EncodePowerShellCommand(script);
        string decoded = Encoding.Unicode.GetString(Convert.FromBase64String(encoded));
        Assert.Equal(script, decoded);

        var ex = Assert.Throws<DefenderOperationException>(() =>
            WindowsDefenderManager.EscapePsSingleQuoted("Z:\\good\nRemove-Item C:\\"));
        Assert.Equal("UNSAFE_TARGET", ex.Code);
    }

    [Fact]
    public void LiveReadOnly_DefenderStatus_Succeeds_AndFiltersNonAdminPlaceholder()
    {
        var status = WindowsDefenderManager.Default.GetStatus();
        output.WriteLine($"Live Defender Status: available={status.Available} isAdmin={status.IsAdmin} av={status.AntivirusEnabled} rtp={status.RealTimeProtectionEnabled} tamper={status.TamperProtected} canManage={status.CanManage} paths={status.ExclusionPaths.Count} procs={status.ExclusionProcesses.Count} err={status.Error}");
        Assert.NotNull(status.ExclusionPaths);
        Assert.NotNull(status.ExclusionProcesses);
        Assert.DoesNotContain(status.ExclusionPaths, p => p.StartsWith("N/A:", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(status.ExclusionProcesses, p => p.StartsWith("N/A:", StringComparison.OrdinalIgnoreCase));
        Assert.Equal(status.Available && status.IsAdmin, status.CanManage);
    }

    [Fact]
    public async Task WebControlPlane_DefenderApi_Guardrails_MockMutations_AndJobsAudit()
    {
        string tempDir = Path.Combine(TestPaths.RepoRoot, "tmp", "csharp-defender-test");
        if (Directory.Exists(tempDir)) Directory.Delete(tempDir, recursive: true);
        Directory.CreateDirectory(tempDir);

        try
        {
            var mock = new MockDefenderExecutor { Admin = false };
            using var cp = new BtrfsControlPlane(new WebControlPlaneOptions
            {
                ListenAddr = "127.0.0.1:0",
                StateFilePath = Path.Combine(tempDir, "state.json"),
                EngineSearchRoot = tempDir,
                DefenderExecutor = mock,
            });
            cp.Start();
            using var http = new HttpClient { BaseAddress = new Uri($"http://{cp.BoundAddress}") };

            // 1. GET /api/v1/defender/status (non-admin)
            using (var stResp = await http.GetAsync("/api/v1/defender/status"))
            {
                Assert.Equal(HttpStatusCode.OK, stResp.StatusCode);
                string raw = await stResp.Content.ReadAsStringAsync();
                Assert.Contains("\"available\":true", raw);
                Assert.Contains("\"isAdmin\":false", raw);
                Assert.Contains("\"canManage\":false", raw);
                Assert.Contains("\"tamperProtected\":true", raw);
                var st = JsonSerializer.Deserialize(raw, BtrfsWebJsonContext.Default.DefenderStatusDto)!;
                Assert.True(st.Available);
                Assert.False(st.IsAdmin);
                Assert.False(st.CanManage);
                Assert.Empty(st.ExclusionPaths);
                Assert.Empty(st.ExclusionProcesses);
            }

            // 2. 400 UNSAFE_TARGET (even when confirmed=true)
            foreach (string bad in new[] { @"C:\", @"C:", @"\", @"/", @"%SystemDrive%\", @"%SystemRoot%", @"C:\Windows*", @"C:\Program Files*" })
            {
                var req = new DefenderExclusionRequest { Action = "add", Kind = "path", Target = bad, Confirmed = true };
                using var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody(JsonSerializer.Serialize(req, BtrfsWebJsonContext.Default.DefenderExclusionRequest)));
                Assert.Equal(HttpStatusCode.BadRequest, resp.StatusCode);
                var err = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                Assert.Equal("UNSAFE_TARGET", err.Code);
            }

            // 3. 400 CONFIRMATION_REQUIRED when action == "add" and confirmed == false
            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"add","kind":"path","target":"Z:\\","confirmed":false}""")))
            {
                Assert.Equal(HttpStatusCode.BadRequest, resp.StatusCode);
                var err = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                Assert.Equal("CONFIRMATION_REQUIRED", err.Code);
            }

            // 4. 403 ELEVATION_REQUIRED when non-admin tries confirmed add or remove
            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"add","kind":"path","target":"Z:\\","confirmed":true}""")))
            {
                Assert.Equal(HttpStatusCode.Forbidden, resp.StatusCode);
                var err = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                Assert.Equal("ELEVATION_REQUIRED", err.Code);
            }
            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"remove","kind":"path","target":"Z:\\","confirmed":false}""")))
            {
                Assert.Equal(HttpStatusCode.Forbidden, resp.StatusCode);
                var err = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.ApiErrorResponse)!;
                Assert.Equal("ELEVATION_REQUIRED", err.Code);
            }
            Assert.Equal(0, mock.AddCalls);
            Assert.Equal(0, mock.RemoveCalls);

            // 5. Elevated admin: add path, add process, remove path (without confirmed), remove process
            mock.Admin = true;
            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"add","kind":"path","target":"Z:\\","confirmed":true}""")))
            {
                Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
                var r = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DefenderExclusionResponse)!;
                Assert.True(r.Ok);
                Assert.Equal("add", r.Action);
                Assert.Equal("path", r.Kind);
                Assert.Equal(@"Z:\", r.Target);
                Assert.True(r.Status.CanManage);
                Assert.Contains(@"Z:\", r.Status.ExclusionPaths);
            }

            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"add","kind":"process","target":"btrfs-win-csharp.exe","confirmed":true}""")))
            {
                Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
                var r = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DefenderExclusionResponse)!;
                Assert.True(r.Ok);
                Assert.Equal("process", r.Kind);
                Assert.Contains("btrfs-win-csharp.exe", r.Status.ExclusionProcesses);
            }

            // Revoke without confirmed=true must succeed
            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"remove","kind":"path","target":"Z:\\","confirmed":false}""")))
            {
                Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
                var r = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DefenderExclusionResponse)!;
                Assert.True(r.Ok);
                Assert.Equal("remove", r.Action);
                Assert.DoesNotContain(@"Z:\", r.Status.ExclusionPaths);
            }

            using (var resp = await http.PostAsync("/api/v1/defender/exclusion", JsonBody("""{"action":"remove","kind":"process","target":"btrfs-win-csharp.exe","confirmed":false}""")))
            {
                Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
                var r = JsonSerializer.Deserialize(await resp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.DefenderExclusionResponse)!;
                Assert.True(r.Ok);
                Assert.Empty(r.Status.ExclusionProcesses);
            }

            Assert.Equal(2, mock.AddCalls);
            Assert.Equal(2, mock.RemoveCalls);

            // 6. Audit trail in GET /api/v1/jobs
            using (var jobsResp = await http.GetAsync("/api/v1/jobs"))
            {
                Assert.Equal(HttpStatusCode.OK, jobsResp.StatusCode);
                var jl = JsonSerializer.Deserialize(await jobsResp.Content.ReadAsStringAsync(), BtrfsWebJsonContext.Default.JobsListResponse)!;
                Assert.Contains(jl.Jobs, j => j.Action == "defender-add" && j.Status == "ok" && j.Summary.Contains(@"Z:\"));
                Assert.Contains(jl.Jobs, j => j.Action == "defender-add" && j.Status == "ok" && j.Summary.Contains("btrfs-win-csharp.exe"));
                Assert.Contains(jl.Jobs, j => j.Action == "defender-remove" && j.Status == "ok" && j.Summary.Contains(@"Z:\"));
                Assert.Contains(jl.Jobs, j => j.Action == "defender-remove" && j.Status == "ok" && j.Summary.Contains("btrfs-win-csharp.exe"));
                Assert.Contains(jl.Jobs, j => j.Action == "defender-add" && j.Status == "error");
            }
        }
        finally
        {
            try { if (Directory.Exists(tempDir)) Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    [Fact]
    public void Cli_DefenderStatus_And_AddWithoutConfirm_BehaveAsExpected()
    {
        string? cliExe = new[]
        {
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Release", "net11.0", "btrfs-win-csharp.exe"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Release", "net11.0", "win-x64", "btrfs-win-csharp.exe"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Release", "net11.0", "win-arm64", "btrfs-win-csharp.exe"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Debug", "net11.0", "btrfs-win-csharp.exe"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "bin", "btrfs-win-csharp.exe"),
        }.FirstOrDefault(File.Exists);

        string? cliDll = new[]
        {
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Release", "net11.0", "btrfs-win-csharp.dll"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Release", "net11.0", "win-x64", "btrfs-win-csharp.dll"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Release", "net11.0", "win-arm64", "btrfs-win-csharp.dll"),
            Path.Combine(TestPaths.RepoRoot, "csharp", "src", "BtrfsWin.Cli", "bin", "Debug", "net11.0", "btrfs-win-csharp.dll"),
        }.FirstOrDefault(File.Exists);

        Assert.True(cliExe is not null || cliDll is not null, "Built BtrfsWin.Cli executable/dll not found");

        static (int ExitCode, string Stdout, string Stderr) RunCli(string? exe, string? dll, params string[] args)
        {
            var psi = new ProcessStartInfo
            {
                FileName = exe ?? "dotnet",
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            if (exe is null && dll is not null)
                psi.ArgumentList.Add(dll);
            foreach (string a in args) psi.ArgumentList.Add(a);
            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("Failed to start CLI");
            var o = proc.StandardOutput.ReadToEndAsync();
            var e = proc.StandardError.ReadToEndAsync();
            Assert.True(proc.WaitForExit(90_000), "CLI timed out");
            return (proc.ExitCode, o.GetAwaiter().GetResult(), e.GetAwaiter().GetResult());
        }

        // 1. `defender status` succeeds and prints structured status
        var st = RunCli(cliExe, cliDll, "defender", "status");
        output.WriteLine(st.Stdout);
        Assert.True(st.ExitCode == 0, $"defender status failed (exit={st.ExitCode}): {st.Stderr}");
        Assert.Contains("Available:", st.Stdout);
        Assert.Contains("IsAdmin:", st.Stdout);
        Assert.Contains("CanManage:", st.Stdout);

        // 2. `defender add Z:\` without `-confirm` is blocked with risk notice
        var blocked = RunCli(cliExe, cliDll, "defender", "add", @"Z:\");
        output.WriteLine(blocked.Stderr);
        Assert.NotEqual(0, blocked.ExitCode);
        Assert.Contains("-confirm", blocked.Stderr);

        // 3. `defender add -confirm C:\` is blocked as unsafe system root
        var unsafeAdd = RunCli(cliExe, cliDll, "defender", "add", "-confirm", @"C:\");
        output.WriteLine(unsafeAdd.Stderr);
        Assert.NotEqual(0, unsafeAdd.ExitCode);
        Assert.Contains("system drive root", unsafeAdd.Stderr, StringComparison.OrdinalIgnoreCase);
    }
}
