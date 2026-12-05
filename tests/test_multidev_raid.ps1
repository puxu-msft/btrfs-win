param(
    [Parameter(Mandatory=$true)][string]$Binary,
    [Parameter(Mandatory=$true)][string]$Name,
    [switch]$SkipVm,
    [string]$VmConfigPath = "",
    [string]$MountPoint = "",
    [string]$Distro = "Ubuntu-24.04"
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$binFull = [System.IO.Path]::GetFullPath($Binary)
if (-not (Test-Path $binFull)) {
    throw "Binary not found: $binFull"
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

function New-MultiDevImages([string]$OutDir, [int]$Count, [int]$SizeMiB, [string]$MkfsArgs) {
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $paths = @()
    $sb = New-Object System.Text.StringBuilder
    $null = $sb.AppendLine("set -euo pipefail")
    $null = $sb.AppendLine('WORK=/tmp/p5-mkfs-$$')
    $null = $sb.AppendLine('mkdir -p "$WORK"; trap ''rm -rf "$WORK"'' EXIT')
    for ($i = 1; $i -le $Count; $i++) {
        $p = Join-Path $OutDir "d$i.img"
        $paths += $p
        $null = $sb.AppendLine("truncate -s ${SizeMiB}M `"`$WORK/d$i.img`"")
    }
    $devList = (1..$Count | ForEach-Object { "`"`$WORK/d$_.img`"" }) -join " "
    $null = $sb.AppendLine("mkfs.btrfs -q -f $MkfsArgs $devList")
    for ($i = 1; $i -le $Count; $i++) {
        $wp = Convert-ToWslPath $paths[$i-1]
        $null = $sb.AppendLine("cp `"`$WORK/d$i.img`" '$wp'")
    }
    $null = Invoke-WslBash $sb.ToString()
    return $paths
}

function Invoke-WslMultiDevOracle([string[]]$Paths, [hashtable]$ExpectedFiles, [bool]$MountKernel, [bool]$RwProbe, [string]$ExtraCheckScript = "") {
    $manifestPath = Join-Path (Split-Path -Parent $Paths[0]) "oracle_manifest.json"
    [System.IO.File]::WriteAllText($manifestPath, ($ExpectedFiles | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    $wslManifest = Convert-ToWslPath $manifestPath

    $sb = New-Object System.Text.StringBuilder
    $null = $sb.AppendLine("set -euo pipefail")
    $null = $sb.AppendLine('exec 9>/tmp/btrfs-win-wsl-loop.lock')
    $null = $sb.AppendLine('flock -x 9')
    $null = $sb.AppendLine('WORK=/tmp/p5-oracle-$$')
    $null = $sb.AppendLine('mkdir -p "$WORK/mnt"')
    $null = $sb.AppendLine('LOOPS=()')
    $null = $sb.AppendLine('cleanup() { umount "$WORK/mnt" 2>/dev/null || true; for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null || true; done; rm -rf "$WORK"; }')
    $null = $sb.AppendLine('trap cleanup EXIT')
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        $wp = Convert-ToWslPath $Paths[$i]
        $idx = $i + 1
        $null = $sb.AppendLine("cp '$wp' `"`$WORK/d$idx.img`"")
        $null = $sb.AppendLine("L=`$(losetup -f --show `"`$WORK/d$idx.img`")")
        $null = $sb.AppendLine('LOOPS+=("$L")')
    }
    $null = $sb.AppendLine('# Verify all attached loops are distinct (guard against external losetup -D)')
    $null = $sb.AppendLine('UNIQ=$(printf "%s\n" "${LOOPS[@]}" | sort -u | wc -l)')
    $null = $sb.AppendLine('if [ "$UNIQ" -ne "${#LOOPS[@]}" ]; then echo "TRANSIENT_LOOP_RACE"; exit 86; fi')
    $null = $sb.AppendLine('btrfs device scan "${LOOPS[@]}"')
    $null = $sb.AppendLine('btrfs check --readonly --check-data-csum "${LOOPS[0]}"')
    if ($ExtraCheckScript) {
        $null = $sb.AppendLine($ExtraCheckScript)
    }
    if ($MountKernel) {
        $null = $sb.AppendLine('DEV_OPTS=""')
        $null = $sb.AppendLine('for l in "${LOOPS[@]}"; do DEV_OPTS="${DEV_OPTS},device=${l}"; done')
        $null = $sb.AppendLine('mount -t btrfs -o "ro${DEV_OPTS}" "${LOOPS[0]}" "$WORK/mnt"')
        $null = $sb.AppendLine("python3 - `"`$WORK/mnt`" '$wslManifest' << 'PY'")
        $null = $sb.AppendLine('import hashlib, json, os, sys')
        $null = $sb.AppendLine('root = sys.argv[1]')
        $null = $sb.AppendLine('want = json.load(open(sys.argv[2], "r", encoding="utf-8"))')
        $null = $sb.AppendLine('for rel, exp in want.items():')
        $null = $sb.AppendLine('    p = os.path.join(root, rel.lstrip("/"))')
        $null = $sb.AppendLine('    assert os.path.isfile(p), f"missing {rel}"')
        $null = $sb.AppendLine('    got = hashlib.sha256(open(p, "rb").read()).hexdigest()')
        $null = $sb.AppendLine('    assert got == exp, f"{rel} sha256 mismatch: {got} != {exp}"')
        $null = $sb.AppendLine('print(f"LINUX_MOUNT_OK={len(want)}")')
        $null = $sb.AppendLine('PY')
        $null = $sb.AppendLine('umount "$WORK/mnt"')
        if ($RwProbe) {
            $null = $sb.AppendLine('mount -t btrfs -o "rw${DEV_OPTS}" "${LOOPS[0]}" "$WORK/mnt"')
            $null = $sb.AppendLine('dd if=/dev/urandom of="$WORK/mnt/linux_rw_probe.bin" bs=4096 count=32 status=none')
            $null = $sb.AppendLine('sync')
            $null = $sb.AppendLine('umount "$WORK/mnt"')
            $null = $sb.AppendLine('btrfs check --readonly --check-data-csum "${LOOPS[0]}"')
        }
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            return Invoke-WslBash $sb.ToString()
        } catch {
            if ($attempt -lt 3 -and ($_.Exception.Message -match 'TRANSIENT_LOOP_RACE|device \d+ is missing|No such file or directory')) {
                Start-Sleep -Milliseconds 500
                continue
            }
            throw
        }
    }
}

# Language-agnostic WSL2 helper that inspects a multi-device Btrfs volume via Linux btrfs-progs
# and returns exact physical (devid, offset) replicas of the root tree block and a target file's first extent.
function Get-ReplicaLocationsViaWsl([string[]]$Paths, [string]$FileName) {
    $sb = New-Object System.Text.StringBuilder
    $null = $sb.AppendLine("set -euo pipefail")
    $null = $sb.AppendLine('exec 9>/tmp/btrfs-win-wsl-loop.lock')
    $null = $sb.AppendLine('flock -x 9')
    $null = $sb.AppendLine('WORK=/tmp/p5-loc-$$')
    $null = $sb.AppendLine('mkdir -p "$WORK"; LOOPS=()')
    $null = $sb.AppendLine('cleanup() { for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null || true; done; rm -rf "$WORK"; }')
    $null = $sb.AppendLine('trap cleanup EXIT')
    for ($i = 0; $i -lt $Paths.Count; $i++) {
        $wp = Convert-ToWslPath $Paths[$i]
        $idx = $i + 1
        $null = $sb.AppendLine("cp '$wp' `"`$WORK/d$idx.img`"")
        $null = $sb.AppendLine("L=`$(losetup -f --show `"`$WORK/d$idx.img`")")
        $null = $sb.AppendLine('LOOPS+=("$L")')
    }
    $null = $sb.AppendLine('UNIQ=$(printf "%s\n" "${LOOPS[@]}" | sort -u | wc -l)')
    $null = $sb.AppendLine('if [ "$UNIQ" -ne "${#LOOPS[@]}" ]; then echo "TRANSIENT_LOOP_RACE"; exit 86; fi')
    $null = $sb.AppendLine('btrfs device scan "${LOOPS[@]}" >/dev/null')
    $null = $sb.AppendLine("python3 - `"`${LOOPS[0]}`" '$FileName' << 'PY'")
    $null = $sb.AppendLine(@'
import json, re, subprocess, sys

dev0, target_name = sys.argv[1], sys.argv[2]
sb = subprocess.check_output(["btrfs", "inspect-internal", "dump-super", dev0], text=True)
root_logical = int(re.search(r"^root\s+(\d+)", sb, re.M).group(1))

chunks_txt = subprocess.check_output(["btrfs", "inspect-internal", "dump-tree", "-t", "3", dev0], text=True)
chunks = []
cur = None
for line in chunks_txt.splitlines():
    m = re.search(r"item \d+ key \(FIRST_CHUNK_TREE CHUNK_ITEM (\d+)\)", line)
    if m:
        if cur: chunks.append(cur)
        cur = {"logical": int(m.group(1)), "stripes": []}
        continue
    if cur is None: continue
    ml = re.search(r"length (\d+) owner \d+ stripe_len (\d+) type (.+)$", line)
    if ml:
        cur["length"] = int(ml.group(1))
        cur["stripe_len"] = int(ml.group(2))
        cur["type"] = ml.group(3).strip()
    mn = re.search(r"num_stripes (\d+) sub_stripes (\d+)", line)
    if mn:
        cur["num_stripes"] = int(mn.group(1))
        cur["sub_stripes"] = int(mn.group(2))
    ms = re.search(r"stripe \d+ devid (\d+) offset (\d+)", line)
    if ms:
        cur["stripes"].append({"devid": int(ms.group(1)), "offset": int(ms.group(2))})
if cur: chunks.append(cur)

def map_logical(logical):
    for c in chunks:
        if c["logical"] <= logical < c["logical"] + c["length"]:
            rel = logical - c["logical"]
            t = c["type"]
            sl = c["stripe_len"]
            if "RAID10" in t:
                sub = c["sub_stripes"]
                groups = len(c["stripes"]) // sub
                snr = rel // sl
                soff = rel % sl
                g = snr % groups
                row = snr // groups
                return [{"devid": c["stripes"][g*sub+j]["devid"], "offset": c["stripes"][g*sub+j]["offset"] + row*sl + soff} for j in range(sub)]
            elif "RAID0" in t:
                n = len(c["stripes"])
                snr = rel // sl
                soff = rel % sl
                s = c["stripes"][snr % n]
                return [{"devid": s["devid"], "offset": s["offset"] + (snr // n)*sl + soff}]
            else:
                return [{"devid": s["devid"], "offset": s["offset"] + rel} for s in c["stripes"]]
    raise RuntimeError(f"unmapped logical {logical}")

fs_txt = subprocess.check_output(["btrfs", "inspect-internal", "dump-tree", "-t", "5", dev0], text=True)
ino = None
cur_ino = None
for line in fs_txt.splitlines():
    ml = re.search(r"location key \((\d+) INODE_ITEM 0\)", line)
    if ml: cur_ino = int(ml.group(1))
    mn = re.search(r"^\s*name: (.+)$", line)
    if mn and cur_ino is not None:
        if mn.group(1).strip() == target_name:
            ino = cur_ino
        cur_ino = None
assert ino is not None, f"file {target_name} not found in FS_TREE"

ext_logical = None
active = False
for line in fs_txt.splitlines():
    mi = re.search(r"item \d+ key \((\d+) EXTENT_DATA (\d+)\)", line)
    if mi:
        active = (int(mi.group(1)) == ino and int(mi.group(2)) == 0)
        continue
    if re.search(r"item \d+ key \(", line):
        active = False
        continue
    if active:
        md = re.search(r"extent data disk byte (\d+) nr (\d+)", line)
        if md:
            ext_logical = int(md.group(1))
            break
assert ext_logical is not None, f"extent 0 not found for {target_name}"

out = {
    "root_targets": map_logical(root_logical),
    "data0_targets": map_logical(ext_logical),
    "data1_targets": map_logical(ext_logical + 65536),
}
print(json.dumps(out))
PY
'@)
    $raw = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $raw = Invoke-WslBash $sb.ToString()
            break
        } catch {
            if ($attempt -lt 3 -and ($_.Exception.Message -match 'TRANSIENT_LOOP_RACE|device \d+ is missing|No such file or directory')) {
                Start-Sleep -Milliseconds 500
                continue
            }
            throw
        }
    }
    $jsonLine = ($raw -split "`n" | Where-Object { $_.Trim().StartsWith("{") } | Select-Object -Last 1)
    return ($jsonLine | ConvertFrom-Json)
}

function Invoke-CorruptBytes([string]$DiskPath, [int64]$Offset, [int]$Len = 64) {
    $fs = [System.IO.File]::Open($DiskPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
    try {
        $buf = New-Object byte[] $Len
        $null = $fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $null = $fs.Read($buf, 0, $Len)
        for ($i = 0; $i -lt $Len; $i++) { $buf[$i] = $buf[$i] -bxor 0xFF }
        $null = $fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
        $fs.Write($buf, 0, $Len)
        $fs.Flush($true)
    } finally {
        $fs.Dispose()
    }
}

$workDir = Join-Path $repoRoot "tmp\multidev-$Name"
if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir }
New-Item -ItemType Directory -Force $workDir | Out-Null

# Deterministic payloads
$big280k = New-Object byte[] (280 * 1024)
$sha = [System.Security.Cryptography.SHA256]::Create()
for ($p = 0; $p -lt $big280k.Length; $p += 32) {
    $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("p5_suite_big:$p"))
    [Array]::Copy($h, 0, $big280k, $p, 32)
}
$mod96k = New-Object byte[] (96 * 1024)
for ($p = 0; $p -lt $mod96k.Length; $p += 32) {
    $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("p5_suite_mod:$p"))
    [Array]::Copy($h, 0, $mod96k, $p, 32)
}
$drop2m = New-Object byte[] (2 * 1024 * 1024)
for ($p = 0; $p -lt $drop2m.Length; $p += 32) {
    $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("p5_suite_drop:$p"))
    [Array]::Copy($h, 0, $drop2m, $p, 32)
}
$sha.Dispose()

$sbC = New-Object System.Text.StringBuilder (200 * 1024 + 128)
$ci = 0
while ($sbC.Length -lt 200 * 1024) {
    $null = $sbC.AppendFormat("P5_SUITE_ZSTD_LINE_{0:D6}_CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC`n", $ci)
    $ci++
}
$comp200k = [System.Text.Encoding]::UTF8.GetBytes($sbC.ToString().Substring(0, 200 * 1024))

$bigFile  = Join-Path $workDir "big280k.bin";  [System.IO.File]::WriteAllBytes($bigFile,  $big280k)
$compFile = Join-Path $workDir "comp200k.bin"; [System.IO.File]::WriteAllBytes($compFile, $comp200k)
$modFile  = Join-Path $workDir "mod96k.bin";   [System.IO.File]::WriteAllBytes($modFile,  $mod96k)
$dropFile = Join-Path $workDir "drop2m.bin";   [System.IO.File]::WriteAllBytes($dropFile, $drop2m)

$bigSha  = Get-BytesSha256 $big280k
$compSha = Get-BytesSha256 $comp200k
$modSha  = Get-BytesSha256 $mod96k

# ==============================================================================
# PART 1: 5 Multi-device RAID & RST layouts (Write + Compress + Reflink + Snap)
# ==============================================================================
$layouts = @(
    @{ Name = "raid0_raid1";     Count = 2; Size = 192; Mkfs = "-d raid0 -m raid1";                        Kernel = $true;  RST = $false },
    @{ Name = "raid1_raid1";     Count = 2; Size = 192; Mkfs = "-d raid1 -m raid1";                        Kernel = $true;  RST = $false },
    @{ Name = "raid10_raid1c3";  Count = 4; Size = 192; Mkfs = "-d raid10 -m raid1c3";                     Kernel = $true;  RST = $false },
    @{ Name = "raid1c4_raid1c4"; Count = 4; Size = 192; Mkfs = "-d raid1c4 -m raid1c4";                    Kernel = $true;  RST = $false },
    @{ Name = "rst_raid0_raid1"; Count = 2; Size = 192; Mkfs = "-O raid-stripe-tree -d raid0 -m raid1";    Kernel = $false; RST = $true  }
)

Write-Host "=== [Phase 5 1/5] Multi-device RAID family & RAID_STRIPE_TREE (5 layouts) ==="
foreach ($ly in $layouts) {
    Write-Host "  -> Testing layout $($ly.Name) ($($ly.Count) disks, $($ly.Mkfs)) ..."
    $dir = Join-Path $workDir "layout_$($ly.Name)"
    $disks = New-MultiDevImages $dir $ly.Count $ly.Size $ly.Mkfs
    $spec = $disks -join ","

    $null = Invoke-Cli @("inspect", $spec)
    $null = Invoke-Cli @("mkdir", $spec, "/data")
    $null = Invoke-Cli @("write", $spec, "/data/big.bin", $bigFile)
    $null = Invoke-Cli @("write", "-compress", "zstd", $spec, "/data/comp.bin", $compFile)
    $null = Invoke-Cli @("reflink", $spec, "/data/big.bin", "/data/clone.bin")
    $null = Invoke-Cli @("subvol", "create", $spec, "/sv")
    $null = Invoke-Cli @("write", $spec, "/sv/item.bin", $bigFile)
    $null = Invoke-Cli @("subvol", "snapshot", "-r", $spec, "/sv", "/sv_ro")
    $null = Invoke-Cli @("write", $spec, "/sv/item.bin", $modFile)
    if ($ly.RST) {
        $null = Invoke-Cli @("write", $spec, "/data/rst_temp.bin", $modFile)
        $null = Invoke-Cli @("rm", $spec, "/data/rst_temp.bin")
    }
    $null = Invoke-Cli @("verify", $spec)

    # Engine readback SHA-256 check
    if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $spec, "/data/big.bin"))) -ne $bigSha) { throw "$($ly.Name): /data/big.bin mismatch" }
    if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $spec, "/data/comp.bin"))) -ne $compSha) { throw "$($ly.Name): /data/comp.bin mismatch" }
    if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $spec, "/data/clone.bin"))) -ne $bigSha) { throw "$($ly.Name): /data/clone.bin mismatch" }
    if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $spec, "/sv/item.bin"))) -ne $modSha) { throw "$($ly.Name): /sv/item.bin mismatch" }
    if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $spec, "/sv_ro/item.bin"))) -ne $bigSha) { throw "$($ly.Name): /sv_ro/item.bin mismatch" }

    $expected = @{
        "/data/big.bin"   = $bigSha
        "/data/comp.bin"  = $compSha
        "/data/clone.bin" = $bigSha
        "/sv/item.bin"    = $modSha
        "/sv_ro/item.bin" = $bigSha
    }
    $extra = ""
    if ($ly.RST) {
        $extra = @'
RST_DUMP=$(btrfs inspect-internal dump-tree -t 12 "${LOOPS[0]}")
echo "$RST_DUMP" | grep -q "RAID_STRIPE" || { echo "MISSING RAID_STRIPE in tree 12"; exit 1; }
echo "$RST_DUMP" | grep -q "encoding: RAID0" || { echo "MISSING encoding: RAID0 in tree 12"; exit 1; }
echo "RST_TREE12_VERIFIED"
'@
    }
    $null = Invoke-WslMultiDevOracle $disks $expected $ly.Kernel $ly.Kernel $extra
}

