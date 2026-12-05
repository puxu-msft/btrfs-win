param(
    [Parameter(Mandatory=$true)][string]$Binary,
    [Parameter(Mandatory=$true)][string]$Name,
    [string]$Distro = "Ubuntu-24.04"
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$binFull = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path $binFull)) {
    throw "Binary not found: $binFull"
}
$baseImg = Join-Path $repoRoot "tests\fixtures\rw_base_default.img"
if (-not (Test-Path $baseImg)) {
    throw "Missing fixture $baseImg. Run tests\golden.ps1 -Action generate first."
}

function Convert-ToWslPath([string]$WinPath) {
    $abs = [System.IO.Path]::GetFullPath($WinPath)
    if ($abs -match '^([A-Za-z]):\\(.*)$') {
        return "/mnt/$($Matches[1].ToLower())/$($Matches[2].Replace('\', '/'))"
    }
    throw "Unsupported Windows path: $abs"
}

function Invoke-WslBash([string]$Script) {
    $lf = $Script.Replace("`r`n", "`n")
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($lf))
    $out = & wsl -d $Distro -u root bash -c "echo $b64 | base64 -d | bash -s" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "WSL2 command failed (exit=$LASTEXITCODE):`n$($out -join "`n")"
    }
    return ($out -join "`n")
}

function Invoke-Cli([string[]]$CliArgs, [switch]$ExpectFail) {
    $out = & $binFull @CliArgs 2>&1
    $code = $LASTEXITCODE
    if ($ExpectFail) {
        if ($code -eq 0) {
            throw "Expected CLI failure but succeeded: $($CliArgs -join ' ')`nOUT: $($out -join "`n")"
        }
        return ($out -join "`n")
    }
    if ($code -ne 0) {
        throw "CLI failed (exit=$code): $($CliArgs -join ' ')`nOUT: $($out -join "`n")"
    }
    return ($out -join "`n")
}

function Invoke-CliBytes([string[]]$CliArgs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $binFull
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($a in $CliArgs) { $psi.ArgumentList.Add($a) }
    $p = [System.Diagnostics.Process]::Start($psi)
    $ms = New-Object System.IO.MemoryStream
    $p.StandardOutput.BaseStream.CopyTo($ms)
    $errTxt = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) {
        throw "CLI bytes failed (exit=$($p.ExitCode)): $($CliArgs -join ' ')`nERR: $errTxt"
    }
    return $ms.ToArray()
}

function Get-BytesSha256([byte[]]$Data) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($Data)).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

function New-DetBytes([string]$Seed, [int]$Len) {
    $buf = New-Object byte[] $Len
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        for ($p = 0; $p -lt $Len; $p += 32) {
            $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("${Seed}:$p"))
            $n = [Math]::Min(32, $Len - $p)
            [Array]::Copy($h, 0, $buf, $p, $n)
        }
    } finally {
        $sha.Dispose()
    }
    return $buf
}

$workDir = Join-Path $repoRoot "tmp\phase6-$Name"
if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir }
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

# ==============================================================================
# PART 0: Backends & CPU SIMD feature inspection
# ==============================================================================
Write-Host "=== [Phase 6 0/4] Inspecting active build backends & CPU SIMD features ==="
$backendOut = Invoke-Cli @("inspect", "-backends")
Write-Host $backendOut

# ==============================================================================
# PART 1: Bidirectional send / receive (Linux 6.18 <-> CLI, v1 / -p inc / v2 comp)
# ==============================================================================
Write-Host "=== [Phase 6 1/4] Bidirectional btrfs send / receive (v1 full, -p incremental, v2 compressed) ==="

$linuxV1Full = Join-Path $workDir "linux_v1_full.stream"
$linuxV1Inc  = Join-Path $workDir "linux_v1_inc.stream"
$linuxV2Comp = Join-Path $workDir "linux_v2_comp.stream"
$wslLV1Full  = Convert-ToWslPath $linuxV1Full
$wslLV1Inc   = Convert-ToWslPath $linuxV1Inc
$wslLV2Comp  = Convert-ToWslPath $linuxV2Comp

