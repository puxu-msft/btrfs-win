param(
    [Parameter(Mandatory=$true)][string]$BinaryPath,
    [Parameter(Mandatory=$true)][string]$WorkDir,
    [Parameter(Mandatory=$true)][string]$RwImage,
    [Parameter(Mandatory=$true)][string]$ResultJson,
    [string]$MountPoint = "Z:"
)

$ErrorActionPreference = "Stop"

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class WinFspReflinkHelper
{
    public const uint IOCTL_BTRFS_CLONE_RANGE      = 0x80422004;
    public const uint IOCTL_BTRFS_DUPLICATE_EXTENTS = 0x80098344;
    public const uint FSCTL_DUPLICATE_EXTENTS_TO_FILE = 0x00098344;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(
        SafeFileHandle hDevice,
        uint dwIoControlCode,
        byte[] lpInBuffer,
        uint nInBufferSize,
        byte[] lpOutBuffer,
        uint nOutBufferSize,
        out uint lpBytesReturned,
        IntPtr lpOverlapped);

    public static void CloneRangeByPath(string dstPath, string srcRelWinPath, ulong srcOff, ulong dstOff, ulong byteCount)
    {
        byte[] pathBytes = Encoding.Unicode.GetBytes(srcRelWinPath);
        byte[] inBuf = new byte[28 + pathBytes.Length];
        Array.Copy(BitConverter.GetBytes(srcOff), 0, inBuf, 0, 8);
        Array.Copy(BitConverter.GetBytes(dstOff), 0, inBuf, 8, 8);
        Array.Copy(BitConverter.GetBytes(byteCount), 0, inBuf, 16, 8);
        Array.Copy(BitConverter.GetBytes((uint)pathBytes.Length), 0, inBuf, 24, 4);
        Array.Copy(pathBytes, 0, inBuf, 28, pathBytes.Length);

        using (var fs = new FileStream(dstPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite))
        {
            uint returned;
            if (!DeviceIoControl(fs.SafeFileHandle, IOCTL_BTRFS_CLONE_RANGE, inBuf, (uint)inBuf.Length, null, 0, out returned, IntPtr.Zero))
            {
                throw new IOException("DeviceIoControl(IOCTL_BTRFS_CLONE_RANGE) failed: win32=" + Marshal.GetLastWin32Error());
            }
        }
    }

    public static bool TryDuplicateExtentsWithPid(string srcPath, string dstPath, long srcOff, long dstOff, long byteCount)
    {
        using (var srcFs = new FileStream(srcPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var dstFs = new FileStream(dstPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite))
        {
            byte[] inBuf = new byte[36];
            long handleVal = srcFs.SafeFileHandle.DangerousGetHandle().ToInt64();
            Array.Copy(BitConverter.GetBytes(handleVal), 0, inBuf, 0, 8);
            Array.Copy(BitConverter.GetBytes(srcOff), 0, inBuf, 8, 8);
            Array.Copy(BitConverter.GetBytes(dstOff), 0, inBuf, 16, 8);
            Array.Copy(BitConverter.GetBytes(byteCount), 0, inBuf, 24, 8);
            Array.Copy(BitConverter.GetBytes((uint)System.Diagnostics.Process.GetCurrentProcess().Id), 0, inBuf, 32, 4);

            uint returned;
            if (DeviceIoControl(dstFs.SafeFileHandle, IOCTL_BTRFS_DUPLICATE_EXTENTS, inBuf, (uint)inBuf.Length, null, 0, out returned, IntPtr.Zero))
                return true;
            return false;
        }
    }
}
'@

function Get-BytesSha256([byte[]]$Data) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($Data)).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

$readyFile = Join-Path $WorkDir "modern_ready.txt"
$stopFile  = Join-Path $WorkDir "modern_stop.txt"
$stdoutLog = Join-Path $WorkDir "modern_stdout.log"
$stderrLog = Join-Path $WorkDir "modern_stderr.log"
Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $stdoutLog, $stderrLog

