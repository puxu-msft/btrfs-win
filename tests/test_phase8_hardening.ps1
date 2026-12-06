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

$workRoot = Join-Path $repoRoot ("tmp\phase8-$Name")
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

function Get-Sha256Hex([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

Write-Host "================================================================="
Write-Host "Phase 8 Hardening Acceptance Suite: $Name ($Binary)"
Write-Host "================================================================="

# =====================================================================
# 1/4: Offline deep check [-repair] [-data] + WSL2 Linux btrfs check
# =====================================================================
Write-Host "`n=== [Phase 8 1/4] Offline check [-repair] [-data] ==="
$chkImg = Join-Path $workRoot "p8_check.img"
$rawFile = Join-Path $workRoot "raw128k.bin"
$compFile = Join-Path $workRoot "comp96k.txt"
$smallFile = Join-Path $workRoot "sv_item.txt"

$rawBytes = New-Object byte[] (128 * 1024)
(New-Object Random 8001).NextBytes($rawBytes)
[IO.File]::WriteAllBytes($rawFile, $rawBytes)
$rawSha = Get-Sha256Hex $rawBytes

$sbComp = New-Object System.Text.StringBuilder
for ($i = 0; $sbComp.Length -lt 96 * 1024; $i++) {
    [void]$sbComp.AppendFormat("PHASE8_CHECK_ZSTD_LINE_{0:D5}_PPPPPPPPPPPPPPPPPPPPPPPP`n", $i)
}
$compBytes = [Text.Encoding]::UTF8.GetBytes($sbComp.ToString().Substring(0, 96 * 1024))
[IO.File]::WriteAllBytes($compFile, $compBytes)
$compSha = Get-Sha256Hex $compBytes

$svBytes = [Text.Encoding]::UTF8.GetBytes("phase8-subvol-content`n")
[IO.File]::WriteAllBytes($smallFile, $svBytes)
$svSha = Get-Sha256Hex $svBytes

$null = Invoke-Cli @("mkfs", "-size", "128M", "-label", "p8-check", "-force", $chkImg)
$null = Invoke-Cli @("mkdir", $chkImg, "/docs")
$null = Invoke-Cli @("write", $chkImg, "/docs/raw.bin", $rawFile)
$null = Invoke-Cli @("write", "-compress", "zstd", $chkImg, "/docs/comp.txt", $compFile)
$null = Invoke-Cli @("subvol", "create", $chkImg, "/sv1")
$null = Invoke-Cli @("write", $chkImg, "/sv1/item.txt", $smallFile)
$null = Invoke-Cli @("subvol", "snapshot", "-r", $chkImg, "/sv1", "/sv1_snap")

$rClean = Invoke-Cli @("check", "-data", $chkImg)
Write-Host "  Clean check: $($rClean.Output.Trim())"
if ($rClean.Output -notmatch 'check:\s+errors=0\s+repaired=0\s+remaining=0') {
    throw "Expected clean check summary 'check: errors=0 repaired=0 remaining=0', got:`n$($rClean.Output)"
}

# Inject real multi-dimension corruptions in Python (backup SB, DUP ROOT_TREE mirror 1, BG.used, SB.bytes_used, inode.nlink/nbytes, dir.size)
$wslChkImg = To-WslPath $chkImg
$corruptScript = @"
set -euo pipefail
python3 - '$wslChkImg' << 'PY'
import struct, sys

# Pure-Python Castagnoli CRC32C matching Btrfs on-disk crc32c (~crc32c_le(~0, buf) == standard crc32c_le(0xFFFFFFFF, buf) ^ 0xFFFFFFFF)
POLY = 0x82F63B78
TABLE = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ POLY if (c & 1) else (c >> 1)
    TABLE.append(c)

def btrfs_crc32c(data: bytes) -> bytes:
    c = 0xFFFFFFFF
    for b in data:
        c = TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
    # Btrfs uses raw crc32c(~0, buf) WITHOUT final XOR!
    return struct.pack("<I", (~c) & 0xFFFFFFFF if False else c)

def btrfs_crc32c_raw(data: bytes) -> bytes:
    # Verify against primary superblock at 0x10000 to be 100% certain of inversion convention
    c = 0xFFFFFFFF
    for b in data:
        c = TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
    return struct.pack("<I", c)

p = sys.argv[1]
buf = bytearray(open(p, "rb").read())

# Verify CRC convention against existing superblock[0]
sb0 = buf[0x10000:0x11000]
stored = bytes(sb0[0:4])
c_noinv = btrfs_crc32c_raw(sb0[0x20:])
c_inv = struct.pack("<I", struct.unpack("<I", c_noinv)[0] ^ 0xFFFFFFFF)
if stored == c_noinv:
    calc = lambda d: btrfs_crc32c_raw(d)
elif stored == c_inv:
    calc = lambda d: struct.pack("<I", struct.unpack("<I", btrfs_crc32c_raw(d))[0] ^ 0xFFFFFFFF)
else:
    raise SystemExit(f"CRC mismatch on primary SB: stored={stored.hex()} noinv={c_noinv.hex()} inv={c_inv.hex()}")

nodesize = struct.unpack_from("<I", sb0, 0x94)[0]
root_bytenr = struct.unpack_from("<Q", sb0, 0x50)[0]
chunk_root = struct.unpack_from("<Q", sb0, 0x58)[0]
sys_arr_sz = struct.unpack_from("<I", sb0, 0xA0)[0]

# Parse sys_chunk_array + CHUNK_TREE chunks to map logical -> physical targets
chunks = []
def parse_chunks_from_sys():
    off = 0x32B
    end = off + sys_arr_sz
    while off < end:
        key_obj, key_type, key_off = struct.unpack_from("<QBQ", sb0, off)
        off += 17
        length, owner, stripe_len, ctype, io_a, io_w, ss, nstripes, sub = struct.unpack_from("<QQQQIIIHH", sb0, off)
        off += 48
        stripes = []
        for _ in range(nstripes):
            devid, soff = struct.unpack_from("<QQ", sb0, off)
            off += 32
            stripes.append((devid, soff))
        chunks.append((key_off, length, ctype, stripes))

parse_chunks_from_sys()

def map_logical(logical):
    for c_log, c_len, c_type, stripes in chunks:
        if c_log <= logical < c_log + c_len:
            delta = logical - c_log
            return [soff + delta for _, soff in stripes]
    raise SystemExit(f"Cannot map logical 0x{logical:x}")

# Load all CHUNK_ITEMs from CHUNK_TREE leaf
ct_phys = map_logical(chunk_root)[0]
ct_node = buf[ct_phys:ct_phys+nodesize]
ct_nritems = struct.unpack_from("<I", ct_node, 0x60)[0]
for i in range(ct_nritems):
    k_obj, k_type, k_off, ioff, isz = struct.unpack_from("<QBQII", ct_node, 0x65 + i*25)
    if k_type == 228:
        d = ct_node[0x65+ioff : 0x65+ioff+isz]
        length, owner, stripe_len, ctype, io_a, io_w, ss, nstripes, sub = struct.unpack_from("<QQQQIIIHH", d, 0)
        stripes = []
        for s in range(nstripes):
            devid, soff = struct.unpack_from("<QQ", d, 48 + s*32)
            stripes.append((devid, soff))
        if not any(c[0] == k_off for c in chunks):
            chunks.append((k_off, length, ctype, stripes))

def update_node_csum(phys_list):
    for po in phys_list:
        buf[po:po+4] = calc(buf[po+0x20:po+nodesize])

# Locate EXTENT_TREE (2), BLOCK_GROUP_TREE (11), and FS_TREE (5) roots from ROOT_TREE
rt_phys_list = map_logical(root_bytenr)
rt_node = buf[rt_phys_list[0]:rt_phys_list[0]+nodesize]
rt_nritems = struct.unpack_from("<I", rt_node, 0x60)[0]
roots = {}
for i in range(rt_nritems):
    k_obj, k_type, k_off, ioff, isz = struct.unpack_from("<QBQII", rt_node, 0x65 + i*25)
    if k_type == 132:
        roots[k_obj] = struct.unpack_from("<Q", rt_node, 0x65 + ioff + 0xB0)[0]

# 1. Corrupt backup superblock at 64 MiB (0x4000000)
for i in range(64):
    buf[0x4000000 + i] = 0xAA

# 2. Tamper BLOCK_GROUP_ITEM.used in EXTENT_TREE (or BLOCK_GROUP_TREE)
bg_tree_root = roots.get(11, roots[2])
bg_phys_list = map_logical(bg_tree_root)
bg_node = buf[bg_phys_list[0]:bg_phys_list[0]+nodesize]
bg_nr = struct.unpack_from("<I", bg_node, 0x60)[0]
bg_patched = False
for i in range(bg_nr):
    k_obj, k_type, k_off, ioff, isz = struct.unpack_from("<QBQII", bg_node, 0x65 + i*25)
    if k_type == 192:
        for po in bg_phys_list:
            u = struct.unpack_from("<Q", buf, po + 0x65 + ioff)[0]
            struct.pack_into("<Q", buf, po + 0x65 + ioff, u + 8192)
        update_node_csum(bg_phys_list)
        bg_patched = True
        break
assert bg_patched, "Failed to find BLOCK_GROUP_ITEM"

# 3. Tamper dir inode.size and regular file inode.nlink & inode.nbytes in FS_TREE
fs_phys_list = map_logical(roots[5])
fs_node = buf[fs_phys_list[0]:fs_phys_list[0]+nodesize]
fs_nr = struct.unpack_from("<I", fs_node, 0x60)[0]
dir_patched = False
reg_patched = False
for i in range(fs_nr):
    k_obj, k_type, k_off, ioff, isz = struct.unpack_from("<QBQII", fs_node, 0x65 + i*25)
    if k_type == 1:
        mode = struct.unpack_from("<I", fs_node, 0x65 + ioff + 0x34)[0]
        if (mode & 0o170000) == 0o040000 and not dir_patched:
            for po in fs_phys_list:
                sz = struct.unpack_from("<Q", buf, po + 0x65 + ioff + 0x10)[0]
                struct.pack_into("<Q", buf, po + 0x65 + ioff + 0x10, sz + 12)
            dir_patched = True
        elif (mode & 0o170000) == 0o100000 and not reg_patched:
            for po in fs_phys_list:
                nb = struct.unpack_from("<Q", buf, po + 0x65 + ioff + 0x18)[0]
                nl = struct.unpack_from("<I", buf, po + 0x65 + ioff + 0x28)[0]
                struct.pack_into("<Q", buf, po + 0x65 + ioff + 0x18, nb + 4096)
                struct.pack_into("<I", buf, po + 0x65 + ioff + 0x28, nl + 2)
            reg_patched = True
assert dir_patched and reg_patched, f"dir={dir_patched} reg={reg_patched}"
update_node_csum(fs_phys_list)

# 4. Tamper primary SB bytes_used (re-checksummed) AND corrupt DUP ROOT_TREE mirror #1!
cur_used = struct.unpack_from("<Q", buf, 0x10000 + 0x78)[0]
struct.pack_into("<Q", buf, 0x10000 + 0x78, cur_used + 16384)
buf[0x10000:0x10004] = calc(buf[0x10020:0x11000])
assert len(rt_phys_list) >= 2, "Expected DUP ROOT_TREE"
for i in range(64):
    buf[rt_phys_list[1] + 0x40 + i] ^= 0xFF

open(p, "wb").write(buf)
print("CORRUPTED_OK")
PY
"@
$null = Invoke-WslBash $corruptScript

# Verify `check -data` detects errors and exits non-zero
$rDet = Invoke-Cli @("check", "-data", $chkImg) -AllowFail
Write-Host "  Corrupted check (exit=$($rDet.ExitCode)):`n$($rDet.Output)"
if ($rDet.ExitCode -eq 0) {
    throw "Expected check -data on corrupted image to return non-zero exit code!"
}
if ($rDet.Output -notmatch 'check:\s+errors=(\d+)\s+repaired=0\s+remaining=(\d+)') {
    throw "Unexpected corrupted check summary:`n$($rDet.Output)"
}
$detErrors = [int]$Matches[1]
if ($detErrors -lt 6) {
    throw "Expected >=6 detected errors, got $detErrors"
}

# Run `check -repair -data` -> must exit 0 with remaining=0
$rRep = Invoke-Cli @("check", "-repair", "-data", $chkImg)
Write-Host "  Repaired check:`n$($rRep.Output)"
if ($rRep.Output -notmatch 'check:\s+errors=(\d+)\s+repaired=(\d+)\s+remaining=0') {
    throw "Expected remaining=0 after check -repair -data, got:`n$($rRep.Output)"
}

# Re-run `check -data` -> must be 0 errors!
$rPost = Invoke-Cli @("check", "-data", $chkImg)
Write-Host "  Post-repair check: $($rPost.Output.Trim())"
if ($rPost.Output -notmatch 'check:\s+errors=0\s+repaired=0\s+remaining=0') {
    throw "Expected 0 errors after repair, got:`n$($rPost.Output)"
}

# WSL2 Linux btrfs check + kernel mount SHA-256 verify!
$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p8-chk-verify-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT
cp '$wslChkImg' "`$WORK/chk.img"
btrfs check --readonly --check-data-csum "`$WORK/chk.img"
mount -o loop,ro "`$WORK/chk.img" "`$WORK/mnt"
test "`$(sha256sum "`$WORK/mnt/docs/raw.bin" | awk '{print `$1}')" = "$rawSha"
test "`$(sha256sum "`$WORK/mnt/docs/comp.txt" | awk '{print `$1}')" = "$compSha"
test "`$(sha256sum "`$WORK/mnt/sv1/item.txt" | awk '{print `$1}')" = "$svSha"
test "`$(sha256sum "`$WORK/mnt/sv1_snap/item.txt" | awk '{print `$1}')" = "$svSha"
umount "`$WORK/mnt"
"@
Write-Host "  PASS [1/4]: check [-repair] [-data] + WSL2 Linux btrfs check & kernel mount verified!"

