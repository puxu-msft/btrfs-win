param(
    [ValidateSet("btrfs", "ntfs", "memfs")]
    [string]$Mode = "btrfs",

    [string]$Binary = "",
    [string]$Name = "",
    [string]$OutDir = "",
    [string]$VmConfigPath = "",
    [string]$MountPoint = "",
    [string]$Distro = "Ubuntu-24.04",
    [string[]]$ExtraMountArgs = @(),
    [switch]$SkipUploadFixtures
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $VmConfigPath) {
    $VmConfigPath = Join-Path $repoRoot "var\vm.json"
}
if (-not (Test-Path $VmConfigPath)) {
    throw "VM config not found at $VmConfigPath."
}
$cfg = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json
if (-not $MountPoint) {
    $MountPoint = if ($cfg.mountPoint) { $cfg.mountPoint } else { "Z:" }
}

if (-not $Name) {
    $Name = $Mode
}
if (-not $OutDir) {
    $OutDir = Join-Path $repoRoot "tmp\bench-$Name"
}
New-Item -ItemType Directory -Force $OutDir | Out-Null

$binFull = ""
$binName = ""
$binBytes = 0
if ($Mode -eq "btrfs") {
    if (-not $Binary) { throw "-Binary is required when -Mode btrfs" }
    $binFull = [System.IO.Path]::GetFullPath($Binary)
    if (-not (Test-Path $binFull)) { throw "Binary not found: $binFull" }
    $fi = Get-Item $binFull
    $binName = $fi.Name
    $binBytes = $fi.Length
}

$fixturesDir = Join-Path $repoRoot "tests\fixtures"
$roFixture   = Join-Path $fixturesDir "bench_ro.img"
$rwFixture   = Join-Path $fixturesDir "bench_rw.img"
$manifestFix = Join-Path $fixturesDir "bench_manifest.json"
if ($Mode -eq "btrfs") {
    foreach ($f in @($roFixture, $rwFixture, $manifestFix)) {
        if (-not (Test-Path $f)) {
            throw "Missing benchmark fixture $f. Run tests\golden.ps1 -Action generate-bench first."
        }
    }
}

$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-i", $cfg.sshKey
)
$sshTarget = "$($cfg.user)@$($cfg.host)"
$remoteDir = "C:\Windows\Temp\btrfs-bench"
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

Write-Host "=== [1/4] Preparing remote benchmark workspace on $($cfg.vmName) ($($cfg.host)) ==="
Invoke-VmSsh "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""

Write-Host "=== [2/4] Uploading worker script and inputs (Mode=$Mode, Name=$Name) ==="
Copy-ToVm (Join-Path $repoRoot "tests\vm_bench_worker.ps1") "vm_bench_worker.ps1"

