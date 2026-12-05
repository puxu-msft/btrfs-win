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

function Get-BytesSha256([byte[]]$Data) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($Data)).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

$workDir = Join-Path $repoRoot "tmp\modern-$Name"
if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir }
New-Item -ItemType Directory -Force $workDir | Out-Null

$cliImg = Join-Path $workDir "modern_cli.img"
Copy-Item -Force $baseImg $cliImg

# Prepare deterministic test payload files
$sb = New-Object System.Text.StringBuilder (262144 + 128)
$i = 0
while ($sb.Length -lt 262144) {
    $null = $sb.AppendFormat("PHASE4_COMPRESSIBLE_LINE_{0:D6}_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA`n", $i)
    $i++
}
$compBytes = [System.Text.Encoding]::UTF8.GetBytes($sb.ToString().Substring(0, 262144))
$compFile = Join-Path $workDir "comp_256k.bin"
[System.IO.File]::WriteAllBytes($compFile, $compBytes)

$randBytes = New-Object byte[] 65536
$sha = [System.Security.Cryptography.SHA256]::Create()
for ($p = 0; $p -lt $randBytes.Length; $p += 32) {
    $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("p4_rand:$p"))
    [Array]::Copy($h, 0, $randBytes, $p, 32)
}
$sha.Dispose()
$randFile = Join-Path $workDir "rand_64k.bin"
[System.IO.File]::WriteAllBytes($randFile, $randBytes)

$randAlt = New-Object byte[] 65536
for ($k = 0; $k -lt $randAlt.Length; $k++) { $randAlt[$k] = $randBytes[$k] -bxor 0x5A }
$randAltFile = Join-Path $workDir "rand_alt_64k.bin"
[System.IO.File]::WriteAllBytes($randAltFile, $randAlt)

$noteV1   = Join-Path $workDir "note_v1.txt";   [System.IO.File]::WriteAllBytes($noteV1,   [System.Text.Encoding]::UTF8.GetBytes("version-1-initial`n"))
$noteOrig = Join-Path $workDir "note_orig.txt"; [System.IO.File]::WriteAllBytes($noteOrig, [System.Text.Encoding]::UTF8.GetBytes("version-2-origin`n"))
$noteSnap = Join-Path $workDir "note_snap.txt"; [System.IO.File]::WriteAllBytes($noteSnap, [System.Text.Encoding]::UTF8.GetBytes("version-2-snapshot`n"))
$hlFile   = Join-Path $workDir "hl.txt";        [System.IO.File]::WriteAllBytes($hlFile,   [System.Text.Encoding]::UTF8.GetBytes("hardlink-shared-content`n"))
$emptyFile = Join-Path $workDir "empty.bin";    [System.IO.File]::WriteAllBytes($emptyFile, [byte[]]@())

Write-Host "=== [Phase 4 CLI 1/5] Transparent compression writes (zstd / zlib / lzo / fallback) & NOCOW ==="
$null = Invoke-Cli @("write", "-compress", "zstd", $cliImg, "/p4_zstd.bin", $compFile)
$null = Invoke-Cli @("write", "-compress", "zlib", $cliImg, "/p4_zlib.bin", $compFile)
$null = Invoke-Cli @("write", "-compress", "lzo",  $cliImg, "/p4_lzo.bin",  $compFile)
$null = Invoke-Cli @("write", "-compress", "zstd", $cliImg, "/p4_incomp.bin", $randFile)
$null = Invoke-Cli @("write", "-nocow", $cliImg, "/p4_nocow.bin", $randFile)

Write-Host "=== [Phase 4 CLI 2/5] Subvolumes & Snapshots (create / snapshot -r / fork / set-ro / delete) ==="
$null = Invoke-Cli @("subvol", "create", $cliImg, "/sv_work")
$null = Invoke-Cli @("write", $cliImg, "/sv_work/data.bin", $randFile)
$null = Invoke-Cli @("write", $cliImg, "/sv_work/note.txt", $noteV1)
$null = Invoke-Cli @("subvol", "snapshot", $cliImg, "/sv_work", "/snap_rw")
$null = Invoke-Cli @("subvol", "snapshot", "-r", $cliImg, "/sv_work", "/snap_ro")
$svListOut = Invoke-Cli @("subvol", "list", $cliImg)
foreach ($expectSv in @("sv_work", "snap_rw", "snap_ro")) {
    if ($svListOut -notmatch $expectSv) {
        throw "subvol list missing $expectSv`nOUT: $svListOut"
    }
}
# Diverge both origin and writable snapshot; ensure RO snapshot rejects writes
$null = Invoke-Cli @("write", $cliImg, "/sv_work/note.txt", $noteOrig)
$null = Invoke-Cli @("write", $cliImg, "/snap_rw/note.txt", $noteSnap)
$null = Invoke-Cli @("write", $cliImg, "/snap_ro/blocked.txt", $noteV1) -ExpectFail