# =====================================================================
# 2/4: 16 KiB & 64 KiB Big Sectors (Native mkfs + Linux mkfs bidirectional)
# =====================================================================
Write-Host "`n=== [Phase 8 2/4] 16 KiB & 64 KiB Big Sectors ==="
$bigRaw = Join-Path $workRoot "raw256k.bin"
$bigComp = Join-Path $workRoot "comp256k.txt"
$bigRawBytes = New-Object byte[] (256 * 1024)
(New-Object Random 8002).NextBytes($bigRawBytes)
[IO.File]::WriteAllBytes($bigRaw, $bigRawBytes)
$bigRawSha = Get-Sha256Hex $bigRawBytes

$sbBig = New-Object System.Text.StringBuilder
for ($i = 0; $sbBig.Length -lt 256 * 1024; $i++) {
    [void]$sbBig.AppendFormat("PHASE8_BIGSECTOR_LINE_{0:D6}_SSSSSSSSSSSSSSSSSSSSSSSSSSSS`n", $i)
}
$bigCompBytes = [Text.Encoding]::UTF8.GetBytes($sbBig.ToString().Substring(0, 256 * 1024))
[IO.File]::WriteAllBytes($bigComp, $bigCompBytes)
$bigCompSha = Get-Sha256Hex $bigCompBytes

