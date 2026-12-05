param(
    [Parameter(Mandatory=$true)][string]$BinaryPath,
    [Parameter(Mandatory=$true)][string]$WorkDir,
    [Parameter(Mandatory=$true)][string]$Disk1,
    [Parameter(Mandatory=$true)][string]$Disk2,
    [Parameter(Mandatory=$true)][int64]$CorruptDisk1Offset,
    [Parameter(Mandatory=$true)][string]$ExpectedPreSha256,
    [Parameter(Mandatory=$true)][string]$ResultJson,
    [string]$MountPoint = "Z:"
)

$ErrorActionPreference = "Stop"

function Get-BytesSha256([byte[]]$Data) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($Data)).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

function Start-BtrfsMount([string[]]$ExtraArgs, [string]$Tag) {
    $readyFile = Join-Path $WorkDir "raid_${Tag}_ready.txt"
    $stopFile  = Join-Path $WorkDir "raid_${Tag}_stop.txt"
    $stdoutLog = Join-Path $WorkDir "raid_${Tag}_stdout.log"
    $stderrLog = Join-Path $WorkDir "raid_${Tag}_stderr.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $stdoutLog, $stderrLog

    $devSpec = "$Disk1,$Disk2"
    $argList = @("mount") + $ExtraArgs + @("-ready-file", $readyFile, "-stop-file", $stopFile, $devSpec, $MountPoint)
    $proc = Start-Process -FilePath $BinaryPath -ArgumentList $argList `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -PassThru -NoNewWindow
    $null = $proc.Handle

    $driveRoot = "$MountPoint\"
    $ready = $false
    for ($i = 0; $i -lt 400; $i++) {
        if ($proc.HasExited) {
            $errTxt = if (Test-Path $stderrLog) { Get-Content -Raw $stderrLog } else { "" }
            throw "mount ($Tag) exited early (code=$($proc.ExitCode)): $errTxt"
        }
        if ((Test-Path $readyFile) -and (Test-Path $driveRoot)) {
            $ready = $true
            break
        }
        Start-Sleep -Milliseconds 50
    }
    if (-not $ready) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        throw "Timed out waiting for mount ($Tag) at $MountPoint"
    }
    return @{ Proc = $proc; StopFile = $stopFile; StderrLog = $stderrLog }
}

function Stop-BtrfsMount($Handle) {
    [System.IO.File]::WriteAllText($Handle.StopFile, "stop")
    $exited = $Handle.Proc.WaitForExit(15000)
    if (-not $exited) {
        Stop-Process -Id $Handle.Proc.Id -Force -ErrorAction SilentlyContinue
        throw "mount did not exit cleanly within 15s"
    }
    if ($Handle.Proc.ExitCode -ne 0) {
        $errTxt = if (Test-Path $Handle.StderrLog) { Get-Content -Raw $Handle.StderrLog } else { "" }
        throw "mount exited with non-zero code $($Handle.Proc.ExitCode): $errTxt"
    }
}

$driveRoot = "$MountPoint\"

# Phase 1: Mount 2-disk RAID1 with -discard, read pre-existing file, write new files + delete temp file.
$bigData = New-Object byte[] (512 * 1024)
$sha = [System.Security.Cryptography.SHA256]::Create()
for ($p = 0; $p -lt $bigData.Length; $p += 32) {
    $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("vm_raid1_big:$p"))
    [Array]::Copy($h, 0, $bigData, $p, 32)
}
$sha.Dispose()
$subText = [System.Text.Encoding]::UTF8.GetBytes("windows-raid1-multidev-ok`n")

$m1 = Start-BtrfsMount @("-discard") "p1"
try {
    $preRead = [System.IO.File]::ReadAllBytes((Join-Path $driveRoot "pre_heal.bin"))
    if ((Get-BytesSha256 $preRead) -ne $ExpectedPreSha256) {
        throw "Phase 1 pre_heal.bin SHA-256 mismatch before corruption"
    }

    $bigPath = Join-Path $driveRoot "win_raid_big.bin"
    $fs = [System.IO.File]::Open($bigPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    try {
        $fs.Write($bigData, 0, $bigData.Length)
        $fs.Flush($true)
    } finally {
        $fs.Dispose()
    }

    $subDir = Join-Path $driveRoot "win_dir"
    New-Item -ItemType Directory -Force -Path $subDir | Out-Null
    [System.IO.File]::WriteAllBytes((Join-Path $subDir "sub.txt"), $subText)

    # Create & delete a 256 KiB temp file to exercise online -discard on unmount/commit.
    $tmpPath = Join-Path $driveRoot "discard_tmp.bin"
    [System.IO.File]::WriteAllBytes($tmpPath, $bigData[0..262143])
    Remove-Item -Force $tmpPath
} finally {
    Stop-BtrfsMount $m1
}

# Phase 2: Corrupt pre_heal.bin's physical bytes on Disk 1 while unmounted!
$origSample = New-Object byte[] 128
$fsRaw = [System.IO.File]::Open($Disk1, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
try {
    $null = $fsRaw.Seek($CorruptDisk1Offset, [System.IO.SeekOrigin]::Begin)
    $null = $fsRaw.Read($origSample, 0, $origSample.Length)
    $corrupt = New-Object byte[] 128
    for ($i = 0; $i -lt $corrupt.Length; $i++) { $corrupt[$i] = $origSample[$i] -bxor 0xFF }
    $null = $fsRaw.Seek($CorruptDisk1Offset, [System.IO.SeekOrigin]::Begin)
    $fsRaw.Write($corrupt, 0, $corrupt.Length)
    $fsRaw.Flush($true)
} finally {
    $fsRaw.Dispose()
}

# Phase 3: Remount RW, read pre_heal.bin -> must transparently failover to Disk 2 AND self-heal Disk 1!
$m2 = Start-BtrfsMount @() "p2"
try {
    $healedRead = [System.IO.File]::ReadAllBytes((Join-Path $driveRoot "pre_heal.bin"))
    if ((Get-BytesSha256 $healedRead) -ne $ExpectedPreSha256) {
        throw "Phase 3 pre_heal.bin SHA-256 mismatch during RAID1 failover read"
    }
    $gotBig = [System.IO.File]::ReadAllBytes((Join-Path $driveRoot "win_raid_big.bin"))
    if ((Get-BytesSha256 $gotBig) -ne (Get-BytesSha256 $bigData)) {
        throw "Phase 3 win_raid_big.bin SHA-256 mismatch after remount"
    }
} finally {
    Stop-BtrfsMount $m2
}

# Verify raw bytes on Disk 1 at CorruptDisk1Offset were restored by read-time self-healing!
$afterSample = New-Object byte[] 128
$fsCheck = [System.IO.File]::Open($Disk1, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read)
try {
    $null = $fsCheck.Seek($CorruptDisk1Offset, [System.IO.SeekOrigin]::Begin)
    $null = $fsCheck.Read($afterSample, 0, $afterSample.Length)
} finally {
    $fsCheck.Dispose()
}
$selfHealed = $true
for ($i = 0; $i -lt $origSample.Length; $i++) {
    if ($afterSample[$i] -ne $origSample[$i]) {
        $selfHealed = $false
        break
    }
}
if (-not $selfHealed) {
    throw "Disk 1 corrupted bytes at offset $CorruptDisk1Offset were NOT self-healed on RW WinFsp read!"
}

$res = [ordered]@{
    preSha256    = $ExpectedPreSha256
    bigSha256    = (Get-BytesSha256 $bigData)
    subSha256    = (Get-BytesSha256 $subText)
    selfHealedOk = $selfHealed
}
[System.IO.File]::WriteAllText($ResultJson, ($res | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "VM_RAID1_WINFSP_SELFHEAL_PASS"
