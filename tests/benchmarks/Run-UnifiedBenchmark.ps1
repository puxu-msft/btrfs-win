<#
.SYNOPSIS
    Unified black-box benchmark harness for one or more btrfs-win engines (Go, C#, Zig).
    Reuses tests/contract/Harness.psm1 for workspace isolation, free-drive probing, mount/unmount lifecycle,
    and Win32 direct-read / memory sampling.

.EXAMPLE
    .\tests\benchmarks\Run-UnifiedBenchmark.ps1 -Engines `
      "csharp=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-csharp-windows-amd64.exe", `
      "go=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-go-windows-amd64.exe", `
      "zig=C:\opt\btrfs-win\releases\v0.3.5\btrfs-win-zig-windows-amd64.exe" `
      -JsonOut .\bench_v035.json
#>
[CmdletBinding()]
param(
    [string[]]$Engines = @(),
    [string]$Drive = "",
    [string]$WorkRoot = "",
    [string]$JsonOut = "",
    [int]$PayloadMiB = 256,
    [int]$SmallFiles = 2000,
    [int]$CiStats = 1000,
    [switch]$ExcludeBenchmarkDriveFromDefender,
    [switch]$SkipPostSbSyncAB,
    [switch]$SkipLiveUpgrade,
    [switch]$KeepWorkspace
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Import-Module (Join-Path $PSScriptRoot "..\contract\Harness.psm1") -Force

if (-not (Test-WinFspAvailable)) {
    throw "WinFsp is required to run Run-UnifiedBenchmark.ps1"
}
if ($PayloadMiB -lt 8 -or ($PayloadMiB % 4) -ne 0) {
    throw "-PayloadMiB must be a multiple of 4 and >= 8 (got $PayloadMiB)"
}

# Explicit opt-in Defender exclusion requires elevation; fail loudly before creating workspace or mounting.
if ($ExcludeBenchmarkDriveFromDefender) {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "-ExcludeBenchmarkDriveFromDefender requires an elevated Administrator PowerShell session."
    }
}

function Get-DefenderRealtimeStatus {
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        if ($null -ne $mp -and $null -ne $mp.RealTimeProtectionEnabled) {
            return [bool]$mp.RealTimeProtectionEnabled
        }
    } catch {}
    return $null
}

function Get-MetricInt64 {
    param($Obj, [string]$Field)
    if ($null -eq $Obj) { return [int64]0 }
    $prop = $Obj.PSObject.Properties[$Field]
    if ($null -eq $prop -or $null -eq $prop.Value) { return [int64]0 }
    return [int64]$prop.Value
}

function Get-ReadSubstageUs {
    param($MetricsObj, [string]$PrimaryName, [string]$ShortName)
    if ($null -eq $MetricsObj) { return [int64]0 }
    foreach ($secName in @("read", "winfsp", "commit")) {
        $secProp = $MetricsObj.PSObject.Properties[$secName]
        if ($null -eq $secProp -or $null -eq $secProp.Value) { continue }
        $sec = $secProp.Value
        $p1 = $sec.PSObject.Properties[$PrimaryName]
        if ($null -ne $p1 -and $null -ne $p1.Value) { return [int64]$p1.Value }
        $p2 = $sec.PSObject.Properties[$ShortName]
        if ($null -ne $p2 -and $null -ne $p2.Value) { return [int64]$p2.Value }
    }
    return [int64]0
}