foreach ($ss in @(16384, 65536)) {
    # Native mkfs -> RW + zstd/zlib/lzo + snapshot -> check -data + WSL2 btrfs check
    $nImg = Join-Path $workRoot "native_s${ss}.img"
    $null = Invoke-Cli @("mkfs", "-sectorsize", "$ss", "-nodesize", "$ss", "-size", "128M", "-label", "s$ss", "-force", $nImg)
    $null = Invoke-Cli @("write", $nImg, "/raw.bin", $bigRaw)
    $null = Invoke-Cli @("write", "-compress", "zstd", $nImg, "/zstd.txt", $bigComp)
    $null = Invoke-Cli @("write", "-compress", "zlib", $nImg, "/zlib.txt", $bigComp)
    $null = Invoke-Cli @("write", "-compress", "lzo", $nImg, "/lzo.txt", $bigComp)
    $null = Invoke-Cli @("subvol", "create", $nImg, "/sv")
    $null = Invoke-Cli @("write", $nImg, "/sv/item.txt", $smallFile)
    $null = Invoke-Cli @("subvol", "snapshot", "-r", $nImg, "/sv", "/sv_snap")

    $chkRes = Invoke-Cli @("check", "-data", $nImg)
    if ($chkRes.Output -notmatch 'check:\s+errors=0\s+repaired=0\s+remaining=0') {
        throw "Native s=$ss check -data failed:`n$($chkRes.Output)"
    }
    $wslNImg = To-WslPath $nImg
    $null = Invoke-WslBash @"
set -euo pipefail
cp '$wslNImg' /tmp/p8-ns${ss}-`$`$.img
trap 'rm -f /tmp/p8-ns${ss}-`$`$.img' EXIT
btrfs check --readonly --check-data-csum /tmp/p8-ns${ss}-`$`$.img
"@

    # Linux mkfs.btrfs -s $ss -n $ss -> CLI RW + zstd/lzo + snapshot -> WSL2 btrfs check
    $lImg = Join-Path $workRoot "linux_s${ss}.img"
    $wslLImg = To-WslPath $lImg
    $null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p8-ls${ss}-`$`$
mkdir -p "`$WORK"; trap 'rm -rf "`$WORK"' EXIT
truncate -s 128M "`$WORK/s.img"
mkfs.btrfs -q -f -s $ss -n $ss "`$WORK/s.img"
cp "`$WORK/s.img" '$wslLImg'
"@
    $null = Invoke-Cli @("write", $lImg, "/raw.bin", $bigRaw)
    $null = Invoke-Cli @("write", "-compress", "zstd", $lImg, "/zstd.txt", $bigComp)
    $null = Invoke-Cli @("write", "-compress", "lzo", $lImg, "/lzo.txt", $bigComp)
    $null = Invoke-Cli @("subvol", "create", $lImg, "/sv")
    $null = Invoke-Cli @("write", $lImg, "/sv/item.txt", $smallFile)
    $null = Invoke-Cli @("subvol", "snapshot", "-r", $lImg, "/sv", "/sv_snap")
    $chkRes2 = Invoke-Cli @("check", "-data", $lImg)
    if ($chkRes2.Output -notmatch 'check:\s+errors=0\s+repaired=0\s+remaining=0') {
        throw "Linux-mkfs s=$ss check -data failed:`n$($chkRes2.Output)"
    }
    $null = Invoke-WslBash @"
set -euo pipefail
cp '$wslLImg' /tmp/p8-lschk${ss}-`$`$.img
trap 'rm -f /tmp/p8-lschk${ss}-`$`$.img' EXIT
btrfs check --readonly --check-data-csum /tmp/p8-lschk${ss}-`$`$.img
"@
    Write-Host "  PASS: s=$ss native mkfs + Linux mkfs bidirectional RW/compress/snapshot + btrfs check 0 errors"
}

