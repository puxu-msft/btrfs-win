param(
    [Parameter(Mandatory = $true)][string]$VmHost,
    [string]$VmUser = "Administrator",
    [Parameter(Mandatory = $true)][string]$SshKey,
    [string]$DriveLetter = "B",
    [string]$BuildDir = "",
    [string]$ManifestPath = "",
    [string]$ResultJson = ""
)

$ErrorActionPreference = "Stop"

$kernelDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $kernelDir
if (-not $BuildDir) { $BuildDir = Join-Path $repoRoot "tmp\kernel-spike\build" }
if (-not $ManifestPath) { $ManifestPath = Join-Path $repoRoot "tmp\kernel-spike\manifest.json" }
if (-not $ResultJson) { $ResultJson = Join-Path $repoRoot "tmp\kernel-spike\kernel_bench_result.json" }

$sysFile = Join-Path $BuildDir "btrfskm.sys"
$cerFile = Join-Path $BuildDir "btrfskm_test.cer"
$benchExe = Join-Path $BuildDir "btrfs_bench.exe"

foreach ($f in @($sysFile, $cerFile, $benchExe, $ManifestPath)) {
    if (-not (Test-Path $f)) { throw "Required artifact missing: $f" }
}

$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-i", $SshKey
)
$target = "${VmUser}@${VmHost}"
$remoteDir = "C:\btrfs-km"
$remoteScp = "C:/btrfs-km"

function Invoke-Remote([string]$PsCommand) {
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($PsCommand))
    $out = & ssh @sshOpts $target "powershell -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $encoded"
    if ($LASTEXITCODE -ne 0) {
        throw "Remote PowerShell failed (exit=$LASTEXITCODE)`nOutput:`n$($out -join "`n")"
    }
    return $out
}

Write-Host "=== [1/5] Uploading btrfskm.sys, test cert, btrfs_bench.exe, and manifest to $VmHost ==="
Invoke-Remote "New-Item -ItemType Directory -Force '$remoteDir' | Out-Null" | Out-Null
& scp @sshOpts $sysFile $cerFile $benchExe $ManifestPath "${target}:${remoteScp}/"
if ($LASTEXITCODE -ne 0) { throw "SCP upload failed" }

Write-Host "=== [2/5] Installing test cert, registering & starting btrfskm.sys, and mounting ${DriveLetter}: ==="
$mountScript = @"
`$ErrorActionPreference = 'Stop'
# Stop any prior instance cleanly
`$oldSvc = Get-Service -Name btrfskm -ErrorAction SilentlyContinue
if (`$oldSvc) {
    `$ErrorActionPreference = 'Continue'
    if (`$oldSvc.Status -eq 'Running') {
        & '$remoteDir\btrfs_bench.exe' dismount '${DriveLetter}:' 2>`$null | Out-Null
        `$d0 = Get-Disk | Where-Object { `$_.Size -eq 268435456 -and `$_.PartitionStyle -eq 'GPT' } | Select-Object -First 1
        if (`$d0 -and -not `$d0.IsOffline) { Set-Disk -Number `$d0.Number -IsOffline `$true }
        Start-Sleep -Milliseconds 500
        & '$remoteDir\btrfs_bench.exe' unregister 2>`$null | Out-Null
        & sc.exe stop btrfskm 2>`$null | Out-Null
        Start-Sleep -Milliseconds 500
    }
    & sc.exe delete btrfskm 2>`$null | Out-Null
    Start-Sleep -Milliseconds 500
    `$ErrorActionPreference = 'Stop'
}

