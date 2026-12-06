param(
    [Parameter(Mandatory = $true)][string]$Binary,
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$VmConfigPath = "",
    [string]$DriveLetter = "Z",
    [switch]$SkipVm
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Binary = (Resolve-Path $Binary).Path
if (-not $VmConfigPath) { $VmConfigPath = Join-Path $repoRoot "var\vm.json" }

$workRoot = Join-Path $repoRoot ("tmp\phase9-$Name")
if (Test-Path $workRoot) { Remove-Item -Recurse -Force $workRoot }
New-Item -ItemType Directory -Force $workRoot | Out-Null

function To-WslPath([string]$WinPath) {
    $full = [IO.Path]::GetFullPath($WinPath).Replace('\', '/')
    if ($full -match '^([A-Za-z]):(.*)$') {
        return "/mnt/$($Matches[1].ToLower())$($Matches[2])"
    }
    return $full
}

function Invoke-WslBash([string]$Script) {
    $out = $Script | & wsl -d Ubuntu-24.04 -u root -- bash -c "tr -d '\r' | bash -s" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "WSL2 bash failed (exit=$LASTEXITCODE):`n$($out -join "`n")"
    }
    return ($out -join "`n")
}

function Invoke-Cli([string[]]$CliArgs, [switch]$AllowFail) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = (& $Binary @CliArgs 2>&1) | ForEach-Object { "$_" }
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $joined = $out -join "`n"
    if (-not $AllowFail -and $rc -ne 0) {
        throw "CLI failed (exit=$rc): $Binary $($CliArgs -join ' ')`n$joined"
    }
    return @{ ExitCode = $rc; Output = $joined }
}

Write-Host "================================================================="
Write-Host "Phase 9 Full WinFsp 2.2 + Partition Slicing Suite: $Name ($Binary)"
Write-Host "================================================================="

# =====================================================================
# 1/2: Offline GPT Partition Table Scan + -part 2 + Auto-Detect + WSL2 losetup -P Oracle
# =====================================================================
Write-Host "`n=== [Phase 9 1/2] GPT Partition Slicing (-part 2 & auto-detect) + WSL2 losetup -P ==="
$gptImg = Join-Path $workRoot "p9_gpt.img"
$wslGptImg = To-WslPath $gptImg

$createGptScript = @"
set -euo pipefail
truncate -s 200M '$wslGptImg'
sfdisk -q '$wslGptImg' << 'EOF'
label: gpt
size=16M, name="other_part"
size=160M, name="btrfs_main"
EOF
LOOP=`$(losetup -fP --show '$wslGptImg')
cleanup() {
    umount /tmp/p9_gpt_mnt 2>/dev/null || true
    losetup -d "`$LOOP" 2>/dev/null || true
}
trap cleanup EXIT
udevadm settle 2>/dev/null || sleep 0.3
mkfs.btrfs -q -L GPT_P9 "`${LOOP}p2"
mkdir -p /tmp/p9_gpt_mnt
mount -t btrfs "`${LOOP}p2" /tmp/p9_gpt_mnt
printf 'hello-from-gpt-part2\n' > /tmp/p9_gpt_mnt/gpt_seed.txt
sync
umount /tmp/p9_gpt_mnt
"@
$null = Invoke-WslBash $createGptScript

$rParts = Invoke-Cli @("inspect", "-partitions", $gptImg)
Write-Host $rParts.Output.Trim()
if ($rParts.Output -notmatch '(?i)gpt' -or $rParts.Output -notmatch '(?i)btrfs' -or $rParts.Output -notmatch 'GPT_P9') {
    throw "inspect -partitions output missing expected GPT / Btrfs / GPT_P9 markers:`n$($rParts.Output)"
}

# Explicit -part 2 read
$rCatExplicit = Invoke-Cli @("cat", "-part", "2", $gptImg, "/gpt_seed.txt")
if ($rCatExplicit.Output.Trim() -ne "hello-from-gpt-part2") {
    throw "cat -part 2 mismatch: '$($rCatExplicit.Output)'"
}

# Auto-detect single Btrfs partition (no -part flag)
$rCatAuto = Invoke-Cli @("cat", $gptImg, "/gpt_seed.txt")
if ($rCatAuto.Output.Trim() -ne "hello-from-gpt-part2") {
    throw "cat auto-detect partition mismatch: '$($rCatAuto.Output)'"
}