$sendOut = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-lsend-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT
truncate -s 128M "`$WORK/src.img"
mkfs.btrfs -q -f "`$WORK/src.img"
mount -o loop,compress=zstd "`$WORK/src.img" "`$WORK/mnt"
btrfs subvolume create "`$WORK/mnt/base" >/dev/null
mkdir -p "`$WORK/mnt/base/sub"
python3 -c "open('`$WORK/mnt/base/comp.bin','wb').write(b'P6_LINUX_ZSTD_BLOCK_' * 4096)"
dd if=/dev/urandom of="`$WORK/mnt/base/sub/rand.bin" bs=4096 count=12 status=none
ln "`$WORK/mnt/base/sub/rand.bin" "`$WORK/mnt/base/sub/rand_hl.bin"
ln -s sub/rand.bin "`$WORK/mnt/base/sym.lnk"
setfattr -n user.origin -v "linux-6.18" "`$WORK/mnt/base/comp.bin"
btrfs subvolume snapshot -r "`$WORK/mnt/base" "`$WORK/mnt/snap1" >/dev/null

echo "added-in-snap2" > "`$WORK/mnt/base/sub/added.txt"
rm -f "`$WORK/mnt/base/sub/rand_hl.bin"
setfattr -n user.origin -v "linux-6.18-v2" "`$WORK/mnt/base/comp.bin"
btrfs subvolume snapshot -r "`$WORK/mnt/base" "`$WORK/mnt/snap2" >/dev/null

btrfs send -q "`$WORK/mnt/snap1" -f '$wslLV1Full'
btrfs send -q -p "`$WORK/mnt/snap1" "`$WORK/mnt/snap2" -f '$wslLV1Inc'
btrfs send -q --proto 2 --compressed-data "`$WORK/mnt/snap1" -f '$wslLV2Comp'

echo "COMP_SHA=`$(sha256sum "`$WORK/mnt/snap1/comp.bin" | awk '{print `$1}')"
echo "RAND_SHA=`$(sha256sum "`$WORK/mnt/snap1/sub/rand.bin" | awk '{print `$1}')"
echo "ADDED_SHA=`$(sha256sum "`$WORK/mnt/snap2/sub/added.txt" | awk '{print `$1}')"
umount "`$WORK/mnt"
"@

$compShaL = ""; $randShaL = ""; $addedShaL = ""
foreach ($ln in ($sendOut -split "`n")) {
    $t = $ln.Trim()
    if ($t.StartsWith("COMP_SHA="))  { $compShaL  = $t.Substring(9) }
    if ($t.StartsWith("RAND_SHA="))  { $randShaL  = $t.Substring(9) }
    if ($t.StartsWith("ADDED_SHA=")) { $addedShaL = $t.Substring(10) }
}
if (-not $compShaL -or -not $randShaL -or -not $addedShaL) {
    throw "Failed to extract Linux send SHA-256 values:`n$sendOut"
}

$recvImg = Join-Path $workDir "recv_from_linux.img"
Copy-Item -Force $baseImg $recvImg
$null = Invoke-Cli @("mkdir", $recvImg, "/v1_recv")
$null = Invoke-Cli @("mkdir", $recvImg, "/v2_recv")
$null = Invoke-Cli @("receive", $recvImg, "/v1_recv", $linuxV1Full)
$null = Invoke-Cli @("receive", $recvImg, "/v1_recv", $linuxV1Inc)
$null = Invoke-Cli @("receive", $recvImg, "/v2_recv", $linuxV2Comp)

$wslRecvImg = Convert-ToWslPath $recvImg
$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-rchk-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT
cp '$wslRecvImg' "`$WORK/recv.img"
btrfs check --readonly --check-data-csum "`$WORK/recv.img"
mount -o loop,ro "`$WORK/recv.img" "`$WORK/mnt"
test "`$(sha256sum "`$WORK/mnt/v1_recv/snap1/comp.bin" | awk '{print `$1}')" = "$compShaL"
test "`$(sha256sum "`$WORK/mnt/v1_recv/snap1/sub/rand.bin" | awk '{print `$1}')" = "$randShaL"
test "`$(sha256sum "`$WORK/mnt/v1_recv/snap1/sub/rand_hl.bin" | awk '{print `$1}')" = "$randShaL"
test "`$(readlink "`$WORK/mnt/v1_recv/snap1/sym.lnk")" = "sub/rand.bin"
test "`$(getfattr --only-values -n user.origin "`$WORK/mnt/v1_recv/snap1/comp.bin")" = "linux-6.18"
test "`$(sha256sum "`$WORK/mnt/v1_recv/snap2/sub/added.txt" | awk '{print `$1}')" = "$addedShaL"
test ! -e "`$WORK/mnt/v1_recv/snap2/sub/rand_hl.bin"
test "`$(getfattr --only-values -n user.origin "`$WORK/mnt/v1_recv/snap2/comp.bin")" = "linux-6.18-v2"
test "`$(sha256sum "`$WORK/mnt/v2_recv/snap1/comp.bin" | awk '{print `$1}')" = "$compShaL"
umount "`$WORK/mnt"
"@