# =====================================================================
# 3/4: Graceful Read-Only Fallback (unknown CompatROFlags bit 1<<60)
# =====================================================================
Write-Host "`n=== [Phase 8 3/4] Graceful Read-Only Fallback (unknown CompatROFlags) ==="
$roImg = Join-Path $workRoot "p8_compat_ro.img"
$null = Invoke-Cli @("mkfs", "-size", "64M", "-label", "p8-ro", "-force", $roImg)
$null = Invoke-Cli @("write", $roImg, "/hello.txt", $smallFile)

$wslRoImg = To-WslPath $roImg
$null = Invoke-WslBash @"
set -euo pipefail
python3 - '$wslRoImg' << 'PY'
import struct, sys
POLY = 0x82F63B78
TABLE = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ POLY if (c & 1) else (c >> 1)
    TABLE.append(c)
def crc_raw(d):
    c = 0xFFFFFFFF
    for b in d:
        c = TABLE[(c ^ b) & 0xFF] ^ (c >> 8)
    return struct.pack("<I", c)

p = sys.argv[1]
buf = bytearray(open(p, "rb").read())
sb0 = buf[0x10000:0x11000]
c0 = crc_raw(sb0[0x20:])
calc = (lambda d: crc_raw(d)) if bytes(sb0[0:4]) == c0 else (lambda d: struct.pack("<I", struct.unpack("<I", crc_raw(d))[0] ^ 0xFFFFFFFF))

