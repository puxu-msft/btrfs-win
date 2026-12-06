param(
    [Parameter(Mandatory = $true)][string]$VmHost,
    [string]$VmUser = "Administrator",
    [Parameter(Mandatory = $true)][string]$SshKey,
    [string]$DriveLetter = "B",
    [int]$DiskNumber = -1,
    [string]$ExpectedDiskUniqueId = "",
    [string]$ExpectedVolumeLabel = "BTRFS_KM",
    [string]$ExpectedVolumeGuid = "",
    [string]$BuildDir = "",
    [string]$OutLog = ""
)

$ErrorActionPreference = "Stop"

$kernelDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $kernelDir
if (-not $BuildDir) { $BuildDir = Join-Path $repoRoot "tmp\kernel-devdrv\build" }
if (-not $OutLog)   { $OutLog   = Join-Path $repoRoot "tmp\kernel-devdrv\devdrv_experiment_report.txt" }

$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-i", $SshKey
)
$target = "${VmUser}@${VmHost}"

$remoteScriptLocal = Join-Path (Split-Path -Parent $OutLog) "remote_devdrv_exp.ps1"
New-Item -ItemType Directory -Force (Split-Path -Parent $OutLog) | Out-Null

$remotePs = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'

`$TargetDrive          = '${DriveLetter}'
`$ExplicitDiskNumber   = ${DiskNumber}
`$ExpectedDiskUid      = '${ExpectedDiskUniqueId}'
`$ExpectedVolLabel     = '${ExpectedVolumeLabel}'
`$ExpectedVolGuid      = '${ExpectedVolumeGuid}'

`$diskNumber           = -1
`$origDiskOffline      = `$true
`$volGuidBare          = ''
`$regKeyExistedBefore  = `$false
`$didModifyDevMode     = `$false
`$didTrustVolume       = `$false
`$didSetAllowedFilters = `$false
`$experimentError      = `$null

function ColdMount-Btrfs {
    param([int]`$DiskNum, [string]`$Letter)
    if (-not (Get-Disk -Number `$DiskNum).IsOffline) {
        Set-Disk -Number `$DiskNum -IsOffline `$true
        Start-Sleep -Milliseconds 700
    }
    Set-Disk -Number `$DiskNum -IsOffline `$false
    Start-Sleep -Milliseconds 700
    `$part = Get-Partition -DiskNumber `$DiskNum -PartitionNumber 1
    if (`$part.DriveLetter -ne `$Letter) {
        if (`$part.DriveLetter) {
            Remove-PartitionAccessPath -DiskNumber `$DiskNum -PartitionNumber 1 -AccessPath "`$(`$part.DriveLetter):\"
        }
        Set-Partition -DiskNumber `$DiskNum -PartitionNumber 1 -NewDriveLetter `$Letter
    }
    Start-Sleep -Milliseconds 600
    `$di = [System.IO.DriveInfo]::new(`$Letter)
    if (-not `$di.IsReady) { throw "Drive `${Letter}: is not ready after mount" }
    Write-Host "Mounted `${Letter}: IsReady=`$(`$di.IsReady) DriveFormat=`$(`$di.DriveFormat) Label=`$(`$di.VolumeLabel)"
    return `$di
}

try {
    Write-Host "================ [SETUP] Ensure btrfskm.sys running & load non-AV filter (FileInfo) ================"
    `$svc = Get-Service -Name btrfskm -ErrorAction SilentlyContinue
    if (-not `$svc -or `$svc.Status -ne 'Running') {
        Copy-Item -Force 'C:\btrfs-km\btrfskm.sys' 'C:\Windows\System32\drivers\btrfskm.sys'
        & sc.exe start btrfskm | Out-Host
        if (`$LASTEXITCODE -ne 0) { throw "sc start btrfskm failed: `$LASTEXITCODE" }
    }
    `$fi = Get-Item 'C:\Windows\System32\drivers\btrfskm.sys'
    Write-Host "DriverBytes=`$(`$fi.Length) Signature=`$((Get-AuthenticodeSignature `$fi.FullName).Status) ServiceState=`$((Get-Service btrfskm).Status)"
    & fltmc.exe load FileInfo 2>&1 | Out-Host
    Write-Host "--- Loaded filters ---"
    & fltmc.exe filters | Out-Host

    # Strictly identify target disk (fail closed on 0 or ambiguous matches)
    if (`$ExplicitDiskNumber -ge 0) {
        `$disk = Get-Disk -Number `$ExplicitDiskNumber
        if (-not `$disk) { throw "Explicit disk `$ExplicitDiskNumber not found" }
    } elseif (`$ExpectedDiskUid) {
        `$cands = @(Get-Disk | Where-Object { `$_.UniqueId -eq `$ExpectedDiskUid -and -not `$_.IsBoot -and -not `$_.IsSystem })
        if (`$cands.Count -ne 1) { throw "Expected exactly 1 disk matching UniqueId=`$ExpectedDiskUid, found `$(`$cands.Count)" }
        `$disk = `$cands[0]
    } else {
        `$cands = @(Get-Disk | Where-Object { `$_.Size -eq 268435456 -and `$_.PartitionStyle -eq 'GPT' -and -not `$_.IsBoot -and -not `$_.IsSystem })
        if (`$cands.Count -ne 1) { throw "Ambiguous or missing 256 MiB non-system GPT test disk (found `$(`$cands.Count)); pass -DiskNumber or -ExpectedDiskUniqueId" }
        `$disk = `$cands[0]
    }
    `$diskNumber = [int]`$disk.Number
    `$origDiskOffline = [bool]`$disk.IsOffline
    Write-Host "SelectedDisk: Number=`$diskNumber UniqueId=`$(`$disk.UniqueId) Size=`$(`$disk.Size) OrigIsOffline=`$origDiskOffline"

    Write-Host "`n================ [STAGE 0: Mode=0 Default OFF (Normal Btrfs) + Identity Binding] ================"
    if (-not (Get-Disk -Number `$diskNumber).IsOffline) { Set-Disk -Number `$diskNumber -IsOffline `$true; Start-Sleep -Milliseconds 600 }
    & C:\btrfs-km\btrfs_bench.exe setdevdrv 0 1 | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "setdevdrv 0 1 failed" }
    `$didModifyDevMode = `$true

    `$di0 = ColdMount-Btrfs -DiskNum `$diskNumber -Letter `$TargetDrive
    if (`$di0.DriveFormat -ne 'Btrfs') { throw "Target drive `${TargetDrive}: is not Btrfs (got `$(`$di0.DriveFormat))" }
    if (`$ExpectedVolLabel -and `$di0.VolumeLabel -ne `$ExpectedVolLabel) {
        throw "Target volume label mismatch: got '`$(`$di0.VolumeLabel)', expected '`$ExpectedVolLabel'"
    }

    `$volUniqueId = (Get-Volume -DriveLetter `$TargetDrive).UniqueId
    `$volGuidBare = (`$volUniqueId -replace '.*\{','' -replace '\}.*','')
    if (-not (`$volGuidBare -match '^[0-9a-fA-F-]{36}`$')) {
        throw "Could not resolve valid MountMgr VolumeGuid for `${TargetDrive}: (got '`$volUniqueId')"
    }
    if (`$ExpectedVolGuid -and (`$volGuidBare -ne `$ExpectedVolGuid.Trim('{}'))) {
        throw "VolumeGuid mismatch: got '`$volGuidBare', expected '`$ExpectedVolGuid'"
    }
    `$volRegPath = "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}"
    `$regKeyExistedBefore = Test-Path `$volRegPath
    Write-Host "VerifiedTargetVolume: UniqueId=`$volUniqueId RegKeyExistedBefore=`$regKeyExistedBefore"

    Write-Host "--- [0-1] Kernel security/lock/stream selftest + 511-file SHA-256 verify ---"
    & C:\btrfs-km\btrfs_bench.exe selftest "`${TargetDrive}:\" | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "btrfs_bench selftest failed" }
    & C:\btrfs-km\btrfs_bench.exe verify "`${TargetDrive}:\" 'C:\btrfs-km\manifest.json' | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "btrfs_bench verify failed" }

    Write-Host "--- [0-2] fltmc instances & fsutil devdrv query (Mode=0 Normal Btrfs) ---"
    & fltmc.exe instances | Out-Host
    & fsutil.exe devdrv query "`${TargetDrive}:" | Out-Host
    & C:\btrfs-km\btrfs_bench.exe diag | Out-Host
    & C:\btrfs-km\btrfs_bench.exe smallfiles "`${TargetDrive}:\" btrfskm_mode0_normal_pass1 5 | Out-Host

    Write-Host "`n================ [STAGE A1: Mode=1 (FileSystemName=Btrfs + DEV_VOLUME, Untrusted)] ================"
    Set-Disk -Number `$diskNumber -IsOffline `$true
    Start-Sleep -Milliseconds 700
    & C:\btrfs-km\btrfs_bench.exe setdevdrv 1 1 | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "setdevdrv 1 1 failed" }
    [void](ColdMount-Btrfs -DiskNum `$diskNumber -Letter `$TargetDrive)
    & C:\btrfs-km\btrfs_bench.exe diag | Out-Host
    & C:\btrfs-km\btrfs_bench.exe querypvs "`${TargetDrive}:" | Out-Host
    & fsutil.exe devdrv query "`${TargetDrive}:" | Out-Host
    & fltmc.exe instances | Out-Host

    Write-Host "`n================ [STAGE A2: Per-Volume fsutil devdrv trust + Cold Remount (No Global Trust Flag)] ================"
    & fsutil.exe devdrv trust "`${TargetDrive}:" | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "fsutil devdrv trust failed: `$LASTEXITCODE" }
    `$didTrustVolume = `$true
    & C:\btrfs-km\btrfs_bench.exe diag | Out-Host
    & reg.exe query "HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}" /s | Out-Host

    Write-Host "--- [A2-1] Cold remounting `${TargetDrive}: with Mode=1 (trust loaded strictly from per-volume registry) ---"
    Set-Disk -Number `$diskNumber -IsOffline `$true
    Start-Sleep -Milliseconds 700
    & C:\btrfs-km\btrfs_bench.exe setdevdrv 1 1 | Out-Host
    [void](ColdMount-Btrfs -DiskNum `$diskNumber -Letter `$TargetDrive)
    & C:\btrfs-km\btrfs_bench.exe diag | Out-Host
    & fsutil.exe devdrv query "`${TargetDrive}:" | Out-Host
    & fltmc.exe instances | Out-Host
    & C:\btrfs-km\btrfs_bench.exe smallfiles "`${TargetDrive}:\" btrfskm_mode1_devdrv_trusted_pass1 5 | Out-Host

    Write-Host "`n================ [STAGE A3: Per-Volume setFiltersAllowed / clearFiltersAllowed] ================"
    & fsutil.exe devdrv setFiltersAllowed /volume "`${TargetDrive}:" FileInfo | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "setFiltersAllowed failed: `$LASTEXITCODE" }
    `$didSetAllowedFilters = `$true
    [void](ColdMount-Btrfs -DiskNum `$diskNumber -Letter `$TargetDrive)
    & fsutil.exe devdrv query "`${TargetDrive}:" | Out-Host
    & fltmc.exe instances | Out-Host
    & fsutil.exe devdrv clearFiltersAllowed "`${TargetDrive}:" | Out-Host
    if (`$LASTEXITCODE -ne 0) { throw "clearFiltersAllowed failed: `$LASTEXITCODE" }
    `$didSetAllowedFilters = `$false
}
catch {
    `$experimentError = `$_
    Write-Host "EXPERIMENT_ERROR: `$(`$_.Exception.Message)"
}
finally {
    Write-Host "`n================ [FINALLY CLEANUP: Unconditional Exception-Safe Restoration] ================"
    `$cleanupFailures = @()
    `$ErrorActionPreference = 'Continue'

    if (`$diskNumber -ge 0 -and (`$didSetAllowedFilters -or `$didTrustVolume)) {
        try {
            if ((Get-Disk -Number `$diskNumber).IsOffline) {
                [void](ColdMount-Btrfs -DiskNum `$diskNumber -Letter `$TargetDrive)
            }
            if (`$didSetAllowedFilters) {
                & fsutil.exe devdrv clearFiltersAllowed "`${TargetDrive}:" 2>&1 | Out-Host
                if (`$LASTEXITCODE -ne 0) { `$cleanupFailures += "clearFiltersAllowed exit=`$LASTEXITCODE" }
            }
            if (`$didTrustVolume) {
                & fsutil.exe devdrv untrust "`${TargetDrive}:" 2>&1 | Out-Host
                if (`$LASTEXITCODE -ne 0) { `$cleanupFailures += "untrust exit=`$LASTEXITCODE" }
                & fsutil.exe devdrv query "`${TargetDrive}:" 2>&1 | Out-Host
            }
        } catch {
            `$cleanupFailures += "trust/filter restore failed: `$(`$_.Exception.Message)"
        }
    }

    if (`$diskNumber -ge 0) {
        try {
            if (-not (Get-Disk -Number `$diskNumber).IsOffline) {
                Set-Disk -Number `$diskNumber -IsOffline `$true -ErrorAction Stop
                Start-Sleep -Milliseconds 600
            }
        } catch {
            `$cleanupFailures += "disk offline before mode reset failed: `$(`$_.Exception.Message)"
        }
    }

    if (`$didModifyDevMode) {
        try {
            & C:\btrfs-km\btrfs_bench.exe setdevdrv 0 1 2>&1 | Out-Host
            if (`$LASTEXITCODE -ne 0) {
                `$cleanupFailures += "setdevdrv 0 1 exit=`$LASTEXITCODE"
            } else {
                `$diagLine = (& C:\btrfs-km\btrfs_bench.exe diag | Select-Object -First 1)
                Write-Host "PostCleanupDiag: `$diagLine"
                if (`$diagLine -notmatch 'mode=0\b') {
                    `$cleanupFailures += "driver did not restore to mode=0 (`$diagLine)"
                }
            }
        } catch {
            `$cleanupFailures += "setdevdrv reset failed: `$(`$_.Exception.Message)"
        }
    }

    if (`$volGuidBare -and (-not `$regKeyExistedBefore)) {
        try {
            `$volRegPath = "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}"
            if (Test-Path `$volRegPath) {
                Remove-Item -Path `$volRegPath -Recurse -Force -ErrorAction Stop
            }
            if (Test-Path `$volRegPath) {
                `$cleanupFailures += "registry key still exists: `$volRegPath"
            }
        } catch {
            `$cleanupFailures += "registry cleanup failed: `$(`$_.Exception.Message)"
        }
    }

    if (`$diskNumber -ge 0) {
        try {
            `$curOffline = [bool](Get-Disk -Number `$diskNumber).IsOffline
            if (`$curOffline -ne `$origDiskOffline) {
                Set-Disk -Number `$diskNumber -IsOffline `$origDiskOffline -ErrorAction Stop
                Start-Sleep -Milliseconds 500
            }
            Write-Host "DiskStateRestored: Number=`$diskNumber IsOffline=`$((Get-Disk -Number `$diskNumber).IsOffline) (expected `$origDiskOffline)"
        } catch {
            `$cleanupFailures += "disk original state restore failed: `$(`$_.Exception.Message)"
        }
    }

    `$bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    `$newDumps = @(Get-ChildItem 'C:\Windows\Minidump','C:\Windows\MEMORY.DMP' -ErrorAction SilentlyContinue | Where-Object { `$_.LastWriteTime -ge `$bootTime })
    `$sysErrs = @(Get-WinEvent -FilterHashtable @{ LogName='System'; StartTime=`$bootTime; Level=1,2 } -ErrorAction SilentlyContinue |
        Where-Object { `$_.ProviderName -match 'BugCheck|btrfskm|FltMgr|Ntfs|Disk|PartMgr' })
    Write-Host "HealthCheck: NewDumpCount=`$(`$newDumps.Count) KernelErrorEvents=`$(`$sysErrs.Count)"
    if (`$sysErrs.Count -gt 0) {
        `$sysErrs | Select-Object TimeCreated,ProviderName,Id,Message | Format-List | Out-String | Write-Host
    }

    if (`$cleanupFailures.Count -gt 0) {
        Write-Host "CLEANUP_FAILURES: `$(`$cleanupFailures -join '; ')"
        exit 2
    }
    if (`$experimentError -ne `$null) {
        throw `$experimentError
    }
}
"@

[System.IO.File]::WriteAllText($remoteScriptLocal, $remotePs, (New-Object System.Text.UTF8Encoding($false)))
& scp @sshOpts $remoteScriptLocal "${target}:C:/btrfs-km/remote_devdrv_exp.ps1"
if ($LASTEXITCODE -ne 0) { throw "SCP remote_devdrv_exp.ps1 failed" }

$output = & ssh @sshOpts $target "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\btrfs-km\remote_devdrv_exp.ps1"
$sshExit = $LASTEXITCODE
$text = ($output -join "`n")
[System.IO.File]::WriteAllText($OutLog, $text, (New-Object System.Text.UTF8Encoding($false)))
Write-Output $text
if ($sshExit -ne 0) {
    throw "Remote DevDrive experiment failed with exit code $sshExit"
}