# CLI send -> Linux 6.18 btrfs receive
$sendImg = Join-Path $workDir "send_to_linux.img"
Copy-Item -Force $baseImg $sendImg

$sbComp = New-Object System.Text.StringBuilder (160 * 1024 + 128)
$ci = 0
while ($sbComp.Length -lt 160 * 1024) {
    $null = $sbComp.AppendFormat("CLI_SEND_ZSTD_LINE_{0:D6}_SSSSSSSSSSSSSSSSSSSSSSSSSSSS`n", $ci)
    $ci++
}
$cliCompBytes = [System.Text.Encoding]::UTF8.GetBytes($sbComp.ToString().Substring(0, 160 * 1024))
$cliRawBytes  = New-DetBytes "p6_cli_send_raw" (40 * 1024)
$cliIncBytes  = [System.Text.Encoding]::UTF8.GetBytes("incremental-from-$Name`n")

$cliCompFile = Join-Path $workDir "cli_comp.bin"; [System.IO.File]::WriteAllBytes($cliCompFile, $cliCompBytes)
$cliRawFile  = Join-Path $workDir "cli_raw.bin";  [System.IO.File]::WriteAllBytes($cliRawFile,  $cliRawBytes)
$cliIncFile  = Join-Path $workDir "cli_inc.txt";  [System.IO.File]::WriteAllBytes($cliIncFile,  $cliIncBytes)

$null = Invoke-Cli @("subvol", "create", $sendImg, "/work")
$null = Invoke-Cli @("mkdir", $sendImg, "/work/d")
$null = Invoke-Cli @("write", "-compress", "zstd", $sendImg, "/work/comp.bin", $cliCompFile)
$null = Invoke-Cli @("reflink", $sendImg, "/work/comp.bin", "/work/comp_clone.bin")
$null = Invoke-Cli @("write", $sendImg, "/work/d/raw.bin", $cliRawFile)
$null = Invoke-Cli @("ln", $sendImg, "/work/d/raw.bin", "/work/d/raw_hl.bin")
$null = Invoke-Cli @("symlink", $sendImg, "d/raw.bin", "/work/link.sym")
$null = Invoke-Cli @("xattr", "set", $sendImg, "/work/comp.bin", "user.sender", "$Name-v1")
$null = Invoke-Cli @("subvol", "snapshot", "-r", $sendImg, "/work", "/s1")

$null = Invoke-Cli @("write", $sendImg, "/work/d/inc.txt", $cliIncFile)
$null = Invoke-Cli @("rm", $sendImg, "/work/d/raw_hl.bin")
$null = Invoke-Cli @("xattr", "set", $sendImg, "/work/comp.bin", "user.sender", "$Name-v2")
$null = Invoke-Cli @("subvol", "snapshot", "-r", $sendImg, "/work", "/s2")

$cliV1Full = Join-Path $workDir "cli_v1_full.stream"
$cliV1Inc  = Join-Path $workDir "cli_v1_inc.stream"
$cliV2Comp = Join-Path $workDir "cli_v2_comp.stream"
$null = Invoke-Cli @("send", "-proto", "1", $sendImg, "/s1", $cliV1Full)
$null = Invoke-Cli @("send", "-p", "/s1", "-proto", "1", $sendImg, "/s2", $cliV1Inc)
$null = Invoke-Cli @("send", "-proto", "2", "-compressed", $sendImg, "/s1", $cliV2Comp)

$wslCV1Full = Convert-ToWslPath $cliV1Full
$wslCV1Inc  = Convert-ToWslPath $cliV1Inc
$wslCV2Comp = Convert-ToWslPath $cliV2Comp
$cliCompSha = Get-BytesSha256 $cliCompBytes
$cliRawSha  = Get-BytesSha256 $cliRawBytes
$cliIncSha  = Get-BytesSha256 $cliIncBytes