# Write new file to partition 2 via -part 2 & offline check -data
$winPayloadFile = Join-Path $workRoot "from_win.txt"
[IO.File]::WriteAllText($winPayloadFile, "written-into-gpt-part2`n")
$null = Invoke-Cli @("write", "-part", "2", $gptImg, "/from_win.txt", $winPayloadFile)
$rChkPart = Invoke-Cli @("check", "-data", "-part", "2", $gptImg)
Write-Host "  GPT part 2 check: $($rChkPart.Output.Trim())"
if ($rChkPart.Output -notmatch 'remaining=0') {
    throw "check -part 2 reported remaining errors:`n$($rChkPart.Output)"
}

# Verify partition 2 in WSL2 via losetup -P + btrfs check --readonly --check-data-csum + kernel mount
$verifyGptScript = @"
set -euo pipefail
LOOP=`$(losetup -fP --show '$wslGptImg')
cleanup() {
    umount /tmp/p9_gpt_verify 2>/dev/null || true
    losetup -d "`$LOOP" 2>/dev/null || true
}
trap cleanup EXIT
udevadm settle 2>/dev/null || sleep 0.3
btrfs check --readonly --check-data-csum "`${LOOP}p2"
mkdir -p /tmp/p9_gpt_verify
mount -t btrfs -o ro "`${LOOP}p2" /tmp/p9_gpt_verify
test "`$(cat /tmp/p9_gpt_verify/from_win.txt)" = "written-into-gpt-part2"
echo "WSL2_GPT_ORACLE_OK"
"@
$vGptOut = Invoke-WslBash $verifyGptScript
if ($vGptOut -notmatch 'WSL2_GPT_ORACLE_OK') { throw "WSL2 GPT verification failed:`n$vGptOut" }
Write-Host "  [PASS 1/2] GPT partition slicing (-part 2 & auto-detect) + WSL2 losetup -P verified!"

# =====================================================================
# 2/2: Live vs-ws25-2 WinFsp 2.2 Full Capabilities + WSL2 Oracle
# =====================================================================
if ($SkipVm) {
    Write-Host "`n[SKIP] -SkipVm specified; skipping live vs-ws25-2 WinFsp 2.2 pass."
    Write-Host "PHASE 9 ACCEPTANCE (OFFLINE): ALL PASS ($Name)"
    exit 0
}