# Toggle set-ro false -> write -> set-ro true -> reject write
$null = Invoke-Cli @("subvol", "set-ro", $cliImg, "/snap_ro", "false")
$null = Invoke-Cli @("write", $cliImg, "/snap_ro/after_rw.txt", $noteV1)
$null = Invoke-Cli @("subvol", "set-ro", $cliImg, "/snap_ro", "true")
$null = Invoke-Cli @("write", $cliImg, "/snap_ro/blocked2.txt", $noteV1) -ExpectFail

# Snapshot of snapshot + delete original subvol (tests FULL_BACKREF preservation!)
$null = Invoke-Cli @("subvol", "create", $cliImg, "/sv_temp")
$null = Invoke-Cli @("subvol", "delete", $cliImg, "/sv_temp")
$null = Invoke-Cli @("subvol", "snapshot", $cliImg, "/snap_rw", "/snap_rw2")
$null = Invoke-Cli @("subvol", "delete", $cliImg, "/sv_work")

Write-Host "=== [Phase 4 CLI 3/5] Reflink zero-copy clones (full, range, compressed, NOCOW COW fallback) ==="
$null = Invoke-Cli @("reflink", $cliImg, "/p4_incomp.bin", "/p4_ref_full.bin")
$null = Invoke-Cli @("reflink", $cliImg, "/p4_zstd.bin", "/p4_ref_zstd.bin")
$null = Invoke-Cli @("write", $cliImg, "/p4_ref_range.bin", $emptyFile)
$null = Invoke-Cli @("reflink", $cliImg, "/p4_incomp.bin", "/p4_ref_range.bin", "4096", "8192", "32768")

# Reflink NOCOW file -> overwrite original -> clone MUST stay intact!
$null = Invoke-Cli @("reflink", $cliImg, "/p4_nocow.bin", "/p4_nocow_clone.bin")
$null = Invoke-Cli @("write", "-nocow", $cliImg, "/p4_nocow.bin", $randAltFile)

Write-Host "=== [Phase 4 CLI 4/5] Hard links (ln), Xattrs (xattr), and chattr (+C/-C/+m/-m) ==="
$null = Invoke-Cli @("write", $cliImg, "/hl_a.txt", $hlFile)
$null = Invoke-Cli @("mkdir", $cliImg, "/hl_sub")
$null = Invoke-Cli @("ln", $cliImg, "/hl_a.txt", "/hl_b.txt")
$null = Invoke-Cli @("ln", $cliImg, "/hl_a.txt", "/hl_sub/hl_c.txt")
$null = Invoke-Cli @("rm", $cliImg, "/hl_a.txt")

$null = Invoke-Cli @("xattr", "set", $cliImg, "/hl_b.txt", "user.btrfs_win", "hello-xattr-p4")
$null = Invoke-Cli @("xattr", "set", $cliImg, "/hl_b.txt", "user.dropme", "bye")
$null = Invoke-Cli @("xattr", "rm",  $cliImg, "/hl_b.txt", "user.dropme")
$xLs = Invoke-Cli @("xattr", "ls",  $cliImg, "/hl_b.txt")
$xVal = Invoke-Cli @("xattr", "get", $cliImg, "/hl_b.txt", "user.btrfs_win")
if ($xLs -notmatch "user\.btrfs_win" -or $xLs -match "user\.dropme" -or $xVal -ne "hello-xattr-p4") {
    throw "CLI xattr verification failed: ls='$xLs' val='$xVal'"
}

$null = Invoke-Cli @("chattr", $cliImg, "/hl_b.txt", "+m")
$null = Invoke-Cli @("chattr", $cliImg, "/hl_b.txt", "-m")
$null = Invoke-Cli @("chattr", $cliImg, "/p4_nocow.bin", "-C")
$null = Invoke-Cli @("chattr", $cliImg, "/p4_nocow.bin", "+C")

