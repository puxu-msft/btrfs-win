param(
    [Parameter(Mandatory=$true)][string]$BinaryPath,
    [Parameter(Mandatory=$true)][string]$WorkDir,
    [Parameter(Mandatory=$true)][string]$DefaultImage,
    [Parameter(Mandatory=$true)][string]$CompressedImage,
    [Parameter(Mandatory=$true)][string]$RwImage,
    [Parameter(Mandatory=$true)][string]$ManifestPath,
    [Parameter(Mandatory=$true)][string]$ResultJson,
    [string]$MountPoint = "Z:"
)

$ErrorActionPreference = "Stop"

function Get-Sha256Hex([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            $hash = $sha.ComputeHash($fs)
            return ([System.BitConverter]::ToString($hash).Replace("-", "").ToLowerInvariant())
        } finally {
            $fs.Dispose()
        }
    } finally {
        $sha.Dispose()
    }
}

function Get-BytesSha256Hex([byte[]]$Data) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Data)
        return ([System.BitConverter]::ToString($hash).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

function New-DeterministicBytes([string]$Seed, [int]$Length) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $out = New-Object byte[] $Length
        $pos = 0
        $counter = 0
        while ($pos -lt $Length) {
            $inBytes = [System.Text.Encoding]::UTF8.GetBytes("${Seed}:${counter}")
            $h = $sha.ComputeHash($inBytes)
            $take = [Math]::Min($h.Length, $Length - $pos)
            [Array]::Copy($h, 0, $out, $pos, $take)
            $pos += $take
            $counter++
        }
        return $out
    } finally {
        $sha.Dispose()
    }
}

function Start-MountedFS {
    param(
        [string]$Image,
        [bool]$ReadOnly,
        [string]$Tag
    )
    $readyFile = Join-Path $WorkDir "ready_${Tag}.txt"
    $stopFile  = Join-Path $WorkDir "stop_${Tag}.txt"
    $stdoutLog = Join-Path $WorkDir "stdout_${Tag}.log"
    $stderrLog = Join-Path $WorkDir "stderr_${Tag}.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $stdoutLog, $stderrLog

    $argList = @("mount")
    if ($ReadOnly) { $argList += "-ro" }
    $argList += @("-ready-file", $readyFile, "-stop-file", $stopFile, $Image, $MountPoint)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $BinaryPath -ArgumentList $argList `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -PassThru -NoNewWindow
    # Cache Handle in Windows PowerShell 5.1 so ExitCode is populated after exit.
    $null = $proc.Handle

    $deadline = (Get-Date).AddSeconds(20)
    $driveRoot = "$MountPoint\"
    while ((Get-Date) -lt $deadline) {
        if ($proc.HasExited) {
            $outTxt = if (Test-Path $stdoutLog) { Get-Content -Raw $stdoutLog } else { "" }
            $errTxt = if (Test-Path $stderrLog) { Get-Content -Raw $stderrLog } else { "" }
            throw "Mount process exited prematurely (code=$($proc.ExitCode)) for ${Tag}`nSTDOUT: $outTxt`nSTDERR: $errTxt"
        }
        if ((Test-Path $readyFile) -and (Test-Path $driveRoot)) {
            $sw.Stop()
            return [PSCustomObject]@{
                Process   = $proc
                StopFile  = $stopFile
                ReadyFile = $readyFile
                StdoutLog = $stdoutLog
                StderrLog = $stderrLog
                MountMs   = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
            }
        }
        Start-Sleep -Milliseconds 25
    }
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    throw "Timed out waiting for mount $MountPoint ($Tag) to become ready"
}

function Stop-MountedFS($Handle) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [System.IO.File]::WriteAllText($Handle.StopFile, "stop")
    $exited = $Handle.Process.WaitForExit(15000)
    $sw.Stop()
    if (-not $exited) {
        Stop-Process -Id $Handle.Process.Id -Force -ErrorAction SilentlyContinue
        throw "Mounted process PID=$($Handle.Process.Id) did not exit cleanly within 15s"
    }
    $Handle.Process.Refresh()
    if ($Handle.Process.ExitCode -ne 0) {
        $errTxt = if (Test-Path $Handle.StderrLog) { Get-Content -Raw $Handle.StderrLog } else { "" }
        throw "Mounted process exited with non-zero code $($Handle.Process.ExitCode)`nSTDERR: $errTxt"
    }
    # Wait briefly for Windows drive letter teardown
    $driveRoot = "$MountPoint\"
    for ($i = 0; $i -lt 40; $i++) {
        if (-not (Test-Path $driveRoot)) { break }
        Start-Sleep -Milliseconds 50
    }
    if (Test-Path $driveRoot) {
        throw "Mount point $driveRoot still exists after clean unmount"
    }
    return [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
}