$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-lrecv-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT
truncate -s 128M "`$WORK/dst.img"
mkfs.btrfs -q -f "`$WORK/dst.img"
mount -o loop "`$WORK/dst.img" "`$WORK/mnt"
mkdir -p "`$WORK/mnt/r1" "`$WORK/mnt/r2"
btrfs receive -q "`$WORK/mnt/r1" -f '$wslCV1Full'
btrfs receive -q "`$WORK/mnt/r1" -f '$wslCV1Inc'
btrfs receive -q "`$WORK/mnt/r2" -f '$wslCV2Comp'

test "`$(sha256sum "`$WORK/mnt/r1/s1/comp.bin" | awk '{print `$1}')" = "$cliCompSha"
test "`$(sha256sum "`$WORK/mnt/r1/s1/comp_clone.bin" | awk '{print `$1}')" = "$cliCompSha"
test "`$(sha256sum "`$WORK/mnt/r1/s1/d/raw.bin" | awk '{print `$1}')" = "$cliRawSha"
test "`$(sha256sum "`$WORK/mnt/r1/s1/d/raw_hl.bin" | awk '{print `$1}')" = "$cliRawSha"
test "`$(readlink "`$WORK/mnt/r1/s1/link.sym")" = "d/raw.bin"
test "`$(getfattr --only-values -n user.sender "`$WORK/mnt/r1/s1/comp.bin")" = "$Name-v1"

test "`$(sha256sum "`$WORK/mnt/r1/s2/d/inc.txt" | awk '{print `$1}')" = "$cliIncSha"
test ! -e "`$WORK/mnt/r1/s2/d/raw_hl.bin"
test "`$(getfattr --only-values -n user.sender "`$WORK/mnt/r1/s2/comp.bin")" = "$Name-v2"

test "`$(sha256sum "`$WORK/mnt/r2/s1/comp.bin" | awk '{print `$1}')" = "$cliCompSha"
test "`$(sha256sum "`$WORK/mnt/r2/s1/comp_clone.bin" | awk '{print `$1}')" = "$cliCompSha"
sync
umount "`$WORK/mnt"
btrfs check --readonly --check-data-csum "`$WORK/dst.img"
"@

# ==============================================================================
# PART 2: Simple Quota (squota) & Qgroup Limit Enforcement
# ==============================================================================
Write-Host "=== [Phase 6 2/4] Simple Quota (mkfs -O squota, quota show/enable/limit & Linux [7/7] check) ==="

$sqImg = Join-Path $workDir "squota_mkfs.img"
$wslSqImg = Convert-ToWslPath $sqImg
$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-sq-`$`$
mkdir -p "`$WORK"; trap 'rm -rf "`$WORK"' EXIT
truncate -s 128M "`$WORK/sq.img"
mkfs.btrfs -q -f -O squota "`$WORK/sq.img"
cp "`$WORK/sq.img" '$wslSqImg'
"@

$b64kFile  = Join-Path $workDir "b64k.bin";  [System.IO.File]::WriteAllBytes($b64kFile,  (New-DetBytes "sq64k" 65536))
$b32kFile  = Join-Path $workDir "b32k.bin";  [System.IO.File]::WriteAllBytes($b32kFile,  (New-DetBytes "sq32k" 32768))
$b256kFile = Join-Path $workDir "b256k.bin"; [System.IO.File]::WriteAllBytes($b256kFile, (New-DetBytes "sq256k" 262144))

$qShow0 = Invoke-Cli @("quota", "show", $sqImg)
if ($qShow0 -notmatch '(?i)simple') { throw "quota show did not detect simple mode:`n$qShow0" }
$null = Invoke-Cli @("write", $sqImg, "/root_a.bin", $b64kFile)
$null = Invoke-Cli @("subvol", "create", $sqImg, "/sv_q")
$null = Invoke-Cli @("write", $sqImg, "/sv_q/data.bin", $b32kFile)
$null = Invoke-Cli @("subvol", "snapshot", "-r", $sqImg, "/sv_q", "/sv_q_snap")
$null = Invoke-Cli @("quota", "limit", $sqImg, "/sv_q", "204800")
$null = Invoke-Cli @("write", $sqImg, "/sv_q/over.bin", $b256kFile) -ExpectFail
$null = Invoke-Cli @("write", $sqImg, "/sv_q/ok.bin", $b64kFile)
$qShow1 = Invoke-Cli @("quota", "show", $sqImg)
if ($qShow1 -notmatch '204800') { throw "quota show missing limit 204800:`n$qShow1" }