# Run binary's own verify first
$null = Invoke-Cli @("verify", $cliImg)

Write-Host "=== [Phase 4 CLI 5/5] WSL2 Linux 6.18 deep oracle verification ==="
$expectedRange = New-Object byte[] (8192 + 32768)
[Array]::Copy($randBytes, 4096, $expectedRange, 8192, 32768)

$oracleSpec = [ordered]@{
    compSha       = (Get-BytesSha256 $compBytes)
    randSha       = (Get-BytesSha256 $randBytes)
    randAltSha    = (Get-BytesSha256 $randAlt)
    rangeSha      = (Get-BytesSha256 $expectedRange)
    noteV1Sha     = (Get-BytesSha256 ([System.Text.Encoding]::UTF8.GetBytes("version-1-initial`n")))
    noteSnapSha   = (Get-BytesSha256 ([System.Text.Encoding]::UTF8.GetBytes("version-2-snapshot`n")))
    hlSha         = (Get-BytesSha256 ([System.Text.Encoding]::UTF8.GetBytes("hardlink-shared-content`n")))
}
$oracleJson = Join-Path $workDir "oracle_spec.json"
[System.IO.File]::WriteAllText($oracleJson, ($oracleSpec | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))

$wslCliImg = Convert-ToWslPath $cliImg
$wslOracleJson = Convert-ToWslPath $oracleJson

$verifyPy = @'
import hashlib, json, os, re, subprocess, sys

img_src, spec_path = sys.argv[1], sys.argv[2]
work = f"/tmp/btrfs-p4-oracle-{os.getpid()}"
mnt = os.path.join(work, "mnt")
img = os.path.join(work, "modern.img")
os.makedirs(mnt, exist_ok=True)
subprocess.check_call(["cp", "-f", img_src, img])
subprocess.check_call(["chmod", "u+w", img])

def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()