# ==============================================================================
# PART 2: Fault Injection, Scrub Detection & Scrub -repair
# ==============================================================================
Write-Host "=== [Phase 5 2/5] Fault injection, scrub detection & scrub -repair (RAID1 & RAID10+RAID1C3) ==="

# 2A: 2-disk RAID1 (corrupt 1 disk data + 1 disk root tree block)
$scrubR1Dir = Join-Path $workDir "scrub_raid1"
$r1Disks = New-MultiDevImages $scrubR1Dir 2 192 "-d raid1 -m raid1"
$r1Spec = $r1Disks -join ","
$null = Invoke-Cli @("write", $r1Spec, "/target.bin", $bigFile)
$locsR1 = Get-ReplicaLocationsViaWsl $r1Disks "target.bin"
Invoke-CorruptBytes $r1Disks[$locsR1.root_targets[0].devid - 1] ([int64]$locsR1.root_targets[0].offset + 128)
Invoke-CorruptBytes $r1Disks[$locsR1.data0_targets[0].devid - 1] ([int64]$locsR1.data0_targets[0].offset + 128)
$null = Invoke-Cli @("scrub", $r1Spec) -ExpectFail
$null = Invoke-Cli @("scrub", "-repair", $r1Spec)
$null = Invoke-Cli @("scrub", $r1Spec)
$null = Invoke-WslMultiDevOracle $r1Disks @{ "/target.bin" = $bigSha } $true $false