for off in (0x10000, 0x4000000):
    if off + 4096 <= len(buf) and buf[off+0x40:off+0x48] == b"_BHRfS_M":
        cur = struct.unpack_from("<Q", buf, off + 0xB4)[0]
        struct.pack_into("<Q", buf, off + 0xB4, cur | (1 << 60))
        buf[off:off+4] = calc(buf[off+0x20:off+0x1000])
open(p, "wb").write(buf)
PY
"@

$rInsp = Invoke-Cli @("inspect", $roImg)
$rLs   = Invoke-Cli @("ls", $roImg, "/")
$rCat  = Invoke-Cli @("cat", $roImg, "/hello.txt")
$rVer  = Invoke-Cli @("verify", $roImg)
$rChk  = Invoke-Cli @("check", $roImg)
if ($rCat.Output.Trim() -ne "phase8-subvol-content") {
    throw "cat on unknown-CompatRO image mismatch: '$($rCat.Output)'"
}
$rWr   = Invoke-Cli @("write", $roImg, "/blocked.txt", $smallFile) -AllowFail
$rMk   = Invoke-Cli @("mkdir", $roImg, "/blocked_dir") -AllowFail
$rRepR = Invoke-Cli @("check", "-repair", $roImg) -AllowFail
if ($rWr.ExitCode -eq 0 -or $rMk.ExitCode -eq 0 -or $rRepR.ExitCode -eq 0) {
    throw "Expected write/mkdir/check -repair to be rejected on unknown CompatROFlags! exits=$($rWr.ExitCode)/$($rMk.ExitCode)/$($rRepR.ExitCode)"
}
Write-Host "  PASS [3/4]: unknown CompatROFlags (1<<60) allowed inspect/ls/cat/verify/check and safely blocked write/mkdir/repair!"