try:
    with open(spec_path, "r", encoding="utf-8") as f:
        spec = json.load(f)

    # 1. Strict btrfs check --readonly --check-data-csum (0 errors!)
    subprocess.check_call(["btrfs", "check", "--readonly", "--check-data-csum", img])

    # 2. Verify real on-disk compression types & shared reflink disk byte via dump-tree -t 5
    dump = subprocess.check_output(["btrfs", "inspect-internal", "dump-tree", "-t", "5", img], text=True)
    # Map filename -> inode from DIR_ITEM
    name_to_ino = {}
    cur_ino = None
    for line in dump.splitlines():
        m_loc = re.search(r"location key \((\d+) INODE_ITEM 0\)", line)
        if m_loc:
            cur_ino = int(m_loc.group(1))
        m_name = re.search(r"^\s*name: (.+)$", line)
        if m_name and cur_ino is not None:
            name_to_ino[m_name.group(1).strip()] = cur_ino
            cur_ino = None

    ino_comp = {}
    ino_disk = {}
    ino_flags = {}
    active_ino = None
    active_type = None
    for line in dump.splitlines():
        m_it = re.search(r"item \d+ key \((\d+) (EXTENT_DATA|INODE_ITEM) (\d+)\)", line)
        if m_it:
            active_ino = int(m_it.group(1))
            active_type = m_it.group(2)
            continue
        if active_ino is not None and active_type == "EXTENT_DATA":
            mc = re.search(r"extent compression (\d+) \((\w+)\)", line)
            if mc:
                ino_comp.setdefault(active_ino, set()).add(mc.group(2))
            md = re.search(r"extent data disk byte (\d+) nr (\d+)", line)
            if md:
                ino_disk.setdefault(active_ino, []).append(int(md.group(1)))
        elif active_ino is not None and active_type == "INODE_ITEM":
            mf = re.search(r"flags (0x[0-9a-fA-F]+)\(([^)]*)\)", line)
            if mf:
                ino_flags[active_ino] = mf.group(2)

    for fname, want_algo in [("p4_zstd.bin", "zstd"), ("p4_zlib.bin", "zlib"), ("p4_lzo.bin", "lzo"), ("p4_incomp.bin", "none")]:
        ino = name_to_ino.get(fname)
        assert ino is not None, f"Missing {fname} in FS_TREE"
        got_algos = ino_comp.get(ino, set())
        assert want_algo in got_algos, f"{fname} (ino={ino}) expected compression '{want_algo}', got {got_algos}"

    # Verify reflink physical extent sharing!
    for src_f, dst_f in [("p4_incomp.bin", "p4_ref_full.bin"), ("p4_zstd.bin", "p4_ref_zstd.bin")]:
        s_disk = ino_disk.get(name_to_ino[src_f], [])
        d_disk = ino_disk.get(name_to_ino[dst_f], [])
        assert s_disk and s_disk == d_disk, f"Reflink {src_f} -> {dst_f} does not share physical extents: {s_disk} vs {d_disk}"

    # Verify NOCOW flags on p4_nocow.bin
    nc_flags = ino_flags.get(name_to_ino["p4_nocow.bin"], "")
    assert "NODATACOW" in nc_flags and "NODATASUM" in nc_flags, f"p4_nocow.bin missing NODATACOW/NODATASUM flags: {nc_flags}"

    # 3. Real Linux 6.18 kernel RO mount verification
    subprocess.check_call(["mount", "-o", "loop,ro", "-t", "btrfs", img, mnt])
    try:
        # Subvolumes check
        sv_out = subprocess.check_output(["btrfs", "subvolume", "list", mnt], text=True)
        assert "snap_rw" in sv_out and "snap_ro" in sv_out and "snap_rw2" in sv_out, f"Unexpected subvol list:\n{sv_out}"
        assert "sv_work" not in sv_out and "sv_temp" not in sv_out, f"Deleted subvols still listed:\n{sv_out}"

        # Byte-for-byte SHA-256 verification of all files
        checks = {
            "p4_zstd.bin": spec["compSha"],
            "p4_zlib.bin": spec["compSha"],
            "p4_lzo.bin": spec["compSha"],
            "p4_incomp.bin": spec["randSha"],
            "p4_ref_full.bin": spec["randSha"],
            "p4_ref_zstd.bin": spec["compSha"],
            "p4_ref_range.bin": spec["rangeSha"],
            "p4_nocow.bin": spec["randAltSha"],
            "p4_nocow_clone.bin": spec["randSha"],
            "snap_ro/data.bin": spec["randSha"],
            "snap_ro/note.txt": spec["noteV1Sha"],
            "snap_ro/after_rw.txt": spec["noteV1Sha"],
            "snap_rw/data.bin": spec["randSha"],
            "snap_rw/note.txt": spec["noteSnapSha"],
            "snap_rw2/data.bin": spec["randSha"],
            "snap_rw2/note.txt": spec["noteSnapSha"],
            "hl_b.txt": spec["hlSha"],
            "hl_sub/hl_c.txt": spec["hlSha"],
        }
        for rel, want in checks.items():
            full = os.path.join(mnt, rel)
            assert os.path.isfile(full), f"Missing file on Linux mount: {rel}"
            got = sha256_file(full)
            assert got == want, f"SHA256 mismatch on {rel}: got {got} want {want}"

        # Verify hardlink inode & nlink == 2
        st_b = os.lstat(os.path.join(mnt, "hl_b.txt"))
        st_c = os.lstat(os.path.join(mnt, "hl_sub/hl_c.txt"))
        assert st_b.st_ino == st_c.st_ino and st_b.st_nlink == 2, f"Hardlink stat mismatch: b={st_b} c={st_c}"
        assert not os.path.exists(os.path.join(mnt, "hl_a.txt")), "Unlinked hl_a.txt still exists"

        # Verify xattr via real Linux getfattr!
        xval = subprocess.check_output(["getfattr", "--only-values", "-n", "user.btrfs_win", os.path.join(mnt, "hl_b.txt")], text=True)
        assert xval == "hello-xattr-p4", f"Linux getfattr mismatch: got {xval!r}"
        xall = subprocess.check_output(["getfattr", "-d", os.path.join(mnt, "hl_b.txt")], text=True)
        assert "user.dropme" not in xall, f"Removed xattr user.dropme still visible:\n{xall}"
    finally:
        subprocess.check_call(["umount", mnt])

    # 4. Linux RW probe + final btrfs check
    subprocess.check_call(["mount", "-o", "loop,rw", "-t", "btrfs", img, mnt])
    try:
        with open(os.path.join(mnt, "linux_rw_probe.txt"), "w") as f:
            f.write("linux-phase4-rw-ok\n")
        subprocess.check_call(["sync"])
    finally:
        subprocess.check_call(["umount", mnt])
    subprocess.check_call(["btrfs", "check", "--readonly", "--check-data-csum", img])
    print("LINUX_PHASE4_CLI_ORACLE_PASS")