& certutil.exe -addstore -f Root '$remoteDir\btrfskm_test.cer' | Out-Null
if (`$LASTEXITCODE -ne 0) { throw "certutil Root failed: `$LASTEXITCODE" }
& certutil.exe -addstore -f TrustedPublisher '$remoteDir\btrfskm_test.cer' | Out-Null
if (`$LASTEXITCODE -ne 0) { throw "certutil TrustedPublisher failed: `$LASTEXITCODE" }

`$sig = Get-AuthenticodeSignature '$remoteDir\btrfskm.sys'
Write-Host "SignatureStatus=`$(`$sig.Status)"
if (`$sig.Status -ne 'Valid') { throw "Driver signature invalid: `$(`$sig.Status) - `$(`$sig.StatusMessage)" }

Copy-Item -Force '$remoteDir\btrfskm.sys' 'C:\Windows\System32\drivers\btrfskm.sys'
& sc.exe create btrfskm type= filesys start= demand binPath= system32\drivers\btrfskm.sys | Out-Host
if (`$LASTEXITCODE -ne 0) { throw "sc create failed" }
& sc.exe start btrfskm | Out-Host
if (`$LASTEXITCODE -ne 0) { throw "sc start failed" }

Write-Host "StatusBeforeMount: `$(& '$remoteDir\btrfs_bench.exe' status)"

`$disk = Get-Disk | Where-Object { `$_.Size -eq 268435456 -and `$_.PartitionStyle -eq 'GPT' } | Select-Object -First 1
if (-not `$disk) { throw "256 MiB GPT Btrfs test disk not found inside VM" }
if (`$disk.IsOffline) { Set-Disk -Number `$disk.Number -IsOffline `$false }
Start-Sleep -Milliseconds 500

`$part = Get-Partition -DiskNumber `$disk.Number -PartitionNumber 1
if (`$part.DriveLetter -ne '${DriveLetter}') {
    if (`$part.DriveLetter) {
        Remove-PartitionAccessPath -DiskNumber `$disk.Number -PartitionNumber 1 -AccessPath "`$(`$part.DriveLetter):\"
    }
    Set-Partition -DiskNumber `$disk.Number -PartitionNumber 1 -NewDriveLetter '${DriveLetter}'
}
Start-Sleep -Milliseconds 500

# Trigger mount and query DriveInfo
`$di = [System.IO.DriveInfo]::new('${DriveLetter}')
Write-Host "DriveReady=`$(`$di.IsReady) DriveFormat=`$(`$di.DriveFormat) VolumeLabel=`$(`$di.VolumeLabel) TotalSize=`$(`$di.TotalSize) FreeSpace=`$(`$di.TotalFreeSpace)"
if (`$di.DriveFormat -ne 'Btrfs') { throw "Expected DriveFormat=Btrfs, got `$(`$di.DriveFormat)" }
Write-Host "StatusAfterMount: `$(& '$remoteDir\btrfs_bench.exe' status)"
"@
(Invoke-Remote $mountScript) | ForEach-Object { Write-Host $_ }

Write-Host "=== [3/5] Running full SHA-256 (511 files) + functional verification on ${DriveLetter}:\ ==="
$verifyOut = Invoke-Remote "& '$remoteDir\btrfs_bench.exe' verify '${DriveLetter}:\' '$remoteDir\manifest.json'"
$verifyJson = ($verifyOut | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)
Write-Host "Verify: $verifyJson"
$verifyObj = $verifyJson | ConvertFrom-Json
if ($verifyObj.fileFailures -ne 0 -or $verifyObj.extraFailures -ne 0 -or $verifyObj.driveFormat -ne "Btrfs") {
    throw "Verification failed: $verifyJson"
}

Write-Host "=== [4/5] Running kernel FSD benchmark (${DriveLetter}:\) and local NTFS baseline (C:\btrfs-ntfs-baseline) ==="
$benchKmOut = Invoke-Remote "& '$remoteDir\btrfs_bench.exe' bench '${DriveLetter}:\' btrfskm_kernel"
$benchKmJson = ($benchKmOut -join "`n").Trim()
Write-Host $benchKmJson
$benchKmObj = $benchKmJson | ConvertFrom-Json

$ntfsSetup = @"
`$ErrorActionPreference = 'Stop'
`$dst = 'C:\btrfs-ntfs-baseline'
if (Test-Path `$dst) { Remove-Item -Recurse -Force `$dst }
New-Item -ItemType Directory -Force `$dst | Out-Null
Copy-Item -Recurse -Force '${DriveLetter}:\*' `$dst
# Clear readonly attribute on NTFS baseline copy so cleanup is trivial
Get-ChildItem -Recurse -Force `$dst | ForEach-Object { `$_.Attributes = `$_.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly) }
& '$remoteDir\btrfs_bench.exe' bench `$dst ntfs_local_ws25_1
"@
$benchNtfsOut = Invoke-Remote $ntfsSetup
$benchNtfsJson = ($benchNtfsOut -join "`n").Trim()
Write-Host $benchNtfsJson
$benchNtfsObj = $benchNtfsJson | ConvertFrom-Json

Write-Host "=== [5/5] Verifying clean dismount, driver unload, zero BSOD/dumps, and clean event logs ==="
$unloadScript = @"
`$ErrorActionPreference = 'Stop'
if (Test-Path 'C:\btrfs-ntfs-baseline') { Remove-Item -Recurse -Force 'C:\btrfs-ntfs-baseline' }

`$disk = Get-Disk | Where-Object { `$_.Size -eq 268435456 -and `$_.PartitionStyle -eq 'GPT' } | Select-Object -First 1
Write-Host "RawDiskBtrfs: `$(& '$remoteDir\btrfs_bench.exe' rawbench `"\\.\PhysicalDrive`$(`$disk.Number)`" 32)"
`$sysDisk = Get-Disk | Where-Object { `$_.IsBoot } | Select-Object -First 1
if (`$sysDisk) {
    Write-Host "RawDiskSystem: `$(& '$remoteDir\btrfs_bench.exe' rawbench `"\\.\PhysicalDrive`$(`$sysDisk.Number)`" 64)"
}
Set-Disk -Number `$disk.Number -IsOffline `$true
Start-Sleep -Milliseconds 800

`$stAfterDismount = & '$remoteDir\btrfs_bench.exe' status
Write-Host "StatusAfterDismount: `$stAfterDismount"

& '$remoteDir\btrfs_bench.exe' unregister | Out-Host
Start-Sleep -Milliseconds 300
Write-Host "StatusAfterUnregister: `$(& '$remoteDir\btrfs_bench.exe' status)"
& sc.exe stop btrfskm | Out-Host
for (`$w = 0; `$w -lt 10; `$w++) {
    Start-Sleep -Milliseconds 500
    `$svc = Get-Service -Name btrfskm
    if (`$svc.Status -eq 'Stopped') { break }
}
Write-Host "ServiceStateAfterStop=`$(`$svc.Status)"

`$bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
`$newDumps = @(Get-ChildItem 'C:\Windows\Minidump','C:\Windows\MEMORY.DMP' -ErrorAction SilentlyContinue | Where-Object { `$_.LastWriteTime -ge `$bootTime })
`$sysErrs = @(Get-WinEvent -FilterHashtable @{ LogName='System'; StartTime=`$bootTime; Level=1,2 } -ErrorAction SilentlyContinue |
    Where-Object { `$_.ProviderName -match 'BugCheck|btrfskm|Ntfs|Disk|PartMgr' })
Write-Host "NewDumpCount=`$(`$newDumps.Count) KernelErrorEvents=`$(`$sysErrs.Count)"
if (`$sysErrs.Count -gt 0) {
    `$sysErrs | Select-Object TimeCreated,ProviderName,Id,Message | Format-List | Out-String | Write-Host
}
if (`$svc.Status -ne 'Stopped') {
    Write-Host "NOTE: Driver service state is `$(`$svc.Status) (diagnostic above)."
}
"@
$unloadOut = Invoke-Remote $unloadScript
$unloadOut | ForEach-Object { Write-Host $_ }

$combined = [ordered]@{
    vmHost      = $VmHost
    timestamp   = (Get-Date).ToUniversalTime().ToString("o")
    driverBytes = (Get-Item $sysFile).Length
    verify      = $verifyObj
    btrfskm     = $benchKmObj
    ntfsLocal   = $benchNtfsObj
    unloadLog   = ($unloadOut -join "`n")
}
[System.IO.File]::WriteAllText($ResultJson, ($combined | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "`nSaved full benchmark report to: $ResultJson"