# 2B: 4-disk RAID10+RAID1C3 (corrupt 2 of 3 RAID1C3 metadata copies + split RAID10 mirrors)
$scrubQDir = Join-Path $workDir "scrub_raid10_1c3"
$qDisks = New-MultiDevImages $scrubQDir 4 192 "-d raid10 -m raid1c3"
$qSpec = $qDisks -join ","
$null = Invoke-Cli @("write", $qSpec, "/target.bin", $bigFile)
$locsQ = Get-ReplicaLocationsViaWsl $qDisks "target.bin"
Invoke-CorruptBytes $qDisks[$locsQ.root_targets[0].devid - 1] ([int64]$locsQ.root_targets[0].offset + 128)
Invoke-CorruptBytes $qDisks[$locsQ.root_targets[1].devid - 1] ([int64]$locsQ.root_targets[1].offset + 128)
Invoke-CorruptBytes $qDisks[$locsQ.data0_targets[0].devid - 1] ([int64]$locsQ.data0_targets[0].offset + 128)
Invoke-CorruptBytes $qDisks[$locsQ.data1_targets[1].devid - 1] ([int64]$locsQ.data1_targets[1].offset + 128)
$null = Invoke-Cli @("scrub", $qSpec) -ExpectFail
$null = Invoke-Cli @("scrub", "-repair", $qSpec)
$null = Invoke-Cli @("scrub", $qSpec)
$null = Invoke-WslMultiDevOracle $qDisks @{ "/target.bin" = $bigSha } $true $false