$sqChkOut = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-sqchk-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT
cp '$wslSqImg' "`$WORK/sq.img"
btrfs check --readonly --check-data-csum "`$WORK/sq.img"
mount -o loop,ro "`$WORK/sq.img" "`$WORK/mnt"
btrfs qgroup show -re "`$WORK/mnt"
umount "`$WORK/mnt"
"@
if ($sqChkOut -match 'checking quota groups skipped') {
    throw "Linux btrfs check skipped quota groups on -O squota image!`n$sqChkOut"
}

# Late enable: quota enable -simple on regular volume + limit enforcement
$sqLateImg = Join-Path $workDir "squota_late.img"
Copy-Item -Force $baseImg $sqLateImg
$null = Invoke-Cli @("quota", "enable", "-simple", $sqLateImg)
$null = Invoke-Cli @("subvol", "create", $sqLateImg, "/lim")
$null = Invoke-Cli @("quota", "limit", $sqLateImg, "/lim", "131072", "131072")
$null = Invoke-Cli @("write", $sqLateImg, "/lim/ok.bin", $b32kFile)
$null = Invoke-Cli @("write", $sqLateImg, "/lim/over.bin", $b256kFile) -ExpectFail
$wslSqLate = Convert-ToWslPath $sqLateImg
$sqLateOut = Invoke-WslBash @"
set -euo pipefail
cp '$wslSqLate' /tmp/p6-suite-sqlate-`$`$.img
trap 'rm -f /tmp/p6-suite-sqlate-`$`$.img' EXIT
btrfs check --readonly --check-data-csum /tmp/p6-suite-sqlate-`$`$.img
"@
if ($sqLateOut -match 'checking quota groups skipped') {
    throw "Linux btrfs check skipped quota groups on late-enabled squota image!`n$sqLateOut"
}

# ==============================================================================
# PART 3: fs-verity (enable, measure vs Python reference, RO lock, tamper detect)
# ==============================================================================
Write-Host "=== [Phase 6 3/4] fs-verity (enable, measure vs Python reference, RO lock, tamper detect) ==="

$verImg = Join-Path $workDir "verity.img"
Copy-Item -Force $baseImg $verImg
$emptyFile = Join-Path $workDir "v_empty.bin"; [System.IO.File]::WriteAllBytes($emptyFile, [byte[]]@())
$multiBytes = New-DetBytes "p6_verity_multi_600k" (600 * 1024)
$multiFile = Join-Path $workDir "v_multi.bin"; [System.IO.File]::WriteAllBytes($multiFile, $multiBytes)
$multiSha  = Get-BytesSha256 $multiBytes

$null = Invoke-Cli @("write", $verImg, "/v_empty.bin", $emptyFile)
$null = Invoke-Cli @("write", $verImg, "/v_multi.bin", $multiFile)
$enEmpty = (Invoke-Cli @("verity", "enable", $verImg, "/v_empty.bin")).Trim()
$enMulti = (Invoke-Cli @("verity", "enable", $verImg, "/v_multi.bin")).Trim()
$msEmpty = (Invoke-Cli @("verity", "measure", $verImg, "/v_empty.bin")).Trim()
$msMulti = (Invoke-Cli @("verity", "measure", $verImg, "/v_multi.bin")).Trim()
if ($enEmpty -ne $msEmpty -or $enMulti -ne $msMulti) {
    throw "verity enable/measure mismatch: empty=($enEmpty vs $msEmpty) multi=($enMulti vs $msMulti)"
}
if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $verImg, "/v_multi.bin"))) -ne $multiSha) {
    throw "verity cat readback SHA-256 mismatch"
}
# Writes & truncates must be rejected on verity-enabled file
$null = Invoke-Cli @("write", $verImg, "/v_multi.bin", $b32kFile) -ExpectFail
$null = Invoke-Cli @("truncate", $verImg, "/v_multi.bin", "100") -ExpectFail

