param(
    [Parameter(Mandatory = $true)][string]$VmHost,
    [string]$VmUser = "Administrator",
    [Parameter(Mandatory = $true)][string]$SshKey,
    [string]$DriveLetter = "B",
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
`$ErrorActionPreference = 'Continue'
`$ProgressPreference = 'SilentlyContinue'

Write-Host "================ [SETUP] Ensure btrfskm.sys running & load non-AV filter (FileInfo) ================"
`$svc = Get-Service -Name btrfskm -ErrorAction SilentlyContinue
if (-not `$svc -or `$svc.Status -ne 'Running') {
    Copy-Item -Force 'C:\btrfs-km\btrfskm.sys' 'C:\Windows\System32\drivers\btrfskm.sys'
    sc.exe start btrfskm | Out-Host
}
`$fi = Get-Item 'C:\Windows\System32\drivers\btrfskm.sys'
Write-Host "DriverBytes=`$(`$fi.Length) Signature=`$((Get-AuthenticodeSignature `$fi.FullName).Status) ServiceState=`$((Get-Service btrfskm).Status)"
fltmc load FileInfo 2>&1 | Out-Host
Write-Host "--- Loaded filters ---"
fltmc filters

`$disk = Get-Disk | Where-Object { `$_.Size -eq 268435456 -and `$_.PartitionStyle -eq 'GPT' } | Select-Object -First 1
if (-not `$disk) { throw "256 MiB GPT Btrfs test disk not found" }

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
    Write-Host "Mounted `${Letter}: IsReady=`$(`$di.IsReady) DriveFormat=`$(`$di.DriveFormat) Label=`$(`$di.VolumeLabel)"
}

