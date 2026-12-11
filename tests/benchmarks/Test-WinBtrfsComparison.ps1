<#
.SYNOPSIS
    Automated self-verification test suite for Run-WinBtrfsComparison.ps1 and WinBtrfsComparison.psm1.
    Covers AST parsing, statistics/percentiles, mode isolation, Defender opt-in guardrails,
    native resource/read helpers, JSON round-trip, Markdown rendering (zh/en/both),
    and -PreflightOnly / -DryRun / -RenderOnly CLI entry points.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$benchDir = $PSScriptRoot
$modulePath = Join-Path $benchDir "WinBtrfsComparison.psm1"
$scriptPath = Join-Path $benchDir "Run-WinBtrfsComparison.ps1"
$selfPath = Join-Path $benchDir "Test-WinBtrfsComparison.ps1"

Import-Module $modulePath -Force

$passed = 0
$failed = 0
$failures = New-Object 'System.Collections.Generic.List[string]'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "Assertion failed ($Message): expected='$Expected', actual='$Actual'"
    }
}

function Assert-Near {
    param([double]$Expected, [double]$Actual, [double]$Tolerance = 0.01, [string]$Message = "")
    if ([Math]::Abs($Expected - $Actual) -gt $Tolerance) {
        throw "Assertion failed ($Message): expected=$Expected (+/-$Tolerance), actual=$Actual"
    }
}

function Assert-Throws {
    param([scriptblock]$Block, [string]$ExpectedPattern = "", [string]$Message = "")
    $threw = $false
    $errMsg = ""
    try {
        & $Block | Out-Null
    } catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    if (-not $threw) {
        throw "Assertion failed ($Message): expected an exception, but none was thrown."
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedPattern) -and ($errMsg -notmatch $ExpectedPattern)) {
        throw "Assertion failed ($Message): exception '$errMsg' did not match /$ExpectedPattern/."
    }
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:passed++
        Write-Host ("[PASS] {0}" -f $Name) -ForegroundColor Green
    } catch {
        $script:failed++
        $msg = "{0}: {1}" -f $Name, $_.Exception.Message
        $script:failures.Add($msg)
        Write-Host ("[FAIL] {0}" -f $msg) -ForegroundColor Red
    }
}