$argList = @("mount", "-compress", "zstd", "-ready-file", $readyFile, "-stop-file", $stopFile, $RwImage, $MountPoint)
$proc = Start-Process -FilePath $BinaryPath -ArgumentList $argList `
    -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
    -PassThru -NoNewWindow
$null = $proc.Handle

$driveRoot = "$MountPoint\"
$ready = $false
for ($i = 0; $i -lt 400; $i++) {
    if ($proc.HasExited) {
        $errTxt = if (Test-Path $stderrLog) { Get-Content -Raw $stderrLog } else { "" }
        throw "mount -compress zstd exited early (code=$($proc.ExitCode)): $errTxt"
    }
    if ((Test-Path $readyFile) -and (Test-Path $driveRoot)) {
        $ready = $true
        break
    }
    Start-Sleep -Milliseconds 50
}
if (-not $ready) {
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    throw "Timed out waiting for mount -compress zstd at $MountPoint"
}

try {
    # 1. Write a 256 KiB compressible file directly through Windows WinFsp mount -> must compress with zstd!
    $sb = New-Object System.Text.StringBuilder (262144 + 128)
    $lineIdx = 0
    while ($sb.Length -lt 262144) {
        $null = $sb.AppendFormat("WIN_MOUNT_ZSTD_LINE_{0:D6}_BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB`n", $lineIdx)
        $lineIdx++
    }
    $zstdData = [System.Text.Encoding]::UTF8.GetBytes($sb.ToString().Substring(0, 262144))
    $srcWinFile = Join-Path $driveRoot "win_zstd.bin"
    $fs = [System.IO.File]::Open($srcWinFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    try {
        $fs.Write($zstdData, 0, $zstdData.Length)
        $fs.Flush($true)
    } finally {
        $fs.Dispose()
    }

    # 2. Trigger zero-copy Btrfs reflink via Win32 DeviceIoControl (IOCTL_BTRFS_CLONE_RANGE)!
    $dstWinFile = Join-Path $driveRoot "win_zstd_cloned.bin"
    [WinFspReflinkHelper]::CloneRangeByPath($dstWinFile, "\win_zstd.bin", 0, 0, [uint64]$zstdData.Length)

    # Also test DUPLICATE_EXTENTS_DATA + CallerPID variant (IOCTL_BTRFS_DUPLICATE_EXTENTS)
    $dstDupFile = Join-Path $driveRoot "win_zstd_dup.bin"
    $dupOk = [WinFspReflinkHelper]::TryDuplicateExtentsWithPid($srcWinFile, $dstDupFile, 0, 0, [int64]$zstdData.Length)

    # Verify byte-for-byte readback on Windows
    $gotClone = [System.IO.File]::ReadAllBytes($dstWinFile)
    if ((Get-BytesSha256 $gotClone) -ne (Get-BytesSha256 $zstdData)) {
        throw "Windows readback SHA-256 mismatch on win_zstd_cloned.bin"
    }
    if ($dupOk) {
        $gotDup = [System.IO.File]::ReadAllBytes($dstDupFile)
        if ((Get-BytesSha256 $gotDup) -ne (Get-BytesSha256 $zstdData)) {
            throw "Windows readback SHA-256 mismatch on win_zstd_dup.bin"
        }
    }

    $res = [ordered]@{
        zstdSha256      = (Get-BytesSha256 $zstdData)
        zstdSize        = $zstdData.Length
        cloneRangeOk    = $true
        dupExtentsPidOk = $dupOk
    }
    [System.IO.File]::WriteAllText($ResultJson, ($res | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "VM_MODERN_WINFSP_PASS (dupExtentsPidOk=$dupOk)"
} finally {
    [System.IO.File]::WriteAllText($stopFile, "stop")
    if (-not $proc.WaitForExit(20000)) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        throw "Timed out unmounting Z:"
    }
    $proc.Refresh()
    if ($proc.ExitCode -ne 0) {
        $errTxt = if (Test-Path $stderrLog) { Get-Content -Raw $stderrLog } else { "" }
        throw "Mount process exited with code $($proc.ExitCode): $errTxt"
    }
    for ($i = 0; $i -lt 40; $i++) {
        if (-not (Test-Path $driveRoot)) { break }
        Start-Sleep -Milliseconds 50
    }
}
