<#
.SYNOPSIS
    Unified black-box benchmark harness for one or more btrfs-win engines (Go, C#, Zig).
    Reuses tests/contract/Harness.psm1 for workspace isolation, free-drive probing, mount/unmount lifecycle,
    and Win32 direct-read / memory sampling.

.EXAMPLE
    .\tests\benchmarks\Run-UnifiedBenchmark.ps1 -Engines `
      "csharp=C:\opt\btrfs-win\releases\v0.3.1\btrfs-win-csharp-windows-amd64.exe", `
      "go=C:\opt\btrfs-win\releases\v0.3.1\btrfs-win-go-windows-amd64.exe", `
      "zig=C:\opt\btrfs-win\releases\v0.3.1\btrfs-win-zig-windows-amd64.exe" `
      -JsonOut .\bench_v031.json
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

$resolvedEngines = Resolve-BtrfsEngines -Engines $Engines
$driveLetter = Find-FreeDriveLetter -Preferred $Drive
$ws = New-ContractWorkspace -Prefix "btrfs-bench" -WorkRoot $WorkRoot

Write-Host ("=== btrfs-win Unified Benchmark (run={0}, drive={1}, payload={2} MiB) ===" -f $ws.RunId, $driveLetter, $PayloadMiB)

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
    foreach ($e in $resolvedEngines) {
        Write-Host ("`n==================== [{0}] {1} on {2} ====================" -f $e.Name.ToUpperInvariant(), $e.Exe, $driveLetter) -ForegroundColor Cyan
        $engDir = Join-Path $ws.Root $e.Name
        New-Item -ItemType Directory -Force -Path $engDir | Out-Null
        $vhdx = Join-Path $engDir "bench.vhdx"
        $vhdxByEngine[$e.Name] = $vhdx
        $errors = New-Object System.Collections.Generic.List[string]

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
            $w1ShaOk = ($dr1.Sha256Hex -eq $w1.Sha256Hex -and $dr1.BytesRead -eq $w1.BytesWritten)
            if (-not $w1ShaOk) { $errors.Add("W1 SHA-256 mismatch") }

            $mPostW1 = Wait-BtrfsMetricsDrained -MetricsFile $mnt.MetricsFile -TimeoutSec 20
            $c0 = $mPreW1.commit; $c1 = $mPostW1.commit
            $w1Skips = [int64]($c1.compress_heuristic_skips - $c0.compress_heuristic_skips)
            $w1Att = [int64]($c1.compress_attempts - $c0.compress_attempts)
            $rec["w1_buffered_write_mibs"] = [Math]::Round($w1.BufferedMiBPerSec, 1)
            $rec["w1_uncomp_write_mibs"] = [Math]::Round($w1.SyncMiBPerSec, 1)
            $rec["w1_direct_read_mibs"] = [Math]::Round($dr1.MiBPerSec, 1)
            $rec["w1_sha_ok"] = $w1ShaOk
            $rec["w1_compress_heuristic_skips"] = $w1Skips
            $rec["w1_compress_attempts"] = $w1Att
            $rec["w1_skip_rate_pct"] = if (($w1Skips + $w1Att) -gt 0) { [Math]::Round(100.0 * $w1Skips / ($w1Skips + $w1Att), 1) } else { 0.0 }
            $rec["w1_data_write_calls"] = [int64]($c1.data_write_calls - $c0.data_write_calls)
            $rec["w1_commits"] = [int64]($mPostW1.writeback.commits_total - $mPreW1.writeback.commits_total)
            $rec["w1_pre_sb_sync_us"] = [int64]($c1.pre_sb_sync_us - $c0.pre_sb_sync_us)
            $rec["w1_post_sb_sync_us"] = [int64]($c1.post_sb_sync_us - $c0.post_sb_sync_us)
            $rec["w1_vhdx_sync_calls"] = [int64]($mPostW1.vhdx.sync_calls - $mPreW1.vhdx.sync_calls)
            Write-Host ("  W1 Uncomp {0}M: Buf={1} Sync={2} DirR={3} MiB/s | SHA={4} | skip={5}%" -f $PayloadMiB, $rec["w1_buffered_write_mibs"], $rec["w1_uncomp_write_mibs"], $rec["w1_direct_read_mibs"], $w1ShaOk, $rec["w1_skip_rate_pct"])

            # W2: Compressible zstd sequential write + NO_BUFFERING direct read + SHA-256
            $w2Path = "$driveLetter\comp.log"
            $w2 = [BtrfsContractNative]::SequentialWriteAndFlush($w2Path, $compChunkArr, $chunkCount)
            $dr2 = [BtrfsContractNative]::DirectReadSha256($w2Path, $w2.BytesWritten, $chunkBytes)
            $w2ShaOk = ($dr2.Sha256Hex -eq $w2.Sha256Hex -and $dr2.BytesRead -eq $w2.BytesWritten)
            if (-not $w2ShaOk) { $errors.Add("W2 SHA-256 mismatch") }

            $mPostW2 = Wait-BtrfsMetricsDrained -MetricsFile $mnt.MetricsFile -TimeoutSec 20
            $c2 = $mPostW2.commit
            $w2In = [int64]($c2.compress_in_bytes - $c1.compress_in_bytes)
            $w2Out = [int64]($c2.compress_out_bytes - $c1.compress_out_bytes)
            $rec["w2_buffered_write_mibs"] = [Math]::Round($w2.BufferedMiBPerSec, 1)
            $rec["w2_comp_write_mibs"] = [Math]::Round($w2.SyncMiBPerSec, 1)
            $rec["w2_direct_read_mibs"] = [Math]::Round($dr2.MiBPerSec, 1)
            $rec["w2_sha_ok"] = $w2ShaOk
            $rec["w2_compress_in_bytes"] = $w2In
            $rec["w2_compress_out_bytes"] = $w2Out
            $rec["w2_compress_ratio"] = if ($w2Out -gt 0) { [Math]::Round($w2In / $w2Out, 2) } else { 0.0 }
            $rec["w2_compress_us"] = [int64]($c2.compress_us - $c1.compress_us)
            $rec["w2_data_write_calls"] = [int64]($c2.data_write_calls - $c1.data_write_calls)
            Write-Host ("  W2 Comp   {0}M: Buf={1} Sync={2} DirR={3} MiB/s | ratio={4}x | SHA={5}" -f $PayloadMiB, $rec["w2_buffered_write_mibs"], $rec["w2_comp_write_mibs"], $rec["w2_direct_read_mibs"], $rec["w2_compress_ratio"], $w2ShaOk)

            # W3: 8-thread mixed contention (4 writers x 32 MiB + 4 meta threads x 100 rounds)
            $w3 = [BtrfsContractNative]::RunMixedStressW3($driveLetter, $uncompChunks, 4, 8, 4, 100)
            $rec["w3_4t_write_mibs"] = [Math]::Round($w3.Write4TMiBPerSec, 1)
            $rec["w3_meta_rounds"] = $w3.MetaRounds
            $rec["w3_meta_p50_ms"] = [Math]::Round($w3.MetaP50Ms, 2)
            $rec["w3_meta_p99_ms"] = [Math]::Round($w3.MetaP99Ms, 2)
            $rec["w3_meta_max_ms"] = [Math]::Round($w3.MetaMaxMs, 2)
            foreach ($we in $w3.Errors) { $errors.Add($we) }
            Write-Host ("  W3 8T Mixed  : 4T-Write={0} MiB/s | Meta P50={1}ms P99={2}ms Max={3}ms" -f $rec["w3_4t_write_mibs"], $rec["w3_meta_p50_ms"], $rec["w3_meta_p99_ms"], $rec["w3_meta_max_ms"])

            # W4: Small files + CI Stat
            $mPreW4 = Wait-BtrfsMetricsDrained -MetricsFile $mnt.MetricsFile -TimeoutSec 20
            $w4 = [BtrfsContractNative]::RunSmallFilesW4($driveLetter, $SmallFiles, $CiStats)
            $mPostW4 = Wait-BtrfsMetricsDrained -MetricsFile $mnt.MetricsFile -TimeoutSec 20
            $rec["w4_small_files_sec"] = [Math]::Round($w4.SmallFilesSec, 2)
            $rec["w4_small_files_fps"] = [Math]::Round($w4.SmallFilesPerSec, 1)
            $rec["w4_ci_stat_ms"] = [Math]::Round($w4.CiStatMs, 1)
            $rec["w4_ci_ok"] = $w4.CiOk
            if (-not $w4.CiOk) { $errors.Add("W4 CI stat mismatch") }
            if ($mPreW4 -and $mPostW4) {
                $rec["w4_commits"] = [int64]($mPostW4.writeback.commits_total - $mPreW4.writeback.commits_total)
                $rec["w4_case_cache_hits"] = [int64]($mPostW4.winfsp.case_cache_hits - $mPreW4.winfsp.case_cache_hits)
                $rec["w4_case_cache_dir_scans"] = [int64]($mPostW4.winfsp.case_cache_dir_scans - $mPreW4.winfsp.case_cache_dir_scans)
            }
            Write-Host ("  W4 Small {0}: {1}s ({2} f/s) | {3} CI-Stat={4}ms" -f $SmallFiles, $rec["w4_small_files_sec"], $rec["w4_small_files_fps"], $CiStats, $rec["w4_ci_stat_ms"])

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
                $mAb1 = Wait-BtrfsMetricsDrained -MetricsFile $abMnt.MetricsFile -TimeoutSec 20
                $rec["w1_always_post_sb_sync_cfg"] = $mAb1.config.post_sb_sync
                $rec["w1_always_buffered_mibs"] = [Math]::Round($wAb.BufferedMiBPerSec, 1)
                $rec["w1_always_uncomp_write_mibs"] = [Math]::Round($wAb.SyncMiBPerSec, 1)
                $rec["w1_always_sha_ok"] = ($drAb.Sha256Hex -eq $wAb.Sha256Hex)
                $rec["w1_always_commits"] = [int64]($mAb1.writeback.commits_total - $mAb0.writeback.commits_total)
                $rec["w1_always_pre_sb_sync_us"] = [int64]($mAb1.commit.pre_sb_sync_us - $mAb0.commit.pre_sb_sync_us)
                $rec["w1_always_post_sb_sync_us"] = [int64]($mAb1.commit.post_sb_sync_us - $mAb0.commit.post_sb_sync_us)
                $rec["w1_always_vhdx_sync_calls"] = [int64]($mAb1.vhdx.sync_calls - $mAb0.vhdx.sync_calls)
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

    $outputObj = [pscustomobject]@{
        runId      = $ws.RunId
        finishedUtc = [DateTime]::UtcNow.ToString("o")
        drive      = $driveLetter
        payloadMiB = $PayloadMiB
        results    = $engineResults.ToArray()
        interop    = $interop
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        $parent = Split-Path -Parent $JsonOut
        if (-not [string]::IsNullOrWhiteSpace($parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        [System.IO.File]::WriteAllText($JsonOut, ($outputObj | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        Write-Host "`nBenchmark JSON written to: $JsonOut"
    }
} finally {
    if (-not $KeepWorkspace) {
        Remove-ContractWorkspace -Path $ws.Root
    }
}