function Verify-ROImageAgainstManifest {
    param(
        [string]$ImageName,
        [object]$ImageSpec,
        [string]$Root
    )
    $checkedFiles = 0
    $checkedDirs = 0
    foreach ($ent in $ImageSpec.entries) {
        $winRel = $ent.path.Replace("/", "\")
        $fullPath = Join-Path $Root $winRel
        if ($ent.type -eq "dir") {
            if (-not [System.IO.Directory]::Exists($fullPath)) {
                throw "[$ImageName] missing dir on Windows mount: $fullPath"
            }
            $checkedDirs++
        } elseif ($ent.type -eq "file") {
            if (-not [System.IO.File]::Exists($fullPath)) {
                throw "[$ImageName] missing file on Windows mount: $fullPath"
            }
            $fi = New-Object System.IO.FileInfo($fullPath)
            if ($fi.Length -ne [int64]$ent.size) {
                throw "[$ImageName] size mismatch on ${fullPath}: got $($fi.Length) want $($ent.size)"
            }
            $gotHash = Get-Sha256Hex $fullPath
            if ($gotHash -ne $ent.sha256) {
                throw "[$ImageName] sha256 mismatch on ${fullPath}: got $gotHash want $($ent.sha256)"
            }
            $checkedFiles++
        }
    }
    return [PSCustomObject]@{ Files = $checkedFiles; Dirs = $checkedDirs }
}

$manifest = Get-Content -Raw -Encoding UTF8 $ManifestPath | ConvertFrom-Json
$metrics = [ordered]@{
    binaryPath = $BinaryPath
    mountPoint = $MountPoint
    suites     = [ordered]@{}
}

$root = "$MountPoint\"

Write-Host "=== [Suite A] RO mount default_crc32c.img ==="
$h = Start-MountedFS -Image $DefaultImage -ReadOnly $true -Tag "ro_default"
try {
    $di = New-Object System.IO.DriveInfo($MountPoint.TrimEnd(":"))
    if ($di.DriveFormat -ne "Btrfs") {
        throw "Unexpected DriveFormat: $($di.DriveFormat) (expected Btrfs)"
    }
    if ($di.TotalSize -le 0) {
        throw "Unexpected TotalSize: $($di.TotalSize)"
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resA = Verify-ROImageAgainstManifest -ImageName "default_crc32c" -ImageSpec $manifest.images.default_crc32c -Root $root
    $sw.Stop()

    # Verify ReadDirectory multi-page Marker pagination on 160-file directory + wildcard filtering
    $manyEntries = [System.IO.Directory]::GetFiles((Join-Path $root "many_files"))
    if ($manyEntries.Count -ne 160) {
        throw "ReadDirectory pagination mismatch on many_files: got $($manyEntries.Count), want 160"
    }
    $uniqueMany = ($manyEntries | Sort-Object -Unique).Count
    if ($uniqueMany -ne 160) {
        throw "ReadDirectory returned duplicate entries on many_files: unique=$uniqueMany total=$($manyEntries.Count)"
    }
    $wild = [System.IO.Directory]::GetFiles((Join-Path $root "many_files"), "file_015*.txt")
    if ($wild.Count -ne 10) {
        throw "Wildcard query file_015*.txt returned $($wild.Count), want 10"
    }
    # Verify case-insensitive lookup on RO mount
    $ciText = [System.IO.File]::ReadAllText((Join-Path $root "DIR1\DIR2\DIR3\DEEP.TXT"))
    if ($ciText -ne "deeply nested content`n") {
        throw "Case-insensitive read on DIR1\DIR2\DIR3\DEEP.TXT returned unexpected content: '$ciText'"
    }

    # Verify RO mount rejects writes
    $roRejected = $false
    try {
        [System.IO.File]::WriteAllText((Join-Path $root "should_fail.txt"), "nope")
    } catch {
        $roRejected = $true
    }
    if (-not $roRejected) {
        throw "Read-only mount unexpectedly allowed file creation"
    }

    $unmountMs = Stop-MountedFS $h
    $metrics.suites["ro_default"] = [ordered]@{
        mountMs      = $h.MountMs
        unmountMs    = $unmountMs
        verifyMs     = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
        filesChecked = $resA.Files
        dirsChecked  = $resA.Dirs
        volumeFormat = $di.DriveFormat
        volumeLabel  = $di.VolumeLabel
        totalBytes   = $di.TotalSize
        freeBytes    = $di.AvailableFreeSpace
    }
    Write-Host "Suite A PASS: $($resA.Files) files, $($resA.Dirs) dirs verified (mount=$($h.MountMs)ms)"
} catch {
    Stop-Process -Id $h.Process.Id -Force -ErrorAction SilentlyContinue
    throw
}

Write-Host "=== [Suite B] RO mount compressed.img (zlib/zstd/lzo) ==="
$h = Start-MountedFS -Image $CompressedImage -ReadOnly $true -Tag "ro_compressed"
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resB = Verify-ROImageAgainstManifest -ImageName "compressed" -ImageSpec $manifest.images.compressed -Root $root
    $sw.Stop()
    $unmountMs = Stop-MountedFS $h
    $metrics.suites["ro_compressed"] = [ordered]@{
        mountMs      = $h.MountMs
        unmountMs    = $unmountMs
        verifyMs     = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
        filesChecked = $resB.Files
        dirsChecked  = $resB.Dirs
    }
    Write-Host "Suite B PASS: $($resB.Files) compressed files verified (mount=$($h.MountMs)ms)"
} catch {
    Stop-Process -Id $h.Process.Id -Force -ErrorAction SilentlyContinue
    throw
}

Write-Host "=== [Suite C] RW mount rw_base_default.img ==="
$h = Start-MountedFS -Image $RwImage -ReadOnly $false -Tag "rw_default"
$expectedEntries = @()
try {
    $di = New-Object System.IO.DriveInfo($MountPoint.TrimEnd(":"))
    if ($di.DriveFormat -ne "Btrfs") {
        throw "RW DriveFormat mismatch: $($di.DriveFormat)"
    }

    # 1. Verify existing Linux-created files
    $initOrig = [System.IO.File]::ReadAllText((Join-Path $root "init.txt"))
    if ($initOrig -ne "initial readme`n") {
        throw "Unexpected initial init.txt content: '$initOrig'"
    }

    # 2. Append to existing file (exercises WriteToEndOfFile)
    $appendBytes = [System.Text.Encoding]::UTF8.GetBytes("WINDOWS_WINFSP_APPEND`n")
    $fs = [System.IO.File]::Open((Join-Path $root "init.txt"), [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write)
    try { $fs.Write($appendBytes, 0, $appendBytes.Length) } finally { $fs.Dispose() }
    $expectedInit = [System.Text.Encoding]::UTF8.GetBytes("initial readme`nWINDOWS_WINFSP_APPEND`n")

    # 3. Create directories (including Unicode)
    [System.IO.Directory]::CreateDirectory((Join-Path $root "win_dir\nested")) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $root "中文目录")) | Out-Null

    # 4. Empty file & small inline file + attribute & timestamp updates
    [System.IO.File]::WriteAllBytes((Join-Path $root "win_empty.txt"), [byte[]]@())
    $smallBytes = [System.Text.Encoding]::UTF8.GetBytes("Hello from Windows Server 2025 WinFsp!`r`n")
    $smallPath = Join-Path $root "win_small.txt"
    [System.IO.File]::WriteAllBytes($smallPath, $smallBytes)

    $fixedUtc = [DateTime]::SpecifyKind([DateTime]::Parse("2026-06-15T12:30:00Z"), [DateTimeKind]::Utc)
    [System.IO.File]::SetLastWriteTimeUtc($smallPath, $fixedUtc)
    $readMtime = [System.IO.File]::GetLastWriteTimeUtc($smallPath)
    if ([Math]::Abs(($readMtime - $fixedUtc).TotalSeconds) -gt 2) {
        throw "Timestamp mismatch on win_small.txt: got $readMtime want $fixedUtc"
    }

    # Toggle ReadOnly attribute
    $emptyPath = Join-Path $root "win_empty.txt"
    [System.IO.File]::SetAttributes($emptyPath, [System.IO.FileAttributes]::ReadOnly)
    if (([System.IO.File]::GetAttributes($emptyPath) -band [System.IO.FileAttributes]::ReadOnly) -eq 0) {
        throw "ReadOnly attribute did not stick on win_empty.txt"
    }
    [System.IO.File]::SetAttributes($emptyPath, [System.IO.FileAttributes]::Normal)

    # 5. Overwrite existing file (exercises WinFsp Overwrite)
    $rewritePath = Join-Path $root "win_rewrite.txt"
    [System.IO.File]::WriteAllBytes($rewritePath, [System.Text.Encoding]::UTF8.GetBytes("old content that is much longer than replacement"))
    $newRewrite = [System.Text.Encoding]::UTF8.GetBytes("short new")
    [System.IO.File]::WriteAllBytes($rewritePath, $newRewrite)
    if ((Get-Sha256Hex $rewritePath) -ne (Get-BytesSha256Hex $newRewrite)) {
        throw "Overwrite verification failed on win_rewrite.txt"
    }

    # 6. 2 MiB binary write + sequential read throughput benchmark + mid-file partial unaligned overwrite
    $bigSize = 2 * 1024 * 1024
    $bigData = New-DeterministicBytes -Seed "win_2m" -Length $bigSize
    $bigPath = Join-Path $root "win_2m.bin"

    $swW = [System.Diagnostics.Stopwatch]::StartNew()
    [System.IO.File]::WriteAllBytes($bigPath, $bigData)
    $swW.Stop()
    $writeMBs = [Math]::Round(($bigSize / 1MB) / [Math]::Max($swW.Elapsed.TotalSeconds, 0.0001), 2)

    $swR = [System.Diagnostics.Stopwatch]::StartNew()
    $readBack = [System.IO.File]::ReadAllBytes($bigPath)
    $swR.Stop()
    $readMBs = [Math]::Round(($bigSize / 1MB) / [Math]::Max($swR.Elapsed.TotalSeconds, 0.0001), 2)
    if ((Get-BytesSha256Hex $readBack) -ne (Get-BytesSha256Hex $bigData)) {
        throw "2 MiB readback SHA-256 mismatch"
    }

    # Partial unaligned mid-file overwrite
    $patch = New-DeterministicBytes -Seed "win_patch" -Length 7000
    $patchOff = 65536 + 333
    $fs = [System.IO.File]::Open($bigPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
    try {
        $fs.Seek($patchOff, [System.IO.SeekOrigin]::Begin) | Out-Null
        $fs.Write($patch, 0, $patch.Length)
    } finally { $fs.Dispose() }
    [Array]::Copy($patch, 0, $bigData, $patchOff, $patch.Length)

    # 7. Truncate shrink & re-grow (exercises SetFileSize)
    $truncPath = Join-Path $root "win_trunc.bin"
    $truncInit = New-Object byte[] 20000
    for ($i = 0; $i -lt $truncInit.Length; $i++) { $truncInit[$i] = 0x41 }
    [System.IO.File]::WriteAllBytes($truncPath, $truncInit)
    $fs = [System.IO.File]::Open($truncPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite)
    try {
        $fs.SetLength(5000)
        $fs.SetLength(12000)
    } finally { $fs.Dispose() }
    $expectedTrunc = New-Object byte[] 12000
    [Array]::Copy($truncInit, 0, $expectedTrunc, 0, 5000)
    if ((Get-Sha256Hex $truncPath) -ne (Get-BytesSha256Hex $expectedTrunc)) {
        throw "Truncate shrink+regrow mismatch on win_trunc.bin"
    }

    # 8. Sparse write via Seek
    $sparsePath = Join-Path $root "win_sparse.bin"
    $spHead = New-DeterministicBytes -Seed "win_sp_h" -Length 4096
    $spTail = New-DeterministicBytes -Seed "win_sp_t" -Length 8192
    $fs = [System.IO.File]::Open($sparsePath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::ReadWrite)
    try {
        $fs.Write($spHead, 0, $spHead.Length)
        $fs.Seek(131072, [System.IO.SeekOrigin]::Begin) | Out-Null
        $fs.Write($spTail, 0, $spTail.Length)
    } finally { $fs.Dispose() }
    $expectedSparse = New-Object byte[] (131072 + 8192)
    [Array]::Copy($spHead, 0, $expectedSparse, 0, $spHead.Length)
    [Array]::Copy($spTail, 0, $expectedSparse, 131072, $spTail.Length)

    # 9. Cross-dir rename with overwrite + same-dir rename
    $moveBytes = [System.Text.Encoding]::UTF8.GetBytes("moved across dirs and replaced victim")
    [System.IO.File]::WriteAllBytes((Join-Path $root "win_dir\nested\move_me.txt"), $moveBytes)
    [System.IO.File]::WriteAllBytes((Join-Path $root "win_dir\victim.txt"), [System.Text.Encoding]::UTF8.GetBytes("old victim"))
    # Delete-and-replace or Win32 MoveFileEx(REPLACE_EXISTING) via .NET
    Add-Type -Namespace Win32Move -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError=true, CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, uint dwFlags);
'@
    if (-not [Win32Move.Native]::MoveFileEx((Join-Path $root "win_dir\nested\move_me.txt"), (Join-Path $root "win_dir\victim.txt"), 1)) {
        throw "MoveFileEx(REPLACE_EXISTING) failed with Win32 error $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())"
    }
    [System.IO.File]::Move((Join-Path $root "win_dir\victim.txt"), (Join-Path $root "win_dir\renamed.txt"))

    # Write a Unicode file inside Unicode directory
    $uniBytes = [System.Text.Encoding]::UTF8.GetBytes("Windows Unicode 文件内容")
    [System.IO.File]::WriteAllBytes((Join-Path $root "中文目录\测试.txt"), $uniBytes)

    # 9b. Case-only rename (win_case.txt -> WIN_CASE.TXT -> win_case.txt) and DeleteOnClose temp file
    $casePath1 = Join-Path $root "win_case.txt"
    $casePath2 = Join-Path $root "WIN_CASE.TXT"
    [System.IO.File]::WriteAllText($casePath1, "case-rename-payload")
    [System.IO.File]::Move($casePath1, $casePath2)
    $caseNames = [System.IO.Directory]::GetFiles($root, "win_case.txt") | ForEach-Object { [System.IO.Path]::GetFileName($_) }
    if ($caseNames -notcontains "WIN_CASE.TXT") {
        throw "Case-only rename did not update filename casing: got $($caseNames -join ', ')"
    }
    [System.IO.File]::Delete($casePath2)

    $docPath = Join-Path $root "delete_on_close.tmp"
    $docFs = New-Object System.IO.FileStream($docPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::DeleteOnClose)
    try {
        $tmpBytes = [System.Text.Encoding]::UTF8.GetBytes("ephemeral")
        $docFs.Write($tmpBytes, 0, $tmpBytes.Length)
    } finally {
        $docFs.Dispose()
    }
    if ([System.IO.File]::Exists($docPath)) {
        throw "FileOptions.DeleteOnClose did not delete $docPath upon handle close"
    }

    # 10. Non-empty directory delete MUST fail; empty directory delete MUST succeed
    $nonEmptyBlocked = $false
    try {
        [System.IO.Directory]::Delete((Join-Path $root "win_dir"), $false)
    } catch {
        $nonEmptyBlocked = $true
    }
    if (-not $nonEmptyBlocked) {
        throw "Deleting non-empty directory win_dir unexpectedly succeeded"
    }
    [System.IO.Directory]::Delete((Join-Path $root "win_dir\nested"), $false)
    [System.IO.File]::Delete((Join-Path $root "existing_dir\child.txt"))
    [System.IO.Directory]::Delete((Join-Path $root "existing_dir"), $false)

    $unmountMs = Stop-MountedFS $h

    $expectedEntries = @(
        [ordered]@{ path = "init.txt";          type = "file"; size = $expectedInit.Length;   sha256 = (Get-BytesSha256Hex $expectedInit) },
        [ordered]@{ path = "win_empty.txt";     type = "file"; size = 0;                      sha256 = (Get-BytesSha256Hex ([byte[]]@())) },
        [ordered]@{ path = "win_small.txt";     type = "file"; size = $smallBytes.Length;     sha256 = (Get-BytesSha256Hex $smallBytes) },
        [ordered]@{ path = "win_rewrite.txt";   type = "file"; size = $newRewrite.Length;     sha256 = (Get-BytesSha256Hex $newRewrite) },
        [ordered]@{ path = "win_2m.bin";        type = "file"; size = $bigData.Length;        sha256 = (Get-BytesSha256Hex $bigData) },
        [ordered]@{ path = "win_trunc.bin";     type = "file"; size = $expectedTrunc.Length;  sha256 = (Get-BytesSha256Hex $expectedTrunc) },
        [ordered]@{ path = "win_sparse.bin";    type = "file"; size = $expectedSparse.Length; sha256 = (Get-BytesSha256Hex $expectedSparse) },
        [ordered]@{ path = "win_dir";           type = "dir" },
        [ordered]@{ path = "win_dir/renamed.txt"; type = "file"; size = $moveBytes.Length;    sha256 = (Get-BytesSha256Hex $moveBytes) },
        [ordered]@{ path = "中文目录";           type = "dir" },
        [ordered]@{ path = "中文目录/测试.txt";   type = "file"; size = $uniBytes.Length;       sha256 = (Get-BytesSha256Hex $uniBytes) }
    )

    $metrics.suites["rw_default"] = [ordered]@{
        mountMs       = $h.MountMs
        unmountMs     = $unmountMs
        write2MiBMs   = [Math]::Round($swW.Elapsed.TotalMilliseconds, 2)
        writeMBPerSec = $writeMBs
        read2MiBMs    = [Math]::Round($swR.Elapsed.TotalMilliseconds, 2)
        readMBPerSec  = $readMBs
    }
    $metrics["expectedManifest"] = [ordered]@{
        exact   = $true
        entries = $expectedEntries
    }
    Write-Host "Suite C PASS: RW CRUD/Overwrite/Append/Truncate/Sparse/Rename/Delete/Clean-Unmount OK (mount=$($h.MountMs)ms, write=${writeMBs}MB/s, read=${readMBs}MB/s)"
} catch {
    Stop-Process -Id $h.Process.Id -Force -ErrorAction SilentlyContinue
    throw
}

# Verify zero residual processes of this binary
$procName = [System.IO.Path]::GetFileNameWithoutExtension($BinaryPath)
$leftover = Get-Process -Name $procName -ErrorAction SilentlyContinue
if ($leftover) {
    throw "Residual process(es) still running after E2E: $($leftover.Id -join ', ')"
}

$json = $metrics | ConvertTo-Json -Depth 8
[System.IO.File]::WriteAllText($ResultJson, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "VM_E2E_ALL_PASS"