if ($Mode -eq "btrfs") {
    Copy-ToVm $binFull $binName
    if (-not $SkipUploadFixtures) {
        Copy-ToVm $manifestFix "bench_manifest.json"
        Copy-ToVm $roFixture   "bench_ro.img"
        Copy-ToVm $rwFixture   "bench_rw_base.img"
    }
    # Always start RW benchmark from a fresh copy of bench_rw_base.img on VM
    Invoke-VmSsh "powershell -NoProfile -NonInteractive -Command `"Copy-Item -Force '$remoteDir\bench_rw_base.img' '$remoteDir\bench_rw_work.img'`""
}

Write-Host "=== [3/4] Running benchmark workload on $($cfg.vmName) ==="
$extraArgStr = ""
if ($ExtraMountArgs.Count -gt 0) {
    $quoted = ($ExtraMountArgs | ForEach-Object { "'$_'" }) -join ","
    $extraArgStr = " -ExtraMountArgs @($quoted)"
}

$runCmd = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$remoteDir\vm_bench_worker.ps1`" " +
    "-Mode $Mode -WorkDir `"$remoteDir`" -ResultJson `"$remoteDir\bench_result.json`" -MountPoint `"$MountPoint`""
if ($Mode -eq "btrfs") {
    $runCmd += " -BinaryPath `"$remoteDir\$binName`" -RoImage `"$remoteDir\bench_ro.img`" -RwImage `"$remoteDir\bench_rw_work.img`" -BenchManifest `"$remoteDir\bench_manifest.json`"$extraArgStr"
}
Invoke-VmSsh $runCmd

Write-Host "=== [4/4] Fetching benchmark results ==="
$localResult = Join-Path $OutDir "bench.json"
Copy-FromVm "bench_result.json" $localResult
$benchObj = Get-Content -Raw -Encoding UTF8 $localResult | ConvertFrom-Json

$linuxOracle = "N/A"
if ($Mode -eq "btrfs") {
    $localRwOut = Join-Path $OutDir "bench_rw_out.img"
    Write-Host "=== Downloading bench_rw_work.img for WSL2 Linux btrfs check --readonly --check-data-csum ==="
    Copy-FromVm "bench_rw_work.img" $localRwOut
    $goldenPs1 = Join-Path $repoRoot "tests\golden.ps1"
    & $goldenPs1 -Action verify -ImagePath $localRwOut -RwProbe -Distro $Distro
    if ($LASTEXITCODE -ne 0) {
        throw "WSL2 Linux btrfs check FAILED after benchmark run for $Name!"
    }
    $linuxOracle = "PASS (btrfs check --readonly --check-data-csum: 0 errors + Linux RW probe)"
    # Remove large 256 MiB downloaded image once verified to keep tmp/ lean
    Remove-Item -Force -ErrorAction SilentlyContinue $localRwOut
}

$wrapped = [ordered]@{
    name          = $Name
    mode          = $Mode
    binaryName    = $binName
    binaryBytes   = $binBytes
    binaryMiB     = if ($binBytes -gt 0) { [Math]::Round($binBytes / 1MB, 2) } else { 0 }
    vmName        = $cfg.vmName
    vmHost        = $cfg.host
    winfspVersion = $cfg.winfspVersion
    linuxOracle   = $linuxOracle
    timestampUtc  = (Get-Date).ToUniversalTime().ToString("o")
    result        = $benchObj
}
[System.IO.File]::WriteAllText($localResult, ($wrapped | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))

$b = $benchObj.benchmarks
Write-Host ""
Write-Host "================ BENCHMARK SUMMARY ($Name / $Mode) ================"
if ($binBytes -gt 0) {
    Write-Host "Binary:              $binName ($binBytes bytes / $([Math]::Round($binBytes / 1MB, 2)) MiB)"
}
Write-Host "Seq Write 32 MiB:    $($b.seqWrite32MiB.mbPerSec) MB/s ($($b.seqWrite32MiB.elapsedMs) ms)"
if ($b.PSObject.Properties["seqRead32MiBCold"]) {
    Write-Host "Seq Read 32M Cold:   $($b.seqRead32MiBCold.mbPerSec) MB/s ($($b.seqRead32MiBCold.elapsedMs) ms)"
}
Write-Host "Seq Read 32M Direct: $($b.seqRead32MiBDirect.mbPerSec) MB/s ($($b.seqRead32MiBDirect.elapsedMs) ms)"
Write-Host "Seq Read 32M Cached: $($b.seqRead32MiBCached.mbPerSec) MB/s ($($b.seqRead32MiBCached.elapsedMs) ms)"
Write-Host "Rand Read 4K Direct: $($b.randRead4KDirect.iops) IOPS ($($b.randRead4KDirect.mbPerSec) MB/s)"
Write-Host "Rand Read 4K Cached: $($b.randRead4KCached.iops) IOPS ($($b.randRead4KCached.mbPerSec) MB/s)"
Write-Host "Rand Write 4K:       $($b.randWrite4K.iops) IOPS ($($b.randWrite4K.mbPerSec) MB/s)"
Write-Host "Metadata 500x1K:     create=$($b.metadata500.createOpsPerSec)/s enum=$($b.metadata500.enumStatOpsPerSec)/s read=$($b.metadata500.readOpsPerSec)/s del=$($b.metadata500.deleteOpsPerSec)/s"
Write-Host "Concurrent 4T Read:  $($b.concurrentRead4TDirect.mbPerSec) MB/s ($($b.concurrentRead4TDirect.elapsedMs) ms)"
if ($b.PSObject.Properties["compressedRead2MiB"]) {
    $c = $b.compressedRead2MiB
    Write-Host "Compressed 2M 64K:   zlib=$($c.zlib.mbPerSec) MB/s, zstd=$($c.zstd.mbPerSec) MB/s, lzo=$($c.lzo.mbPerSec) MB/s"
}
Write-Host "Linux Oracle:        $linuxOracle"
Write-Host "Saved JSON:          $localResult"
Write-Host "==================================================================="
