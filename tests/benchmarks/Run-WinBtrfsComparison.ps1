<#
.SYNOPSIS
    Fair, reproducible same-host head-to-head benchmark harness comparing btrfs-win (Go, C# NativeAOT, Zig)
    against WinBtrfs (maharmstone/btrfs kernel FSD btrfs.sys).

.DESCRIPTION
    Strictly separates two deployment comparison modes and NEVER averages them together:
      1. raw-partition : Same-shape raw GPT partition control on identical Windows-attached VHDX storage
                         (WinBtrfs native partition mount vs btrfs-win -part raw partition mount).
      2. best-fit      : Each project's natural best Windows deployment shape
                         (btrfs-win native dynamic VHDX container vs WinBtrfs native partition mount).

    Guardrails:
      - Never downloads or installs third-party kernel drivers automatically.
      - Never modifies Windows Defender exclusions by default (-ExcludeBenchmarkDriveFromDefender is explicit opt-in,
        requires Administrator elevation, preserves pre-existing exclusions, and verifies removal in finally).
      - Uses binary MiB/s (2^20 B/s), pre-computed expected SHA-256 outside timed regions, and Win32 ReadFile-isolated
        direct/cached read timers aligned with tests/benchmarks/Run-UnifiedBenchmark.ps1.
      - Supports -PreflightOnly, -DryRun, and standalone -RenderOnly Markdown generation for docs/vs-winbtrfs*.md.

.EXAMPLE
    # 1. Safe read-only environment readiness check (no disk or policy modifications)
    .\tests\benchmarks\Run-WinBtrfsComparison.ps1 -PreflightOnly

.EXAMPLE
    # 2. Print complete planned test matrix without modifying disks
    .\tests\benchmarks\Run-WinBtrfsComparison.ps1 -DryRun -Checksum blake2 -CompressModes none,zstd -Iterations 3

.EXAMPLE
    # 3. Render Markdown tables from a previously saved comparison JSON
    .\tests\benchmarks\Run-WinBtrfsComparison.ps1 -RenderOnly -JsonIn .\winbtrfs_cmp.json -MarkdownOut .\winbtrfs_cmp.md -Language both

.EXAMPLE
    # 4. Run full elevated head-to-head comparison with Linux 6.18 safety validation
    .\tests\benchmarks\Run-WinBtrfsComparison.ps1 -Modes raw-partition,best-fit -Targets winbtrfs,go,csharp,zig `
        -Checksum blake2 -CompressModes none,zstd -Iterations 3 -IncludeLinuxSafetyCheck `
        -JsonOut .\winbtrfs_cmp.json -MarkdownOut .\winbtrfs_cmp.md
#>
[CmdletBinding()]
param(
    [ValidateSet("raw-partition", "best-fit")]
    [string[]]$Modes = @("raw-partition", "best-fit"),

    [ValidateSet("winbtrfs", "go", "csharp", "zig")]
    [string[]]$Targets = @("winbtrfs", "go", "csharp", "zig"),

    [string[]]$Engines = @(),

    [ValidateSet("crc32c", "blake2")]
    [string]$Checksum = "blake2",

    [ValidateSet("none", "zstd")]
    [string[]]$CompressModes = @("none", "zstd"),

    [ValidateRange(1, 50)]
    [int]$Iterations = 3,

    [int]$PayloadMiB = 256,
    [int]$VolumeSizeMiB = 2048,
    [int]$SmallFiles = 2000,
    [int]$CiStats = 1000,

    [int]$W3WriterThreads = 4,
    [int]$W3ChunksPerWriter = 8,
    [int]$W3ReaderThreads = 2,
    [int]$W3MetaThreads = 4,
    [int]$W3MetaRounds = 100,

    [ValidateSet("default", "hdd", "ssd", "low-mem")]
    [string]$Profile = "ssd",

    [ValidateSet("always", "on-flush")]
    [string]$PostSbSync = "always",

    [ValidateSet("auto", "btrfs-win", "mkbtrfs", "wsl")]
    [string]$RawFormatter = "auto",

    [ValidateSet("physical-drive", "vhdx-gpt")]
    [string]$RawPartitionBackend = "physical-drive",

    [string]$Drive = "",
    [string]$WorkRoot = "",
    [string]$WslDistro = "",

    [string]$JsonOut = "",
    [string]$MarkdownOut = "",
    [string]$JsonIn = "",

    [ValidateSet("zh", "en", "both")]
    [string]$Language = "both",

    [switch]$RawVhdxFixed,
    [switch]$SkipColdRemount,
    [switch]$IncludeLinuxSafetyCheck,
    [switch]$ExcludeBenchmarkDriveFromDefender,
    [switch]$SkipMissingTargets,
    [switch]$KeepWorkspace,

    [switch]$PreflightOnly,
    [switch]$StrictPreflight,
    [switch]$DryRun,
    [switch]$RenderOnly,
    [switch]$ShowIterationP99
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Import-Module (Join-Path $PSScriptRoot "..\contract\Harness.psm1") -Force
Import-Module (Join-Path $PSScriptRoot "WinBtrfsComparison.psm1") -Force

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function Get-MetricInt64Safe {
    param($Obj, [string]$Field)
    if ($null -eq $Obj) { return [int64]0 }
    $prop = $Obj.PSObject.Properties[$Field]
    if ($null -eq $prop -or $null -eq $prop.Value) { return [int64]0 }
    return [int64]$prop.Value
}

function Wait-FreshBtrfsMetrics {
    param(
        [Parameter(Mandatory = $true)][string]$MetricsFile,
        [Parameter(Mandatory = $true)][DateTime]$AfterUtc,
        [int]$TimeoutSec = 20,
        [switch]$RequireDrained,
        [string]$PhaseLabel = ""
    )
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $last = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $MetricsFile) {
            try {
                $fi = Get-Item -LiteralPath $MetricsFile -ErrorAction Stop
                $m = ([System.IO.File]::ReadAllText($MetricsFile) | ConvertFrom-Json)
                $last = $m
                if ($fi.LastWriteTimeUtc -gt $AfterUtc) {
                    if (-not $RequireDrained -or ($m.writeback -and $m.writeback.dirty_bytes_current -eq 0 -and $m.writeback.flushing_bytes_current -eq 0)) {
                        $m | Add-Member -NotePropertyName "_metrics_stale" -NotePropertyValue $false -Force
                        return $m
                    }
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 150
    }
    Write-Warning ("Wait-FreshBtrfsMetrics({0}) timed out after {1}s; marking snapshot stale." -f $PhaseLabel, $TimeoutSec)
    if ($null -ne $last) {
        $last | Add-Member -NotePropertyName "_metrics_stale" -NotePropertyValue $true -Force
        return $last
    }
    return $null
}

function Format-PreflightConsoleReport {
    param([Parameter(Mandatory = $true)]$Preflight)

    Write-Host "=== btrfs-win vs WinBtrfs Comparison Preflight ===" -ForegroundColor Cyan
    Write-Host ("  Host        : {0} (Build {1}) | {2} ({3}C/{4}T) | {5} GiB RAM" -f `
        $Preflight.host.os_caption, $Preflight.host.os_build, $Preflight.host.cpu_name, `
        $Preflight.host.cpu_cores, $Preflight.host.cpu_logical, $Preflight.host.memory_total_gib)
    Write-Host ("  Session     : PowerShell {0} | Elevated Admin={1}" -f $Preflight.host.powershell_version, $Preflight.host.is_admin)
    Write-Host ("  WinBtrfs    : installed={0}, running={1}, status={2}, version={3}, sig={4}, mkbtrfs={5}" -f `
        $Preflight.winbtrfs.installed, $Preflight.winbtrfs.running, $Preflight.winbtrfs.service_status, `
        $(if ($Preflight.winbtrfs.driver_version) { $Preflight.winbtrfs.driver_version } else { "N/A" }), `
        $(if ($Preflight.winbtrfs.signature_status) { $Preflight.winbtrfs.signature_status } else { "N/A" }), `
        $(if ($Preflight.winbtrfs.mkbtrfs_path) { $Preflight.winbtrfs.mkbtrfs_path } else { "not-found" }))
    Write-Host ("  WinFsp      : available={0}, version={1}, launcher={2}" -f `
        $Preflight.winfsp.available, `
        $(if ($Preflight.winfsp.file_version) { $Preflight.winfsp.file_version } else { "N/A" }), `
        $Preflight.winfsp.launcher_status)

    $foundNames = @($Preflight.btrfs_win_engines.found | ForEach-Object { "{0} ({1} MiB)" -f $_.name, $_.size_mib })
    $missingNames = @($Preflight.btrfs_win_engines.missing | ForEach-Object { $_.name })
    Write-Host ("  btrfs-win   : found=[{0}] | missing=[{1}]" -f ($foundNames -join ", "), ($missingNames -join ", "))
    Write-Host ("  WSL2 Oracle : available={0}, distro={1}, kernel={2}, btrfs-progs={3}" -f `
        $Preflight.wsl2.wsl_available, `
        $(if ($Preflight.wsl2.distro) { $Preflight.wsl2.distro } else { "N/A" }), `
        $(if ($Preflight.wsl2.kernel_release) { $Preflight.wsl2.kernel_release } else { "N/A" }), `
        $(if ($Preflight.wsl2.btrfs_progs_version) { $Preflight.wsl2.btrfs_progs_version } else { "not-installed" }))
    Write-Host ("  Defender    : realtime_protection={0}, existing_exclusions={1}, filters={2}" -f `
        $Preflight.defender.realtime_protection_enabled, `
        $Preflight.defender.existing_exclusion_count, `
        $Preflight.defender.filter_drivers_status)
    Write-Host ("  Readiness   : requested_run={0} | full_head2head={1} | btrfs_win_best_fit={2}" -f `
        $Preflight.ready_for_requested_run, $Preflight.ready_for_winbtrfs_head2head, $Preflight.ready_for_btrfs_win_best_fit)

    if (@($Preflight.blockers).Count -gt 0) {
        Write-Host "`n  Blockers:" -ForegroundColor Yellow
        foreach ($b in @($Preflight.blockers)) { Write-Host "    - $b" -ForegroundColor Yellow }
    }
    if (@($Preflight.warnings).Count -gt 0) {
        Write-Host "`n  Warnings:" -ForegroundColor DarkYellow
        foreach ($w in @($Preflight.warnings)) { Write-Host "    - $w" -ForegroundColor DarkYellow }
    }
    if (@($Preflight.winbtrfs.guidance).Count -gt 0) {
        Write-Host "`n  WinBtrfs Guidance:" -ForegroundColor Cyan
        foreach ($g in @($Preflight.winbtrfs.guidance)) { Write-Host "    * $g" }
    }
    if (@($Preflight.btrfs_win_engines.missing).Count -gt 0) {
        Write-Host "`n  Missing btrfs-win Engine Build Hints:" -ForegroundColor Cyan
        foreach ($m in @($Preflight.btrfs_win_engines.missing)) {
            Write-Host ("    * {0}: {1}" -f $m.name, $m.hint)
        }
    }
    if (@($Preflight.wsl2.guidance).Count -gt 0) {
        Write-Host "`n  WSL2 Guidance:" -ForegroundColor Cyan
        foreach ($wg in @($Preflight.wsl2.guidance)) { Write-Host "    * $wg" }
    }
}

function Format-DryRunConsolePlan {
    param([Parameter(Mandatory = $true)]$Plan)

    Write-Host "`n=== Dry-Run Execution Matrix (NO disks, mounts, registry, or security policies modified) ===" -ForegroundColor Cyan
    Write-Host ("  Drive={0} | Checksum={1} | Compress=[{2}] | Iterations={3} | Payload={4} MiB | Volume={5} MiB ({6})" -f `
        $Plan.drive, $Plan.checksum, ($Plan.compress_modes -join ","), $Plan.iterations, `
        $Plan.payload_mib, $Plan.volume_size_mib, $Plan.raw_vhdx_type)
    Write-Host ("  ColdRemount={0} | Linux6.18Safety={1} | DefenderOptInExclusion={2} | CrossModeAveragingForbidden={3}" -f `
        $Plan.cold_remount_enabled, $Plan.include_linux_safety_check, $Plan.defender_exclusion_opt_in, $Plan.cross_mode_aggregation_forbidden)
    Write-Host ("  btrfs-win tuning: -profile {0} -post-sb-sync {1} | raw_formatter={2} | raw_backend={3}" -f `
        $Plan.btrfs_win_tuning.profile, $Plan.btrfs_win_tuning.post_sb_sync, $Plan.raw_formatter, $Plan.raw_part_backend)

    foreach ($mode in @($Plan.modes)) {
        $mp = $Plan.mode_plans.$mode
        Write-Host ("`n  --- Mode: {0} (isolated={1}) ---" -f $mp.mode, $mp.isolated) -ForegroundColor Green
        Write-Host ("  {0}" -f $mp.description)
        foreach ($c in @($mp.cases)) {
            Write-Host ("    * target={0,-8} kind={1,-10} csum={2,-6} comp={3,-4} iters={4} shape=[{5}]" -f `
                $c.target, $c.target_kind, $c.checksum, $c.compression, $c.iterations, $c.storage_shape)
        }
    }
    Write-Host ("`n  Total planned case-iterations: {0}" -f $Plan.total_case_iterations) -ForegroundColor Cyan
}

# ---------------------------------------------------------------------------
# Entry Mode 1: Standalone Markdown Renderer (-RenderOnly)
# ---------------------------------------------------------------------------
if ($RenderOnly) {
    if ([string]::IsNullOrWhiteSpace($JsonIn)) {
        throw "-RenderOnly requires -JsonIn <path-to-comparison-json>."
    }
    if (-not (Test-Path -LiteralPath $JsonIn)) {
        throw "Input JSON file not found: $JsonIn"
    }
    $reportObj = [System.IO.File]::ReadAllText($JsonIn) | ConvertFrom-Json
    $md = ConvertTo-WinBtrfsComparisonMarkdown -Report $reportObj -Language $Language -ShowIterationP99:$ShowIterationP99
    if (-not [string]::IsNullOrWhiteSpace($MarkdownOut)) {
        Write-Utf8NoBom -Path $MarkdownOut -Content $md
        Write-Host "Rendered Markdown report written to: $MarkdownOut" -ForegroundColor Green
    } else {
        Write-Output $md
    }
    exit 0
}

# ---------------------------------------------------------------------------
# Entry Mode 2: Preflight Only (-PreflightOnly)
# ---------------------------------------------------------------------------
$preflight = Get-ComparisonPreflight `
    -Engines $Engines `
    -WslDistro $WslDistro `
    -WorkRoot $WorkRoot `
    -RepoRoot $repoRoot `
    -Modes $Modes `
    -Targets $Targets `
    -IncludeLinuxSafetyCheck:$IncludeLinuxSafetyCheck `
    -ExcludeBenchmarkDriveFromDefender:$ExcludeBenchmarkDriveFromDefender

if ($PreflightOnly) {
    Format-PreflightConsoleReport -Preflight $preflight
    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        Write-Utf8NoBom -Path $JsonOut -Content ($preflight | ConvertTo-Json -Depth 12)
        Write-Host "`nPreflight JSON written to: $JsonOut"
    }
    if ($StrictPreflight -and -not $preflight.ready_for_requested_run) {
        exit 2
    }
    exit 0
}

# Resolve target drive letter (safe non-C:/non-D: probe)
$resolvedDrive = if (-not [string]::IsNullOrWhiteSpace($Drive)) {
    if ($DryRun) {
        $dNorm = $Drive.Trim().TrimEnd('\').ToUpperInvariant()
        if ($dNorm.Length -eq 1) { $dNorm = "${dNorm}:" }
        $dNorm
    } else {
        Find-FreeDriveLetter -Preferred $Drive
    }
} else {
    Find-FreeDriveLetter
}

# Build validated execution plan
$plan = New-WinBtrfsComparisonPlan `
    -Modes $Modes `
    -Targets $Targets `
    -Checksum $Checksum `
    -CompressModes $CompressModes `
    -Iterations $Iterations `
    -PayloadMiB $PayloadMiB `
    -VolumeSizeMiB $VolumeSizeMiB `
    -SmallFiles $SmallFiles `
    -CiStats $CiStats `
    -W3WriterThreads $W3WriterThreads `
    -W3ChunksPerWriter $W3ChunksPerWriter `
    -W3ReaderThreads $W3ReaderThreads `
    -W3MetaThreads $W3MetaThreads `
    -W3MetaRounds $W3MetaRounds `
    -Profile $Profile `
    -PostSbSync $PostSbSync `
    -RawFormatter $RawFormatter `
    -RawPartitionBackend $RawPartitionBackend `
    -Drive $resolvedDrive `
    -RawVhdxFixed:$RawVhdxFixed `
    -SkipColdRemount:$SkipColdRemount `
    -IncludeLinuxSafetyCheck:$IncludeLinuxSafetyCheck `
    -ExcludeBenchmarkDriveFromDefender:$ExcludeBenchmarkDriveFromDefender

# ---------------------------------------------------------------------------
# Entry Mode 3: Dry-Run Plan Preview (-DryRun)
# ---------------------------------------------------------------------------
if ($DryRun) {
    Format-PreflightConsoleReport -Preflight $preflight
    Format-DryRunConsolePlan -Plan $plan

    $dryObj = [pscustomobject]@{
        schema_version = "1.0"
        dry_run        = $true
        generated_utc  = [DateTime]::UtcNow.ToString("o")
        preflight      = $preflight
        plan           = $plan
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        Write-Utf8NoBom -Path $JsonOut -Content ($dryObj | ConvertTo-Json -Depth 14)
        Write-Host "`nDry-run plan JSON written to: $JsonOut"
    }
    if (-not [string]::IsNullOrWhiteSpace($MarkdownOut)) {
        $mdLines = New-Object 'System.Collections.Generic.List[string]'
        $mdLines.Add("# WinBtrfs vs btrfs-win Comparison Dry-Run Plan")
        $mdLines.Add("")
        $mdLines.Add(("- Generated (UTC): ``{0}``" -f $dryObj.generated_utc))
        $mdLines.Add(("- Ready for requested run: ``{0}``" -f $preflight.ready_for_requested_run))
        $mdLines.Add(("- Checksum: ``{0}`` | Compression: ``{1}`` | Iterations: ``{2}`` | Payload: ``{3} MiB``" -f `
            $plan.checksum, ($plan.compress_modes -join ", "), $plan.iterations, $plan.payload_mib))
        $mdLines.Add(("- Defender opt-in exclusion: ``{0}`` | Linux 6.18 safety check: ``{1}``" -f `
            $plan.defender_exclusion_opt_in, $plan.include_linux_safety_check))
        $mdLines.Add("")
        foreach ($mode in @($plan.modes)) {
            $mp = $plan.mode_plans.$mode
            $mdLines.Add(("## Mode: ``{0}``" -f $mode))
            $mdLines.Add("")
            $mdLines.Add("| Target | Kind | Checksum | Compress | Iterations | Storage Shape |")
            $mdLines.Add("| --- | --- | :---: | :---: | ---: | --- |")
            foreach ($c in @($mp.cases)) {
                $mdLines.Add(("| ``{0}`` | ``{1}`` | ``{2}`` | ``{3}`` | {4} | ``{5}`` |" -f `
                    $c.target, $c.target_kind, $c.checksum, $c.compression, $c.iterations, $c.storage_shape))
            }
            $mdLines.Add("")
        }
        Write-Utf8NoBom -Path $MarkdownOut -Content (($mdLines -join "`n") + "`n")
        Write-Host "Dry-run plan Markdown written to: $MarkdownOut"
    }
    exit 0
}

# ---------------------------------------------------------------------------
# Entry Mode 4: Live Fair Head-to-Head Benchmark Execution
# ---------------------------------------------------------------------------

# Fail loudly BEFORE creating workspaces or modifying any system state if required prerequisites are missing.
if ($ExcludeBenchmarkDriveFromDefender -and -not $preflight.host.is_admin) {
    throw "-ExcludeBenchmarkDriveFromDefender requires an elevated Administrator PowerShell session."
}

$engineMap = @{}
foreach ($eng in @($preflight.btrfs_win_engines.found)) {
    $engineMap[$eng.name] = $eng.exe
}

$runnableTargets = New-Object 'System.Collections.Generic.List[string]'
$skippedTargets = @{}
foreach ($t in @($plan.targets)) {
    if ($t -eq "winbtrfs") {
        if (-not $preflight.winbtrfs.installed -or -not $preflight.winbtrfs.running) {
            $skippedTargets[$t] = "WinBtrfs kernel driver/service not installed or not running (status=$($preflight.winbtrfs.service_status))."
        } elseif (-not $preflight.host.is_admin) {
            $skippedTargets[$t] = "Administrator elevation required to attach/mount WinBtrfs GPT VHDX partition."
        } else {
            $runnableTargets.Add($t)
        }
    } else {
        if (-not $preflight.winfsp.available) {
            $skippedTargets[$t] = "WinFsp 2.2 is not installed."
        } elseif (-not $engineMap.ContainsKey($t)) {
            $skippedTargets[$t] = "btrfs-win '$t' engine binary was not found."
        } elseif ((@($plan.modes) -contains "raw-partition") -and ($RawPartitionBackend -eq "physical-drive") -and (-not $preflight.host.is_admin)) {
            $skippedTargets[$t] = "Administrator elevation required for raw-partition (\\.\PhysicalDriveN) mode."
        } else {
            $runnableTargets.Add($t)
        }
    }
}

if ($skippedTargets.Count -gt 0 -and -not $SkipMissingTargets) {
    Format-PreflightConsoleReport -Preflight $preflight
    $details = ($skippedTargets.GetEnumerator() | ForEach-Object { "  - $($_.Key): $($_.Value)" }) -join "`n"
    throw ("Cannot run live comparison because one or more requested targets are unavailable (use -PreflightOnly, -DryRun, or -SkipMissingTargets):`n$details")
}
if ($runnableTargets.Count -eq 0) {
    Format-PreflightConsoleReport -Preflight $preflight
    throw "No requested targets are ready to run on this host."
}
if ($IncludeLinuxSafetyCheck -and -not $preflight.wsl2.btrfs_available) {
    throw "-IncludeLinuxSafetyCheck requires WSL2 btrfs-progs (btrfs check). Run -PreflightOnly for installation guidance."
}

# Helper functions for Live VHDX / Partition / WinBtrfs / Linux Safety lifecycle
function Invoke-DiskpartScript {
    param(
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [Parameter(Mandatory = $true)][string]$ScriptText
    )
    $dpFile = Join-Path $WorkDir ("dp_" + [Guid]::NewGuid().ToString("N") + ".txt")
    [System.IO.File]::WriteAllText($dpFile, $ScriptText, [System.Text.Encoding]::ASCII)
    try {
        $out = & diskpart /s $dpFile 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "diskpart failed (exit=$LASTEXITCODE):`n$($out -join "`n")"
        }
        return ($out -join "`n")
    } finally {
        Remove-Item -LiteralPath $dpFile -Force -ErrorAction SilentlyContinue
    }
}

function Dismount-VhdxSafe {
    param([string]$VhdxPath)
    if ([string]::IsNullOrWhiteSpace($VhdxPath) -or -not (Test-Path -LiteralPath $VhdxPath)) { return }
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $img = Get-DiskImage -ImagePath $VhdxPath -ErrorAction SilentlyContinue
            if ($null -eq $img -or -not $img.Attached) { return }
            Dismount-DiskImage -ImagePath $VhdxPath -ErrorAction Stop | Out-Null
            Start-Sleep -Milliseconds 300
            return
        } catch {
            Start-Sleep -Milliseconds 400
        }
    }
}

function New-FormattedGptVhdxPartition {
    param(
        [Parameter(Mandatory = $true)][string]$VhdxPath,
        [Parameter(Mandatory = $true)][int]$SizeMiB,
        [Parameter(Mandatory = $true)][string]$ChecksumAlgo,
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [string]$Formatter = "auto",
        [switch]$Fixed,
        [hashtable]$AvailableBtrfsWinEngines,
        $PreflightInfo
    )

    Dismount-VhdxSafe -VhdxPath $VhdxPath
    if (Test-Path -LiteralPath $VhdxPath) {
        Remove-Item -LiteralPath $VhdxPath -Force
    }

    $vtype = if ($Fixed) { "fixed" } else { "expandable" }
    $dp = @"
create vdisk file="$VhdxPath" maximum=$SizeMiB type=$vtype
exit
"@
    [void](Invoke-DiskpartScript -WorkDir $WorkDir -ScriptText $dp)

    Mount-DiskImage -ImagePath $VhdxPath -NoDriveLetter -ErrorAction Stop | Out-Null
    Start-Sleep -Milliseconds 400
    $disk = Get-DiskImage -ImagePath $VhdxPath | Get-Disk
    if ($null -eq $disk) {
        throw "Failed to resolve Disk object after mounting $VhdxPath"
    }
    $diskNum = [int]$disk.Number
    if ($disk.IsOffline) { Set-Disk -Number $diskNum -IsOffline $false }
    if ($disk.IsReadOnly) { Set-Disk -Number $diskNum -IsReadOnly $false }

    Initialize-Disk -Number $diskNum -PartitionStyle GPT -Confirm:$false | Out-Null
    $part = New-Partition -DiskNumber $diskNum -UseMaximumSize
    Start-Sleep -Milliseconds 300
    $part = Get-Partition -DiskNumber $diskNum -PartitionNumber $part.PartitionNumber
    $volPathRaw = @($part.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}*' } | Select-Object -First 1)
    if ($volPathRaw.Count -eq 0) {
        throw "Could not resolve \\?\Volume{GUID} path for Disk $diskNum Partition $($part.PartitionNumber)"
    }
    $volPath = ([string]$volPathRaw[0]).TrimEnd('\')

    # Select formatter consistently
    $chosenFormatter = $Formatter
    if ($chosenFormatter -eq "auto") {
        if ($AvailableBtrfsWinEngines.Count -gt 0) {
            $chosenFormatter = "btrfs-win"
        } elseif (-not [string]::IsNullOrWhiteSpace($PreflightInfo.winbtrfs.mkbtrfs_path)) {
            $chosenFormatter = "mkbtrfs"
        } else {
            throw "No Btrfs raw partition formatter available (neither btrfs-win binary nor mkbtrfs.exe found)."
        }
    }

    $fsid = $null
    $mkfsMs = 0.0
    if ($chosenFormatter -eq "btrfs-win") {
        $fmtExe = $null
        foreach ($pref in @("go", "csharp", "zig")) {
            if ($AvailableBtrfsWinEngines.ContainsKey($pref)) { $fmtExe = $AvailableBtrfsWinEngines[$pref]; break }
        }
        if ($null -eq $fmtExe) { throw "Requested -RawFormatter btrfs-win, but no btrfs-win binary is available." }
        $mk = Invoke-BtrfsCommand -Exe $fmtExe -Arguments @("mkfs", "-csum", $ChecksumAlgo, "-label", $Label, "-force", $volPath)
        $mkfsMs = $mk.ElapsedMs
        $fsid = Get-KeyValueToken -Text $mk.StdOut -Key "fsid"
    } elseif ($chosenFormatter -eq "mkbtrfs") {
        $mkExe = $PreflightInfo.winbtrfs.mkbtrfs_path
        if ([string]::IsNullOrWhiteSpace($mkExe)) { throw "Requested -RawFormatter mkbtrfs, but mkbtrfs.exe was not found." }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = & $mkExe "--csum=$ChecksumAlgo" "-l" $Label $volPath 2>&1
        $rc = $LASTEXITCODE
        $sw.Stop()
        if ($rc -ne 0) { throw "mkbtrfs.exe failed (exit=$rc): $($out -join "`n")" }
        $mkfsMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
        if (($out -join " ") -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
            $fsid = $Matches[1].ToLowerInvariant()
        }
    } elseif ($chosenFormatter -eq "wsl") {
        if (-not $PreflightInfo.wsl2.mkfs_btrfs_available) {
            throw "Requested -RawFormatter wsl, but mkfs.btrfs is unavailable in WSL2."
        }
        $tmpRaw = Join-Path $WorkDir "wsl_fmt_part.img"
        $wslTmp = Convert-WindowsPathToWslPath -WindowsPath $tmpRaw
        $partBytes = [int64]$part.Size
        $wslCsum = if ($ChecksumAlgo -eq "blake2") { "blake2b" } else { "crc32c" }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $wslCmd = 'truncate -s ' + $partBytes + " '" + $wslTmp + "' && mkfs.btrfs -q --csum " + $wslCsum + " -L '" + $Label + "' '" + $wslTmp + "' && btrfs inspect-internal dump-super '" + $wslTmp + "' | awk '/^fsid/{print $2}'"
        $wslOut = & wsl.exe -d $PreflightInfo.wsl2.distro -u root -- bash -lc $wslCmd 2>&1
        if ($LASTEXITCODE -ne 0) { throw "WSL2 mkfs.btrfs failed: $($wslOut -join "`n")" }
        Copy-FileStreamToRawDevice -SourceFile $tmpRaw -RawDevicePath $volPath
        $sw.Stop()
        Remove-Item -LiteralPath $tmpRaw -Force -ErrorAction SilentlyContinue
        $mkfsMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
        if (($wslOut -join " ") -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
            $fsid = $Matches[1].ToLowerInvariant()
        }
    }

    return [pscustomobject]@{
        VhdxPath        = $VhdxPath
        DiskNumber      = $diskNum
        PartitionNumber = [int]$part.PartitionNumber
        PartitionBytes  = [int64]$part.Size
        VolumePath      = $volPath
        Fsid            = $fsid
        FormatterUsed   = $chosenFormatter
        MkfsMs          = [Math]::Round($mkfsMs, 1)
    }
}

function Copy-RawDeviceToFile {
    param(
        [Parameter(Mandatory = $true)][string]$RawDevicePath,
        [Parameter(Mandatory = $true)][string]$DestinationFile,
        [Parameter(Mandatory = $true)][int64]$ByteLength
    )
    $srcPath = $RawDevicePath.TrimEnd('\')
    $buf = New-Object byte[] (4 * 1024 * 1024)
    $src = [System.IO.File]::Open($srcPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $dst = [System.IO.File]::Open($DestinationFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $rem = $ByteLength
            while ($rem -gt 0) {
                $toRead = [int][Math]::Min([int64]$buf.Length, $rem)
                $n = $src.Read($buf, 0, $toRead)
                if ($n -le 0) { break }
                $dst.Write($buf, 0, $n)
                $rem -= $n
            }
            $dst.Flush($true)
        } finally {
            $dst.Dispose()
        }
    } finally {
        $src.Dispose()
    }
}

function Copy-FileStreamToRawDevice {
    param(
        [Parameter(Mandatory = $true)][string]$SourceFile,
        [Parameter(Mandatory = $true)][string]$RawDevicePath
    )
    $dstPath = $RawDevicePath.TrimEnd('\')
    $buf = New-Object byte[] (4 * 1024 * 1024)
    $src = [System.IO.File]::Open($SourceFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $dst = [System.IO.File]::Open($dstPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        try {
            while ($true) {
                $n = $src.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                $dst.Write($buf, 0, $n)
            }
            $dst.Flush($true)
        } finally {
            $dst.Dispose()
        }
    } finally {
        $src.Dispose()
    }
}

function Enter-WinBtrfsPerVolumeConfig {
    <#
    .SYNOPSIS
        Creates an isolated per-FSID registry subkey under WinBtrfs for this temporary benchmark volume ONLY.
        Never modifies global WinBtrfs service registry settings.
    #>
    param(
        [string]$Fsid,
        [Parameter(Mandatory = $true)][ValidateSet("none", "zstd")][string]$Compression
    )
    if ([string]::IsNullOrWhiteSpace($Fsid)) { return $null }
    $baseKey = "HKLM:\SYSTEM\CurrentControlSet\Services\btrfs"
    if (-not (Test-Path -LiteralPath $baseKey)) { return $null }
    $volKey = Join-Path $baseKey ($Fsid.Trim().Trim('{}').ToLowerInvariant())
    if (Test-Path -LiteralPath $volKey) {
        # Refuse to clobber a pre-existing key we did not create.
        return $null
    }
    New-Item -Path $volKey -Force | Out-Null
    if ($Compression -eq "zstd") {
        New-ItemProperty -Path $volKey -Name "Compress" -PropertyType DWord -Value 1 -Force | Out-Null
        New-ItemProperty -Path $volKey -Name "CompressType" -PropertyType DWord -Value 3 -Force | Out-Null
        New-ItemProperty -Path $volKey -Name "CompressForce" -PropertyType DWord -Value 0 -Force | Out-Null
    } else {
        New-ItemProperty -Path $volKey -Name "Compress" -PropertyType DWord -Value 0 -Force | Out-Null
        New-ItemProperty -Path $volKey -Name "CompressForce" -PropertyType DWord -Value 0 -Force | Out-Null
    }
    return $volKey
}

function Exit-WinBtrfsPerVolumeConfig {
    param([string]$VolumeRegistryKey)
    if (-not [string]::IsNullOrWhiteSpace($VolumeRegistryKey) -and (Test-Path -LiteralPath $VolumeRegistryKey)) {
        Remove-Item -LiteralPath $VolumeRegistryKey -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Mount-WinBtrfsVolumeOnDrive {
    param(
        [Parameter(Mandatory = $true)][string]$VhdxPath,
        [Parameter(Mandatory = $true)][string]$DriveLetterColon,
        [int]$TimeoutSec = 25
    )
    $driveChar = $DriveLetterColon.TrimEnd(':').ToUpperInvariant()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $img = Get-DiskImage -ImagePath $VhdxPath
    if (-not $img.Attached) {
        Mount-DiskImage -ImagePath $VhdxPath -NoDriveLetter -ErrorAction Stop | Out-Null
        Start-Sleep -Milliseconds 400
    }
    $disk = Get-DiskImage -ImagePath $VhdxPath | Get-Disk
    $part = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -ne 'Reserved' } | Select-Object -First 1
    if ($null -eq $part) {
        throw "No data partition found on $VhdxPath (Disk $($disk.Number))"
    }
    if ($part.DriveLetter -ne $driveChar) {
        Set-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -NewDriveLetter $driveChar -ErrorAction Stop
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $ready = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        if ([BtrfsContractNative]::DriveExists($DriveLetterColon)) {
            try {
                $vol = Get-Volume -DriveLetter $driveChar -ErrorAction Stop
                if ($vol.FileSystem -match '(?i)btrfs') {
                    $ready = $true
                    break
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 150
    }
    $sw.Stop()
    if (-not $ready) {
        throw "Timed out waiting for WinBtrfs to mount $DriveLetterColon from $VhdxPath"
    }
    return [pscustomobject]@{
        DiskNumber      = [int]$disk.Number
        PartitionNumber = [int]$part.PartitionNumber
        MountMs         = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
    }
}

function Invoke-ComparisonWorkloadPass {
    param(
        [Parameter(Mandatory = $true)][string]$Drive,
        [Parameter(Mandatory = $true)][string]$TargetKind, # "user-mode" | "kernel-fsd"
        [Parameter(Mandatory = $true)][string]$TargetName,
        [Parameter(Mandatory = $true)][string]$CompressionMode,
        [Parameter(Mandatory = $true)][byte[][]]$UncompChunks,
        [Parameter(Mandatory = $true)][byte[][]]$CompChunkArr,
        [Parameter(Mandatory = $true)][int]$ChunkCount,
        [Parameter(Mandatory = $true)][int]$ChunkBytes,
        [Parameter(Mandatory = $true)][scriptblock]$ColdRemountCallback,
        [int]$EnginePid = 0,
        [string]$MetricsFile = "",
        [switch]$SkipColdRemountPhase
    )

    $errors = New-Object 'System.Collections.Generic.List[string]'
    $stalePhases = New-Object 'System.Collections.Generic.List[string]'
    $metricsStale = $false

    Start-Sleep -Milliseconds 250
    $idleSample = Get-ResourceSample -ProcessId $EnginePid -PoolTagPrefix "btr"

    $mPreW1 = $null
    if (-not [string]::IsNullOrWhiteSpace($MetricsFile) -and (Test-Path -LiteralPath $MetricsFile)) {
        try { $mPreW1 = Read-BtrfsMetricsSnapshot -MetricsFile $MetricsFile -WaitMs 1000 -TimeoutSec 10 } catch {}
    }

    # --- W1: Incompressible sequential write (Buffered + FlushFileBuffers Sync) + Direct / Cold / Warm Read ---
    $w1Path = "$Drive\w1_uncomp.bin"
    $w1 = [BtrfsContractNative]::SequentialWriteAndFlush($w1Path, $UncompChunks, $ChunkCount)
    $dr1 = [BtrfsContractNative]::DirectReadSha256($w1Path, $w1.BytesWritten, $ChunkBytes)
    $w1DirectShaOk = ($dr1.Sha256Hex -eq $w1.Sha256Hex -and $dr1.BytesRead -eq $w1.BytesWritten)
    if (-not $w1DirectShaOk) { $errors.Add("W1 direct read SHA-256 mismatch") }

    $w1ColdMiBs = $null
    $w1WarmMiBs = $null
    $w1ColdShaOk = $true
    $w1WarmShaOk = $true
    if (-not $SkipColdRemountPhase) {
        $remInfo = & $ColdRemountCallback
        if ($null -ne $remInfo -and $null -ne $remInfo.PSObject.Properties["ActivePid"] -and $remInfo.ActivePid -gt 0) {
            $EnginePid = [int]$remInfo.ActivePid
        }
        $cr1 = [WinBtrfsComparisonNative]::CachedReadSha256($w1Path, $w1.BytesWritten, $ChunkBytes)
        $w1ColdMiBs = [Math]::Round($cr1.MiBPerSec, 1)
        $w1ColdShaOk = ($cr1.Sha256Hex -eq $w1.Sha256Hex -and $cr1.BytesRead -eq $w1.BytesWritten)
        if (-not $w1ColdShaOk) { $errors.Add("W1 cold cached read SHA-256 mismatch") }
    }
    $wr1 = [WinBtrfsComparisonNative]::CachedReadSha256($w1Path, $w1.BytesWritten, $ChunkBytes)
    $w1WarmMiBs = [Math]::Round($wr1.MiBPerSec, 1)
    $w1WarmShaOk = ($wr1.Sha256Hex -eq $w1.Sha256Hex -and $wr1.BytesRead -eq $w1.BytesWritten)
    if (-not $w1WarmShaOk) { $errors.Add("W1 warm cached read SHA-256 mismatch") }
    $w1ShaOk = ($w1DirectShaOk -and $w1ColdShaOk -and $w1WarmShaOk)
    Write-Host ("    W1 Incomp : Buf={0} Sync={1} DirR={2} ColdR={3} WarmR={4} MiB/s | SHA={5}" -f `
        ([Math]::Round($w1.BufferedMiBPerSec, 1)), ([Math]::Round($w1.SyncMiBPerSec, 1)), ([Math]::Round($dr1.MiBPerSec, 1)), `
        $(if ($null -ne $w1ColdMiBs) { $w1ColdMiBs } else { "skip" }), $w1WarmMiBs, $w1ShaOk)

    # --- W2: Compressible structured text write + ratio + Direct / Cold / Warm Read ---
    $mPreW2 = $null
    if (-not [string]::IsNullOrWhiteSpace($MetricsFile)) {
        try { $mPreW2 = Read-BtrfsMetricsSnapshot -MetricsFile $MetricsFile -WaitMs 1200 -TimeoutSec 10 } catch {}
    }
    $usedBeforeW2 = [WinBtrfsComparisonNative]::GetDiskUsedBytes("$Drive\")
    $w2Path = "$Drive\w2_comp.log"
    $w2 = [BtrfsContractNative]::SequentialWriteAndFlush($w2Path, $CompChunkArr, $ChunkCount)
    $dr2 = [BtrfsContractNative]::DirectReadSha256($w2Path, $w2.BytesWritten, $ChunkBytes)
    $tPostW2 = [DateTime]::UtcNow
    $w2DirectShaOk = ($dr2.Sha256Hex -eq $w2.Sha256Hex -and $dr2.BytesRead -eq $w2.BytesWritten)
    if (-not $w2DirectShaOk) { $errors.Add("W2 direct read SHA-256 mismatch") }

    $usedAfterW2 = [WinBtrfsComparisonNative]::GetDiskUsedBytes("$Drive\")
    $allocFileW2 = [WinBtrfsComparisonNative]::GetAllocatedFileBytes($w2Path)
    $usedDeltaW2 = if ($usedAfterW2 -gt $usedBeforeW2) { $usedAfterW2 - $usedBeforeW2 } else { [uint64]0 }

    $w2Ratio = 1.0
    $w2RatioSource = "logical_fallback"
    $mPostW2 = $null
    if (-not [string]::IsNullOrWhiteSpace($MetricsFile)) {
        $mPostW2 = Wait-FreshBtrfsMetrics -MetricsFile $MetricsFile -AfterUtc $tPostW2 -TimeoutSec 20 -RequireDrained -PhaseLabel "$TargetName:post-W2"
        if ($null -ne $mPostW2 -and $mPostW2._metrics_stale) { $metricsStale = $true; $stalePhases.Add("post-W2") }
        if ($null -ne $mPreW2 -and $null -ne $mPostW2) {
            $cIn = (Get-MetricInt64Safe $mPostW2.commit "compress_in_bytes") - (Get-MetricInt64Safe $mPreW2.commit "compress_in_bytes")
            $cOut = (Get-MetricInt64Safe $mPostW2.commit "compress_out_bytes") - (Get-MetricInt64Safe $mPreW2.commit "compress_out_bytes")
            if ($cIn -gt 0 -and $cOut -gt 0) {
                $w2Ratio = [Math]::Round($cIn / [double]$cOut, 2)
                $w2RatioSource = "btrfs_win_metrics"
            }
        }
    }
    if ($w2RatioSource -eq "logical_fallback") {
        if ($usedDeltaW2 -gt 0 -and $usedDeltaW2 -lt [uint64]$w2.BytesWritten) {
            $w2Ratio = [Math]::Round($w2.BytesWritten / [double]$usedDeltaW2, 2)
            $w2RatioSource = "disk_used_delta"
        } elseif ($allocFileW2 -gt 0 -and $allocFileW2 -le [uint64]$w2.BytesWritten) {
            $w2Ratio = [Math]::Round($w2.BytesWritten / [double]$allocFileW2, 2)
            $w2RatioSource = "compressed_file_size_api"
        }
    }

    $w2ColdMiBs = $null
    $w2WarmMiBs = $null
    $w2ColdShaOk = $true
    $w2WarmShaOk = $true
    if (-not $SkipColdRemountPhase) {
        $remInfo2 = & $ColdRemountCallback
        if ($null -ne $remInfo2 -and $null -ne $remInfo2.PSObject.Properties["ActivePid"] -and $remInfo2.ActivePid -gt 0) {
            $EnginePid = [int]$remInfo2.ActivePid
        }
        $cr2 = [WinBtrfsComparisonNative]::CachedReadSha256($w2Path, $w2.BytesWritten, $ChunkBytes)
        $w2ColdMiBs = [Math]::Round($cr2.MiBPerSec, 1)
        $w2ColdShaOk = ($cr2.Sha256Hex -eq $w2.Sha256Hex -and $cr2.BytesRead -eq $w2.BytesWritten)
        if (-not $w2ColdShaOk) { $errors.Add("W2 cold cached read SHA-256 mismatch") }
    }
    $wr2 = [WinBtrfsComparisonNative]::CachedReadSha256($w2Path, $w2.BytesWritten, $ChunkBytes)
    $w2WarmMiBs = [Math]::Round($wr2.MiBPerSec, 1)
    $w2WarmShaOk = ($wr2.Sha256Hex -eq $w2.Sha256Hex -and $wr2.BytesRead -eq $w2.BytesWritten)
    if (-not $w2WarmShaOk) { $errors.Add("W2 warm cached read SHA-256 mismatch") }
    $w2ShaOk = ($w2DirectShaOk -and $w2ColdShaOk -and $w2WarmShaOk)
    Write-Host ("    W2 Comp   : Buf={0} Sync={1} DirR={2} ColdR={3} WarmR={4} MiB/s | ratio={5}x ({6}) | SHA={7}" -f `
        ([Math]::Round($w2.BufferedMiBPerSec, 1)), ([Math]::Round($w2.SyncMiBPerSec, 1)), ([Math]::Round($dr2.MiBPerSec, 1)), `
        $(if ($null -ne $w2ColdMiBs) { $w2ColdMiBs } else { "skip" }), $w2WarmMiBs, $w2Ratio, $w2RatioSource, $w2ShaOk)

    # --- W3: Multi-threaded Mixed Read + Write + Metadata Contention ---
    $w3 = [WinBtrfsComparisonNative]::RunMixedReadWriteMetaW3(
        $Drive, $w1Path, $w1.Sha256Hex, $UncompChunks,
        $W3WriterThreads, $W3ChunksPerWriter, $W3ReaderThreads, $W3MetaThreads, $W3MetaRounds)
    foreach ($we in @($w3.Errors)) { $errors.Add($we) }
    Write-Host ("    W3 Mixed  : Write={0} Read={1} MiB/s (R-SHA={2}) | Meta P50={3}ms P99={4}ms Max={5}ms (slow>=40ms: {6})" -f `
        ([Math]::Round($w3.WriteAggregateMiBPerSec, 1)), ([Math]::Round($w3.ReadAggregateMiBPerSec, 1)), $w3.ReadShaOk, `
        ([Math]::Round($w3.MetaP50Ms, 2)), ([Math]::Round($w3.MetaP99Ms, 2)), ([Math]::Round($w3.MetaMaxMs, 2)), @($w3.SlowRounds).Count)

    # --- W4: Small Files Creation + Case-Insensitive Stat ---
    Start-Sleep -Milliseconds 1000
    $mPreW4 = $null
    if (-not [string]::IsNullOrWhiteSpace($MetricsFile)) {
        $mPreW4 = Wait-FreshBtrfsMetrics -MetricsFile $MetricsFile -AfterUtc ([DateTime]::UtcNow) -TimeoutSec 20 -RequireDrained -PhaseLabel "$TargetName:pre-W4"
        if ($null -ne $mPreW4 -and $mPreW4._metrics_stale) { $metricsStale = $true; $stalePhases.Add("pre-W4") }
    }
    $w4 = [BtrfsContractNative]::RunSmallFilesW4($Drive, $SmallFiles, $CiStats)
    $tAfterW4 = [DateTime]::UtcNow
    if (-not $w4.CiOk) { $errors.Add("W4 case-insensitive stat mismatch") }
    Write-Host ("    W4 Small  : {0} files in {1}s ({2} f/s) | {3} CI-Stat={4}ms (ok={5})" -f `
        $SmallFiles, ([Math]::Round($w4.SmallFilesSec, 2)), ([Math]::Round($w4.SmallFilesPerSec, 1)), `
        $CiStats, ([Math]::Round($w4.CiStatMs, 1)), $w4.CiOk)

    $w4EngineCbMs = $null
    $w4ResidMs = $null
    $w4ResidPct = $null
    if (-not [string]::IsNullOrWhiteSpace($MetricsFile)) {
        $mPostW4 = Wait-FreshBtrfsMetrics -MetricsFile $MetricsFile -AfterUtc $tAfterW4 -TimeoutSec 20 -RequireDrained -PhaseLabel "$TargetName:post-W4"
        if ($null -ne $mPostW4 -and $mPostW4._metrics_stale) { $metricsStale = $true; $stalePhases.Add("post-W4") }
        if ($null -ne $mPreW4 -and $null -ne $mPostW4) {
            $w4WallMs = ($w4.SmallFilesSec * 1000.0) + $w4.CiStatMs
            $w4CbFields = @(
                "cb_create_us", "cb_write_us", "cb_open_us", "cb_close_us", "cb_cleanup_us",
                "cb_set_file_size_us", "cb_set_basic_info_us", "cb_get_sec_by_name_us",
                "cb_read_dir_us", "cb_read_us", "cb_flush_us", "cb_get_file_info_us", "cb_get_security_us"
            )
            $sumCbUs = [int64]0
            foreach ($cf in $w4CbFields) {
                $sumCbUs += ((Get-MetricInt64Safe $mPostW4.winfsp $cf) - (Get-MetricInt64Safe $mPreW4.winfsp $cf))
            }
            $cbMs = $sumCbUs / 1000.0
            $resMs = $w4WallMs - $cbMs
            $w4EngineCbMs = [Math]::Round($cbMs, 1)
            $w4ResidMs = [Math]::Round($resMs, 1)
            $w4ResidPct = if ($w4WallMs -gt 0.0) { [Math]::Round(100.0 * $resMs / $w4WallMs, 1) } else { 0.0 }
        }
    }

    $postStressSample = Get-ResourceSample -ProcessId $EnginePid -PoolTagPrefix "btr"
    $resSummary = ConvertTo-ResourceSummary -TargetKind $TargetKind -IdleSample $idleSample -PostStressSample $postStressSample

    return [pscustomobject]@{
        w1_buffered_write_mibs   = [Math]::Round($w1.BufferedMiBPerSec, 1)
        w1_sync_write_mibs       = [Math]::Round($w1.SyncMiBPerSec, 1)
        w1_direct_read_mibs      = [Math]::Round($dr1.MiBPerSec, 1)
        w1_cold_read_mibs        = $w1ColdMiBs
        w1_warm_read_mibs        = $w1WarmMiBs
        w1_sha_ok                = $w1ShaOk
        w2_buffered_write_mibs   = [Math]::Round($w2.BufferedMiBPerSec, 1)
        w2_sync_write_mibs       = [Math]::Round($w2.SyncMiBPerSec, 1)
        w2_direct_read_mibs      = [Math]::Round($dr2.MiBPerSec, 1)
        w2_cold_read_mibs        = $w2ColdMiBs
        w2_warm_read_mibs        = $w2WarmMiBs
        w2_sha_ok                = $w2ShaOk
        w2_compress_ratio        = $w2Ratio
        w2_compress_ratio_source = $w2RatioSource
        w2_disk_used_delta_bytes = [int64]$usedDeltaW2
        w3_write_mibs            = [Math]::Round($w3.WriteAggregateMiBPerSec, 1)
        w3_read_mibs             = [Math]::Round($w3.ReadAggregateMiBPerSec, 1)
        w3_read_sha_ok           = [bool]$w3.ReadShaOk
        w3_meta_rounds           = [int]$w3.MetaRounds
        w3_meta_p50_ms           = [Math]::Round($w3.MetaP50Ms, 2)
        w3_meta_p99_ms           = [Math]::Round($w3.MetaP99Ms, 2)
        w3_meta_max_ms           = [Math]::Round($w3.MetaMaxMs, 2)
        w3_step_p99_ms           = [pscustomobject]@{
            create_write = [Math]::Round($w3.StepP99Ms.CreateWriteMs, 2)
            stat         = [Math]::Round($w3.StepP99Ms.StatMs, 2)
            move         = [Math]::Round($w3.StepP99Ms.MoveMs, 2)
            delete       = [Math]::Round($w3.StepP99Ms.DeleteMs, 2)
        }
        w3_slow_round_count      = @($w3.SlowRounds).Count
        w4_small_files_sec       = [Math]::Round($w4.SmallFilesSec, 2)
        w4_small_files_fps       = [Math]::Round($w4.SmallFilesPerSec, 1)
        w4_ci_stat_ms            = [Math]::Round($w4.CiStatMs, 1)
        w4_ci_ok                 = [bool]$w4.CiOk
        w4_engine_total_cb_ms    = $w4EngineCbMs
        w4_unattributed_resid_ms = $w4ResidMs
        w4_unattributed_resid_pct = $w4ResidPct
        metrics_stale            = $metricsStale
        metrics_stale_phases     = @($stalePhases.ToArray())
        resources                = $resSummary
        errors                   = @($errors.ToArray())
    }
}

function Invoke-Linux618SafetyStage {
    param(
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$Target,
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [Parameter(Mandatory = $true)][string]$WslDistroName,
        [Parameter(Mandatory = $true)][string]$Drive,
        [string]$VolumePath = "",
        [int64]$PartitionBytes = 0,
        [string]$VhdxPath = "",
        [string]$BtrfsWinExe = "",
        [int]$PartitionNumber = 1
    )

    $safetyDir = Join-Path $WorkDir "linux_safety"
    New-Item -ItemType Directory -Force -Path $safetyDir | Out-Null
    $rawImg = Join-Path $safetyDir "part_check.img"
    $wslRaw = Convert-WindowsPathToWslPath -WindowsPath $rawImg

    $postBenchOk = $false
    $linuxToWinShaOk = $false
    $finalLinuxOk = $false
    $offlineCheckOk = $null
    $notes = New-Object 'System.Collections.Generic.List[string]'

    try {
        # Step 1: Extract raw partition image for WSL2 btrfs check
        if (-not [string]::IsNullOrWhiteSpace($VolumePath) -and $PartitionBytes -gt 0) {
            Copy-RawDeviceToFile -RawDevicePath $VolumePath -DestinationFile $rawImg -ByteLength $PartitionBytes
            $notes.Add("extracted_via=raw_volume_stream")
        } elseif (-not [string]::IsNullOrWhiteSpace($VhdxPath) -and -not [string]::IsNullOrWhiteSpace($BtrfsWinExe)) {
            # For native btrfs-win best-fit VHDX, run offline btrfs-win check -data directly on VHDX,
            # and run Linux 6.18 alternating RW round-trip on a fresh raw image formatted with same checksum.
            $chk = Invoke-BtrfsCommand -Exe $BtrfsWinExe -Arguments @("check", "-data", $VhdxPath) -TimeoutSec 180 -AllowFailure
            $offlineCheckOk = ($chk.ExitCode -eq 0 -and (($chk.StdOut + " " + $chk.StdErr) -match 'errors=0'))
            [void](Invoke-BtrfsCommand -Exe $BtrfsWinExe -Arguments @("mkfs", "-size", "512M", "-csum", $Checksum, "-label", "safety-$Target", "-force", $rawImg))
            $notes.Add("best_fit_vhdx_checked_offline=true;linux_roundtrip_via=raw_image")
        } else {
            throw "Insufficient volume/image parameters for Linux 6.18 safety check."
        }

        # Step 2: Post-benchmark btrfs check + Linux 6.18 RW mount + write Linux sentinel
        $linuxStep1 = @"
set -euo pipefail
WORK="/tmp/btrfs-win-cmp-safety-`$`$"
MNT="`$WORK/mnt"
IMG="`$WORK/check.img"
cleanup() {
    set +e
    mountpoint -q "`$MNT" 2>/dev/null && umount "`$MNT"
    rm -rf "`$WORK"
}
trap cleanup EXIT
exec 9>/tmp/btrfs-win-wsl-loop.lock
flock -x 9
modprobe btrfs 2>/dev/null || true
mkdir -p "`$MNT"
cp -f '$wslRaw' "`$IMG"
chmod u+w "`$IMG"
btrfs check --readonly --check-data-csum "`$IMG"
echo "POST_BENCH_CHECK_OK=1"
mount -o loop,rw -t btrfs "`$IMG" "`$MNT"
dd if=/dev/urandom of="`$MNT/linux_roundtrip.bin" bs=4096 count=64 status=none
SHA=`$(sha256sum "`$MNT/linux_roundtrip.bin" | awk '{print `$1}')
echo "LINUX_SENTINEL_SHA=`$SHA"
sync
umount "`$MNT"
btrfs check --readonly --check-data-csum "`$IMG"
cp -f "`$IMG" '$wslRaw'
"@
        $out1 = $linuxStep1 | & wsl.exe -d $WslDistroName -u root -- bash -c "tr -d '\r' | bash -s" 2>&1
        $text1 = ($out1 -join "`n")
        if ($LASTEXITCODE -ne 0) {
            throw "WSL2 Linux step 1 failed (exit=$LASTEXITCODE): $text1"
        }
        $postBenchOk = ($text1 -match 'POST_BENCH_CHECK_OK=1')
        $expectedLinuxSha = ""
        if ($text1 -match 'LINUX_SENTINEL_SHA=([0-9a-fA-F]{64})') {
            $expectedLinuxSha = $Matches[1].ToLowerInvariant()
        }

        # Step 3: Mount on Windows under target -> verify Linux sentinel -> write Windows sentinel
        if ($Target -eq "winbtrfs") {
            if (-not [string]::IsNullOrWhiteSpace($VolumePath) -and $PartitionBytes -gt 0) {
                $errCode = 0
                [void][WinBtrfsComparisonNative]::TryDismountVolumeDevice($VolumePath, [ref]$errCode)
                Copy-FileStreamToRawDevice -SourceFile $rawImg -RawDevicePath $VolumePath
            }
            [void](Mount-WinBtrfsVolumeOnDrive -VhdxPath $VhdxPath -DriveLetterColon $Drive)
            try {
                $winGotSha = (Get-FileHash -LiteralPath "$Drive\linux_roundtrip.bin" -Algorithm SHA256).Hash.ToLowerInvariant()
                $linuxToWinShaOk = ($winGotSha -eq $expectedLinuxSha -and -not [string]::IsNullOrWhiteSpace($expectedLinuxSha))
                [BtrfsContractNative]::WritePathBytes("$Drive\win_after_linux.txt", [System.Text.Encoding]::UTF8.GetBytes("winbtrfs-post-linux-ok"))
            } finally {
                Dismount-VhdxSafe -VhdxPath $VhdxPath
            }
            # Re-attach without drive letter to read updated partition bytes
            Mount-DiskImage -ImagePath $VhdxPath -NoDriveLetter -ErrorAction Stop | Out-Null
            Start-Sleep -Milliseconds 300
            $dObj = Get-DiskImage -ImagePath $VhdxPath | Get-Disk
            $pObj = Get-Partition -DiskNumber $dObj.Number -PartitionNumber $PartitionNumber
            $vp = (@($pObj.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}*' } | Select-Object -First 1))[0].TrimEnd('\')
            Copy-RawDeviceToFile -RawDevicePath $vp -DestinationFile $rawImg -ByteLength $PartitionBytes
            Dismount-VhdxSafe -VhdxPath $VhdxPath
        } else {
            $mntSafety = Start-BtrfsMount -Exe $BtrfsWinExe -ImagePath $rawImg -Drive $Drive -WorkDir $safetyDir -Profile $Profile -Compress "zstd" -PostSbSync $PostSbSync -VolName "B-safety"
            try {
                $winGotSha = (Get-FileHash -LiteralPath "$Drive\linux_roundtrip.bin" -Algorithm SHA256).Hash.ToLowerInvariant()
                $linuxToWinShaOk = ($winGotSha -eq $expectedLinuxSha -and -not [string]::IsNullOrWhiteSpace($expectedLinuxSha))
                [BtrfsContractNative]::WritePathBytes("$Drive\win_after_linux.txt", [System.Text.Encoding]::UTF8.GetBytes("btrfs-win-post-linux-ok"))
            } finally {
                [void](Stop-BtrfsMount -Mount $mntSafety)
            }
            if ($null -eq $offlineCheckOk) {
                $chk2 = Invoke-BtrfsCommand -Exe $BtrfsWinExe -Arguments @("check", "-data", $rawImg) -TimeoutSec 180 -AllowFailure
                $offlineCheckOk = ($chk2.ExitCode -eq 0 -and (($chk2.StdOut + " " + $chk2.StdErr) -match 'errors=0'))
            }
        }

        # Step 4: Final WSL2 Linux 6.18 btrfs check --readonly --check-data-csum
        $linuxStep2 = @"
set -euo pipefail
WORK="/tmp/btrfs-win-cmp-safety2-`$`$"
IMG="`$WORK/final.img"
cleanup() { rm -rf "`$WORK"; }
trap cleanup EXIT
exec 9>/tmp/btrfs-win-wsl-loop.lock
flock -x 9
mkdir -p "`$WORK"
cp -f '$wslRaw' "`$IMG"
btrfs check --readonly --check-data-csum "`$IMG"
echo "FINAL_LINUX_CHECK_OK=1"
"@
        $out2 = $linuxStep2 | & wsl.exe -d $WslDistroName -u root -- bash -c "tr -d '\r' | bash -s" 2>&1
        $text2 = ($out2 -join "`n")
        $finalLinuxOk = ($LASTEXITCODE -eq 0 -and ($text2 -match 'FINAL_LINUX_CHECK_OK=1'))
    } catch {
        $notes.Add("error=$($_.Exception.Message)")
    } finally {
        Remove-Item -LiteralPath $rawImg -Force -ErrorAction SilentlyContinue
    }

    $overall = ($postBenchOk -and $linuxToWinShaOk -and $finalLinuxOk -and ($null -eq $offlineCheckOk -or $offlineCheckOk -eq $true))
    return [pscustomobject]@{
        mode                       = $Mode
        target                     = $Target
        post_bench_linux_check_ok  = $postBenchOk
        linux_to_windows_sha_ok    = $linuxToWinShaOk
        final_linux_check_ok       = $finalLinuxOk
        offline_btrfs_win_check_ok = $offlineCheckOk
        overall_ok                 = $overall
        notes                      = @($notes.ToArray())
    }
}

# Create isolated workspace
$ws = New-ContractWorkspace -Prefix "winbtrfs-cmp" -WorkRoot $WorkRoot
$defenderState = $null
$defenderRestoredVerified = $null
$addedDefenderExclusions = New-Object 'System.Collections.Generic.List[string]'

# Pre-generate deterministic 4 MiB chunks outside timed regions
$chunkBytes = 4 * 1024 * 1024
$chunkCount = [int]($PayloadMiB / 4)
$uncompChunks = [byte[][]]::new(8)
for ($i = 0; $i -lt 8; $i++) {
    $uncompChunks[$i] = [BtrfsContractNative]::MakeHighEntropyChunk($i + 1, $chunkBytes)
}
$compChunkArr = [byte[][]]::new(1)
$compChunkArr[0] = [BtrfsContractNative]::MakeCompressibleChunk($chunkBytes)

$modeResults = [ordered]@{}
$safetyResults = New-Object 'System.Collections.Generic.List[object]'

Write-Host ("=== btrfs-win vs WinBtrfs Fair Head-to-Head Benchmark (run={0}, drive={1}, csum={2}, iters={3}, defender_opt_in={4}) ===" -f `
    $ws.RunId, $resolvedDrive, $Checksum, $Iterations, [bool]$ExcludeBenchmarkDriveFromDefender) -ForegroundColor Cyan

try {
    try {
        $defenderState = Enter-OptInDefenderExclusions `
            -CandidatePaths @("$resolvedDrive\", $ws.Root) `
            -OptIn:$ExcludeBenchmarkDriveFromDefender
        $addedDefenderExclusions = $defenderState.added_paths
        if ($defenderState.active) {
            Write-Host ("  [Defender opt-in] Temporary exclusions added ({0}): {1}" -f `
                $addedDefenderExclusions.Count, ($addedDefenderExclusions -join ", ")) -ForegroundColor Yellow
        }

        foreach ($mode in @($plan.modes)) {
            $modePlan = $plan.mode_plans.$mode
            $modeCasesOut = New-Object 'System.Collections.Generic.List[object]'
            Write-Host ("`n================ MODE: {0} ================" -f $mode.ToUpperInvariant()) -ForegroundColor Magenta

            foreach ($casePlan in @($modePlan.cases)) {
                $target = $casePlan.target
                $comp = $casePlan.compression

                if ($skippedTargets.ContainsKey($target)) {
                    $modeCasesOut.Add([pscustomobject]@{
                        mode          = $mode
                        target        = $target
                        target_kind   = $casePlan.target_kind
                        storage_shape = $casePlan.storage_shape
                        checksum      = $Checksum
                        compression   = $comp
                        status        = "skipped"
                        skip_reason   = $skippedTargets[$target]
                        summary       = $null
                        iterations    = @()
                    })
                    Write-Host ("  [SKIP] {0} | {1} | comp={2} — {3}" -f $mode, $target, $comp, $skippedTargets[$target]) -ForegroundColor Yellow
                    continue
                }

                $iterRecords = New-Object 'System.Collections.Generic.List[object]'
                $lastSafetyCtx = $null

                for ($iter = 1; $iter -le $Iterations; $iter++) {
                    Write-Host ("`n  --- [{0}] target={1} csum={2} comp={3} iter={4}/{5} ---" -f $mode, $target, $Checksum, $comp, $iter, $Iterations) -ForegroundColor Cyan
                    $iterDir = Join-Path $ws.Root ("{0}_{1}_{2}_iter{3}" -f $mode, $target, $comp, $iter)
                    New-Item -ItemType Directory -Force -Path $iterDir | Out-Null

                    if ($target -eq "winbtrfs") {
                        $vhdxPath = Join-Path $iterDir "winbtrfs_gpt.vhdx"
                        $volRegKey = $null
                        $gpt = $null
                        try {
                            $gpt = New-FormattedGptVhdxPartition `
                                -VhdxPath $vhdxPath -SizeMiB $VolumeSizeMiB -ChecksumAlgo $Checksum `
                                -Label ("wb-$comp-$iter") -WorkDir $iterDir -Formatter $RawFormatter `
                                -Fixed:$RawVhdxFixed -AvailableBtrfsWinEngines $engineMap -PreflightInfo $preflight
                            $volRegKey = Enter-WinBtrfsPerVolumeConfig -Fsid $gpt.Fsid -Compression $comp
                            $mntInfo = Mount-WinBtrfsVolumeOnDrive -VhdxPath $vhdxPath -DriveLetterColon $resolvedDrive

                            $coldCb = {
                                Dismount-VhdxSafe -VhdxPath $vhdxPath
                                Start-Sleep -Milliseconds 300
                                [void](Mount-WinBtrfsVolumeOnDrive -VhdxPath $vhdxPath -DriveLetterColon $resolvedDrive)
                                return [pscustomobject]@{ ActivePid = 0 }
                            }

                            $passRec = Invoke-ComparisonWorkloadPass `
                                -Drive $resolvedDrive -TargetKind "kernel-fsd" -TargetName "winbtrfs" `
                                -CompressionMode $comp -UncompChunks $uncompChunks -CompChunkArr $compChunkArr `
                                -ChunkCount $chunkCount -ChunkBytes $chunkBytes -ColdRemountCallback $coldCb `
                                -SkipColdRemountPhase:$SkipColdRemount

                            $swUnmount = [System.Diagnostics.Stopwatch]::StartNew()
                            Dismount-VhdxSafe -VhdxPath $vhdxPath
                            $swUnmount.Stop()

                            $passRec | Add-Member -NotePropertyName "iteration" -NotePropertyValue $iter -Force
                            $passRec | Add-Member -NotePropertyName "mkfs_ms" -NotePropertyValue $gpt.MkfsMs -Force
                            $passRec | Add-Member -NotePropertyName "mount_ms" -NotePropertyValue $mntInfo.MountMs -Force
                            $passRec | Add-Member -NotePropertyName "unmount_ms" -NotePropertyValue ([Math]::Round($swUnmount.Elapsed.TotalMilliseconds, 1)) -Force
                            $passRec | Add-Member -NotePropertyName "formatter" -NotePropertyValue $gpt.FormatterUsed -Force
                            $iterRecords.Add($passRec)

                            if ($IncludeLinuxSafetyCheck -and $iter -eq $Iterations) {
                                $lastSafetyCtx = [pscustomobject]@{
                                    VhdxPath        = $vhdxPath
                                    PartitionNumber = $gpt.PartitionNumber
                                    PartitionBytes  = $gpt.PartitionBytes
                                    WorkDir         = $iterDir
                                }
                            }
                        } finally {
                            Dismount-VhdxSafe -VhdxPath $vhdxPath
                            Exit-WinBtrfsPerVolumeConfig -VolumeRegistryKey $volRegKey
                            if (-not ($IncludeLinuxSafetyCheck -and $iter -eq $Iterations) -and -not $KeepWorkspace) {
                                Remove-Item -LiteralPath $vhdxPath -Force -ErrorAction SilentlyContinue
                            }
                        }
                    } else {
                        # btrfs-win engine target
                        $exePath = $engineMap[$target]
                        if ($mode -eq "raw-partition") {
                            $vhdxPath = Join-Path $iterDir "btrfswin_gpt.vhdx"
                            $gpt = $null
                            $mntRef = @{ Current = $null; ImgTarget = "" }
                            try {
                                $gpt = New-FormattedGptVhdxPartition `
                                    -VhdxPath $vhdxPath -SizeMiB $VolumeSizeMiB -ChecksumAlgo $Checksum `
                                    -Label ("bw-$target-$iter") -WorkDir $iterDir -Formatter $RawFormatter `
                                    -Fixed:$RawVhdxFixed -AvailableBtrfsWinEngines $engineMap -PreflightInfo $preflight

                                if ($RawPartitionBackend -eq "physical-drive") {
                                    $errCode = 0
                                    [void][WinBtrfsComparisonNative]::TryDismountVolumeDevice($gpt.VolumePath, [ref]$errCode)
                                    $mntRef.ImgTarget = "\\.\PhysicalDrive$($gpt.DiskNumber)"
                                } else {
                                    Dismount-VhdxSafe -VhdxPath $vhdxPath
                                    $mntRef.ImgTarget = $vhdxPath
                                }

                                $mntRef.Current = Start-BtrfsMount -Exe $exePath -ImagePath $mntRef.ImgTarget -Drive $resolvedDrive `
                                    -WorkDir $iterDir -Profile $Profile -Compress $comp -PostSbSync $PostSbSync `
                                    -VolName ("BW-" + $target) -ExtraArgs @("-part", [string]$gpt.PartitionNumber)
                                $initialMountMs = $mntRef.Current.MountMs

                                $coldCb = {
                                    [void](Stop-BtrfsMount -Mount $mntRef.Current)
                                    $mntRef.Current = $null
                                    if ($RawPartitionBackend -eq "physical-drive") {
                                        Dismount-VhdxSafe -VhdxPath $vhdxPath
                                        Start-Sleep -Milliseconds 300
                                        Mount-DiskImage -ImagePath $vhdxPath -NoDriveLetter -ErrorAction Stop | Out-Null
                                        Start-Sleep -Milliseconds 350
                                        $dNow = Get-DiskImage -ImagePath $vhdxPath | Get-Disk
                                        $pNow = Get-Partition -DiskNumber $dNow.Number -PartitionNumber $gpt.PartitionNumber
                                        $vpNow = (@($pNow.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}*' } | Select-Object -First 1))[0].TrimEnd('\')
                                        $ec = 0
                                        [void][WinBtrfsComparisonNative]::TryDismountVolumeDevice($vpNow, [ref]$ec)
                                        $mntRef.ImgTarget = "\\.\PhysicalDrive$($dNow.Number)"
                                    }
                                    $mntRef.Current = Start-BtrfsMount -Exe $exePath -ImagePath $mntRef.ImgTarget -Drive $resolvedDrive `
                                        -WorkDir $iterDir -Profile $Profile -Compress $comp -PostSbSync $PostSbSync `
                                        -VolName ("BW-" + $target) -ExtraArgs @("-part", [string]$gpt.PartitionNumber)
                                    return [pscustomobject]@{ ActivePid = $mntRef.Current.ActivePid }
                                }

                                $passRec = Invoke-ComparisonWorkloadPass `
                                    -Drive $resolvedDrive -TargetKind "user-mode" -TargetName $target `
                                    -CompressionMode $comp -UncompChunks $uncompChunks -CompChunkArr $compChunkArr `
                                    -ChunkCount $chunkCount -ChunkBytes $chunkBytes -ColdRemountCallback $coldCb `
                                    -EnginePid $mntRef.Current.ActivePid -MetricsFile $mntRef.Current.MetricsFile `
                                    -SkipColdRemountPhase:$SkipColdRemount

                                $unmountMs = Stop-BtrfsMount -Mount $mntRef.Current
                                $mntRef.Current = $null

                                $passRec | Add-Member -NotePropertyName "iteration" -NotePropertyValue $iter -Force
                                $passRec | Add-Member -NotePropertyName "mkfs_ms" -NotePropertyValue $gpt.MkfsMs -Force
                                $passRec | Add-Member -NotePropertyName "mount_ms" -NotePropertyValue ([Math]::Round($initialMountMs, 1)) -Force
                                $passRec | Add-Member -NotePropertyName "unmount_ms" -NotePropertyValue ([Math]::Round($unmountMs, 1)) -Force
                                $passRec | Add-Member -NotePropertyName "formatter" -NotePropertyValue $gpt.FormatterUsed -Force
                                $iterRecords.Add($passRec)

                                if ($IncludeLinuxSafetyCheck -and $iter -eq $Iterations) {
                                    $lastSafetyCtx = [pscustomobject]@{
                                        VhdxPath        = $vhdxPath
                                        PartitionNumber = $gpt.PartitionNumber
                                        PartitionBytes  = $gpt.PartitionBytes
                                        WorkDir         = $iterDir
                                        ExePath         = $exePath
                                    }
                                }
                            } finally {
                                if ($null -ne $mntRef.Current) { [void](Stop-BtrfsMount -Mount $mntRef.Current) }
                                Dismount-VhdxSafe -VhdxPath $vhdxPath
                                if (-not ($IncludeLinuxSafetyCheck -and $iter -eq $Iterations) -and -not $KeepWorkspace) {
                                    Remove-Item -LiteralPath $vhdxPath -Force -ErrorAction SilentlyContinue
                                }
                            }
                        } else {
                            # best-fit: btrfs-win native dynamic VHDX container
                            $vhdxPath = Join-Path $iterDir "btrfswin_native.vhdx"
                            $mntRef = @{ Current = $null }
                            try {
                                $mk = Invoke-BtrfsCommand -Exe $exePath -Arguments @("mkfs", "-vhdx", "-size", "${VolumeSizeMiB}M", "-csum", $Checksum, "-label", ("bf-$target-$iter"), "-force", $vhdxPath)
                                $mntRef.Current = Start-BtrfsMount -Exe $exePath -ImagePath $vhdxPath -Drive $resolvedDrive `
                                    -WorkDir $iterDir -Profile $Profile -Compress $comp -PostSbSync $PostSbSync `
                                    -VolName ("BF-" + $target)
                                $initialMountMs = $mntRef.Current.MountMs

                                $coldCb = {
                                    [void](Stop-BtrfsMount -Mount $mntRef.Current)
                                    $mntRef.Current = $null
                                    Start-Sleep -Milliseconds 200
                                    $mntRef.Current = Start-BtrfsMount -Exe $exePath -ImagePath $vhdxPath -Drive $resolvedDrive `
                                        -WorkDir $iterDir -Profile $Profile -Compress $comp -PostSbSync $PostSbSync `
                                        -VolName ("BF-" + $target)
                                    return [pscustomobject]@{ ActivePid = $mntRef.Current.ActivePid }
                                }

                                $passRec = Invoke-ComparisonWorkloadPass `
                                    -Drive $resolvedDrive -TargetKind "user-mode" -TargetName $target `
                                    -CompressionMode $comp -UncompChunks $uncompChunks -CompChunkArr $compChunkArr `
                                    -ChunkCount $chunkCount -ChunkBytes $chunkBytes -ColdRemountCallback $coldCb `
                                    -EnginePid $mntRef.Current.ActivePid -MetricsFile $mntRef.Current.MetricsFile `
                                    -SkipColdRemountPhase:$SkipColdRemount

                                $unmountMs = Stop-BtrfsMount -Mount $mntRef.Current
                                $mntRef.Current = $null

                                $passRec | Add-Member -NotePropertyName "iteration" -NotePropertyValue $iter -Force
                                $passRec | Add-Member -NotePropertyName "mkfs_ms" -NotePropertyValue ([Math]::Round($mk.ElapsedMs, 1)) -Force
                                $passRec | Add-Member -NotePropertyName "mount_ms" -NotePropertyValue ([Math]::Round($initialMountMs, 1)) -Force
                                $passRec | Add-Member -NotePropertyName "unmount_ms" -NotePropertyValue ([Math]::Round($unmountMs, 1)) -Force
                                $passRec | Add-Member -NotePropertyName "formatter" -NotePropertyValue "btrfs-win-native-vhdx" -Force
                                $iterRecords.Add($passRec)

                                if ($IncludeLinuxSafetyCheck -and $iter -eq $Iterations) {
                                    $lastSafetyCtx = [pscustomobject]@{
                                        VhdxPath = $vhdxPath
                                        WorkDir  = $iterDir
                                        ExePath  = $exePath
                                    }
                                }
                            } finally {
                                if ($null -ne $mntRef.Current) { [void](Stop-BtrfsMount -Mount $mntRef.Current) }
                                if (-not ($IncludeLinuxSafetyCheck -and $iter -eq $Iterations) -and -not $KeepWorkspace) {
                                    Remove-Item -LiteralPath $vhdxPath -Force -ErrorAction SilentlyContinue
                                }
                            }
                        }
                    }
                }

                # Optional Linux 6.18 Safety Validation on final iteration volume
                if ($IncludeLinuxSafetyCheck -and $null -ne $lastSafetyCtx) {
                    Write-Host ("  [W5 Linux 6.18 Safety] mode={0} target={1} comp={2}" -f $mode, $target, $comp) -ForegroundColor Green
                    if ($target -eq "winbtrfs" -or $mode -eq "raw-partition") {
                        Mount-DiskImage -ImagePath $lastSafetyCtx.VhdxPath -NoDriveLetter -ErrorAction Stop | Out-Null
                        Start-Sleep -Milliseconds 300
                        $dS = Get-DiskImage -ImagePath $lastSafetyCtx.VhdxPath | Get-Disk
                        $pS = Get-Partition -DiskNumber $dS.Number -PartitionNumber $lastSafetyCtx.PartitionNumber
                        $vpS = (@($pS.AccessPaths | Where-Object { $_ -like '\\?\Volume{*}*' } | Select-Object -First 1))[0].TrimEnd('\')
                        $sv = Invoke-Linux618SafetyStage -Mode $mode -Target $target -WorkDir $lastSafetyCtx.WorkDir `
                            -WslDistroName $preflight.wsl2.distro -Drive $resolvedDrive `
                            -VolumePath $vpS -PartitionBytes $lastSafetyCtx.PartitionBytes `
                            -VhdxPath $lastSafetyCtx.VhdxPath `
                            -BtrfsWinExe $(if ($target -ne "winbtrfs") { $lastSafetyCtx.ExePath } else { "" }) `
                            -PartitionNumber $lastSafetyCtx.PartitionNumber
                        Dismount-VhdxSafe -VhdxPath $lastSafetyCtx.VhdxPath
                    } else {
                        $sv = Invoke-Linux618SafetyStage -Mode $mode -Target $target -WorkDir $lastSafetyCtx.WorkDir `
                            -WslDistroName $preflight.wsl2.distro -Drive $resolvedDrive `
                            -VhdxPath $lastSafetyCtx.VhdxPath -BtrfsWinExe $lastSafetyCtx.ExePath
                    }
                    $safetyResults.Add($sv)
                    if (-not $KeepWorkspace) {
                        Remove-Item -LiteralPath $lastSafetyCtx.VhdxPath -Force -ErrorAction SilentlyContinue
                    }
                }

                $caseAgg = Measure-ComparisonCaseIterations -IterationRecords ($iterRecords.ToArray())
                $modeCasesOut.Add([pscustomobject]@{
                    mode          = $mode
                    target        = $target
                    target_kind   = $casePlan.target_kind
                    storage_shape = $casePlan.storage_shape
                    checksum      = $Checksum
                    compression   = $comp
                    status        = "completed"
                    skip_reason   = $null
                    summary       = $caseAgg
                    iterations    = @($iterRecords.ToArray())
                })
            }

            $modeResults[$mode] = [pscustomobject]@{
                mode        = $mode
                description = $modePlan.description
                isolated    = $true
                cases       = @($modeCasesOut.ToArray())
            }
        }
    } finally {
        if ($ExcludeBenchmarkDriveFromDefender) {
            $defenderRestoredVerified = Exit-OptInDefenderExclusionsAndVerify -AddedPaths $addedDefenderExclusions
        }
    }

    $report = [pscustomobject]@{
        schema_version    = "1.0"
        run_id            = $ws.RunId
        finished_utc      = [DateTime]::UtcNow.ToString("o")
        plan              = $plan
        environment       = [pscustomobject]@{
            host                                  = $preflight.host
            winbtrfs                              = $preflight.winbtrfs
            winfsp                                = $preflight.winfsp
            btrfs_win_engines                     = $preflight.btrfs_win_engines
            wsl2                                  = $preflight.wsl2
            defender                              = $preflight.defender
            defender_bench_excluded               = [bool]($null -ne $defenderState -and $defenderState.active)
            defender_exclusions_restored_verified = $defenderRestoredVerified
        }
        modes             = [pscustomobject]$modeResults
        safety_validation = @($safetyResults.ToArray())
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        Write-Utf8NoBom -Path $JsonOut -Content ($report | ConvertTo-Json -Depth 16)
        Write-Host "`nComparison JSON written to: $JsonOut" -ForegroundColor Green
    }

    if (-not [string]::IsNullOrWhiteSpace($MarkdownOut)) {
        $md = ConvertTo-WinBtrfsComparisonMarkdown -Report $report -Language $Language -ShowIterationP99:$ShowIterationP99
        Write-Utf8NoBom -Path $MarkdownOut -Content $md
        Write-Host "Comparison Markdown written to: $MarkdownOut" -ForegroundColor Green
    }

    if ($ExcludeBenchmarkDriveFromDefender -and $defenderRestoredVerified -ne $true) {
        throw "Temporary Defender exclusions could not be verified as removed after benchmark run."
    }
} finally {
    if ($addedDefenderExclusions.Count -gt 0) {
        [void](Exit-OptInDefenderExclusionsAndVerify -AddedPaths $addedDefenderExclusions)
    }
    if (-not $KeepWorkspace) {
        Remove-ContractWorkspace -Path $ws.Root
    }
}