finally:
    subprocess.call(["umount", mnt], stderr=subprocess.DEVNULL)
    subprocess.call(["rm", "-rf", work])
'@

$verifyPyFile = Join-Path $workDir "verify_p4.py"
[System.IO.File]::WriteAllText($verifyPyFile, $verifyPy.Replace("`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
$wslVerifyPy = Convert-ToWslPath $verifyPyFile

wsl -d $Distro -u root -- python3 "$wslVerifyPy" "$wslCliImg" "$wslOracleJson"
if ($LASTEXITCODE -ne 0) {
    throw "WSL2 Linux Phase 4 CLI oracle verification FAILED!"
}

# --- Part 2: Live Windows WinFsp mount (-compress zstd + DeviceIoControl Reflink) on vs-ws25-2 ---
if (-not $SkipVm) {
    if (-not $VmConfigPath) {
        $VmConfigPath = Join-Path $repoRoot "var\vm.json"
    }
    if (-not (Test-Path $VmConfigPath)) {
        throw "VM config not found at $VmConfigPath (pass -SkipVm to run CLI+WSL2 checks only)"
    }
    $cfg = Get-Content -Raw -Encoding UTF8 $VmConfigPath | ConvertFrom-Json
    if (-not $MountPoint) {
        $MountPoint = if ($cfg.mountPoint) { $cfg.mountPoint } else { "Z:" }
    }

    $sshOpts = @(
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=10",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "-i", $cfg.sshKey
    )
    $sshTarget = "$($cfg.user)@$($cfg.host)"
    $remoteDir = "C:\Windows\Temp\btrfs-p4"
    $remoteDirScp = $remoteDir.Replace("\", "/")
    $binName = (Get-Item $binFull).Name

    Write-Host "=== [Phase 4 WinFsp VM 1/3] Uploading $binName & fixture to $($cfg.vmName) ($($cfg.host)) ==="
    & ssh @sshOpts $sshTarget "powershell -NoProfile -NonInteractive -Command `"New-Item -ItemType Directory -Force '$remoteDir' | Out-Null`""
    if ($LASTEXITCODE -ne 0) { throw "SSH prepare failed" }
    & scp @sshOpts $binFull "${sshTarget}:${remoteDirScp}/${binName}"
    if ($LASTEXITCODE -ne 0) { throw "SCP binary failed" }
    & scp @sshOpts (Join-Path $repoRoot "tests\vm_modern_worker.ps1") "${sshTarget}:${remoteDirScp}/vm_modern_worker.ps1"
    if ($LASTEXITCODE -ne 0) { throw "SCP worker failed" }
    & scp @sshOpts $baseImg "${sshTarget}:${remoteDirScp}/modern_vm.img"
    if ($LASTEXITCODE -ne 0) { throw "SCP image failed" }

    Write-Host "=== [Phase 4 WinFsp VM 2/3] Running live mount -compress zstd + DeviceIoControl Reflink on $MountPoint ==="
    $runCmd = "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$remoteDir\vm_modern_worker.ps1`" " +
        "-BinaryPath `"$remoteDir\$binName`" -WorkDir `"$remoteDir`" -RwImage `"$remoteDir\modern_vm.img`" " +
        "-ResultJson `"$remoteDir\vm_modern_res.json`" -MountPoint `"$MountPoint`""
    & ssh @sshOpts $sshTarget $runCmd
    if ($LASTEXITCODE -ne 0) { throw "Live WinFsp Phase 4 VM test FAILED" }

    Write-Host "=== [Phase 4 WinFsp VM 3/3] Verifying VM image in WSL2 (btrfs check + Zstd + Reflink shared disk byte) ==="
    $vmImgLocal = Join-Path $workDir "modern_vm_out.img"
    $vmResLocal = Join-Path $workDir "vm_modern_res.json"
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/modern_vm.img" $vmImgLocal
    if ($LASTEXITCODE -ne 0) { throw "SCP download modern_vm.img failed" }
    & scp @sshOpts "${sshTarget}:${remoteDirScp}/vm_modern_res.json" $vmResLocal
    if ($LASTEXITCODE -ne 0) { throw "SCP download vm_modern_res.json failed" }

    $verifyVmPy = @'
import hashlib, json, os, re, subprocess, sys

img_src, res_path = sys.argv[1], sys.argv[2]
work = f"/tmp/btrfs-p4-vm-oracle-{os.getpid()}"
mnt = os.path.join(work, "mnt")
img = os.path.join(work, "vm.img")
os.makedirs(mnt, exist_ok=True)
subprocess.check_call(["cp", "-f", img_src, img])
subprocess.check_call(["chmod", "u+w", img])

def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()

try:
    with open(res_path, "r", encoding="utf-8") as f:
        res = json.load(f)

    subprocess.check_call(["btrfs", "check", "--readonly", "--check-data-csum", img])

    dump = subprocess.check_output(["btrfs", "inspect-internal", "dump-tree", "-t", "5", img], text=True)
    name_to_ino = {}
    cur_ino = None
    for line in dump.splitlines():
        m_loc = re.search(r"location key \((\d+) INODE_ITEM 0\)", line)
        if m_loc:
            cur_ino = int(m_loc.group(1))
        m_name = re.search(r"^\s*name: (.+)$", line)
        if m_name and cur_ino is not None:
            name_to_ino[m_name.group(1).strip()] = cur_ino
            cur_ino = None

    ino_comp = {}
    ino_disk = {}
    active_ino = None
    for line in dump.splitlines():
        m_it = re.search(r"item \d+ key \((\d+) EXTENT_DATA (\d+)\)", line)
        if m_it:
            active_ino = int(m_it.group(1))
            continue
        if re.search(r"item \d+ key \(", line):
            active_ino = None
            continue
        if active_ino is not None:
            mc = re.search(r"extent compression (\d+) \((\w+)\)", line)
            if mc:
                ino_comp.setdefault(active_ino, set()).add(mc.group(2))
            md = re.search(r"extent data disk byte (\d+) nr (\d+)", line)
            if md:
                ino_disk.setdefault(active_ino, []).append(int(md.group(1)))

    src_ino = name_to_ino["win_zstd.bin"]
    dst_ino = name_to_ino["win_zstd_cloned.bin"]
    assert "zstd" in ino_comp.get(src_ino, set()), f"win_zstd.bin not zstd compressed: {ino_comp.get(src_ino)}"
    assert ino_disk.get(src_ino) and ino_disk[src_ino] == ino_disk.get(dst_ino), (
        f"WinFsp DeviceIoControl reflink did not share physical extents: {ino_disk.get(src_ino)} vs {ino_disk.get(dst_ino)}"
    )
    if res.get("dupExtentsPidOk"):
        dup_ino = name_to_ino["win_zstd_dup.bin"]
        assert ino_disk[src_ino] == ino_disk.get(dup_ino), "IOCTL_BTRFS_DUPLICATE_EXTENTS did not share extents"

    subprocess.check_call(["mount", "-o", "loop,ro", "-t", "btrfs", img, mnt])
    try:
        for fn in ["win_zstd.bin", "win_zstd_cloned.bin"] + (["win_zstd_dup.bin"] if res.get("dupExtentsPidOk") else []):
            got = sha256_file(os.path.join(mnt, fn))
            assert got == res["zstdSha256"], f"VM {fn} sha256 mismatch: got {got} want {res['zstdSha256']}"
    finally:
        subprocess.check_call(["umount", mnt])
    print("LINUX_PHASE4_VM_ORACLE_PASS")
finally:
    subprocess.call(["umount", mnt], stderr=subprocess.DEVNULL)
    subprocess.call(["rm", "-rf", work])
'@
    $verifyVmPyFile = Join-Path $workDir "verify_p4_vm.py"
    [System.IO.File]::WriteAllText($verifyVmPyFile, $verifyVmPy.Replace("`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
    wsl -d $Distro -u root -- python3 "$(Convert-ToWslPath $verifyVmPyFile)" "$(Convert-ToWslPath $vmImgLocal)" "$(Convert-ToWslPath $vmResLocal)"
    if ($LASTEXITCODE -ne 0) {
        throw "WSL2 Linux Phase 4 VM oracle verification FAILED!"
    }
    Remove-Item -Force -ErrorAction SilentlyContinue $vmImgLocal
}

Remove-Item -Force -ErrorAction SilentlyContinue $cliImg
Write-Host ""
Write-Host "================ PHASE 4 MODERN BTRFS SUITE PASS ($Name) ================"