# ==============================================================================
# PART 3: Online COW Balance Conversions
# ==============================================================================
Write-Host "=== [Phase 5 3/5] Online COW balance conversions (raid0<->raid1, raid1->raid10+raid1c3, -dusage) ==="

# 3A: 2-disk raid0 -> raid1 -> raid0 (with compressed + reflink + RO snapshot)
$bal2Dir = Join-Path $workDir "balance_2dev"
$bal2Disks = New-MultiDevImages $bal2Dir 2 256 "-d raid0 -m raid1"
$bal2Spec = $bal2Disks -join ","
$null = Invoke-Cli @("write", $bal2Spec, "/big.bin", $bigFile)
$null = Invoke-Cli @("write", "-compress", "zstd", $bal2Spec, "/comp.bin", $compFile)
$null = Invoke-Cli @("reflink", $bal2Spec, "/big.bin", "/clone.bin")
$null = Invoke-Cli @("subvol", "create", $bal2Spec, "/sv")
$null = Invoke-Cli @("write", $bal2Spec, "/sv/f.bin", $modFile)
$null = Invoke-Cli @("subvol", "snapshot", "-r", $bal2Spec, "/sv", "/sv_ro")

$null = Invoke-Cli @("balance", "-dconvert", "raid1", $bal2Spec)
$insp1 = Invoke-Cli @("inspect", $bal2Spec)
if ($insp1 -match '(?i)\bDATA[^\r\n]*\bRAID0\b') { throw "balance -dconvert raid1 left DATA|RAID0 chunk:`n$insp1" }
if ($insp1 -notmatch '(?i)\bDATA[^\r\n]*\bRAID1\b') { throw "balance -dconvert raid1 missing DATA|RAID1 chunk:`n$insp1" }
$bal2Expected = @{
    "/big.bin"   = $bigSha
    "/comp.bin"  = $compSha
    "/clone.bin" = $bigSha
    "/sv/f.bin"  = $modSha
    "/sv_ro/f.bin" = $modSha
}
$null = Invoke-WslMultiDevOracle $bal2Disks $bal2Expected $true $false