$wslVerImg = Convert-ToWslPath $verImg
$wslMultiFile = Convert-ToWslPath $multiFile
$verOracleOut = Invoke-WslBash @"
set -euo pipefail
cp '$wslVerImg' /tmp/p6-suite-ver-`$`$.img
trap 'rm -f /tmp/p6-suite-ver-`$`$.img' EXIT
btrfs check --readonly --check-data-csum /tmp/p6-suite-ver-`$`$.img
python3 - /tmp/p6-suite-ver-`$`$.img '$wslMultiFile' << 'PY'
import hashlib, re, struct, subprocess, sys

img, multi_path = sys.argv[1], sys.argv[2]

def fsverity_digest(data: bytes) -> str:
    bs = 4096
    n = len(data)
    if n == 0:
        root = b"\x00" * 32
    else:
        num = (n + bs - 1) // bs
        digs = []
        for i in range(num):
            blk = data[i*bs:(i+1)*bs]
            if len(blk) < bs:
                blk += b"\x00" * (bs - len(blk))
            digs.append(hashlib.sha256(blk).digest())
        if len(digs) == 1:
            root = digs[0]
        else:
            while True:
                hpb = bs // 32
                nb = (len(digs) + hpb - 1) // hpb
                next_digs = []
                for b in range(nb):
                    raw = b"".join(digs[b*hpb:(b+1)*hpb])
                    raw += b"\x00" * (bs - len(raw))
                    next_digs.append(hashlib.sha256(raw).digest())
                if nb == 1:
                    root = next_digs[0]
                    break
                digs = next_digs
    desc = struct.pack("<BBBBIQ", 1, 1, 12, 0, 0, n) + root + b"\x00"*(256 - 16 - 32)
    return "sha256:" + hashlib.sha256(desc).hexdigest()

print("REF_EMPTY=" + fsverity_digest(b""))
print("REF_MULTI=" + fsverity_digest(open(multi_path, "rb").read()))

# Also locate physical byte offset of /v_multi.bin first extent for tamper test
d5 = subprocess.check_output(["btrfs", "inspect-internal", "dump-tree", "-t", "5", img], text=True)
d3 = subprocess.check_output(["btrfs", "inspect-internal", "dump-tree", "-t", "3", img], text=True)
ino = None; cur_ino = None
for line in d5.splitlines():
    ml = re.search(r"location key \((\d+) INODE_ITEM 0\)", line)
    if ml: cur_ino = int(ml.group(1))
    mn = re.search(r"^\s*name: (.+)$", line)
    if mn and cur_ino is not None:
        if mn.group(1).strip() == "v_multi.bin": ino = cur_ino
        cur_ino = None
ext_log = None; active = False
for line in d5.splitlines():
    mi = re.search(r"item \d+ key \((\d+) EXTENT_DATA (\d+)\)", line)
    if mi:
        active = (int(mi.group(1)) == ino and int(mi.group(2)) == 0)
        continue
    if re.search(r"item \d+ key \(", line): active = False; continue
    if active:
        md = re.search(r"extent data disk byte (\d+)", line)
        if md: ext_log = int(md.group(1)); break
chunks = []; cur = None
for line in d3.splitlines():
    m = re.search(r"CHUNK_ITEM (\d+)\)", line)
    if m:
        if cur: chunks.append(cur)
        cur = {"logical": int(m.group(1)), "stripes": []}
        continue
    if cur is None: continue
    ml = re.search(r"length (\d+)", line)
    if ml and "length" not in cur: cur["length"] = int(ml.group(1))
    ms = re.search(r"stripe \d+ devid \d+ offset (\d+)", line)
    if ms: cur["stripes"].append(int(ms.group(1)))
if cur: chunks.append(cur)
phys = None
for c in chunks:
    if c["logical"] <= ext_log < c["logical"] + c["length"]:
        phys = c["stripes"][0] + (ext_log - c["logical"])
        break
print(f"TAMPER_PHYS={phys}")
PY
"@

$refEmpty = ""; $refMulti = ""; $tamperPhys = -1
foreach ($ln in ($verOracleOut -split "`n")) {
    $t = $ln.Trim()
    if ($t.StartsWith("REF_EMPTY="))   { $refEmpty   = $t.Substring(10) }
    if ($t.StartsWith("REF_MULTI="))   { $refMulti   = $t.Substring(10) }
    if ($t.StartsWith("TAMPER_PHYS=")) { $tamperPhys = [int64]$t.Substring(12) }
}
if ($msEmpty -ne $refEmpty -or $msMulti -ne $refMulti) {
    throw "fs-verity digest mismatch vs Python reference! empty=($msEmpty vs $refEmpty) multi=($msMulti vs $refMulti)"
}
if ($tamperPhys -lt 0) { throw "Failed to locate /v_multi.bin physical offset" }