# =====================================================================
# 4/4: Live WinFsp 2.2 on vs-ws25-2 (EA + DOSATTRIB + -hide-dot-files + 64K sector mount)
# =====================================================================
if ($SkipVm) {
    Write-Host "`n=== [Phase 8 4/4] Skipped VM tests (-SkipVm) ==="
    Write-Host "PHASE8_HARDENING_PASS ($Name, host-only)"
    exit 0
}

Write-Host "`n=== [Phase 8 4/4] Live WinFsp on vs-ws25-2 (EA, user.DOSATTRIB, -hide-dot-files, 64K sector mount) ==="
if (-not (Test-Path $VmConfigPath)) { throw "VM config not found: $VmConfigPath" }
$cfg = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json
$sshOpts = @(
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-i", $cfg.sshKey
)
$sshTarget = "$($cfg.user)@$($cfg.host)"
$remoteDir = "C:\Windows\Temp\btrfs-phase8-$Name"
$remoteScp = $remoteDir.Replace('\', '/')

# Prepare p8_ea.img and p8_64k.img locally
$eaImg = Join-Path $workRoot "p8_ea.img"
$s64Img = Join-Path $workRoot "p8_64k.img"
$null = Invoke-Cli @("mkfs", "-size", "128M", "-label", "p8-ea", "-force", $eaImg)
$null = Invoke-Cli @("write", $eaImg, "/.hidden_dot", $smallFile)
$null = Invoke-Cli @("write", $eaImg, "/normal.txt", $smallFile)
$null = Invoke-Cli @("mkfs", "-sectorsize", "65536", "-nodesize", "65536", "-size", "128M", "-label", "p8-64k", "-force", $s64Img)

$workerSrc = Join-Path $repoRoot "tests\vm_phase8_worker.ps1"
$binName = [IO.Path]::GetFileName($Binary)

try {
    & ssh @sshOpts $sshTarget "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""
    if ($LASTEXITCODE -ne 0) { throw "Remote mkdir failed" }

    & scp @sshOpts $Binary "${sshTarget}:${remoteScp}/${binName}"
    if ($LASTEXITCODE -ne 0) { throw "SCP binary failed" }
    & scp @sshOpts $workerSrc "${sshTarget}:${remoteScp}/vm_phase8_worker.ps1"
    if ($LASTEXITCODE -ne 0) { throw "SCP worker failed" }
    & scp @sshOpts $eaImg "${sshTarget}:${remoteScp}/p8_ea.img"
    if ($LASTEXITCODE -ne 0) { throw "SCP p8_ea.img failed" }
    & scp @sshOpts $s64Img "${sshTarget}:${remoteScp}/p8_64k.img"
    if ($LASTEXITCODE -ne 0) { throw "SCP p8_64k.img failed" }

    & ssh @sshOpts $sshTarget "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $remoteDir\vm_phase8_worker.ps1 -BinaryPath $remoteDir\$binName -EaImagePath $remoteDir\p8_ea.img -Sec64kImagePath $remoteDir\p8_64k.img -MountPoint ${DriveLetter}: -WorkDir $remoteDir"
    if ($LASTEXITCODE -ne 0) { throw "VM Phase 8 worker failed (exit=$LASTEXITCODE)" }

    $vmResLocal = Join-Path $workRoot "phase8_vm_result.json"
    & scp @sshOpts "${sshTarget}:${remoteScp}/p8_ea.img" $eaImg
    if ($LASTEXITCODE -ne 0) { throw "SCP download p8_ea.img failed" }
    & scp @sshOpts "${sshTarget}:${remoteScp}/p8_64k.img" $s64Img
    if ($LASTEXITCODE -ne 0) { throw "SCP download p8_64k.img failed" }
    & scp @sshOpts "${sshTarget}:${remoteScp}/phase8_vm_result.json" $vmResLocal
    if ($LASTEXITCODE -ne 0) { throw "SCP download result JSON failed" }
} finally {
    & ssh @sshOpts $sshTarget "powershell -NoProfile -NonInteractive -Command `"Remove-Item -Recurse -Force '$remoteDir' -ErrorAction SilentlyContinue`"" 2>$null | Out-Null
}

$vmRes = Get-Content -Raw $vmResLocal | ConvertFrom-Json
$want64kSha = $vmRes.sec64kBigSha256

# Cross-verify downloaded p8_ea.img & p8_64k.img in WSL2 Linux 6.18!
$wslEaImg = To-WslPath $eaImg
$wslS64Img = To-WslPath $s64Img
$null = Invoke-WslBash @"
set -euo pipefail
WORK=/tmp/p8-vm-verify-`$`$
mkdir -p "`$WORK/mnt"
cleanup() { umount "`$WORK/mnt" 2>/dev/null || true; rm -rf "`$WORK"; }
trap cleanup EXIT

cp '$wslEaImg' "`$WORK/ea.img"
btrfs check --readonly --check-data-csum "`$WORK/ea.img"
mount -o loop,ro "`$WORK/ea.img" "`$WORK/mnt"

# Verify EA bridged to Linux user.* xattr (MYATTR present with updated value, BINTAG deleted)
test "`$(getfattr --only-values -n user.MYATTR "`$WORK/mnt/ea_file.txt")" = "value-2-updated"
if getfattr -n user.BINTAG "`$WORK/mnt/ea_file.txt" >/dev/null 2>&1; then
  echo "ERROR: deleted EA user.BINTAG still exists!" >&2
  exit 1
fi

# Verify user.DOSATTRIB on dos_file.txt (0x27 = RO|Hidden|System|Archive) and dos_dir (includes 0x06 = Hidden|System)
DOS_FILE_VAL="`$(getfattr --only-values -n user.DOSATTRIB "`$WORK/mnt/dos_file.txt")"
DOS_DIR_VAL="`$(getfattr --only-values -n user.DOSATTRIB "`$WORK/mnt/dos_dir")"
echo "Linux getfattr user.DOSATTRIB: dos_file.txt=`$DOS_FILE_VAL dos_dir=`$DOS_DIR_VAL"
python3 - "`$DOS_FILE_VAL" "`$DOS_DIR_VAL" << 'PY'
import sys
def parse_dos(s):
    s = s.strip().rstrip('\x00')
    assert s.lower().startswith("0x"), f"unexpected DOSATTRIB format: {s!r}"
    return int(s, 16)
fv = parse_dos(sys.argv[1])
dv = parse_dos(sys.argv[2])
assert (fv & 0x27) == 0x27, f"dos_file.txt DOSATTRIB 0x{fv:x} missing 0x27"
assert (dv & 0x06) == 0x06, f"dos_dir DOSATTRIB 0x{dv:x} missing 0x06"
PY
umount "`$WORK/mnt"

# Verify 64 KiB sector image modified via live WinFsp passes Linux btrfs check --readonly --check-data-csum
cp '$wslS64Img' "`$WORK/s64.img"
btrfs check --readonly --check-data-csum "`$WORK/s64.img"
"@

# Also verify 64 KiB image via CLI check -data and verify big64k.bin SHA-256!
$chk64 = Invoke-Cli @("check", "-data", $s64Img)
if ($chk64.Output -notmatch 'check:\s+errors=0\s+repaired=0\s+remaining=0') {
    throw "Post-WinFsp 64K image check -data failed:`n$($chk64.Output)"
}
$cat64Path = Join-Path $workRoot "big64k_out.bin"
$proc = Start-Process -FilePath $Binary -ArgumentList @("cat", $s64Img, "/big64k.bin") -RedirectStandardOutput $cat64Path -NoNewWindow -PassThru -Wait
if ($proc.ExitCode -ne 0) { throw "CLI cat /big64k.bin failed (exit=$($proc.ExitCode))" }
$got64Sha = Get-Sha256Hex ([IO.File]::ReadAllBytes($cat64Path))
if ($got64Sha -ne $want64kSha) {
    throw "64K big64k.bin CLI readback SHA-256 mismatch: got=$got64Sha want=$want64kSha"
}

Write-Host "`n================================================================="
Write-Host "PHASE8_HARDENING_PASS ($Name): ALL 4/4 CHECKS VERIFIED!"
Write-Host "================================================================="
