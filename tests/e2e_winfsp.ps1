param(
    [Parameter(Mandatory=$true)][string]$Binary,
    [Parameter(Mandatory=$true)][string]$Name,
    [string]$VmConfigPath = "",
    [string]$MountPoint = "",
    [string]$Distro = "Ubuntu-24.04"
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $VmConfigPath) {
    $VmConfigPath = Join-Path $repoRoot "var\vm.json"
}
if (-not (Test-Path $VmConfigPath)) {
    throw "VM config not found at $VmConfigPath. Create var\vm.json with host, user, sshKey, remoteWorkDir, mountPoint."
}
$cfg = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json
if (-not $MountPoint) {
    $MountPoint = if ($cfg.mountPoint) { $cfg.mountPoint } else { "Z:" }
}

$binFull = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path $binFull)) {
    throw "Binary not found: $binFull"
}
$binInfo = Get-Item $binFull
$binName = $binInfo.Name

$fixturesDir = Join-Path $repoRoot "tests\fixtures"
$defaultImg    = Join-Path $fixturesDir "default_crc32c.img"
$compressedImg = Join-Path $fixturesDir "compressed.img"
$rwBaseImg     = Join-Path $fixturesDir "rw_base_default.img"
$manifestFile  = Join-Path $fixturesDir "manifest.json"
foreach ($f in @($defaultImg, $compressedImg, $rwBaseImg, $manifestFile)) {
    if (-not (Test-Path $f)) {
        throw "Missing golden fixture $f. Run tests\golden.ps1 -Action generate first."
    }
}

$localTmp = Join-Path $repoRoot "tmp\e2e-$Name"
New-Item -ItemType Directory -Force $localTmp | Out-Null

$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-i", $cfg.sshKey
)
$sshTarget = "$($cfg.user)@$($cfg.host)"
$remoteDir = $cfg.remoteWorkDir
$remoteDirScp = $remoteDir.Replace("\", "/")

function Invoke-VmSsh([string]$Cmd) {
    & ssh @sshOpts $sshTarget $Cmd
    if ($LASTEXITCODE -ne 0) {
        throw "SSH command failed (exit=$LASTEXITCODE): $Cmd"
    }
}

function Copy-ToVm([string]$LocalFile, [string]$RemoteName) {
    & scp @sshOpts $LocalFile "${sshTarget}:${remoteDirScp}/${RemoteName}"
    if ($LASTEXITCODE -ne 0) {
        throw "SCP upload failed for $LocalFile"
    }
}

function Copy-FromVm([string]$RemoteName, [string]$LocalFile) {
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/${RemoteName}" $LocalFile
    if ($LASTEXITCODE -ne 0) {
        throw "SCP download failed for $RemoteName"
    }
}

Write-Host "=== [1/4] Preparing remote directory on $($cfg.vmName) ($($cfg.host)) ==="
Invoke-VmSsh "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""

Write-Host "=== [2/4] Uploading $binName ($([Math]::Round($binInfo.Length / 1MB, 2)) MiB) and golden fixtures ==="
$workerLocal = Join-Path $repoRoot "tests\vm_e2e_worker.ps1"
Copy-ToVm $binFull       $binName
Copy-ToVm $workerLocal   "vm_e2e_worker.ps1"
Copy-ToVm $manifestFile  "manifest.json"
Copy-ToVm $defaultImg    "default_crc32c.img"
Copy-ToVm $compressedImg "compressed.img"
Copy-ToVm $rwBaseImg     "rw_work.img"

Write-Host "=== [3/4] Running live WinFsp mount E2E suites (A: RO default, B: RO compressed, C: RW full) ==="
$runCmd = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$remoteDir\vm_e2e_worker.ps1`" " +
    "-BinaryPath `"$remoteDir\$binName`" " +
    "-WorkDir `"$remoteDir`" " +
    "-DefaultImage `"$remoteDir\default_crc32c.img`" " +
    "-CompressedImage `"$remoteDir\compressed.img`" " +
    "-RwImage `"$remoteDir\rw_work.img`" " +
    "-ManifestPath `"$remoteDir\manifest.json`" " +
    "-ResultJson `"$remoteDir\result.json`" " +
    "-MountPoint `"$MountPoint`""
Invoke-VmSsh $runCmd

Write-Host "=== [4/4] Fetching modified image & verifying with WSL2 Linux btrfs check + kernel mount ==="
$localRwOut     = Join-Path $localTmp "rw_out.img"
$localResult    = Join-Path $localTmp "vm_result.json"
$localExpected  = Join-Path $localTmp "expected_manifest.json"
$localMetrics   = Join-Path $localTmp "metrics.json"

Copy-FromVm "rw_work.img" $localRwOut
Copy-FromVm "result.json" $localResult

$vmResult = Get-Content -Raw -Encoding UTF8 $localResult | ConvertFrom-Json
$expJson = $vmResult.expectedManifest | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($localExpected, $expJson, (New-Object System.Text.UTF8Encoding($false)))

$goldenPs1 = Join-Path $repoRoot "tests\golden.ps1"
& $goldenPs1 -Action verify -ImagePath $localRwOut -ManifestPath $localExpected -RwProbe -Distro $Distro
if ($LASTEXITCODE -ne 0) {
    throw "WSL2 Linux btrfs check / kernel mount verification FAILED!"
}

$summary = [ordered]@{
    implementation = $Name
    binaryName     = $binName
    binaryBytes    = $binInfo.Length
    binaryMiB      = [Math]::Round($binInfo.Length / 1MB, 2)
    vmName         = $cfg.vmName
    winfspVersion  = $cfg.winfspVersion
    suites         = $vmResult.suites
    linuxOracle    = "PASS (btrfs check --readonly --check-data-csum: 0 errors + RO SHA-256 + RW probe)"
    timestampUtc   = (Get-Date).ToUniversalTime().ToString("o")
}
[System.IO.File]::WriteAllText($localMetrics, ($summary | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

Write-Host ""
Write-Host "================ E2E METRICS SUMMARY ($Name) ================"
Write-Host "Binary:          $binName ($($summary.binaryBytes) bytes / $($summary.binaryMiB) MiB)"
Write-Host "RO default:      mount=$($vmResult.suites.ro_default.mountMs)ms, unmount=$($vmResult.suites.ro_default.unmountMs)ms, files=$($vmResult.suites.ro_default.filesChecked), dirs=$($vmResult.suites.ro_default.dirsChecked)"
Write-Host "RO compressed:   mount=$($vmResult.suites.ro_compressed.mountMs)ms, unmount=$($vmResult.suites.ro_compressed.unmountMs)ms, files=$($vmResult.suites.ro_compressed.filesChecked)"
Write-Host "RW default:      mount=$($vmResult.suites.rw_default.mountMs)ms, unmount=$($vmResult.suites.rw_default.unmountMs)ms, write2MiB=$($vmResult.suites.rw_default.writeMBPerSec) MB/s, read2MiB=$($vmResult.suites.rw_default.readMBPerSec) MB/s"
Write-Host "Linux Oracle:    $($summary.linuxOracle)"
Write-Host "Saved metrics:   $localMetrics"
Write-Host "============================================================="
