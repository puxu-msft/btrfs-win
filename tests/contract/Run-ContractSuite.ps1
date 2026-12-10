<#
.SYNOPSIS
    Parameterized contract verification suite for btrfs-win engines (Go, C#, Zig).

.EXAMPLE
    .\tests\contract\Run-ContractSuite.ps1 -RequireWinFsp -Engines `
      "csharp=C:\opt\btrfs-win\releases\v0.3.0\btrfs-win-csharp-windows-amd64.exe", `
      "go=C:\opt\btrfs-win\releases\v0.3.0\btrfs-win-go-windows-amd64.exe", `
      "zig=C:\opt\btrfs-win\releases\v0.3.0\btrfs-win-zig-windows-amd64.exe" `
      -JsonOut .\contract-report.json
#>
[CmdletBinding()]
param(
    [string[]]$Engines = @(),
    [string[]]$Scenarios = @(),
    [switch]$RequireWinFsp,
    [string]$Drive = "",
    [string]$WorkRoot = "",
    [string]$JsonOut = "",
    [switch]$KeepWorkspace
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

Import-Module (Join-Path $PSScriptRoot "Harness.psm1") -Force

$AllScenarioIds = @(
    "cli-inspect-backends",
    "cli-post-sb-sync-validation",
    "image-roundtrip-check",
    "cross-engine-nxn-interop",
    "winfsp-core-semantics",
    "winfsp-live-upgrade-rollback",
    "winfsp-cross-engine-upgrade"
)

if ($Scenarios -and $Scenarios.Count -gt 0) {
    $selected = @()
    foreach ($s in $Scenarios) {
        $id = $s.Trim().ToLowerInvariant()
        if ($AllScenarioIds -notcontains $id) {
            throw "Unknown scenario ID '$s'. Valid IDs: $($AllScenarioIds -join ', ')"
        }
        $selected += $id
    }
} else {
    $selected = $AllScenarioIds
}

$resolvedEngines = Resolve-BtrfsEngines -Engines $Engines
$needsAnyWinFsp = (@($selected | Where-Object { $_ -like 'winfsp-*' -or $_ -eq 'cross-engine-nxn-interop' }).Count -gt 0)
$winfspReady = Test-WinFspAvailable
$driveLetter = ""
if ($needsAnyWinFsp -and $winfspReady) {
    $driveLetter = Find-FreeDriveLetter -Preferred $Drive
}

$ws = New-ContractWorkspace -Prefix "btrfs-contract" -WorkRoot $WorkRoot
$report = New-ContractReport -SuiteName "btrfs-win-contract" -Engines $resolvedEngines -Drive $driveLetter

Write-Host ("=== btrfs-win Contract Suite (run={0}, drive={1}, winfsp={2}) ===" -f $ws.RunId, $(if ($driveLetter) { $driveLetter } else { "<none>" }), $winfspReady)
foreach ($e in $resolvedEngines) {
    Write-Host ("  Engine [{0}]: {1}" -f $e.Name, $e.Exe)
}

function Assert-Condition {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-CheckClean {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string]$ImagePath,
        [string]$Context = ""
    )
    $r = Invoke-BtrfsCommand -Exe $Exe -Arguments @("check", "-data", $ImagePath) -TimeoutSec 120
    $combined = ($r.StdOut + " " + $r.StdErr)
    if ($combined -notmatch 'errors=0') {
        throw "check -data ($Context) did not report errors=0: $combined"
    }
    return $r
}

function Test-BytesEqual {
    param([byte[]]$A, [byte[]]$B)
    if ($null -eq $A -or $null -eq $B -or $A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

try {
    # 1. cli-inspect-backends
    if ($selected -contains "cli-inspect-backends") {
        [void](Invoke-ContractScenario -Report $report -Id "cli-inspect-backends" -Body {
            $perEngine = [ordered]@{}
            foreach ($e in $resolvedEngines) {
                $r = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("inspect", "-backends") -TimeoutSec 30
                Assert-Condition ($r.StdOut -match '(?i)(CodecBackend|codec_backend):\s*(oss|builtin)') "Engine '$($e.Name)' inspect -backends missing codec backend line: $($r.StdOut)"
                Assert-Condition ($r.StdOut -match '(?i)(HashBackend|hash_backend):\s*(oss|builtin)') "Engine '$($e.Name)' inspect -backends missing hash backend line: $($r.StdOut)"
                $perEngine[$e.Name] = [pscustomobject]@{
                    elapsed_ms = $r.ElapsedMs
                    first_line = (($r.StdOut -split "`r?`n")[0]).Trim()
                }
            }
            return $perEngine
        })
    }

    # 2. cli-post-sb-sync-validation
    if ($selected -contains "cli-post-sb-sync-validation") {
        [void](Invoke-ContractScenario -Report $report -Id "cli-post-sb-sync-validation" -Body {
            $dir = Join-Path $ws.Root "cli-post-sb-sync"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $payloadFile = Join-Path $dir "seed.bin"
            $seedBytes = [BtrfsContractNative]::MakeHighEntropyChunk(7, 262144)
            [System.IO.File]::WriteAllBytes($payloadFile, $seedBytes)

            $perEngine = [ordered]@{}
            foreach ($e in $resolvedEngines) {
                $dummyImg = Join-Path $dir ("nonexistent-" + $e.Name + ".vhdx")
                $bad = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mount", "-post-sb-sync", "bogus_mode", $dummyImg, "S:") -TimeoutSec 20 -AllowFailure
                Assert-Condition ($bad.ExitCode -ne 0) "Engine '$($e.Name)' accepted invalid -post-sb-sync bogus_mode (exit=0)"

                $vhdx = Join-Path $dir ("compact-" + $e.Name + ".vhdx")
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkfs", "-vhdx", "-size", "64M", "-csum", "blake2", "-label", "cmp", "-force", $vhdx))
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("write", $vhdx, "/seed.bin", $payloadFile))
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("rm", $vhdx, "/seed.bin"))

                $cDefault = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("vhdx", "compact", $vhdx)
                $cNoLog = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("vhdx", "compact", "-no-vhdx-log", $vhdx)
                $chk = Assert-CheckClean -Exe $e.Exe -ImagePath $vhdx -Context "$($e.Name) post-compact"

                $perEngine[$e.Name] = [pscustomobject]@{
                    invalid_post_sb_sync_rc = $bad.ExitCode
                    compact_default_ms      = $cDefault.ElapsedMs
                    compact_no_log_ms       = $cNoLog.ElapsedMs
                    check_ms                = $chk.ElapsedMs
                }
            }
            return $perEngine
        })
    }

    # 3. image-roundtrip-check
    if ($selected -contains "image-roundtrip-check") {
        [void](Invoke-ContractScenario -Report $report -Id "image-roundtrip-check" -Body {
            $dir = Join-Path $ws.Root "image-roundtrip"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $txtPath = Join-Path $dir "hello.txt"
            $wantText = "btrfs-win contract roundtrip payload 0123456789 ABCDEF"
            [System.IO.File]::WriteAllText($txtPath, $wantText, [System.Text.UTF8Encoding]::new($false))

            $perEngine = [ordered]@{}
            foreach ($e in $resolvedEngines) {
                $vhdx = Join-Path $dir ($e.Name + ".vhdx")
                $mk = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkfs", "-vhdx", "-size", "128M", "-csum", "blake2", "-label", ("rt-" + $e.Name), "-force", $vhdx)
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkdir", $vhdx, "/sub"))
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("write", "-compress", "zstd", $vhdx, "/sub/hello.txt", $txtPath))
                $cat = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("cat", $vhdx, "/sub/hello.txt")
                Assert-Condition ($cat.StdOut -eq $wantText) "Engine '$($e.Name)' cat mismatch: got '$($cat.StdOut)'"
                $chk = Assert-CheckClean -Exe $e.Exe -ImagePath $vhdx -Context "$($e.Name) roundtrip"

                $perEngine[$e.Name] = [pscustomobject]@{
                    mkfs_ms  = $mk.ElapsedMs
                    check_ms = $chk.ElapsedMs
                }
            }
            return $perEngine
        })
    }

    # 4. cross-engine-nxn-interop
    if ($selected -contains "cross-engine-nxn-interop") {
        [void](Invoke-ContractScenario -Report $report -Id "cross-engine-nxn-interop" -Body {
            $dir = Join-Path $ws.Root "nxn-interop"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $images = [ordered]@{}
            $expectedText = [ordered]@{}

            foreach ($producer in $resolvedEngines) {
                $vhdx = Join-Path $dir ("prod-" + $producer.Name + ".vhdx")
                [void](Invoke-BtrfsCommand -Exe $producer.Exe -Arguments @("mkfs", "-vhdx", "-size", "128M", "-csum", "blake2", "-label", ("nxn-" + $producer.Name), "-force", $vhdx))
                $want = "nxn-interop-from-" + $producer.Name + "-" + $ws.RunId
                $expectedText[$producer.Name] = $want

                if ($winfspReady -and -not [string]::IsNullOrWhiteSpace($driveLetter)) {
                    $mDir = Join-Path $dir ("mnt-" + $producer.Name)
                    $mnt = Start-BtrfsMount -Exe $producer.Exe -ImagePath $vhdx -Drive $driveLetter -WorkDir $mDir -Profile "ssd" -Compress "zstd" -VolName ("nxn-" + $producer.Name)
                    try {
                        [BtrfsContractNative]::WritePathBytes("$driveLetter\interop.txt", [System.Text.Encoding]::UTF8.GetBytes($want))
                        $binData = [BtrfsContractNative]::MakeHighEntropyChunk(19, 131072)
                        [BtrfsContractNative]::WritePathBytes("$driveLetter\blob.bin", $binData)
                    } finally {
                        [void](Stop-BtrfsMount -Mount $mnt)
                    }
                } else {
                    $srcFile = Join-Path $dir ("src-" + $producer.Name + ".txt")
                    [System.IO.File]::WriteAllText($srcFile, $want, [System.Text.UTF8Encoding]::new($false))
                    [void](Invoke-BtrfsCommand -Exe $producer.Exe -Arguments @("write", "-compress", "zstd", $vhdx, "/interop.txt", $srcFile))
                }
                $images[$producer.Name] = $vhdx
            }

            $matrix = [ordered]@{}
            foreach ($checker in $resolvedEngines) {
                foreach ($producer in $resolvedEngines) {
                    $key = "{0}_checks_{1}" -f $checker.Name, $producer.Name
                    $img = $images[$producer.Name]
                    $chk = Assert-CheckClean -Exe $checker.Exe -ImagePath $img -Context $key
                    $cat = Invoke-BtrfsCommand -Exe $checker.Exe -Arguments @("cat", $img, "/interop.txt")
                    Assert-Condition ($cat.StdOut -eq $expectedText[$producer.Name]) "$key cat mismatch: got '$($cat.StdOut)'"
                    $matrix[$key] = [pscustomobject]@{
                        ok       = $true
                        check_ms = $chk.ElapsedMs
                        mode     = $(if ($winfspReady) { "winfsp-mounted-write" } else { "offline-cli-write" })
                    }
                }
            }
            return $matrix
        })
    }

    # 5. winfsp-core-semantics
    if ($selected -contains "winfsp-core-semantics") {
        [void](Invoke-ContractScenario -Report $report -Id "winfsp-core-semantics" -NeedsWinFsp -RequireWinFsp:$RequireWinFsp -Body {
            $dir = Join-Path $ws.Root "winfsp-core"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $perEngine = [ordered]@{}

            foreach ($e in $resolvedEngines) {
                $eDir = Join-Path $dir $e.Name
                New-Item -ItemType Directory -Force -Path $eDir | Out-Null
                $vhdx = Join-Path $eDir "core.vhdx"
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkfs", "-vhdx", "-size", "128M", "-csum", "blake2", "-label", ("core-" + $e.Name), "-force", $vhdx))

                # Mount with default -post-sb-sync (must resolve to "always") and default streams (enabled)
                $mnt = Start-BtrfsMount -Exe $e.Exe -ImagePath $vhdx -Drive $driveLetter -WorkDir $eDir -Profile "ssd" -Compress "zstd" -VolName ("core-" + $e.Name)
                try {
                    # ADS default enabled: CopyFileW with :SmartScreen and :Zone.Identifier
                    $srcAds = Join-Path $eDir "src_ads.exe"
                    $dstAds = "$driveLetter\dst_ads.exe"
                    $mainBytes = [System.Text.Encoding]::ASCII.GetBytes("MZ_ADS_MAIN_CONTRACT_1234567890")
                    $ssBytes = [System.Text.Encoding]::ASCII.GetBytes("Anaheim")
                    $ziBytes = [System.Text.Encoding]::ASCII.GetBytes("[ZoneTransfer]`r`nZoneId=3`r`n")
                    [BtrfsContractNative]::WritePathBytes($srcAds, $mainBytes)
                    [BtrfsContractNative]::WritePathBytes($srcAds + ":SmartScreen", $ssBytes)
                    [BtrfsContractNative]::WritePathBytes($srcAds + ":Zone.Identifier", $ziBytes)

                    Assert-Condition ([BtrfsContractNative]::CopyFileNative($srcAds, $dstAds)) "$($e.Name): CopyFileW with ADS failed"
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes($dstAds)) $mainBytes) "$($e.Name): ADS main stream mismatch"
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes($dstAds + ":SmartScreen")) $ssBytes) "$($e.Name): :SmartScreen mismatch"
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes($dstAds + ":Zone.Identifier")) $ziBytes) "$($e.Name): :Zone.Identifier mismatch"

                    [BtrfsContractNative]::DeletePath($dstAds + ":SmartScreen")
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes($dstAds)) $mainBytes) "$($e.Name): main stream corrupted after ADS delete"
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes($dstAds + ":Zone.Identifier")) $ziBytes) "$($e.Name): :Zone.Identifier lost after :SmartScreen delete"

                    # Case-collision rename/delete coherence
                    $caseDir = "$driveLetter\case_edge"
                    New-Item -ItemType Directory -Force -Path $caseDir | Out-Null
                    $uBytes = [System.Text.Encoding]::ASCII.GetBytes("UPPER_FOO")
                    $lBytes = [System.Text.Encoding]::ASCII.GetBytes("LOWER_FOO")
                    [BtrfsContractNative]::WritePathBytes("$caseDir\Foo.dat", $uBytes)
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes("$caseDir\foo.dat")) $uBytes) "$($e.Name): CI read Foo.dat -> foo.dat mismatch"
                    [BtrfsContractNative]::DeletePath("$caseDir\Foo.dat")
                    [BtrfsContractNative]::WritePathBytes("$caseDir\foo.dat", $lBytes)
                    Assert-Condition (Test-BytesEqual ([BtrfsContractNative]::ReadPathBytes("$caseDir\FOO.DAT")) $lBytes) "$($e.Name): CI read after delete+recreate mismatch"

                    # Unaligned overwrite + truncate shrink + hole extend + tail write
                    $edgePath = "$driveLetter\edge_rw.bin"
                    $ref = New-Object byte[] 100000
                    for ($i = 0; $i -lt $ref.Length; $i++) { $ref[$i] = [byte][char]'A' }
                    $bSpan = New-Object byte[] 6000
                    for ($i = 0; $i -lt $bSpan.Length; $i++) { $bSpan[$i] = [byte][char]'B' }
                    $cSpan = New-Object byte[] 5000
                    for ($i = 0; $i -lt $cSpan.Length; $i++) { $cSpan[$i] = [byte][char]'C' }

                    $hEdge = [BtrfsContractNative]::OpenLiveHandle($edgePath, $true)
                    try {
                        [BtrfsContractNative]::WriteLiveHandleAt($hEdge, 0, $ref, $false)
                        [BtrfsContractNative]::WriteLiveHandleAt($hEdge, 3000, $bSpan, $false)
                        [BtrfsContractNative]::TruncateLiveHandle($hEdge, 5000)
                        [BtrfsContractNative]::TruncateLiveHandle($hEdge, 70000)
                        [BtrfsContractNative]::WriteLiveHandleAt($hEdge, 60000, $cSpan, $true)
                    } finally {
                        [BtrfsContractNative]::CloseLiveHandle($hEdge)
                    }
                    $expectedEdge = New-Object byte[] 70000
                    for ($i = 0; $i -lt 3000; $i++) { $expectedEdge[$i] = [byte][char]'A' }
                    for ($i = 3000; $i -lt 5000; $i++) { $expectedEdge[$i] = [byte][char]'B' }
                    for ($i = 60000; $i -lt 65000; $i++) { $expectedEdge[$i] = [byte][char]'C' }
                    $gotEdge = [BtrfsContractNative]::ReadPathBytes($edgePath)
                    Assert-Condition (Test-BytesEqual $gotEdge $expectedEdge) "$($e.Name): unaligned overwrite/truncate/hole mismatch"

                    # Verify metrics.json & events.jsonl
                    $m = Read-BtrfsMetricsSnapshot -MetricsFile $mnt.MetricsFile -WaitMs 1400
                    Assert-Condition ($null -ne $m.config) "$($e.Name): metrics.json missing config section"
                    Assert-Condition ($m.config.post_sb_sync -eq "always") "$($e.Name): expected default config.post_sb_sync=always, got '$($m.config.post_sb_sync)'"
                    Assert-Condition ($null -ne $m.config.effective_vhdx_log) "$($e.Name): metrics.json missing config.effective_vhdx_log"
                    Assert-Condition ($m.config.enable_streams -eq $true) "$($e.Name): expected config.enable_streams=true"

                    Assert-Condition (Test-Path -LiteralPath $mnt.EventLog) "$($e.Name): events.jsonl not created"
                    $evLines = @(Get-Content -LiteralPath $mnt.EventLog | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                    $evNames = @($evLines | ForEach-Object { ($_ | ConvertFrom-Json).event })
                    Assert-Condition ($evNames -contains "mount_started") "$($e.Name): events.jsonl missing mount_started (got: $($evNames -join ','))"

                    $perEngine[$e.Name] = [pscustomobject]@{
                        mount_ms           = $mnt.MountMs
                        post_sb_sync       = $m.config.post_sb_sync
                        effective_vhdx_log = $m.config.effective_vhdx_log
                        enable_streams     = $m.config.enable_streams
                        events_count       = $evNames.Count
                    }
                } finally {
                    [void](Stop-BtrfsMount -Mount $mnt)
                }

                [void](Assert-CheckClean -Exe $e.Exe -ImagePath $vhdx -Context "$($e.Name) winfsp-core")
            }
            return $perEngine
        })
    }

    # 6. winfsp-live-upgrade-rollback
    if ($selected -contains "winfsp-live-upgrade-rollback") {
        [void](Invoke-ContractScenario -Report $report -Id "winfsp-live-upgrade-rollback" -NeedsWinFsp -RequireWinFsp:$RequireWinFsp -Body {
            $dir = Join-Path $ws.Root "live-upgrade"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $perEngine = [ordered]@{}

            foreach ($e in $resolvedEngines) {
                $eDir = Join-Path $dir $e.Name
                New-Item -ItemType Directory -Force -Path $eDir | Out-Null
                $vhdx = Join-Path $eDir "up.vhdx"
                [void](Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("mkfs", "-vhdx", "-size", "128M", "-csum", "blake2", "-label", ("up-" + $e.Name), "-force", $vhdx))

                $mnt = Start-BtrfsMount -Exe $e.Exe -ImagePath $vhdx -Drive $driveLetter -WorkDir $eDir -Profile "ssd" -Compress "zstd" -PostSbSync "always" -VolName ("up-" + $e.Name)
                $livePath = "$driveLetter\live_handle.bin"
                $hLive = [IntPtr]::Zero
                try {
                    $oldPid = $mnt.ActivePid
                    $c1 = [System.Text.Encoding]::ASCII.GetBytes(("CHUNK_1_BEFORE_ROLLBACK_" * 256))
                    $c2 = [System.Text.Encoding]::ASCII.GetBytes(("CHUNK_2_AFTER_ROLLBACK__" * 256))
                    $c3 = [System.Text.Encoding]::ASCII.GetBytes(("CHUNK_3_AFTER_UPGRADE___" * 256))

                    $hLive = [BtrfsContractNative]::OpenLiveHandle($livePath, $true)
                    [BtrfsContractNative]::WriteLiveHandle($hLive, $c1, $true)

                    # 1) Simulate-fail rollback must leave old PID alive and handle intact
                    $rb = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @("upgrade", "-pipe", $mnt.ControlPipe, "-simulate-fail") -TimeoutSec 30 -AllowFailure
                    $rbOut = ($rb.StdOut + " " + $rb.StdErr)
                    Assert-Condition ($rb.ExitCode -ne 0 -and ($rbOut -match '(?i)rolled_back')) "$($e.Name): -simulate-fail did not report rollback: $rbOut"
                    $stAfterRb = Get-BtrfsMountStatus -Exe $e.Exe -ControlPipe $mnt.ControlPipe
                    Assert-Condition ($stAfterRb.Ok -and $stAfterRb.Pid -eq $oldPid) "$($e.Name): PID changed after rollback ($oldPid -> $($stAfterRb.Pid))"

                    [BtrfsContractNative]::WriteLiveHandle($hLive, $c2, $true)

                    # 2) Same-engine zero-disconnect live upgrade with dynamic override (-profile hdd -post-sb-sync on-flush)
                    $up = Invoke-BtrfsCommand -Exe $e.Exe -Arguments @(
                        "upgrade", "-pipe", $mnt.ControlPipe,
                        "-exe", $e.Exe,
                        "-profile", "hdd",
                        "-post-sb-sync", "on-flush"
                    ) -TimeoutSec 45
                    $stAfterUp = Get-BtrfsMountStatus -Exe $e.Exe -ControlPipe $mnt.ControlPipe
                    Assert-Condition ($stAfterUp.Ok -and $stAfterUp.Pid -gt 0 -and $stAfterUp.Pid -ne $oldPid) "$($e.Name): expected new PID after upgrade (old=$oldPid, got=$($stAfterUp.Pid))"
                    Register-BtrfsMountPid -Mount $mnt -ProcessId $stAfterUp.Pid

                    # Continue writing through the SAME live handle after PID handoff!
                    [BtrfsContractNative]::WriteLiveHandle($hLive, $c3, $true)
                    [BtrfsContractNative]::CloseLiveHandle($hLive)
                    $hLive = [IntPtr]::Zero

                    $expected = New-Object byte[] ($c1.Length + $c2.Length + $c3.Length)
                    [Buffer]::BlockCopy($c1, 0, $expected, 0, $c1.Length)
                    [Buffer]::BlockCopy($c2, 0, $expected, $c1.Length, $c2.Length)
                    [Buffer]::BlockCopy($c3, 0, $expected, $c1.Length + $c2.Length, $c3.Length)
                    $got = [BtrfsContractNative]::ReadPathBytes($livePath)
                    Assert-Condition (Test-BytesEqual $got $expected) "$($e.Name): live handle content mismatch across rollback+upgrade"

                    $m = Read-BtrfsMetricsSnapshot -MetricsFile $mnt.MetricsFile -WaitMs 1500
                    Assert-Condition ($m.config.profile -eq "hdd") "$($e.Name): expected profile=hdd after upgrade, got '$($m.config.profile)'"
                    Assert-Condition ($m.config.post_sb_sync -eq "on-flush") "$($e.Name): expected post_sb_sync=on-flush after upgrade, got '$($m.config.post_sb_sync)'"

                    $perEngine[$e.Name] = [pscustomobject]@{
                        old_pid          = $oldPid
                        new_pid          = $stAfterUp.Pid
                        rollback_ms      = $rb.ElapsedMs
                        upgrade_wall_ms  = $up.ElapsedMs
                        upgrade_out      = $up.StdOut
                        post_profile     = $m.config.profile
                        post_sb_sync     = $m.config.post_sb_sync
                    }
                } finally {
                    if ($hLive -ne [IntPtr]::Zero) { [BtrfsContractNative]::CloseLiveHandle($hLive) }
                    [void](Stop-BtrfsMount -Mount $mnt)
                }

                [void](Assert-CheckClean -Exe $e.Exe -ImagePath $vhdx -Context "$($e.Name) post-live-upgrade")
            }
            return $perEngine
        })
    }

    # 7. winfsp-cross-engine-upgrade
    if ($selected -contains "winfsp-cross-engine-upgrade") {
        $skipCross = ""
        if ($resolvedEngines.Count -lt 2) {
            $skipCross = "Requires at least 2 engines (only $($resolvedEngines.Count) supplied)"
        }
        [void](Invoke-ContractScenario -Report $report -Id "winfsp-cross-engine-upgrade" -NeedsWinFsp -RequireWinFsp:$RequireWinFsp -SkipReason $skipCross -Body {
            $dir = Join-Path $ws.Root "cross-engine-upgrade"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $vhdx = Join-Path $dir "ring.vhdx"
            $startEng = $resolvedEngines[0]
            [void](Invoke-BtrfsCommand -Exe $startEng.Exe -Arguments @("mkfs", "-vhdx", "-size", "128M", "-csum", "blake2", "-label", "xeng-ring", "-force", $vhdx))

            $mnt = Start-BtrfsMount -Exe $startEng.Exe -ImagePath $vhdx -Drive $driveLetter -WorkDir $dir -Profile "ssd" -Compress "zstd" -PostSbSync "always" -VolName "xeng-ring"
            $sharedPath = "$driveLetter\shared_multi_handle.bin"
            $auxPath = "$driveLetter\aux_handle.bin"
            $hA = [IntPtr]::Zero
            $hB = [IntPtr]::Zero
            $hAux = [IntPtr]::Zero
            try {
                # Open TWO live handles to the SAME file (refcount=2) plus an auxiliary live handle.
                $hA = [BtrfsContractNative]::OpenLiveHandle($sharedPath, $true)
                $hB = [BtrfsContractNative]::OpenLiveHandle($sharedPath, $false)
                $hAux = [BtrfsContractNative]::OpenLiveHandle($auxPath, $true)

                $segSize = 8192
                $expectedShared = New-Object System.Collections.Generic.List[byte]
                $expectedAux = New-Object System.Collections.Generic.List[byte]

                $initSeg = [System.Text.Encoding]::ASCII.GetBytes(("INIT_BY_" + $startEng.Name.PadRight(8, '_')) * ($segSize / 16))
                [BtrfsContractNative]::WriteLiveHandleAt($hA, 0, $initSeg, $true)
                $expectedShared.AddRange($initSeg)
                $readViaB = [BtrfsContractNative]::ReadLiveHandleAt($hB, 0, $segSize)
                Assert-Condition (Test-BytesEqual $readViaB $initSeg) "Initial multi-handle read via hB mismatch"

                $auxInit = [System.Text.Encoding]::ASCII.GetBytes("AUX_INIT_" + $startEng.Name + "`n")
                [BtrfsContractNative]::WriteLiveHandle($hAux, $auxInit, $true)
                $expectedAux.AddRange($auxInit)

                # Build closed ring: E0 -> E1 -> ... -> E(N-1) -> E0
                $ringTargets = @()
                for ($i = 1; $i -lt $resolvedEngines.Count; $i++) { $ringTargets += $resolvedEngines[$i] }
                $ringTargets += $resolvedEngines[0]

                $hops = New-Object System.Collections.Generic.List[object]
                $curEng = $startEng
                $curPid = $mnt.ActivePid
                $hopIdx = 0

                foreach ($nextEng in $ringTargets) {
                    $hopIdx++
                    $targetProfile = if (($hopIdx % 2) -eq 1) { "hdd" } else { "ssd" }
                    $targetPostSb = if (($hopIdx % 2) -eq 1) { "on-flush" } else { "always" }

                    $up = Invoke-BtrfsCommand -Exe $nextEng.Exe -Arguments @(
                        "upgrade", "-pipe", $mnt.ControlPipe,
                        "-exe", $nextEng.Exe,
                        "-profile", $targetProfile,
                        "-post-sb-sync", $targetPostSb
                    ) -TimeoutSec 45

                    $st = Get-BtrfsMountStatus -Exe $nextEng.Exe -ControlPipe $mnt.ControlPipe
                    Assert-Condition ($st.Ok -and $st.Pid -gt 0 -and $st.Pid -ne $curPid) "Hop $($curEng.Name)->$($nextEng.Name): PID did not advance ($curPid -> $($st.Pid))"
                    Register-BtrfsMountPid -Mount $mnt -ProcessId $st.Pid
                    $mnt.Exe = $nextEng.Exe

                    # Write via hA at next offset, read back via hB (both still open from before hop 1!), and append to hAux
                    $off = $expectedShared.Count
                    $hopTag = ("HOP{0}_{1}_TO_{2}" -f $hopIdx, $curEng.Name, $nextEng.Name).PadRight(16, '_').Substring(0, 16)
                    $seg = [System.Text.Encoding]::ASCII.GetBytes($hopTag * ($segSize / 16))
                    [BtrfsContractNative]::WriteLiveHandleAt($hA, $off, $seg, $true)
                    $expectedShared.AddRange($seg)

                    $verifyViaB = [BtrfsContractNative]::ReadLiveHandleAt($hB, $off, $segSize)
                    Assert-Condition (Test-BytesEqual $verifyViaB $seg) "Hop $($curEng.Name)->$($nextEng.Name): hB readback after hA write mismatch"

                    $auxSeg = [System.Text.Encoding]::ASCII.GetBytes("AUX_HOP_${hopIdx}_$($nextEng.Name)`n")
                    [BtrfsContractNative]::WriteLiveHandle($hAux, $auxSeg, $true)
                    $expectedAux.AddRange($auxSeg)

                    $m = Read-BtrfsMetricsSnapshot -MetricsFile $mnt.MetricsFile -WaitMs 1500
                    Assert-Condition ($m.config.profile -eq $targetProfile) "Hop $($curEng.Name)->$($nextEng.Name): expected profile=$targetProfile, got '$($m.config.profile)'"
                    Assert-Condition ($m.config.post_sb_sync -eq $targetPostSb) "Hop $($curEng.Name)->$($nextEng.Name): expected post_sb_sync=$targetPostSb, got '$($m.config.post_sb_sync)'"

                    $hops.Add([pscustomobject]@{
                        hop             = "$($curEng.Name)->$($nextEng.Name)"
                        old_pid         = $curPid
                        new_pid         = $st.Pid
                        upgrade_wall_ms = $up.ElapsedMs
                        profile         = $m.config.profile
                        post_sb_sync    = $m.config.post_sb_sync
                        upgrade_out     = $up.StdOut
                    })

                    $curEng = $nextEng
                    $curPid = $st.Pid
                }

                [BtrfsContractNative]::CloseLiveHandle($hA); $hA = [IntPtr]::Zero
                [BtrfsContractNative]::CloseLiveHandle($hB); $hB = [IntPtr]::Zero
                [BtrfsContractNative]::CloseLiveHandle($hAux); $hAux = [IntPtr]::Zero

                $finalShared = [BtrfsContractNative]::ReadPathBytes($sharedPath)
                $finalAux = [BtrfsContractNative]::ReadPathBytes($auxPath)
                Assert-Condition (Test-BytesEqual $finalShared $expectedShared.ToArray()) "Cross-engine ring final shared file mismatch"
                Assert-Condition (Test-BytesEqual $finalAux $expectedAux.ToArray()) "Cross-engine ring final aux file mismatch"
            } finally {
                if ($hA -ne [IntPtr]::Zero) { [BtrfsContractNative]::CloseLiveHandle($hA) }
                if ($hB -ne [IntPtr]::Zero) { [BtrfsContractNative]::CloseLiveHandle($hB) }
                if ($hAux -ne [IntPtr]::Zero) { [BtrfsContractNative]::CloseLiveHandle($hAux) }
                [void](Stop-BtrfsMount -Mount $mnt)
            }

            $checks = [ordered]@{}
            foreach ($e in $resolvedEngines) {
                $chk = Assert-CheckClean -Exe $e.Exe -ImagePath $vhdx -Context "cross-engine-ring checked by $($e.Name)"
                $checks[$e.Name] = $chk.ElapsedMs
            }

            return [pscustomobject]@{
                hops               = $hops.ToArray()
                post_unmount_check = $checks
            }
        })
    }
} finally {
    if (-not $KeepWorkspace) {
        Remove-ContractWorkspace -Path $ws.Root
    }
}

$finalReport = Export-ContractReport -Report $report -JsonOut $JsonOut
Write-Host ""
Write-Host ("=== Summary: total={0}, passed={1}, failed={2}, skipped={3} ===" -f `
    $finalReport.summary.total, $finalReport.summary.passed, $finalReport.summary.failed, $finalReport.summary.skipped)
if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
    Write-Host "JSON report written to: $JsonOut"
}

if ($finalReport.summary.failed -gt 0) {
    exit 1
}
exit 0