Write-Host "`n================ [STAGE 0: Mode=0 Default OFF (Normal Btrfs)] ================"
if (-not (Get-Disk -Number `$disk.Number).IsOffline) { Set-Disk -Number `$disk.Number -IsOffline `$true; Start-Sleep -Milliseconds 600 }
& C:\btrfs-km\btrfs_bench.exe setdevdrv 0 0 1
ColdMount-Btrfs -DiskNum `$disk.Number -Letter '${DriveLetter}'
`$volUniqueId = (Get-Volume -DriveLetter '${DriveLetter}').UniqueId
`$volGuidBare = (`$volUniqueId -replace '.*\{','' -replace '\}.*','')
Write-Host "MountMgr Volume UniqueId=`$volUniqueId"
Write-Host "--- [0-1] fltmc instances (Mode=0 Normal Btrfs) ---"
fltmc instances
Write-Host "--- [0-2] fsutil devdrv query ${DriveLetter}: ---"
fsutil devdrv query ${DriveLetter}:
Write-Host "--- [0-3] Kernel Telemetry (Mode=0) ---"
& C:\btrfs-km\btrfs_bench.exe diag
Write-Host "--- [0-4] SmallFiles Benchmark Pass A (Mode=0 Normal Btrfs) ---"
& C:\btrfs-km\btrfs_bench.exe smallfiles ${DriveLetter}:\ btrfskm_mode0_normal_pass1 5

Write-Host "`n================ [STAGE A1: Mode=1 (FileSystemName=Btrfs + DEV_VOLUME, Untrusted)] ================"
Set-Disk -Number `$disk.Number -IsOffline `$true
Start-Sleep -Milliseconds 700
& C:\btrfs-km\btrfs_bench.exe setdevdrv 1 0 1
ColdMount-Btrfs -DiskNum `$disk.Number -Letter '${DriveLetter}'
Write-Host "--- [A1-1] Kernel Telemetry right after Mode=1 Untrusted mount ---"
& C:\btrfs-km\btrfs_bench.exe diag
Write-Host "--- [A1-2] User-mode querypvs ${DriveLetter}: ---"
& C:\btrfs-km\btrfs_bench.exe querypvs ${DriveLetter}:
Write-Host "--- [A1-3] fsutil fsinfo volumeinfo ${DriveLetter}: ---"
fsutil fsinfo volumeinfo ${DriveLetter}:
Write-Host "--- [A1-4] fsutil devdrv query ${DriveLetter}: (Untrusted) ---"
fsutil devdrv query ${DriveLetter}:
Write-Host "--- [A1-5] fltmc instances (Mode=1 Untrusted: filters should still attach) ---"
fltmc instances

Write-Host "`n================ [STAGE A2: fsutil devdrv trust ${DriveLetter}: + Cold Remount (FileSystemName=Btrfs)] ================"
fsutil devdrv trust ${DriveLetter}:
Write-Host "TRUST_EXIT=`$LASTEXITCODE"
Write-Host "--- [A2-1] Kernel Telemetry after fsutil devdrv trust ---"
& C:\btrfs-km\btrfs_bench.exe diag
Write-Host "--- [A2-2] Registry HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare} ---"
reg.exe query "HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}" /s 2>&1

Write-Host "--- [A2-3] Cold remounting ${DriveLetter}: to trigger FltMgr trusted DevDrive policy ---"
Set-Disk -Number `$disk.Number -IsOffline `$true
Start-Sleep -Milliseconds 700
# Reset telemetry only (keep Mode=1, Trusted=1 set by fsutil devdrv trust!)
& C:\btrfs-km\btrfs_bench.exe setdevdrv 1 1 1
ColdMount-Btrfs -DiskNum `$disk.Number -Letter '${DriveLetter}'
Write-Host "--- [A2-4] Kernel Telemetry after Trusted Btrfs DevDrive mount ---"
& C:\btrfs-km\btrfs_bench.exe diag
Write-Host "--- [A2-5] fsutil devdrv query ${DriveLetter}: (Trusted Btrfs DevDrive) ---"
fsutil devdrv query ${DriveLetter}:
Write-Host "QUERY_EXIT=`$LASTEXITCODE"
Write-Host "--- [A2-6] fltmc volumes & fltmc instances (Trusted Btrfs DevDrive) ---"
fltmc volumes
fltmc instances
Write-Host "--- [A2-7] SmallFiles Benchmark Pass B (Mode=1 Trusted Btrfs DevDrive) ---"
& C:\btrfs-km\btrfs_bench.exe smallfiles ${DriveLetter}:\ btrfskm_mode1_devdrv_trusted_pass1 5

Write-Host "`n================ [STAGE A3: Per-Volume setFiltersAllowed /volume ${DriveLetter}: FileInfo] ================"
fsutil devdrv setFiltersAllowed /volume ${DriveLetter}: FileInfo
Write-Host "SET_FILTERS_EXIT=`$LASTEXITCODE"
reg.exe query "HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}" /s 2>&1
ColdMount-Btrfs -DiskNum `$disk.Number -Letter '${DriveLetter}'
Write-Host "--- [A3-1] fsutil devdrv query ${DriveLetter}: (with FileInfo allowed) ---"
fsutil devdrv query ${DriveLetter}:
Write-Host "--- [A3-2] fltmc instances (FileInfo should attach per allowlist) ---"
fltmc instances
fsutil devdrv clearFiltersAllowed ${DriveLetter}:
Write-Host "CLEAR_FILTERS_EXIT=`$LASTEXITCODE"
reg.exe query "HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}" /s 2>&1

Write-Host "`n================ [STAGE A4: Clean A/B/A/B SmallFiles Comparison (FileInfo attached vs stripped)] ================"
Set-Disk -Number `$disk.Number -IsOffline `$true
Start-Sleep -Milliseconds 700
& C:\btrfs-km\btrfs_bench.exe setdevdrv 0 0 1
ColdMount-Btrfs -DiskNum `$disk.Number -Letter '${DriveLetter}'
Write-Host "--- [A4-1] Normal Btrfs instances on ${DriveLetter}: ---"
fltmc instances | Select-String " ${DriveLetter}: "
& C:\btrfs-km\btrfs_bench.exe smallfiles ${DriveLetter}:\ btrfskm_mode0_normal_pass2 10

Set-Disk -Number `$disk.Number -IsOffline `$true
Start-Sleep -Milliseconds 700
& C:\btrfs-km\btrfs_bench.exe setdevdrv 1 1 1
ColdMount-Btrfs -DiskNum `$disk.Number -Letter '${DriveLetter}'
Write-Host "--- [A4-2] Trusted Btrfs DevDrive instances on ${DriveLetter}: ---"
fltmc instances | Select-String " ${DriveLetter}: "
& C:\btrfs-km\btrfs_bench.exe smallfiles ${DriveLetter}:\ btrfskm_mode1_devdrv_trusted_pass2 10

Write-Host "--- [A4-3] Check Defender Operational events for DevDrive / performance mode ---"
Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' -MaxEvents 15 -ErrorAction SilentlyContinue |
    Select-Object TimeCreated,Id,LevelDisplayName,Message | Format-List | Out-String | Write-Host

Write-Host "`n================ [STAGE CLEANUP: Untrust, restore default Mode=0, clean registry, check dumps/logs] ================"
fsutil devdrv untrust ${DriveLetter}:
Write-Host "UNTRUST_EXIT=`$LASTEXITCODE"
fsutil devdrv query ${DriveLetter}:
Set-Disk -Number `$disk.Number -IsOffline `$true
Start-Sleep -Milliseconds 600
& C:\btrfs-km\btrfs_bench.exe setdevdrv 0 0 1
Remove-Item -Path "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{`$volGuidBare}" -Force -ErrorAction SilentlyContinue
Write-Host "Remaining FileSystemVolumes entries:"
reg.exe query "HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes" /s 2>&1

`$bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
`$newDumps = @(Get-ChildItem 'C:\Windows\Minidump','C:\Windows\MEMORY.DMP' -ErrorAction SilentlyContinue | Where-Object { `$_.LastWriteTime -ge `$bootTime })
`$sysErrs = @(Get-WinEvent -FilterHashtable @{ LogName='System'; StartTime=`$bootTime; Level=1,2 } -ErrorAction SilentlyContinue |
    Where-Object { `$_.ProviderName -match 'BugCheck|btrfskm|FltMgr|Ntfs|Disk|PartMgr' })
Write-Host "HealthCheck: NewDumpCount=`$(`$newDumps.Count) KernelErrorEvents=`$(`$sysErrs.Count)"
if (`$sysErrs.Count -gt 0) {
    `$sysErrs | Select-Object TimeCreated,ProviderName,Id,Message | Format-List | Out-String | Write-Host
}
"@

[System.IO.File]::WriteAllText($remoteScriptLocal, $remotePs, (New-Object System.Text.UTF8Encoding($false)))
& scp @sshOpts $remoteScriptLocal "${target}:C:/btrfs-km/remote_devdrv_exp.ps1"
if ($LASTEXITCODE -ne 0) { throw "SCP remote_devdrv_exp.ps1 failed" }

$output = & ssh @sshOpts $target "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\btrfs-km\remote_devdrv_exp.ps1"
$text = ($output -join "`n")
[System.IO.File]::WriteAllText($OutLog, $text, (New-Object System.Text.UTF8Encoding($false)))
Write-Output $text