$tmpDir = Join-Path $env:TEMP ("winbtrfs-cmp-selftest-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

try {
    # 1. AST Parse Check
    Invoke-TestCase "AST parse zero errors across all WinBtrfs benchmark scripts" {
        foreach ($f in @($modulePath, $scriptPath, $selfPath)) {
            $tokens = $null
            $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errs)
            Assert-Equal 0 @($errs).Count "AST errors in $f"
        }
    }

    # 2. Percentile & Sample Stats
    Invoke-TestCase "Get-PercentileValue and Get-SampleStats edge cases and R-7 accuracy" {
        Assert-Equal $null (Get-PercentileValue -Values @() -Percentile 50) "empty percentile"
        $emptyStats = Get-SampleStats -Values @()
        Assert-Equal 0 $emptyStats.count "empty count"
        Assert-Equal $null $emptyStats.p50 "empty p50"

        $single = Get-SampleStats -Values @(42.5) -Decimals 2
        Assert-Equal 1 $single.count "single count"
        Assert-Near 42.5 $single.p50 0.001 "single p50"
        Assert-Near 42.5 $single.p99 0.001 "single p99"
        Assert-Near 0.0 $single.stddev 0.001 "single stddev"

        $even = @(40.0, 10.0, 30.0, 20.0)
        Assert-Near 10.0 (Get-PercentileValue -Values $even -Percentile 0) 0.001 "even p0"
        Assert-Near 25.0 (Get-PercentileValue -Values $even -Percentile 50) 0.001 "even p50"
        Assert-Near 39.7 (Get-PercentileValue -Values $even -Percentile 99) 0.001 "even p99"
        Assert-Near 40.0 (Get-PercentileValue -Values $even -Percentile 100) 0.001 "even p100"

        $oddStats = Get-SampleStats -Values @(100.0, 10.0, 50.0, 20.0, 40.0, [double]::NaN) -Decimals 2
        Assert-Equal 5 $oddStats.count "NaN filtered count"
        Assert-Near 40.0 $oddStats.p50 0.001 "odd p50"
        Assert-Near 44.0 $oddStats.mean 0.001 "odd mean"
        Assert-Near 35.07 $oddStats.stddev 0.02 "odd sample stddev"
    }

    # 3. Comparison Plan Isolation & Parameter Validation
    Invoke-TestCase "New-WinBtrfsComparisonPlan enforces raw-partition vs best-fit isolation and rejects invalid params" {
        $plan = New-WinBtrfsComparisonPlan `
            -Modes @("raw-partition", "best-fit") `
            -Targets @("winbtrfs", "go", "csharp", "zig") `
            -Checksum "crc32c" `
            -CompressModes @("none", "zstd") `
            -Iterations 3 `
            -PayloadMiB 128 `
            -VolumeSizeMiB 2048 `
            -Drive "S:" `
            -IncludeLinuxSafetyCheck

        Assert-Equal $true $plan.cross_mode_aggregation_forbidden "cross mode averaging forbidden"
        Assert-Equal $false $plan.defender_exclusion_opt_in "Defender opt-in defaults false"
        Assert-Equal $true $plan.mode_plans.'raw-partition'.isolated "raw-partition isolated"
        Assert-Equal $true $plan.mode_plans.'best-fit'.isolated "best-fit isolated"
        Assert-Equal 8 @($plan.mode_plans.'raw-partition'.cases).Count "4 targets x 2 compress in raw-partition"
        Assert-Equal 8 @($plan.mode_plans.'best-fit'.cases).Count "4 targets x 2 compress in best-fit"
        Assert-Equal 48 $plan.total_case_iterations "16 cases x 3 iterations"

        $rawGo = @($plan.mode_plans.'raw-partition'.cases | Where-Object { $_.target -eq "go" -and $_.compression -eq "zstd" })[0]
        $bfGo = @($plan.mode_plans.'best-fit'.cases | Where-Object { $_.target -eq "go" -and $_.compression -eq "zstd" })[0]
        Assert-True ($rawGo.storage_shape -match '-part 1') "raw-partition uses -part"
        Assert-True ($bfGo.storage_shape -match 'native-dynamic-vhdx') "best-fit uses native dynamic VHDX"
        Assert-True (@($rawGo.workloads) -contains "W5_linux618_alternating_rw_and_btrfs_check_csum") "W5 included"

        Assert-Throws { New-WinBtrfsComparisonPlan -Modes @("raw-partition") -Targets @("go") -PayloadMiB 10 } "multiple of 4" "non-multiple-of-4 PayloadMiB"
        Assert-Throws { New-WinBtrfsComparisonPlan -Modes @("raw-partition") -Targets @("go") -Drive "C:" } "unsafe benchmark drive" "reject C:"
        Assert-Throws { New-WinBtrfsComparisonPlan -Modes @("raw-partition") -Targets @("go") -Drive "D:" } "unsafe benchmark drive" "reject D:"
        Assert-Throws { New-WinBtrfsComparisonPlan -Modes @("raw-partition") -Targets @("go") -PayloadMiB 256 -VolumeSizeMiB 512 } "too small" "undersized volume"
        Assert-Throws { New-WinBtrfsComparisonPlan -Modes @("raw-partition") -Targets @("go") -SmallFiles 50 -CiStats 100 } "CiStats" "CiStats > SmallFiles"
    }

    # 4. Defender Opt-In Guardrails (Mocked, Zero Host Policy Mutation)
    Invoke-TestCase "Defender opt-in guard preserves pre-existing exclusions and verifies removal" {
        # Default off: zero calls
        $calledAdd = $false
        $resOff = Enter-OptInDefenderExclusions -CandidatePaths @("S:\", "C:\Temp\bench") -AddExclusion { param($p) $script:calledAdd = $true }
        Assert-Equal $false $resOff.active "opt-in off inactive"
        Assert-Equal 0 $resOff.added_paths.Count "opt-in off zero added"
        Assert-Equal $false $calledAdd "opt-in off never calls AddExclusion"

        # Non-admin opt-in fails loudly
        Assert-Throws {
            Enter-OptInDefenderExclusions -CandidatePaths @("S:\") -OptIn -CheckAdmin { $false }
        } "Administrator" "non-admin Defender opt-in must throw"

        # Admin opt-in skips pre-existing and restores only newly added
        $mockStore = New-Object 'System.Collections.Generic.List[string]'
        [void]$mockStore.Add("C:\PreExisting")
        [void]$mockStore.Add("S:")

        $resOn = Enter-OptInDefenderExclusions `
            -CandidatePaths @("S:\", "C:\Temp\wb-bench") `
            -OptIn `
            -CheckAdmin { $true } `
            -GetExistingExclusions { @($mockStore.ToArray()) } `
            -AddExclusion { param($p) [void]$mockStore.Add($p) }

        Assert-Equal $true $resOn.active "opt-in active"
        Assert-Equal 1 $resOn.added_paths.Count "only new path tracked (S:\ already existed)"
        Assert-Equal "C:\Temp\wb-bench" $resOn.added_paths[0] "tracked path matches"

        $verified = Exit-OptInDefenderExclusionsAndVerify `
            -AddedPaths $resOn.added_paths `
            -RemoveExclusion { param($p) [void]$mockStore.Remove($p) } `
            -GetCurrentExclusions { @($mockStore.ToArray()) }

        Assert-Equal $true $verified "clean removal verified"
        Assert-Equal 0 $resOn.added_paths.Count "added_paths cleared after verified removal"
        Assert-True ($mockStore.Contains("C:\PreExisting") -and $mockStore.Contains("S:")) "pre-existing exclusions untouched"

        # Failed removal verification retains stuck path for retry
        $stuckList = New-Object 'System.Collections.Generic.List[string]'
        [void]$stuckList.Add("C:\Temp\stuck-excl")
        $verifiedFail = Exit-OptInDefenderExclusionsAndVerify `
            -AddedPaths $stuckList `
            -RemoveExclusion { param($p) } `
            -GetCurrentExclusions { @("C:\PreExisting", "C:\Temp\stuck-excl") } -WarningAction SilentlyContinue

        Assert-Equal $false $verifiedFail "stuck exclusion must report false"
        Assert-Equal 1 $stuckList.Count "stuck exclusion retained for retry"
        Assert-Equal "C:\Temp\stuck-excl" $stuckList[0] "retained exact path"
    }

    # 5. Native Resource & CachedReadSha256 Probes
    Invoke-TestCase "Native Win32 memory info, pool tag query, CachedReadSha256, and resource boundary summary" {
        $sysMem = [WinBtrfsComparisonNative]::GetSystemMemoryInfo()
        Assert-Equal $true $sysMem.Available "GetPerformanceInfo available"
        Assert-True ($sysMem.PhysicalTotalMiB -gt 128) "PhysicalTotalMiB positive"
        Assert-True ($sysMem.KernelNonpagedMiB -gt 0) "KernelNonpagedMiB positive"

        $tags = [WinBtrfsComparisonNative]::QueryKernelPoolTags("Ntfs")
        Assert-True ($null -ne $tags) "QueryKernelPoolTags returned object"
        Assert-Equal $true $tags.Available "NtQuerySystemInformation(SystemPoolTagInformation) succeeded"

        $sampleFile = Join-Path $tmpDir "cached_read_test.bin"
        $bytes = New-Object byte[] (2 * 1024 * 1024)
        for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [byte](($i * 31 + 7) -band 0xFF) }
        [System.IO.File]::WriteAllBytes($sampleFile, $bytes)
        $expectedSha = (Get-FileHash -LiteralPath $sampleFile -Algorithm SHA256).Hash.ToLowerInvariant()
        $cr = [WinBtrfsComparisonNative]::CachedReadSha256($sampleFile, $bytes.Length, 256 * 1024)
        Assert-Equal $bytes.Length $cr.BytesRead "CachedReadSha256 byte count"
        Assert-Equal $expectedSha $cr.Sha256Hex "CachedReadSha256 SHA-256 exact match"
        Assert-True ($cr.MiBPerSec -gt 0) "CachedReadSha256 positive MiB/s"

        $sIdle = [pscustomobject]@{
            process_ws_mib = 15.0; process_peak_ws_mib = 18.0; process_private_mib = 10.0; process_cpu_ms = 100.0
            sys_kernel_nonpaged_mib = 500.0; sys_kernel_paged_mib = 800.0; sys_cache_mib = 4000.0
            pool_tags_available = $true; pool_tags_nonpaged_mib = 1.000; pool_tags_paged_mib = 2.000; pool_tags_count = 2
        }
        $sPost = [pscustomobject]@{
            process_ws_mib = 215.0; process_peak_ws_mib = 320.0; process_private_mib = 210.0; process_cpu_ms = 1450.5
            sys_kernel_nonpaged_mib = 512.5; sys_kernel_paged_mib = 824.25; sys_cache_mib = 4256.0
            pool_tags_available = $true; pool_tags_nonpaged_mib = 5.250; pool_tags_paged_mib = 10.500; pool_tags_count = 3
        }
        $uSum = ConvertTo-ResourceSummary -TargetKind "user-mode" -IdleSample $sIdle -PostStressSample $sPost
        $kSum = ConvertTo-ResourceSummary -TargetKind "kernel-fsd" -IdleSample $sIdle -PostStressSample $sPost
        Assert-Near 12.5 $uSum.sys_nonpaged_pool_delta_mib 0.01 "nonpaged delta"
        Assert-Near 4.25 $kSum.pool_tags_nonpaged_delta_mib 0.001 "pool tag nonpaged delta"
        Assert-True ($uSum.accounting_boundary -match 'User-mode') "user-mode boundary disclosed"
        Assert-True ($kSum.accounting_boundary -match 'Kernel FSD') "kernel-fsd boundary disclosed"
    }

    # 6. Case Aggregation, JSON Round-Trip, and Markdown Renderer (-RenderOnly + Module)
    Invoke-TestCase "Measure-ComparisonCaseIterations, JSON round-trip, and zh/en/both Markdown rendering" {
        $mkIter = {
            param($w1s, $w1d, $w2s, $w2r, $w3p99, $w4f, $kind)
            return [pscustomobject]@{
                w1_buffered_write_mibs = $w1s * 2.1
                w1_sync_write_mibs     = $w1s
                w1_direct_read_mibs    = $w1d
                w1_cold_read_mibs      = $w1d * 0.92
                w1_warm_read_mibs      = $w1d * 2.5
                w1_sha_ok              = $true
                w2_buffered_write_mibs = $w2s * 1.8
                w2_sync_write_mibs     = $w2s
                w2_direct_read_mibs    = $w1d * 1.02
                w2_cold_read_mibs      = $w1d * 0.95
                w2_warm_read_mibs      = $w1d * 2.6
                w2_sha_ok              = $true
                w2_compress_ratio      = $w2r
                w3_write_mibs          = $w1s * 1.03
                w3_read_mibs           = $w1d * 0.85
                w3_read_sha_ok         = $true
                w3_meta_p50_ms         = 2.40
                w3_meta_p99_ms         = $w3p99
                w3_meta_max_ms         = $w3p99 * 1.4
                w4_small_files_sec     = 3.40
                w4_small_files_fps     = $w4f
                w4_ci_stat_ms          = 95.2
                w4_ci_ok               = $true
                mount_ms               = 130.0
                unmount_ms             = 240.0
                resources              = [pscustomobject]@{
                    target_kind                  = $kind
                    idle_ws_mib                  = if ($kind -eq "user-mode") { 14.2 } else { $null }
                    idle_private_mib             = if ($kind -eq "user-mode") { 8.1 } else { $null }
                    peak_ws_mib                  = if ($kind -eq "user-mode") { 310.5 } else { $null }
                    post_stress_ws_mib           = if ($kind -eq "user-mode") { 240.0 } else { $null }
                    post_stress_private_mib      = if ($kind -eq "user-mode") { 260.0 } else { $null }
                    process_cpu_delta_ms         = if ($kind -eq "user-mode") { 1200.0 } else { $null }
                    sys_nonpaged_pool_delta_mib  = 4.50
                    sys_paged_pool_delta_mib     = 11.20
                    sys_cache_delta_mib          = 256.40
                    pool_tags_nonpaged_delta_mib = if ($kind -eq "kernel-fsd") { 3.125 } else { 0.000 }
                    pool_tags_paged_delta_mib    = if ($kind -eq "kernel-fsd") { 8.500 } else { 0.000 }
                }
                errors                 = @()
            }
        }

        $wbAgg = Measure-ComparisonCaseIterations -IterationRecords @(
            (& $mkIter 610.0 1120.0 980.0 28.4 14.2 1450.0 "kernel-fsd"),
            (& $mkIter 625.0 1150.0 1010.0 28.5 15.8 1490.0 "kernel-fsd"),
            (& $mkIter 640.0 1180.0 1020.0 28.5 18.0 1510.0 "kernel-fsd")
        )
        $goAgg = Measure-ComparisonCaseIterations -IterationRecords @(
            (& $mkIter 495.0 885.0 1005.0 32.0 24.5 540.0 "user-mode"),
            (& $mkIter 502.0 896.0 1018.0 32.0 28.8 545.0 "user-mode"),
            (& $mkIter 510.0 910.0 1030.0 32.0 31.2 552.0 "user-mode")
        )
        Assert-Equal 3 $wbAgg.iterations "3 iterations aggregated"
        Assert-Equal $true $wbAgg.all_sha_ok "all SHA ok"
        Assert-Near 625.0 $wbAgg.metrics.w1_sync_write_mibs.p50 0.01 "WinBtrfs W1 P50"
        Assert-Near 502.0 $goAgg.metrics.w1_sync_write_mibs.p50 0.01 "Go W1 P50"

        $synthetic = [pscustomobject]@{
            schema_version = "1.0"
            run_id         = "selftest-20261211-000001"
            finished_utc   = "2026-12-11T00:00:01Z"
            plan           = (New-WinBtrfsComparisonPlan -Modes @("raw-partition", "best-fit") -Targets @("winbtrfs", "go", "zig") -Checksum "blake2" -CompressModes @("zstd") -Iterations 3 -IncludeLinuxSafetyCheck)
            environment    = [pscustomobject]@{
                host                                  = [pscustomobject]@{ os_caption = "Windows Server 2025"; os_build = "26100"; cpu_name = "Test CPU"; cpu_cores = 10; cpu_logical = 20; memory_total_gib = 223.7 }
                winbtrfs                              = [pscustomobject]@{ service_status = "Running"; driver_version = "1.10.0.0"; signature_status = "Valid" }
                winfsp                                = [pscustomobject]@{ file_version = "2.2.26323"; launcher_status = "Running" }
                wsl2                                  = [pscustomobject]@{ distro = "wsl-ub2404-gpu"; kernel_release = "6.18.58.1"; btrfs_progs_version = "btrfs-progs v6.12" }
                defender                              = [pscustomobject]@{ realtime_protection_enabled = $true }
                defender_bench_excluded               = $false
                defender_exclusions_restored_verified = $null
            }
            modes          = [pscustomobject]@{
                "raw-partition" = [pscustomobject]@{
                    mode     = "raw-partition"
                    isolated = $true
                    cases    = @(
                        [pscustomobject]@{ mode = "raw-partition"; target = "winbtrfs"; target_kind = "kernel-fsd"; compression = "zstd"; status = "completed"; summary = $wbAgg },
                        [pscustomobject]@{ mode = "raw-partition"; target = "go"; target_kind = "user-mode"; compression = "zstd"; status = "completed"; summary = $goAgg },
                        [pscustomobject]@{ mode = "raw-partition"; target = "zig"; target_kind = "user-mode"; compression = "zstd"; status = "skipped"; skip_reason = "binary not built"; summary = $null }
                    )
                }
                "best-fit"      = [pscustomobject]@{
                    mode     = "best-fit"
                    isolated = $true
                    cases    = @(
                        [pscustomobject]@{ mode = "best-fit"; target = "winbtrfs"; target_kind = "kernel-fsd"; compression = "zstd"; status = "completed"; summary = $wbAgg },
                        [pscustomobject]@{ mode = "best-fit"; target = "go"; target_kind = "user-mode"; compression = "zstd"; status = "completed"; summary = $goAgg }
                    )
                }
            }
            safety_validation = @(
                [pscustomobject]@{ mode = "raw-partition"; target = "winbtrfs"; post_bench_linux_check_ok = $true; linux_to_windows_sha_ok = $true; final_linux_check_ok = $true; offline_btrfs_win_check_ok = $null; overall_ok = $true },
                [pscustomobject]@{ mode = "raw-partition"; target = "go"; post_bench_linux_check_ok = $true; linux_to_windows_sha_ok = $true; final_linux_check_ok = $true; offline_btrfs_win_check_ok = $true; overall_ok = $true }
            )
        }

        $jsonFile = Join-Path $tmpDir "synthetic_report.json"
        $mdFile = Join-Path $tmpDir "synthetic_report.md"
        [System.IO.File]::WriteAllText($jsonFile, ($synthetic | ConvertTo-Json -Depth 16), [System.Text.UTF8Encoding]::new($false))

        # Test standalone -RenderOnly CLI path
        & $scriptPath -RenderOnly -JsonIn $jsonFile -MarkdownOut $mdFile -Language both | Out-Null
        Assert-Equal 0 $LASTEXITCODE "-RenderOnly exit code"
        Assert-True (Test-Path -LiteralPath $mdFile) "rendered Markdown exists"

        $mdText = [System.IO.File]::ReadAllText($mdFile)
        Assert-True (-not $mdText.Contains([char]0x08)) "no accidental backspace control char from unescaped PowerShell backtick"
        Assert-True (-not $mdText.Contains("`r")) "no accidental CR control char from unescaped backtick-r"
        Assert-True ($mdText -match '形态 A：`raw-partition`') "Chinese raw-partition section present"
        Assert-True ($mdText -match '形态 B：`best-fit`') "Chinese best-fit section present"
        Assert-True ($mdText -match 'Mode A: `raw-partition`') "English raw-partition section present"
        Assert-True ($mdText -match 'Mode B: `best-fit`') "English best-fit section present"
        Assert-True ($mdText -match 'WinBtrfs \(`btrfs\.sys`\)') "WinBtrfs display name rendered cleanly"
        Assert-True ($mdText -match '`btrfs-win` Go') "btrfs-win Go display name rendered cleanly"
        Assert-True ($mdText -match 'N/A（内核驱动）' -and $mdText -match 'N/A \(kernel driver\)') "kernel driver memory boundary rendered"
        Assert-True ($mdText -match 'Multi-Iteration Dispersion' -and $mdText -match '多轮重复分位统计') "P50/P99 dispersion rendered"
        Assert-True ($mdText -match 'btrfs check --readonly --check-data-csum') "Linux 6.18 safety matrix rendered"
        Assert-True ($mdText -match '_skipped_') "skipped target handled gracefully"

        # Verify empty cases and empty safety_validation render cleanly in both zh and en
        $minimal = [pscustomobject]@{
            run_id            = "empty-edge-01"
            finished_utc      = "2026-12-11T00:00:02Z"
            plan              = $synthetic.plan
            environment       = $synthetic.environment
            modes             = [pscustomobject]@{ "raw-partition" = [pscustomobject]@{ cases = @() } }
            safety_validation = @()
        }
        $minMd = ConvertTo-WinBtrfsComparisonMarkdown -Report $minimal -Language both
        Assert-True ($minMd -match '本次未采集该形态的实测结果' -and $minMd -match 'No results recorded for this mode') "empty mode cases rendered cleanly"
        Assert-True ($minMd -match '本次未启用 `-IncludeLinuxSafetyCheck` 阶段' -and $minMd -match 'stage was not enabled for this run') "empty safety_validation rendered cleanly"
    }

    # 7. CLI -PreflightOnly and -DryRun real execution (zero host mutation)
    Invoke-TestCase "Run-WinBtrfsComparison.ps1 -PreflightOnly and -DryRun execute cleanly without touching Defender" {
        $defBefore = Get-DefenderStatusSnapshot
        $pfJson = Join-Path $tmpDir "preflight.json"
        $dryJson = Join-Path $tmpDir "dryrun.json"
        $dryMd = Join-Path $tmpDir "dryrun.md"

        & $scriptPath -PreflightOnly -JsonOut $pfJson | Out-Null
        Assert-Equal 0 $LASTEXITCODE "-PreflightOnly exit code"
        $pfObj = [System.IO.File]::ReadAllText($pfJson) | ConvertFrom-Json
        Assert-True ($null -ne $pfObj.winbtrfs -and $null -ne $pfObj.winfsp -and $null -ne $pfObj.wsl2 -and $null -ne $pfObj.defender) "preflight JSON fields"

        & $scriptPath -DryRun -Checksum blake2 -CompressModes none,zstd -Iterations 3 -IncludeLinuxSafetyCheck -JsonOut $dryJson -MarkdownOut $dryMd | Out-Null
        Assert-Equal 0 $LASTEXITCODE "-DryRun exit code"
        $dryObj = [System.IO.File]::ReadAllText($dryJson) | ConvertFrom-Json
        Assert-Equal $true $dryObj.dry_run "dry_run flag true"
        Assert-Equal $true $dryObj.plan.cross_mode_aggregation_forbidden "plan enforces mode separation"
        Assert-True (Test-Path -LiteralPath $dryMd) "dry-run Markdown written"

        $defAfter = Get-DefenderStatusSnapshot
        Assert-Equal $defBefore.existing_exclusion_count $defAfter.existing_exclusion_count "Defender exclusion count untouched"

        # If WinBtrfs is not installed on this host, verify live invocation fails cleanly with friendly guidance
        if (-not $pfObj.winbtrfs.installed -or -not $pfObj.winbtrfs.running) {
            Assert-Throws {
                & $scriptPath -Modes raw-partition -Targets winbtrfs -Iterations 1 -PayloadMiB 8 -VolumeSizeMiB 1024
            } "WinBtrfs|PreflightOnly|DryRun" "missing WinBtrfs produces clear friendly error"
        }
    }
} finally {
    if (Test-Path -LiteralPath $tmpDir) {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("`n=== Self-Test Summary: {0} passed, {1} failed ===" -f $passed, $failed) -ForegroundColor $(if ($failed -eq 0) { "Green" } else { "Red" })
if ($failed -gt 0) {
    foreach ($fl in $failures) { Write-Host "  - $fl" -ForegroundColor Red }
    exit 1
}
exit 0