$null = Invoke-Cli @("balance", "-dconvert", "raid0", $bal2Spec)
$insp2 = Invoke-Cli @("inspect", $bal2Spec)
if ($insp2 -match '(?i)\bDATA[^\r\n]*\bRAID1\b') { throw "balance -dconvert raid0 left DATA|RAID1 chunk:`n$insp2" }
if ($insp2 -notmatch '(?i)\bDATA[^\r\n]*\bRAID0\b') { throw "balance -dconvert raid0 missing DATA|RAID0 chunk:`n$insp2" }
$null = Invoke-WslMultiDevOracle $bal2Disks $bal2Expected $true $true

# 3B: 4-disk raid1+raid1 -> DATA raid10 + METADATA raid1c3 + -dusage 50 defrag
$bal4Dir = Join-Path $workDir "balance_4dev"
$bal4Disks = New-MultiDevImages $bal4Dir 4 256 "-d raid1 -m raid1"
$bal4Spec = $bal4Disks -join ","
$null = Invoke-Cli @("write", $bal4Spec, "/big.bin", $bigFile)
$null = Invoke-Cli @("write", "-compress", "zstd", $bal4Spec, "/comp.bin", $compFile)
$null = Invoke-Cli @("reflink", $bal4Spec, "/comp.bin", "/comp_clone.bin")
$null = Invoke-Cli @("balance", "-dconvert", "raid10", "-mconvert", "raid1c3", $bal4Spec)
$insp4 = Invoke-Cli @("inspect", $bal4Spec)
if ($insp4 -notmatch '(?i)\bDATA[^\r\n]*\bRAID10\b') { throw "4-dev balance missing DATA|RAID10:`n$insp4" }
if ($insp4 -notmatch '(?i)\bMETADATA[^\r\n]*\bRAID1C3\b') { throw "4-dev balance missing METADATA|RAID1C3:`n$insp4" }
$null = Invoke-Cli @("balance", "-dusage", "50", $bal4Spec)
$null = Invoke-WslMultiDevOracle $bal4Disks @{
    "/big.bin"        = $bigSha
    "/comp.bin"       = $compSha
    "/comp_clone.bin" = $compSha
} $true $true