# Inject 1-byte tamper in /v_multi.bin -> verity measure & cat MUST fail!
$fsRaw = [System.IO.File]::Open($verImg, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
try {
    $b1 = New-Object byte[] 1
    $null = $fsRaw.Seek($tamperPhys + 31, [System.IO.SeekOrigin]::Begin)
    $null = $fsRaw.Read($b1, 0, 1)
    $b1[0] = $b1[0] -bxor 0xFF
    $null = $fsRaw.Seek($tamperPhys + 31, [System.IO.SeekOrigin]::Begin)
    $fsRaw.Write($b1, 0, 1)
    $fsRaw.Flush($true)
} finally {
    $fsRaw.Dispose()
}
$null = Invoke-Cli @("verity", "measure", $verImg, "/v_multi.bin") -ExpectFail
$null = Invoke-Cli @("cat", $verImg, "/v_multi.bin") -ExpectFail

# ==============================================================================
# PART 4: subvol set-default / get-default & mixed-bg (mkfs.btrfs -M)
# ==============================================================================
Write-Host "=== [Phase 6 4/4] subvol get-default / set-default & mixed-bg (mkfs.btrfs -M) ==="

$mixImg = Join-Path $workDir "mixed_bg.img"
$wslMixImg = Convert-ToWslPath $mixImg
$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-mix-`$`$
mkdir -p "`$WORK"; trap 'rm -rf "`$WORK"' EXIT
truncate -s 64M "`$WORK/mix.img"
mkfs.btrfs -q -f -M "`$WORK/mix.img"
cp "`$WORK/mix.img" '$wslMixImg'
"@

$big8mBytes = New-DetBytes "p6_mixed_8m" (8 * 1024 * 1024)
$big8mFile = Join-Path $workDir "big8m.bin"; [System.IO.File]::WriteAllBytes($big8mFile, $big8mBytes)
$big8mSha = Get-BytesSha256 $big8mBytes

$null = Invoke-Cli @("write", $mixImg, "/root_big.bin", $big8mFile)
$null = Invoke-Cli @("write", "-compress", "zstd", $mixImg, "/root_comp.bin", $cliCompFile)
$null = Invoke-Cli @("subvol", "create", $mixImg, "/def_sv")
$null = Invoke-Cli @("write", $mixImg, "/def_sv/hello.bin", $cliRawFile)
$null = Invoke-Cli @("subvol", "snapshot", "-r", $mixImg, "/def_sv", "/def_sv_snap")
$null = Invoke-Cli @("subvol", "set-default", $mixImg, "/def_sv")
$defOut = Invoke-Cli @("subvol", "get-default", $mixImg)
if ($defOut -notmatch '256') {
    throw "subvol get-default expected ID 256, got: $defOut"
}
$null = Invoke-Cli @("scrub", $mixImg)

$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p6-suite-mixchk-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT
cp '$wslMixImg' "`$WORK/mix.img"
btrfs check --readonly --check-data-csum "`$WORK/mix.img"
mount -o loop,ro "`$WORK/mix.img" "`$WORK/mnt"
DEF=`$(btrfs subvolume get-default "`$WORK/mnt")
echo "`$DEF" | grep -q "ID 256 " || { echo "Wrong default subvol: `$DEF"; exit 1; }
test "`$(sha256sum "`$WORK/mnt/hello.bin" | awk '{print `$1}')" = "$cliRawSha"
umount "`$WORK/mnt"
mount -o loop,rw,subvolid=5 "`$WORK/mix.img" "`$WORK/mnt"
test "`$(sha256sum "`$WORK/mnt/root_big.bin" | awk '{print `$1}')" = "$big8mSha"
test "`$(sha256sum "`$WORK/mnt/root_comp.bin" | awk '{print `$1}')" = "$cliCompSha"
dd if=/dev/urandom of="`$WORK/mnt/linux_mix_probe.bin" bs=4096 count=16 status=none
sync
umount "`$WORK/mnt"
btrfs check --readonly --check-data-csum "`$WORK/mix.img"
"@

Write-Host ""
Write-Host "================ PHASE 6 ECOSYSTEM SUITE PASS ($Name) ================"
