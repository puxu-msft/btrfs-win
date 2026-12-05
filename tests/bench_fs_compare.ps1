param(
    [string[]]$Targets = @("ntfs", "refs", "refs_integrity", "refs_devdrive", "btrfs_go", "btrfs_go_zstd", "btrfs_zig", "btrfs_zig_zstd"),
    [string]$GoBinary = "",
    [string]$ZigBinary = "",
    [string]$CSharpBinary = "",
    [string]$OutDir = "",
    [string]$VmConfigPath = "",
    [string]$DriveLetter = "Z"
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $VmConfigPath) { $VmConfigPath = Join-Path $repoRoot "var\vm.json" }
if (-not (Test-Path $VmConfigPath)) { throw "VM config not found: $VmConfigPath" }
$cfg = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json

if (-not $OutDir) { $OutDir = Join-Path $repoRoot "tmp\bench-compare" }
New-Item -ItemType Directory -Force $OutDir | Out-Null

if (-not $GoBinary)     { $GoBinary     = Join-Path $repoRoot "go\bin\btrfs-win-go.exe" }
if (-not $ZigBinary)    { $ZigBinary    = Join-Path $repoRoot "zig\bin\btrfs-win-zig.exe" }
if (-not $CSharpBinary) { $CSharpBinary = Join-Path $repoRoot "csharp\bin\btrfs-win-csharp.exe" }

$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-i", $cfg.sshKey
)
$sshTarget = "$($cfg.user)@$($cfg.host)"
$remoteDir = "C:\Windows\Temp\btrfs-compare"
$remoteDirScp = $remoteDir.Replace("\", "/")

function Invoke-VmSsh([string]$Cmd) {
    & ssh @sshOpts $sshTarget $Cmd
    if ($LASTEXITCODE -ne 0) { throw "SSH failed (exit=$LASTEXITCODE): $Cmd" }
}
function Copy-ToVm([string]$LocalFile, [string]$RemoteName) {
    & scp @sshOpts $LocalFile "${sshTarget}:${remoteDirScp}/${RemoteName}"
    if ($LASTEXITCODE -ne 0) { throw "SCP upload failed for $LocalFile" }
}
function Copy-FromVm([string]$RemoteName, [string]$LocalFile) {
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/${RemoteName}" $LocalFile
    if ($LASTEXITCODE -ne 0) { throw "SCP download failed for $RemoteName" }
}

Write-Host "=== [Compare 1/3] Preparing remote workspace on $($cfg.vmName) ($($cfg.host)) ==="
Invoke-VmSsh "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""
Copy-ToVm (Join-Path $repoRoot "tests\vm_fs_compare_worker.ps1") "vm_fs_compare_worker.ps1"

$uploaded = @{}
foreach ($t in $Targets) {
    $bin = ""
    if ($t -like "btrfs_go*")     { $bin = $GoBinary }
    if ($t -like "btrfs_zig*")    { $bin = $ZigBinary }
    if ($t -like "btrfs_csharp*") { $bin = $CSharpBinary }
    if ($bin) {
        if (-not (Test-Path $bin)) { throw "Required binary for target '$t' not found: $bin" }
        $bName = (Get-Item $bin).Name
        if (-not $uploaded.ContainsKey($bName)) {
            Write-Host "=== Uploading $bName ($([Math]::Round((Get-Item $bin).Length/1MB,2)) MiB) ==="
            Copy-ToVm $bin $bName
            $uploaded[$bName] = "$remoteDir\$bName"
        }
    }
}

Write-Host "=== [Compare 2/3] Running targets: $($Targets -join ', ') ==="
$results = @()
foreach ($t in $Targets) {
    Write-Host ""
    Write-Host "---------------- Running target: $t ----------------"
    $remoteBin = ""
    if ($t -like "btrfs_go*")     { $remoteBin = $uploaded[(Get-Item $GoBinary).Name] }
    if ($t -like "btrfs_zig*")    { $remoteBin = $uploaded[(Get-Item $ZigBinary).Name] }
    if ($t -like "btrfs_csharp*") { $remoteBin = $uploaded[(Get-Item $CSharpBinary).Name] }

    $remoteJson = "$remoteDir\res_$t.json"
    $cmd = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$remoteDir\vm_fs_compare_worker.ps1`" " +
           "-Target $t -WorkDir `"$remoteDir`" -ResultJson `"$remoteJson`" -DriveLetter $DriveLetter"
    if ($remoteBin) {
        $cmd += " -BinaryPath `"$remoteBin`""
    }
    Invoke-VmSsh $cmd

    $localJson = Join-Path $OutDir "$t.json"
    Copy-FromVm "res_$t.json" $localJson
    $obj = Get-Content -Raw -Encoding UTF8 $localJson | ConvertFrom-Json
    $results += $obj
}

Write-Host ""
Write-Host "=== [Compare 3/3] Summary Table (saved to $OutDir) ==="
$rows = foreach ($r in $results) {
    $b = $r.benchmarks
    [PSCustomObject]@{
        Target       = $r.meta.target
        SeqW_MBs     = $b.seqWrite32MiB.mbPerSec
        ColdR_MBs    = $b.seqRead32MiBCold.mbPerSec
        CacheR_MBs   = $b.seqRead32MiBCached.mbPerSec
        DirR_MBs     = $b.seqRead32MiBDirect.mbPerSec
        RandR4K_Dir  = $b.randRead4KDirect.iops
        RandR4K_Cch  = $b.randRead4KCached.iops
        RandW4K      = $b.randWrite4K.iops
        Conc4T_Dir   = $b.concurrentRead4TDirect.mbPerSec
        MetaCreate   = $b.metadata500.createOpsPerSec
        Clone_ms     = $b.clone32MiB.elapsedMs
        Clone_Extra  = $b.clone32MiB.extraDiskBytes
        CompW_MBs    = $b.compressible32MiB.writeMbPerSec
        CompRatio    = $b.compressible32MiB.compressionRatio
    }
}
$rows | Format-Table -AutoSize