# ==============================================================================
# PART 4: Discard Free-Space Reclamation
# ==============================================================================
Write-Host "=== [Phase 5 4/5] Discard free-space reclamation (protected SB regions intact) ==="
$discDir = Join-Path $workDir "discard_2dev"
$discDisks = New-MultiDevImages $discDir 2 192 "-d raid1 -m raid1"
$discSpec = $discDisks -join ","
$null = Invoke-Cli @("write", $discSpec, "/keep.bin", $bigFile)
$null = Invoke-Cli @("write", $discSpec, "/drop.bin", $dropFile)
$null = Invoke-Cli @("rm", $discSpec, "/drop.bin")
$null = Invoke-Cli @("discard", $discSpec)
if ((Get-BytesSha256 (Invoke-CliBytes @("cat", $discSpec, "/keep.bin"))) -ne $bigSha) {
    throw "discard corrupted /keep.bin!"
}
$null = Invoke-WslMultiDevOracle $discDisks @{ "/keep.bin" = $bigSha } $true $true

# ==============================================================================
# PART 5: Live Windows WinFsp Multi-Device RAID1 Mount & Self-Healing on vs-ws25-2
# ==============================================================================
if (-not $SkipVm) {
    if (-not $VmConfigPath) {
        $VmConfigPath = Join-Path $repoRoot "var\vm.json"
    }
    if (-not (Test-Path $VmConfigPath)) {
        throw "VM config not found at $VmConfigPath (pass -SkipVm to skip VM stage)"
    }
    $cfg = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json
    if (-not $MountPoint) {
        $MountPoint = if ($cfg.mountPoint) { $cfg.mountPoint } else { "Z:" }
    }

    Write-Host "=== [Phase 5 5/5] Live WinFsp multi-device RAID1 mount, write, fault-inject & self-heal on $($cfg.vmName) ($($cfg.host)) ==="
    $vmLocalDir = Join-Path $workDir "vm_raid1"
    $vmDisks = New-MultiDevImages $vmLocalDir 2 192 "-d raid1 -m raid1"
    $vmSpec = $vmDisks -join ","
    $null = Invoke-Cli @("write", $vmSpec, "/pre_heal.bin", $bigFile)
    $vmLocs = Get-ReplicaLocationsViaWsl $vmDisks "pre_heal.bin"
    $d1Target = $vmLocs.data0_targets | Where-Object { $_.devid -eq 1 } | Select-Object -First 1
    if (-not $d1Target) { throw "Could not find devid=1 target for /pre_heal.bin" }
    $corruptOff = [int64]$d1Target.offset + 128

    $sshOpts = @(
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=10",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "-i", $cfg.sshKey
    )
    $sshTarget = "$($cfg.user)@$($cfg.host)"
    $remoteDir = "C:\Windows\Temp\btrfs-p5"
    $remoteDirScp = $remoteDir.Replace("\", "/")
    $binName = (Get-Item $binFull).Name

    & ssh @sshOpts $sshTarget "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""
    if ($LASTEXITCODE -ne 0) { throw "SSH prepare failed" }
    & scp @sshOpts $binFull "${sshTarget}:${remoteDirScp}/${binName}"
    if ($LASTEXITCODE -ne 0) { throw "SCP binary failed" }
    & scp @sshOpts (Join-Path $repoRoot "tests\vm_raid_worker.ps1") "${sshTarget}:${remoteDirScp}/vm_raid_worker.ps1"
    if ($LASTEXITCODE -ne 0) { throw "SCP worker failed" }
    & scp @sshOpts $vmDisks[0] "${sshTarget}:${remoteDirScp}/d1.img"
    if ($LASTEXITCODE -ne 0) { throw "SCP d1.img failed" }
    & scp @sshOpts $vmDisks[1] "${sshTarget}:${remoteDirScp}/d2.img"
    if ($LASTEXITCODE -ne 0) { throw "SCP d2.img failed" }

    $runCmd = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$remoteDir\vm_raid_worker.ps1`" " +
        "-BinaryPath `"$remoteDir\$binName`" -WorkDir `"$remoteDir`" " +
        "-Disk1 `"$remoteDir\d1.img`" -Disk2 `"$remoteDir\d2.img`" " +
        "-CorruptDisk1Offset $corruptOff -ExpectedPreSha256 `"$bigSha`" " +
        "-ResultJson `"$remoteDir\vm_raid_res.json`" -MountPoint `"$MountPoint`""
    & ssh @sshOpts $sshTarget $runCmd
    if ($LASTEXITCODE -ne 0) { throw "Live WinFsp RAID1 VM test FAILED" }

    $outD1 = Join-Path $vmLocalDir "out_d1.img"
    $outD2 = Join-Path $vmLocalDir "out_d2.img"
    $outRes = Join-Path $vmLocalDir "vm_raid_res.json"
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/d1.img" $outD1
    if ($LASTEXITCODE -ne 0) { throw "SCP download out_d1.img failed" }
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/d2.img" $outD2
    if ($LASTEXITCODE -ne 0) { throw "SCP download out_d2.img failed" }
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/vm_raid_res.json" $outRes
    if ($LASTEXITCODE -ne 0) { throw "SCP download vm_raid_res.json failed" }

    $resObj = Get-Content -Raw -Encoding UTF8 $outRes | ConvertFrom-Json
    # Scrub downloaded RAID1 pair (RO) -> must report 0 errors (proving WinFsp RW self-healing worked!).
    $null = Invoke-Cli @("scrub", "$outD1,$outD2")

    $vmExpected = @{
        "/pre_heal.bin"    = $resObj.preSha256
        "/win_raid_big.bin" = $resObj.bigSha256
        "/win_dir/sub.txt" = $resObj.subSha256
    }
    $null = Invoke-WslMultiDevOracle @($outD1, $outD2) $vmExpected $true $true
}

Write-Host ""
Write-Host "================ PHASE 5 MULTI-DEVICE & RAID SUITE PASS ($Name) ================"