function Wait-FreshMetricsAfter {
    param(
        [Parameter(Mandatory = $true)][string]$MetricsFile,
        [Parameter(Mandatory = $true)][DateTime]$AfterUtc,
        [int]$TimeoutSec = 15,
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
    Write-Warning ("Wait-FreshMetricsAfter({0}) timed out after {1}s waiting for fresh{2} snapshot > {3:o}; marking metrics_stale=true." -f `
        $PhaseLabel, $TimeoutSec, $(if ($RequireDrained) { " drained" } else { "" }), $AfterUtc)
    if ($null -ne $last) {
        $last | Add-Member -NotePropertyName "_metrics_stale" -NotePropertyValue $true -Force
        return $last
    }
    $fallback = Read-BtrfsMetricsSnapshot -MetricsFile $MetricsFile -WaitMs 0 -TimeoutSec 5
    $fallback | Add-Member -NotePropertyName "_metrics_stale" -NotePropertyValue $true -Force
    return $fallback
}

function Test-MetricsStale {
    param($Snapshot)
    if ($null -eq $Snapshot) { return $true }
    $p = $Snapshot.PSObject.Properties["_metrics_stale"]
    return ($null -ne $p -and [bool]$p.Value)
}

function Remove-TempDefenderExclusionsAndVerify {
    param([System.Collections.Generic.List[string]]$AddedPaths)
    if ($null -eq $AddedPaths -or $AddedPaths.Count -eq 0) {
        return $true
    }
    $toRemove = @($AddedPaths.ToArray())
    foreach ($exclPath in $toRemove) {
        try {
            Remove-MpPreference -ExclusionPath $exclPath -ErrorAction Stop
        } catch {
            Write-Warning ("Failed to remove temporary Defender exclusion '{0}': {1}" -f $exclPath, $_.Exception.Message)
        }
    }
    # Re-read ExclusionPath from Defender to assert every temporary path is genuinely gone.
    $stillPresent = New-Object System.Collections.Generic.List[string]
    try {
        $prefAfter = Get-MpPreference -ErrorAction Stop
        $afterSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        if ($null -ne $prefAfter -and $null -ne $prefAfter.ExclusionPath) {
            foreach ($ep in @($prefAfter.ExclusionPath)) {
                if (-not [string]::IsNullOrWhiteSpace($ep)) {
                    [void]$afterSet.Add($ep.Trim().TrimEnd('\'))
                }
            }
        }
        foreach ($exclPath in $toRemove) {
            if ($afterSet.Contains($exclPath.Trim().TrimEnd('\'))) {
                $stillPresent.Add($exclPath)
            }
        }
    } catch {
        Write-Warning ("Failed to re-read Defender ExclusionPath for restoration verification: {0}" -f $_.Exception.Message)
        return $false
    }
    $AddedPaths.Clear()
    foreach ($remaining in $stillPresent) {
        [void]$AddedPaths.Add($remaining)
    }
    if ($stillPresent.Count -gt 0) {
        Write-Warning ("Temporary Defender exclusion(s) STILL PRESENT after removal (retained for retry): {0}" -f ($stillPresent -join ", "))
        return $false
    }
    Write-Host ("  [Defender opt-in] Removed and verified {0} temporary exclusion(s) absent." -f $toRemove.Count) -ForegroundColor Yellow
    return $true
}

$defenderRealtimeProtection = Get-DefenderRealtimeStatus
$defenderBenchExcluded = $false
$defenderRestoredVerified = $null
$addedDefenderExclusions = New-Object System.Collections.Generic.List[string]

$resolvedEngines = Resolve-BtrfsEngines -Engines $Engines
$driveLetter = Find-FreeDriveLetter -Preferred $Drive
$ws = New-ContractWorkspace -Prefix "btrfs-bench" -WorkRoot $WorkRoot

Write-Host ("=== btrfs-win Unified Benchmark (run={0}, drive={1}, payload={2} MiB, defender_rtp={3}, opt_in_excl={4}) ===" -f `
    $ws.RunId, $driveLetter, $PayloadMiB, $defenderRealtimeProtection, [bool]$ExcludeBenchmarkDriveFromDefender)

# Pre-generate reusable 4 MiB chunks outside timed regions
$chunkBytes = 4 * 1024 * 1024
$chunkCount = [int]($PayloadMiB / 4)
$uncompChunks = [byte[][]]::new(8)
for ($i = 0; $i -lt 8; $i++) {
    $uncompChunks[$i] = [BtrfsContractNative]::MakeHighEntropyChunk($i + 1, $chunkBytes)
}
$compChunkArr = [byte[][]]::new(1)
$compChunkArr[0] = [BtrfsContractNative]::MakeCompressibleChunk($chunkBytes)

$engineResults = New-Object System.Collections.Generic.List[object]
$vhdxByEngine = [ordered]@{}

try {
    try {
        if ($ExcludeBenchmarkDriveFromDefender) {
            $pref = Get-MpPreference -ErrorAction Stop
            $existingSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            if ($null -ne $pref -and $null -ne $pref.ExclusionPath) {
                foreach ($ep in @($pref.ExclusionPath)) {
                    if (-not [string]::IsNullOrWhiteSpace($ep)) {
                        [void]$existingSet.Add($ep.Trim().TrimEnd('\'))
                    }
                }
            }
            $candidates = @("$driveLetter\", $ws.Root)
            foreach ($cand in $candidates) {
                $norm = $cand.Trim().TrimEnd('\')
                if (-not $existingSet.Contains($norm)) {
                    Add-MpPreference -ExclusionPath $cand -ErrorAction Stop
                    $addedDefenderExclusions.Add($cand)
                }
            }
            $defenderBenchExcluded = $true
            Write-Host ("  [Defender opt-in] Temporary exclusions active (added={0}): {1}" -f `
                $addedDefenderExclusions.Count, ($addedDefenderExclusions -join ", ")) -ForegroundColor Yellow
        }

        foreach ($e in $resolvedEngines) {
            Write-Host ("`n==================== [{0}] {1} on {2} ====================" -f $e.Name.ToUpperInvariant(), $e.Exe, $driveLetter) -ForegroundColor Cyan
            $engDir = Join-Path $ws.Root $e.Name
            New-Item -ItemType Directory -Force -Path $engDir | Out-Null
            $vhdx = Join-Path $engDir "bench.vhdx"
            $vhdxByEngine[$e.Name] = $vhdx
            $errors = New-Object System.Collections.Generic.List[string]
            $stalePhases = New-Object System.Collections.Generic.List[string]

            $mk = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkfs", "-vhdx", "-size", "2G", "-csum", "blake2", "-label", ("bench-" + $e.Name), "-force", $vhdx)
            $mnt = Start-BtrfsMount -Exe $e.Exe -ImagePath $vhdx -Drive $driveLetter -WorkDir $engDir `
                -Profile "ssd" -Compress "zstd" -PostSbSync "on-flush" -VolName ("B-" + $e.Name)

            $rec = [ordered]@{
                engine               = $e.Name
                drive                = $driveLetter
                exe_mib              = [Math]::Round(((Get-Item -LiteralPath $e.Exe).Length / 1MB), 2)
                mkfs_ms              = [Math]::Round($mk.ElapsedMs, 1)
                mount_ms             = [Math]::Round($mnt.MountMs, 1)
                init_post_sb_sync    = "on-flush"
                metrics_stale        = $false
                metrics_stale_phases = $stalePhases
                errors               = $errors
            }

            try {
                Start-Sleep -Milliseconds 200
                $mem0 = [BtrfsContractNative]::GetProcessMemoryMiB($mnt.ActivePid)
                $rec["idle_ws_mib"] = [Math]::Round($mem0.WorkingSetMiB, 1)
                $rec["idle_priv_mib"] = [Math]::Round($mem0.PrivateMiB, 1)

                $mPreW1 = Read-BtrfsMetricsSnapshot -MetricsFile $mnt.MetricsFile -WaitMs 1200

                # W1: Incompressible sequential write + NO_BUFFERING direct read + SHA-256
                $w1Path = "$driveLetter\uncomp.bin"
                $w1 = [BtrfsContractNative]::SequentialWriteAndFlush($w1Path, $uncompChunks, $chunkCount)
                $dr1 = [BtrfsContractNative]::DirectReadSha256($w1Path, $w1.BytesWritten, $chunkBytes)
                $tPostW1 = [DateTime]::UtcNow
                $w1ShaOk = ($dr1.Sha256Hex -eq $w1.Sha256Hex -and $dr1.BytesRead -eq $w1.BytesWritten)
                if (-not $w1ShaOk) { $errors.Add("W1 SHA-256 mismatch") }

                $mPostW1 = Wait-FreshMetricsAfter -MetricsFile $mnt.MetricsFile -AfterUtc $tPostW1 -TimeoutSec 20 -RequireDrained -PhaseLabel "$($e.Name):post-W1"
                if (Test-MetricsStale $mPostW1) { $rec["metrics_stale"] = $true; $stalePhases.Add("post-W1") }
                $c0 = $mPreW1.commit; $c1 = $mPostW1.commit
                $w1Skips = (Get-MetricInt64 $c1 "compress_heuristic_skips") - (Get-MetricInt64 $c0 "compress_heuristic_skips")
                $w1Att = (Get-MetricInt64 $c1 "compress_attempts") - (Get-MetricInt64 $c0 "compress_attempts")
                $rec["w1_buffered_write_mibs"] = [Math]::Round($w1.BufferedMiBPerSec, 1)
                $rec["w1_uncomp_write_mibs"] = [Math]::Round($w1.SyncMiBPerSec, 1)
                $rec["w1_direct_read_mibs"] = [Math]::Round($dr1.MiBPerSec, 1)
                $rec["w1_sha_ok"] = $w1ShaOk
                $rec["w1_compress_heuristic_skips"] = $w1Skips
                $rec["w1_compress_attempts"] = $w1Att
                $rec["w1_skip_rate_pct"] = if (($w1Skips + $w1Att) -gt 0) { [Math]::Round(100.0 * $w1Skips / ($w1Skips + $w1Att), 1) } else { 0.0 }
                $rec["w1_data_write_calls"] = (Get-MetricInt64 $c1 "data_write_calls") - (Get-MetricInt64 $c0 "data_write_calls")
                $rec["w1_commits"] = (Get-MetricInt64 $mPostW1.writeback "commits_total") - (Get-MetricInt64 $mPreW1.writeback "commits_total")
                $rec["w1_csum_us"] = (Get-MetricInt64 $c1 "csum_us") - (Get-MetricInt64 $c0 "csum_us")
                $rec["w1_data_write_us"] = (Get-MetricInt64 $c1 "data_write_us") - (Get-MetricInt64 $c0 "data_write_us")
                $rec["w1_tree_write_us"] = (Get-MetricInt64 $c1 "tree_write_us") - (Get-MetricInt64 $c0 "tree_write_us")
                $rec["w1_pre_sb_sync_us"] = (Get-MetricInt64 $c1 "pre_sb_sync_us") - (Get-MetricInt64 $c0 "pre_sb_sync_us")
                $rec["w1_post_sb_sync_us"] = (Get-MetricInt64 $c1 "post_sb_sync_us") - (Get-MetricInt64 $c0 "post_sb_sync_us")
                $rec["w1_cb_write_ms"] = [Math]::Round(((Get-MetricInt64 $mPostW1.winfsp "cb_write_us") - (Get-MetricInt64 $mPreW1.winfsp "cb_write_us")) / 1000.0, 1)
                $rec["w1_wb_lock_wait_ms"] = [Math]::Round(((Get-MetricInt64 $mPostW1.writeback "wb_lock_wait_us") - (Get-MetricInt64 $mPreW1.writeback "wb_lock_wait_us")) / 1000.0, 1)
                $rec["w1_flushing_wait_ms"] = [Math]::Round(((Get-MetricInt64 $mPostW1.writeback "flushing_wait_us") - (Get-MetricInt64 $mPreW1.writeback "flushing_wait_us")) / 1000.0, 1)
                $rec["w1_vhdx_sync_calls"] = (Get-MetricInt64 $mPostW1.vhdx "sync_calls") - (Get-MetricInt64 $mPreW1.vhdx "sync_calls")
                $rec["w1_vhdx_blocks_allocated"] = (Get-MetricInt64 $mPostW1.vhdx "blocks_allocated") - (Get-MetricInt64 $mPreW1.vhdx "blocks_allocated")
                $rec["w1_vhdx_alloc_flush_ms"] = [Math]::Round(((Get-MetricInt64 $mPostW1.vhdx "alloc_flush_us") - (Get-MetricInt64 $mPreW1.vhdx "alloc_flush_us")) / 1000.0, 1)
                $rec["w1_vhdx_bat_flush_ms"] = [Math]::Round(((Get-MetricInt64 $mPostW1.vhdx "bat_flush_us") - (Get-MetricInt64 $mPreW1.vhdx "bat_flush_us")) / 1000.0, 1)
                $w1ReadWallMs = (($dr1.BytesRead / (1024.0 * 1024.0)) / [Math]::Max($dr1.MiBPerSec, 1e-6)) * 1000.0
                $w1CbReadMs = ((Get-MetricInt64 $mPostW1.winfsp "cb_read_us") - (Get-MetricInt64 $mPreW1.winfsp "cb_read_us")) / 1000.0
                $rec["w1_direct_read_wall_ms"] = [Math]::Round($w1ReadWallMs, 1)
                $rec["w1_cb_read_ms"] = [Math]::Round($w1CbReadMs, 1)
                $rec["w1_unattributed_residual_ms"] = [Math]::Round($w1ReadWallMs - $w1CbReadMs, 1)
                $rec["w1_read_csum_lookup_ms"] = [Math]::Round(((Get-ReadSubstageUs $mPostW1 "read_csum_lookup_us" "csum_lookup_us") - (Get-ReadSubstageUs $mPreW1 "read_csum_lookup_us" "csum_lookup_us")) / 1000.0, 1)
                $rec["w1_read_dev_io_ms"] = [Math]::Round(((Get-ReadSubstageUs $mPostW1 "read_dev_io_us" "dev_io_us") - (Get-ReadSubstageUs $mPreW1 "read_dev_io_us" "dev_io_us")) / 1000.0, 1)
                $rec["w1_read_verify_ms"] = [Math]::Round(((Get-ReadSubstageUs $mPostW1 "read_verify_us" "verify_us") - (Get-ReadSubstageUs $mPreW1 "read_verify_us" "verify_us")) / 1000.0, 1)
                Write-Host ("  W1 Uncomp {0}M: Buf={1} Sync={2} DirR={3} MiB/s (cb_rd={4}ms, resid={5}ms) | csum={6}ms dwr={7}ms pre_sb={8}ms | SHA={9}" -f `
                    $PayloadMiB, $rec["w1_buffered_write_mibs"], $rec["w1_uncomp_write_mibs"], $rec["w1_direct_read_mibs"], `
                    $rec["w1_cb_read_ms"], $rec["w1_unattributed_residual_ms"], `
                    [Math]::Round($rec["w1_csum_us"] / 1000.0, 1), [Math]::Round($rec["w1_data_write_us"] / 1000.0, 1), [Math]::Round($rec["w1_pre_sb_sync_us"] / 1000.0, 1), $w1ShaOk)

                # W2: Compressible zstd sequential write + NO_BUFFERING direct read + SHA-256
                $w2Path = "$driveLetter\comp.log"
                $w2 = [BtrfsContractNative]::SequentialWriteAndFlush($w2Path, $compChunkArr, $chunkCount)
                $dr2 = [BtrfsContractNative]::DirectReadSha256($w2Path, $w2.BytesWritten, $chunkBytes)
                $tPostW2 = [DateTime]::UtcNow
                $w2ShaOk = ($dr2.Sha256Hex -eq $w2.Sha256Hex -and $dr2.BytesRead -eq $w2.BytesWritten)
                if (-not $w2ShaOk) { $errors.Add("W2 SHA-256 mismatch") }

                $mPostW2 = Wait-FreshMetricsAfter -MetricsFile $mnt.MetricsFile -AfterUtc $tPostW2 -TimeoutSec 20 -RequireDrained -PhaseLabel "$($e.Name):post-W2"
                if (Test-MetricsStale $mPostW2) { $rec["metrics_stale"] = $true; $stalePhases.Add("post-W2") }
                $c2 = $mPostW2.commit
                $w2In = (Get-MetricInt64 $c2 "compress_in_bytes") - (Get-MetricInt64 $c1 "compress_in_bytes")
                $w2Out = (Get-MetricInt64 $c2 "compress_out_bytes") - (Get-MetricInt64 $c1 "compress_out_bytes")
                $rec["w2_buffered_write_mibs"] = [Math]::Round($w2.BufferedMiBPerSec, 1)
                $rec["w2_comp_write_mibs"] = [Math]::Round($w2.SyncMiBPerSec, 1)
                $rec["w2_direct_read_mibs"] = [Math]::Round($dr2.MiBPerSec, 1)
                $rec["w2_sha_ok"] = $w2ShaOk
                $rec["w2_compress_in_bytes"] = $w2In
                $rec["w2_compress_out_bytes"] = $w2Out
                $rec["w2_compress_ratio"] = if ($w2Out -gt 0) { [Math]::Round($w2In / $w2Out, 2) } else { 0.0 }
                $rec["w2_compress_us"] = (Get-MetricInt64 $c2 "compress_us") - (Get-MetricInt64 $c1 "compress_us")
                $rec["w2_data_write_calls"] = (Get-MetricInt64 $c2 "data_write_calls") - (Get-MetricInt64 $c1 "data_write_calls")
                $w2ReadWallMs = (($dr2.BytesRead / (1024.0 * 1024.0)) / [Math]::Max($dr2.MiBPerSec, 1e-6)) * 1000.0
                $w2CbReadMs = ((Get-MetricInt64 $mPostW2.winfsp "cb_read_us") - (Get-MetricInt64 $mPostW1.winfsp "cb_read_us")) / 1000.0
                $rec["w2_direct_read_wall_ms"] = [Math]::Round($w2ReadWallMs, 1)
                $rec["w2_cb_read_ms"] = [Math]::Round($w2CbReadMs, 1)
                $rec["w2_unattributed_residual_ms"] = [Math]::Round($w2ReadWallMs - $w2CbReadMs, 1)
                $rec["w2_read_csum_lookup_ms"] = [Math]::Round(((Get-ReadSubstageUs $mPostW2 "read_csum_lookup_us" "csum_lookup_us") - (Get-ReadSubstageUs $mPostW1 "read_csum_lookup_us" "csum_lookup_us")) / 1000.0, 1)
                $rec["w2_read_dev_io_ms"] = [Math]::Round(((Get-ReadSubstageUs $mPostW2 "read_dev_io_us" "dev_io_us") - (Get-ReadSubstageUs $mPostW1 "read_dev_io_us" "dev_io_us")) / 1000.0, 1)
                $rec["w2_read_verify_ms"] = [Math]::Round(((Get-ReadSubstageUs $mPostW2 "read_verify_us" "verify_us") - (Get-ReadSubstageUs $mPostW1 "read_verify_us" "verify_us")) / 1000.0, 1)
                Write-Host ("  W2 Comp   {0}M: Buf={1} Sync={2} DirR={3} MiB/s (cb_rd={4}ms, resid={5}ms) | ratio={6}x | SHA={7}" -f `
                    $PayloadMiB, $rec["w2_buffered_write_mibs"], $rec["w2_comp_write_mibs"], $rec["w2_direct_read_mibs"], `
                    $rec["w2_cb_read_ms"], $rec["w2_unattributed_residual_ms"], $rec["w2_compress_ratio"], $w2ShaOk)

                # W3: 8-thread mixed contention (4 writers x 32 MiB + 4 meta threads x 100 rounds)
                $w3 = [BtrfsContractNative]::RunMixedStressW3($driveLetter, $uncompChunks, 4, 8, 4, 100)
                $rec["w3_4t_write_mibs"] = [Math]::Round($w3.Write4TMiBPerSec, 1)
                $rec["w3_meta_rounds"] = $w3.MetaRounds
                $rec["w3_meta_p50_ms"] = [Math]::Round($w3.MetaP50Ms, 2)
                $rec["w3_meta_p99_ms"] = [Math]::Round($w3.MetaP99Ms, 2)
                $rec["w3_meta_max_ms"] = [Math]::Round($w3.MetaMaxMs, 2)
                $rec["w3_step_p99_ms"] = [pscustomobject]@{
                    create_write = [Math]::Round($w3.StepP99Ms.CreateWriteMs, 2)
                    stat         = [Math]::Round($w3.StepP99Ms.StatMs, 2)
                    move         = [Math]::Round($w3.StepP99Ms.MoveMs, 2)
                    delete       = [Math]::Round($w3.StepP99Ms.DeleteMs, 2)
                }
                $rec["w3_step_max_ms"] = [pscustomobject]@{
                    create_write = [Math]::Round($w3.StepMaxMs.CreateWriteMs, 2)
                    stat         = [Math]::Round($w3.StepMaxMs.StatMs, 2)
                    move         = [Math]::Round($w3.StepMaxMs.MoveMs, 2)
                    delete       = [Math]::Round($w3.StepMaxMs.DeleteMs, 2)
                }
                $slowArr = @($w3.SlowRounds | ForEach-Object {
                    [pscustomobject]@{
                        thread_id       = $_.ThreadId
                        round           = $_.Round
                        total_ms        = [Math]::Round($_.TotalMs, 2)
                        create_write_ms = [Math]::Round($_.CreateWriteMs, 2)
                        stat_ms         = [Math]::Round($_.StatMs, 2)
                        move_ms         = [Math]::Round($_.MoveMs, 2)
                        delete_ms       = [Math]::Round($_.DeleteMs, 2)
                    }
                })
                $rec["w3_slow_round_count"] = $slowArr.Count
                $rec["w3_slow_rounds"] = $slowArr
                foreach ($we in $w3.Errors) { $errors.Add($we) }
                Write-Host ("  W3 8T Mixed  : 4T-Write={0} MiB/s | Meta P50={1}ms P99={2}ms Max={3}ms (slow>=40ms: {4}; stepP99 cw={5} st={6} mv={7} dl={8}ms)" -f `
                    $rec["w3_4t_write_mibs"], $rec["w3_meta_p50_ms"], $rec["w3_meta_p99_ms"], $rec["w3_meta_max_ms"], $slowArr.Count, `
                    $rec["w3_step_p99_ms"].create_write, $rec["w3_step_p99_ms"].stat, $rec["w3_step_p99_ms"].move, $rec["w3_step_p99_ms"].delete)

                # W4: Small files + CI Stat (let W3 OS lazy-writer/delayed-close settle before taking pre-W4 baseline)
                Start-Sleep -Milliseconds 1500
                $tBeforeW4 = [DateTime]::UtcNow
                $mPreW4 = Wait-FreshMetricsAfter -MetricsFile $mnt.MetricsFile -AfterUtc $tBeforeW4 -TimeoutSec 20 -RequireDrained -PhaseLabel "$($e.Name):pre-W4"
                if (Test-MetricsStale $mPreW4) { $rec["metrics_stale"] = $true; $stalePhases.Add("pre-W4") }
                $w4 = [BtrfsContractNative]::RunSmallFilesW4($driveLetter, $SmallFiles, $CiStats)
                $tAfterW4 = [DateTime]::UtcNow
                $mPostW4 = Wait-FreshMetricsAfter -MetricsFile $mnt.MetricsFile -AfterUtc $tAfterW4 -TimeoutSec 20 -RequireDrained -PhaseLabel "$($e.Name):post-W4"
                if (Test-MetricsStale $mPostW4) { $rec["metrics_stale"] = $true; $stalePhases.Add("post-W4") }
                $rec["w4_small_files_sec"] = [Math]::Round($w4.SmallFilesSec, 2)
                $rec["w4_small_files_fps"] = [Math]::Round($w4.SmallFilesPerSec, 1)
                $rec["w4_ci_stat_ms"] = [Math]::Round($w4.CiStatMs, 1)
                $rec["w4_ci_ok"] = $w4.CiOk
                if (-not $w4.CiOk) { $errors.Add("W4 CI stat mismatch") }
                if ($mPreW4 -and $mPostW4) {
                    $rec["w4_commits"] = (Get-MetricInt64 $mPostW4.writeback "commits_total") - (Get-MetricInt64 $mPreW4.writeback "commits_total")
                    $rec["w4_case_cache_hits"] = (Get-MetricInt64 $mPostW4.winfsp "case_cache_hits") - (Get-MetricInt64 $mPreW4.winfsp "case_cache_hits")
                    $rec["w4_case_cache_dir_scans"] = (Get-MetricInt64 $mPostW4.winfsp "case_cache_dir_scans") - (Get-MetricInt64 $mPreW4.winfsp "case_cache_dir_scans")

                    $w4WallMs = ($w4.SmallFilesSec * 1000.0) + $w4.CiStatMs
                    $w4CreateMs = ((Get-MetricInt64 $mPostW4.winfsp "cb_create_us") - (Get-MetricInt64 $mPreW4.winfsp "cb_create_us")) / 1000.0
                    $w4WriteMs = ((Get-MetricInt64 $mPostW4.winfsp "cb_write_us") - (Get-MetricInt64 $mPreW4.winfsp "cb_write_us")) / 1000.0
                    $w4CbFields = @(
                        "cb_create_us",
                        "cb_write_us",
                        "cb_open_us",
                        "cb_close_us",
                        "cb_cleanup_us",
                        "cb_set_file_size_us",
                        "cb_set_basic_info_us",
                        "cb_get_sec_by_name_us",
                        "cb_read_dir_us",
                        "cb_read_us",
                        "cb_flush_us",
                        "cb_get_file_info_us",
                        "cb_get_security_us"
                    )
                    $w4TotalCbUs = [int64]0
                    foreach ($cf in $w4CbFields) {
                        $w4TotalCbUs += ((Get-MetricInt64 $mPostW4.winfsp $cf) - (Get-MetricInt64 $mPreW4.winfsp $cf))
                    }
                    $w4TotalCbMs = $w4TotalCbUs / 1000.0
                    # Record exact raw residual (wall - engine_total_cb) without clamping negative deltas.
                    $w4ResidMs = $w4WallMs - $w4TotalCbMs
                    $w4ResidPct = if ($w4WallMs -gt 0.0) { 100.0 * $w4ResidMs / $w4WallMs } else { 0.0 }

                    $rec["w4_wall_total_ms"] = [Math]::Round($w4WallMs, 1)
                    $rec["w4_engine_create_ms"] = [Math]::Round($w4CreateMs, 1)
                    $rec["w4_engine_write_ms"] = [Math]::Round($w4WriteMs, 1)
                    $rec["w4_engine_total_cb_ms"] = [Math]::Round($w4TotalCbMs, 1)
                    $rec["w4_unattributed_residual_ms"] = [Math]::Round($w4ResidMs, 1)
                    $rec["w4_unattributed_residual_pct"] = [Math]::Round($w4ResidPct, 1)
                }
                Write-Host ("  W4 Small {0}: {1}s ({2} f/s) | {3} CI-Stat={4}ms | engine_cb={5}ms resid={6}ms ({7}%)" -f `
                    $SmallFiles, $rec["w4_small_files_sec"], $rec["w4_small_files_fps"], $CiStats, $rec["w4_ci_stat_ms"], `
                    $rec["w4_engine_total_cb_ms"], $rec["w4_unattributed_residual_ms"], $rec["w4_unattributed_residual_pct"])

                $memStress = [BtrfsContractNative]::GetProcessMemoryMiB($mnt.ActivePid)
                $rec["peak_ws_mib"] = [Math]::Round($memStress.PeakWorkingSetMiB, 1)
                $rec["post_stress_ws_mib"] = [Math]::Round($memStress.WorkingSetMiB, 1)
                $rec["post_stress_priv_mib"] = [Math]::Round($memStress.PrivateMiB, 1)

                # Optional Option D live upgrade timing
                if (-not $SkipLiveUpgrade) {
                    $livePath = "$driveLetter\bench_live.bin"
                    $hLive = [BtrfsContractNative]::OpenLiveHandle($livePath, $true)
                    try {
                        [BtrfsContractNative]::WriteLiveHandle($hLive, [System.Text.Encoding]::ASCII.GetBytes("PRE_UPGRADE_"), $true)
                        $rb = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("upgrade", "-pipe", $mnt.ControlPipe, "-simulate-fail") -TimeoutSec 30 -AllowFailure
                        $rec["rollback_ok"] = ($rb.ExitCode -ne 0 -and (($rb.StdOut + " " + $rb.StdErr) -match '(?i)rolled_back'))
                        $rec["rollback_ms"] = [Math]::Round($rb.ElapsedMs, 1)

                        $up = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("upgrade", "-pipe", $mnt.ControlPipe, "-exe", $e.Exe, "-profile", "hdd", "-post-sb-sync", "always") -TimeoutSec 45
                        $st = Get-BtrfsMountStatus -Exe $e.Exe -ControlPipe $mnt.ControlPipe
                        if ($st.Ok -and $st.Pid -gt 0) { Register-BtrfsMountPid -Mount $mnt -ProcessId $st.Pid }
                        [BtrfsContractNative]::WriteLiveHandle($hLive, [System.Text.Encoding]::ASCII.GetBytes("POST_UPGRADE"), $true)

                        $memPost = [BtrfsContractNative]::GetProcessMemoryMiB($mnt.ActivePid)
                        $rec["upgrade_wall_ms"] = [Math]::Round($up.ElapsedMs, 1)
                        $rec["upgrade_out"] = $up.StdOut
                        $rec["post_upgrade_ws_mib"] = [Math]::Round($memPost.WorkingSetMiB, 1)
                        $rec["post_upgrade_priv_mib"] = [Math]::Round($memPost.PrivateMiB, 1)
                        Write-Host ("  LiveUpgrade  : RB={0}({1}ms) Wall={2}ms PostWS={3}MiB" -f $rec["rollback_ok"], $rec["rollback_ms"], $rec["upgrade_wall_ms"], $rec["post_upgrade_ws_mib"])
                    } finally {
                        [BtrfsContractNative]::CloseLiveHandle($hLive)
                    }
                }
            } finally {
                $rec["unmount_ms"] = [Math]::Round((Stop-BtrfsMount -Mount $mnt), 1)
            }

            # Dedicated -post-sb-sync always A/B run on fresh 2 GiB VHDX
            if (-not $SkipPostSbSyncAB) {
                $abDir = Join-Path $engDir "ab-always"
                New-Item -ItemType Directory -Force -Path $abDir | Out-Null
                $abVhdx = Join-Path $abDir "bench_always.vhdx"
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkfs", "-vhdx", "-size", "2G", "-csum", "blake2", "-label", "ab-always", "-force", $abVhdx))
                $abMnt = Start-BtrfsMount -Exe $e.Exe -ImagePath $abVhdx -Drive $driveLetter -WorkDir $abDir `
                    -Profile "ssd" -Compress "zstd" -PostSbSync "always" -VolName "AB-always"
                try {
                    $mAb0 = Read-BtrfsMetricsSnapshot -MetricsFile $abMnt.MetricsFile -WaitMs 1200
                    $abPath = "$driveLetter\uncomp_always.bin"
                    $wAb = [BtrfsContractNative]::SequentialWriteAndFlush($abPath, $uncompChunks, $chunkCount)
                    $drAb = [BtrfsContractNative]::DirectReadSha256($abPath, $wAb.BytesWritten, $chunkBytes)
                    $tPostAb = [DateTime]::UtcNow
                    $mAb1 = Wait-FreshMetricsAfter -MetricsFile $abMnt.MetricsFile -AfterUtc $tPostAb -TimeoutSec 20 -RequireDrained -PhaseLabel "$($e.Name):post-W1-always"
                    if (Test-MetricsStale $mAb1) { $rec["metrics_stale"] = $true; $stalePhases.Add("post-W1-always") }
                    $rec["w1_always_post_sb_sync_cfg"] = $mAb1.config.post_sb_sync
                    $rec["w1_always_buffered_mibs"] = [Math]::Round($wAb.BufferedMiBPerSec, 1)
                    $rec["w1_always_uncomp_write_mibs"] = [Math]::Round($wAb.SyncMiBPerSec, 1)
                    $rec["w1_always_sha_ok"] = ($drAb.Sha256Hex -eq $wAb.Sha256Hex)
                    $rec["w1_always_commits"] = (Get-MetricInt64 $mAb1.writeback "commits_total") - (Get-MetricInt64 $mAb0.writeback "commits_total")
                    $rec["w1_always_pre_sb_sync_us"] = (Get-MetricInt64 $mAb1.commit "pre_sb_sync_us") - (Get-MetricInt64 $mAb0.commit "pre_sb_sync_us")
                    $rec["w1_always_post_sb_sync_us"] = (Get-MetricInt64 $mAb1.commit "post_sb_sync_us") - (Get-MetricInt64 $mAb0.commit "post_sb_sync_us")
                    $rec["w1_always_vhdx_sync_calls"] = (Get-MetricInt64 $mAb1.vhdx "sync_calls") - (Get-MetricInt64 $mAb0.vhdx "sync_calls")
                    Write-Host ("  W1 A/B always: Buf={0} Sync={1} MiB/s | vhdx_syncs={2} post_sb_us={3}" -f $rec["w1_always_buffered_mibs"], $rec["w1_always_uncomp_write_mibs"], $rec["w1_always_vhdx_sync_calls"], $rec["w1_always_post_sb_sync_us"])
                } finally {
                    [void](Stop-BtrfsMount -Mount $abMnt)
                }
            }

            $engineResults.Add([pscustomobject]$rec)
        }

        # N x N cross-engine check -data matrix
        $interop = [ordered]@{}
        foreach ($checker in $resolvedEngines) {
            foreach ($producer in $resolvedEngines) {
                $k = "{0}_checks_{1}" -f $checker.Name, $producer.Name
                $chk = Invoke-BtrfsCommand -Exe $checker.Exe -Arguments @("check", "-data", $vhdxByEngine[$producer.Name]) -TimeoutSec 180 -AllowFailure
                $ok = ($chk.ExitCode -eq 0 -and (($chk.StdOut + " " + $chk.StdErr) -match 'errors=0'))
                $interop[$k] = [pscustomobject]@{
                    ok  = $ok
                    ms  = [Math]::Round($chk.ElapsedMs, 1)
                    rc  = $chk.ExitCode
                    out = $chk.StdOut
                }
                Write-Host ("  Interop {0}: ok={1} ({2} ms)" -f $k, $ok, $interop[$k].ms)
            }
        }
    } finally {
        if ($ExcludeBenchmarkDriveFromDefender) {
            $defenderRestoredVerified = Remove-TempDefenderExclusionsAndVerify -AddedPaths $addedDefenderExclusions
        }
    }

    $outputObj = [pscustomobject]@{
        runId       = $ws.RunId
        finishedUtc = [DateTime]::UtcNow.ToString("o")
        drive       = $driveLetter
        payloadMiB  = $PayloadMiB
        environment = [pscustomobject]@{
            defender_realtime_protection          = $defenderRealtimeProtection
            defender_bench_excluded               = $defenderBenchExcluded
            defender_exclusions_restored_verified = $defenderRestoredVerified
        }
        results     = $engineResults.ToArray()
        interop     = $interop
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        $parent = Split-Path -Parent $JsonOut
        if (-not [string]::IsNullOrWhiteSpace($parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        [System.IO.File]::WriteAllText($JsonOut, ($outputObj | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        Write-Host "`nBenchmark JSON written to: $JsonOut"
    }

    if ($ExcludeBenchmarkDriveFromDefender -and $defenderRestoredVerified -ne $true) {
        throw "Temporary Defender exclusions could not be verified as removed after benchmark run."
    }
} finally {
    if ($addedDefenderExclusions.Count -gt 0) {
        [void](Remove-TempDefenderExclusionsAndVerify -AddedPaths $addedDefenderExclusions)
    }
    if (-not $KeepWorkspace) {
        Remove-ContractWorkspace -Path $ws.Root
    }
}