Write-Host "`n=== [Phase 9 2/2] Live vs-ws25-2 WinFsp 2.2 Full Capabilities ==="
if (-not (Test-Path $VmConfigPath)) {
    throw "VM config not found at $VmConfigPath"
}
$vm = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json
$sshKey  = $vm.sshKey
$sshUser = $vm.user
$sshHost = $vm.host
$sshOpts = @("-i", $sshKey, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null")

# Seed p9_live.img in WSL2 with symlinks, @work subvolume, and baseline files
$liveImg = Join-Path $workRoot "p9_live.img"
$wslLiveImg = To-WslPath $liveImg
$seedLiveScript = @"
set -euo pipefail
truncate -s 256M '$wslLiveImg'
mkfs.btrfs -q -L P9_INIT '$wslLiveImg'
mkdir -p /tmp/p9_live_seed
mount -o loop -t btrfs '$wslLiveImg' /tmp/p9_live_seed
trap 'umount /tmp/p9_live_seed 2>/dev/null || true' EXIT
printf 'seed-root-v1\n' > /tmp/p9_live_seed/seed.txt
printf 'symlink-target-payload\n' > /tmp/p9_live_seed/target_file.txt
mkdir -p /tmp/p9_live_seed/target_dir
printf 'inside-target-dir\n' > /tmp/p9_live_seed/target_dir/child.txt
ln -s target_file.txt /tmp/p9_live_seed/linux_file_link
ln -s target_dir /tmp/p9_live_seed/linux_dir_link
printf 'default-mount-no-acl\n' > /tmp/p9_live_seed/default_noacl.txt
btrfs subvolume create /tmp/p9_live_seed/@work >/dev/null
printf 'inside-at-work\n' > /tmp/p9_live_seed/@work/work_only.txt
sync
umount /tmp/p9_live_seed
"@
$null = Invoke-WslBash $seedLiveScript

$remoteDir = "C:\Windows\Temp\btrfs-phase9-$Name"
$remoteScp = $remoteDir.Replace('\', '/')
$binName = [IO.Path]::GetFileName($Binary)
$localWorker = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "vm_phase9_worker.ps1"

& ssh @sshOpts "$sshUser@$sshHost" "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""
if ($LASTEXITCODE -ne 0) { throw "SSH mkdir failed" }

& scp @sshOpts $Binary "$sshUser@${sshHost}:$remoteScp/$binName"
if ($LASTEXITCODE -ne 0) { throw "SCP binary failed" }
& scp @sshOpts $liveImg "$sshUser@${sshHost}:$remoteScp/p9_live.img"
if ($LASTEXITCODE -ne 0) { throw "SCP live image failed" }
& scp @sshOpts $localWorker "$sshUser@${sshHost}:$remoteScp/vm_phase9_worker.ps1"
if ($LASTEXITCODE -ne 0) { throw "SCP worker failed" }

$vmCmd = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $remoteDir\vm_phase9_worker.ps1 -BinaryPath $remoteDir\$binName -LiveImagePath $remoteDir\p9_live.img -MountPoint ${DriveLetter}: -UncShare \btrfs\p9test -WorkDir $remoteDir"
$vmOut = & ssh @sshOpts "$sshUser@$sshHost" $vmCmd 2>&1 | ForEach-Object { "$_" }
$vmRc = $LASTEXITCODE
$vmOut | ForEach-Object { Write-Host "  [vm] $_" }
if ($vmRc -ne 0) {
    throw "VM Phase 9 worker failed (exit=$vmRc)"
}

# Pull back modified p9_live.img and verify everything in WSL2 Linux kernel!
& scp @sshOpts "$sshUser@${sshHost}:$remoteScp/p9_live.img" $liveImg
if ($LASTEXITCODE -ne 0) { throw "SCP back live image failed" }

$verifyLiveScript = @"
set -euo pipefail
btrfs check --readonly --check-data-csum '$wslLiveImg'
LBL=`$(btrfs filesystem label '$wslLiveImg')
echo "LABEL=`$LBL"
test "`$LBL" = "P9_RENAMED"

mkdir -p /tmp/p9_live_verify
mount -o loop,ro -t btrfs '$wslLiveImg' /tmp/p9_live_verify
trap 'umount /tmp/p9_live_verify 2>/dev/null || true' EXIT

# 1. UNC & Subvol writes
test "`$(cat /tmp/p9_live_verify/unc_written.txt)" = "written-over-unc"
test "`$(cat /tmp/p9_live_verify/@work/work_added.txt)" = "added-via-subvol-mount"

# 2. Windows-created symlinks
test "`$(readlink /tmp/p9_live_verify/win_file_link)" = "target_file.txt"
test "`$(readlink /tmp/p9_live_verify/win_dir_link)" = "target_dir"

# 3. POSIX unlink/rename results
test "`$(cat /tmp/p9_live_verify/posix_unlink.txt)" = "brand-new-content"
test "`$(cat /tmp/p9_live_verify/posix_dst.txt)" = "src-new"
test ! -e /tmp/p9_live_verify/posix_src.txt

# 4. CreateEx initial EA
EA_VAL=`$(getfattr --only-values -n user.INITATTR /tmp/p9_live_verify/create_ex_ea.txt)
test "`$EA_VAL" = "created-with-ea"

# 5. Case-sensitive distinct files
test "`$(cat /tmp/p9_live_verify/CaseFile.txt)" = "UPPER-CASE"
test "`$(cat /tmp/p9_live_verify/casefile.txt)" = "lower-case"

# 6. ADS user.ads.Zone.Identifier persisted & TempStream deleted
ADS_VAL=`$(getfattr --only-values -n user.ads.Zone.Identifier /tmp/p9_live_verify/ads.txt)
echo "`$ADS_VAL" | grep -q "ZoneId=3"
if getfattr -n user.ads.TempStream /tmp/p9_live_verify/ads.txt >/dev/null 2>&1; then
    echo "ERROR: deleted ADS TempStream still present as xattr!" >&2
    exit 1
fi

# 7. Opt-in security.NTACL present on acl_file.txt AND ABSENT on default_noacl.txt!
ACL_LEN=`$(getfattr --only-values -n security.NTACL /tmp/p9_live_verify/acl_file.txt | wc -c)
echo "ACL_LEN=`$ACL_LEN"
test "`$ACL_LEN" -ge 20
if getfattr -n security.NTACL /tmp/p9_live_verify/default_noacl.txt >/dev/null 2>&1; then
    echo "ERROR: security.NTACL was written during default mount without -acl!" >&2
    exit 1
fi

echo "WSL2_PHASE9_LIVE_ORACLE_OK"
"@
$vLiveOut = Invoke-WslBash $verifyLiveScript
Write-Host $vLiveOut
if ($vLiveOut -notmatch 'WSL2_PHASE9_LIVE_ORACLE_OK') {
    throw "WSL2 live verification failed!"
}

Write-Host "`n================================================================="
Write-Host "PHASE 9 FULL ACCEPTANCE: ALL PASS (2/2) [$Name]"
Write-Host "================================================================="
