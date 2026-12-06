param(
    [Parameter(Mandatory = $true)][string]$BinaryPath,
    [Parameter(Mandatory = $true)][string]$EaImagePath,
    [Parameter(Mandatory = $true)][string]$Sec64kImagePath,
    [string]$MountPoint = "Z:",
    [string]$WorkDir = "C:\Windows\Temp\btrfs-phase8"
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force $WorkDir | Out-Null
$DriveRoot = $MountPoint.TrimEnd('\') + "\"

Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class Phase8Win32
{
    private const uint GENERIC_READ = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint FILE_READ_EA = 0x00000008;
    private const uint FILE_WRITE_EA = 0x00000010;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint FILE_SHARE_DELETE = 0x00000004;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
    private const uint STATUS_NO_MORE_EAS = 0x80000012;
    private const uint STATUS_NO_EAS_ON_FILE = 0xC0000052;

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_STATUS_BLOCK
    {
        public IntPtr Status;
        public IntPtr Information;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("ntdll.dll")]
    private static extern uint NtSetEaFile(
        SafeFileHandle FileHandle,
        out IO_STATUS_BLOCK IoStatusBlock,
        byte[] Buffer,
        uint Length);

    [DllImport("ntdll.dll")]
    private static extern uint NtQueryEaFile(
        SafeFileHandle FileHandle,
        out IO_STATUS_BLOCK IoStatusBlock,
        byte[] Buffer,
        uint Length,
        [MarshalAs(UnmanagedType.U1)] bool ReturnSingleEntry,
        IntPtr EaList,
        uint EaListLength,
        IntPtr EaIndex,
        [MarshalAs(UnmanagedType.U1)] bool RestartScan);

    private static byte[] BuildSingleEaBuffer(string name, byte[] value)
    {
        byte[] nameBytes = Encoding.ASCII.GetBytes(name);
        if (nameBytes.Length == 0 || nameBytes.Length > 255)
            throw new ArgumentException("Invalid EA name length: " + name);
        int valLen = value == null ? 0 : value.Length;
        int total = 8 + nameBytes.Length + 1 + valLen;
        byte[] buf = new byte[total];
        BitConverter.GetBytes((uint)0).CopyTo(buf, 0);
        buf[4] = 0;
        buf[5] = (byte)nameBytes.Length;
        BitConverter.GetBytes((ushort)valLen).CopyTo(buf, 6);
        Buffer.BlockCopy(nameBytes, 0, buf, 8, nameBytes.Length);
        buf[8 + nameBytes.Length] = 0;
        if (valLen > 0)
            Buffer.BlockCopy(value, 0, buf, 8 + nameBytes.Length + 1, valLen);
        return buf;
    }

    public static void SetEa(string filePath, string name, byte[] value)
    {
        using (var h = CreateFileW(filePath, GENERIC_READ | GENERIC_WRITE | FILE_WRITE_EA,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new IOException("CreateFileW(SetEa) failed for " + filePath + ": win32=" + Marshal.GetLastWin32Error());
            byte[] buf = BuildSingleEaBuffer(name, value);
            IO_STATUS_BLOCK iosb;
            uint st = NtSetEaFile(h, out iosb, buf, (uint)buf.Length);
            if (st != 0)
                throw new IOException(string.Format("NtSetEaFile({0}, {1}) failed: NTSTATUS=0x{2:X8}", filePath, name, st));
        }
    }

    public static Dictionary<string, byte[]> QueryAllEas(string filePath)
    {
        var result = new Dictionary<string, byte[]>(StringComparer.Ordinal);
        using (var h = CreateFileW(filePath, GENERIC_READ | FILE_READ_EA,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new IOException("CreateFileW(QueryEa) failed for " + filePath + ": win32=" + Marshal.GetLastWin32Error());
            byte[] buf = new byte[65536];
            IO_STATUS_BLOCK iosb;
            uint st = NtQueryEaFile(h, out iosb, buf, (uint)buf.Length, false, IntPtr.Zero, 0, IntPtr.Zero, true);
            if (st == STATUS_NO_MORE_EAS || st == STATUS_NO_EAS_ON_FILE)
                return result;
            if (st != 0)
                throw new IOException(string.Format("NtQueryEaFile({0}) failed: NTSTATUS=0x{1:X8}", filePath, st));

            int bytesWritten = (int)iosb.Information.ToInt64();
            if (bytesWritten <= 0)
                return result;

            int off = 0;
            while (off + 8 <= bytesWritten)
            {
                uint nextOff = BitConverter.ToUInt32(buf, off);
                int nameLen = buf[off + 5];
                int valLen = BitConverter.ToUInt16(buf, off + 6);
                string eaName = Encoding.ASCII.GetString(buf, off + 8, nameLen);
                byte[] eaVal = new byte[valLen];
                if (valLen > 0)
                    Buffer.BlockCopy(buf, off + 8 + nameLen + 1, eaVal, 0, valLen);
                result[eaName] = eaVal;
                if (nextOff == 0) break;
                off += (int)nextOff;
            }
        }
        return result;
    }

    public static string Sha256Bytes(byte[] data)
    {
        using (var sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(data)).Replace("-", "").ToLowerInvariant();
    }
}
'@

function Start-Mount([string]$Image, [string]$Tag, [string[]]$ExtraArgs = @()) {
    $readyFile = Join-Path $WorkDir "p8_${Tag}_ready.txt"
    $stopFile  = Join-Path $WorkDir "p8_${Tag}_stop.txt"
    $outLog    = Join-Path $WorkDir "p8_${Tag}_stdout.log"
    $errLog    = Join-Path $WorkDir "p8_${Tag}_stderr.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $outLog, $errLog

    $argList = New-Object System.Collections.Generic.List[string]
    $argList.Add("mount")
    if ($ExtraArgs) {
        foreach ($ea in $ExtraArgs) {
            if (-not [string]::IsNullOrEmpty($ea)) { $argList.Add($ea) }
        }
    }
    $argList.Add("-ready-file"); $argList.Add($readyFile)
    $argList.Add("-stop-file");  $argList.Add($stopFile)
    $argList.Add($Image)
    $argList.Add($MountPoint)

    $proc = Start-Process -FilePath $BinaryPath -ArgumentList $argList.ToArray() `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru -NoNewWindow
    # Touch .Handle while alive so Windows PowerShell 5.1 (.NET Framework) retains the process handle to read ExitCode.
    try { $null = $proc.Handle } catch {}

    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while (-not (Test-Path $readyFile)) {
        if ($proc.HasExited) {
            $errTxt = if (Test-Path $errLog) { Get-Content -Raw $errLog } else { "" }
            throw "Mount($Tag) exited early (exit=$($proc.ExitCode)): $errTxt"
        }
        if ([DateTime]::UtcNow -gt $deadline) {
            try { $proc.Kill() } catch {}
            throw "Mount($Tag) timed out waiting for ready-file"
        }
        Start-Sleep -Milliseconds 100
    }
    Start-Sleep -Milliseconds 250
    return @{ Proc = $proc; StopFile = $stopFile; ErrLog = $errLog }
}

function Stop-Mount($Handle) {
    if ($null -eq $Handle) { return }
    Set-Content -Path $Handle.StopFile -Value "stop" -Encoding ASCII
    if (-not $Handle.Proc.WaitForExit(15000)) {
        try { $Handle.Proc.Kill() } catch {}
        throw "Unmount timed out!"
    }
    $Handle.Proc.Refresh()
    $rc = $Handle.Proc.ExitCode
    if ($null -eq $rc -or $rc -ne 0) {
        $errTxt = if ($Handle.ErrLog -and (Test-Path $Handle.ErrLog)) { Get-Content -Raw $Handle.ErrLog } else { "" }
        throw "Mount process exited with non-zero code '$rc' during unmount:`n$errTxt"
    }
    Start-Sleep -Milliseconds 300
}

function Find-EaCaseInsensitive($Dict, [string]$Name) {
    foreach ($k in $Dict.Keys) {
        if ($k.Equals($Name, [StringComparison]::OrdinalIgnoreCase)) { return @{ Key = $k; Value = $Dict[$k] } }
    }
    return $null
}

$results = [ordered]@{}

# =====================================================================
# Pass 1: Mount p8_ea.img with -hide-dot-files -> test dot-hiding, EAs, DOSATTRIB
# =====================================================================
Write-Host "=== [VM 1/3] Mount p8_ea.img with -hide-dot-files: EA + DOSATTRIB + dot-file hiding ==="
$m1 = Start-Mount $EaImagePath "ea_hide" @("-hide-dot-files")
try {
    $dotAttrs = [IO.File]::GetAttributes((Join-Path $DriveRoot ".hidden_dot"))
    $normAttrs = [IO.File]::GetAttributes((Join-Path $DriveRoot "normal.txt"))
    Write-Host "  -hide-dot-files ON: .hidden_dot=$dotAttrs normal.txt=$normAttrs"
    if (($dotAttrs -band [IO.FileAttributes]::Hidden) -eq 0) {
        throw "Expected .hidden_dot to have Hidden attribute under -hide-dot-files, got $dotAttrs"
    }
    if (($normAttrs -band [IO.FileAttributes]::Hidden) -ne 0) {
        throw "Expected normal.txt NOT to have Hidden attribute, got $normAttrs"
    }
    $results["hideDotFilesOnOk"] = $true

    # EA write / query / case-insensitive update / delete
    $eaFile = Join-Path $DriveRoot "ea_file.txt"
    [IO.File]::WriteAllText($eaFile, "ea-content-v1")
    $val1 = [Text.Encoding]::UTF8.GetBytes("value-1")
    $binVal = [byte[]]@(0x01, 0x02, 0xFE, 0xFF)
    [Phase8Win32]::SetEa($eaFile, "MyAttr", $val1)
    [Phase8Win32]::SetEa($eaFile, "BinTag", $binVal)

    $q1 = [Phase8Win32]::QueryAllEas($eaFile)
    $rMy = Find-EaCaseInsensitive $q1 "MYATTR"
    $rBin = Find-EaCaseInsensitive $q1 "BINTAG"
    if ($null -eq $rMy -or [Text.Encoding]::UTF8.GetString($rMy.Value) -ne "value-1") {
        throw "NtQueryEaFile missing/mismatch MYATTR"
    }
    if ($null -eq $rBin -or $rBin.Value.Length -ne 4 -or $rBin.Value[2] -ne 0xFE) {
        throw "NtQueryEaFile missing/mismatch BINTAG"
    }

    # Case-insensitive update + delete via length-0 value
    $val2 = [Text.Encoding]::UTF8.GetBytes("value-2-updated")
    [Phase8Win32]::SetEa($eaFile, "myattr", $val2)
    [Phase8Win32]::SetEa($eaFile, "bintag", [byte[]]@())

    $q2 = [Phase8Win32]::QueryAllEas($eaFile)
    if ($q2.Count -ne 1) {
        throw "Expected exactly 1 EA after update+delete, got $($q2.Count): $($q2.Keys -join ',')"
    }
    $rMy2 = Find-EaCaseInsensitive $q2 "MYATTR"
    if ($null -eq $rMy2 -or [Text.Encoding]::UTF8.GetString($rMy2.Value) -ne "value-2-updated") {
        throw "Updated MYATTR mismatch!"
    }
    $results["eaWriteUpdateDeleteOk"] = $true

    # DOSATTRIB persistence on regular file + directory + verify DOSATTRIB hidden from EA list
    $dosFile = Join-Path $DriveRoot "dos_file.txt"
    [IO.File]::WriteAllText($dosFile, "dos-attrib-payload")
    $wantFileAttrs = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System -bor [IO.FileAttributes]::Archive -bor [IO.FileAttributes]::ReadOnly
    [IO.File]::SetAttributes($dosFile, $wantFileAttrs)

    $dosDir = Join-Path $DriveRoot "dos_dir"
    [IO.Directory]::CreateDirectory($dosDir) | Out-Null
    $wantDirAttrs = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System
    [IO.File]::SetAttributes($dosDir, $wantDirAttrs)

    $dosEas = [Phase8Win32]::QueryAllEas($dosFile)
    if ($null -ne (Find-EaCaseInsensitive $dosEas "DOSATTRIB")) {
        throw "user.DOSATTRIB leaked into NtQueryEaFile!"
    }
    $results["dosAttribHiddenFromEaOk"] = $true
} finally {
    Stop-Mount $m1
}

# =====================================================================
# Pass 2: Remount p8_ea.img WITHOUT -hide-dot-files -> verify persistence
# =====================================================================
Write-Host "=== [VM 2/3] Remount p8_ea.img (default) -> verify DOSATTRIB, EA, and dot-file default ==="
$m2 = Start-Mount $EaImagePath "ea_verify" @()
try {
    $dotAttrs2 = [IO.File]::GetAttributes((Join-Path $DriveRoot ".hidden_dot"))
    Write-Host "  -hide-dot-files OFF: .hidden_dot=$dotAttrs2"
    if (($dotAttrs2 -band [IO.FileAttributes]::Hidden) -ne 0) {
        throw "Expected .hidden_dot NOT to be Hidden when -hide-dot-files is off, got $dotAttrs2"
    }
    $results["hideDotFilesDefaultOffOk"] = $true

    $gotFileAttrs = [IO.File]::GetAttributes((Join-Path $DriveRoot "dos_file.txt"))
    $gotDirAttrs = [IO.File]::GetAttributes((Join-Path $DriveRoot "dos_dir"))
    Write-Host "  Persisted attrs: dos_file.txt=$gotFileAttrs dos_dir=$gotDirAttrs"
    $reqFileMask = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System -bor [IO.FileAttributes]::Archive -bor [IO.FileAttributes]::ReadOnly
    if (($gotFileAttrs -band $reqFileMask) -ne $reqFileMask) {
        throw "dos_file.txt attributes did not persist across remount: got $gotFileAttrs"
    }
    $reqDirMask = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System
    if (($gotDirAttrs -band $reqDirMask) -ne $reqDirMask) {
        throw "dos_dir attributes did not persist across remount: got $gotDirAttrs"
    }
    $results["dosAttribPersistOk"] = $true

    $qRemount = [Phase8Win32]::QueryAllEas((Join-Path $DriveRoot "ea_file.txt"))
    $rMy3 = Find-EaCaseInsensitive $qRemount "MYATTR"
    if ($qRemount.Count -ne 1 -or $null -eq $rMy3 -or [Text.Encoding]::UTF8.GetString($rMy3.Value) -ne "value-2-updated") {
        throw "EA did not persist across remount: keys=$($qRemount.Keys -join ',')"
    }
    $results["eaPersistOk"] = $true
} finally {
    Stop-Mount $m2
}

# =====================================================================
# Pass 3: Mount 64 KiB sector Btrfs image via WinFsp -> real RW & SHA-256 check
# =====================================================================
Write-Host "=== [VM 3/3] Mount 64 KiB sector image (p8_64k.img) via WinFsp -> live RW test ==="
$m3 = Start-Mount $Sec64kImagePath "sec64k" @()
try {
    $buf = New-Object byte[] (512 * 1024)
    (New-Object Random 202608).NextBytes($buf)
    $wantSha = [Phase8Win32]::Sha256Bytes($buf)

    $big64k = Join-Path $DriveRoot "big64k.bin"
    $small64k = Join-Path $DriveRoot "small64k.txt"
    [IO.File]::WriteAllBytes($big64k, $buf)
    [IO.File]::WriteAllText($small64k, "hello-from-64k-sector-winfsp")

    $gotBuf = [IO.File]::ReadAllBytes($big64k)
    $gotSha = [Phase8Win32]::Sha256Bytes($gotBuf)
    if ($gotSha -ne $wantSha) {
        throw "64K WinFsp readback SHA-256 mismatch: got=$gotSha want=$wantSha"
    }
    if ([IO.File]::ReadAllText($small64k) -ne "hello-from-64k-sector-winfsp") {
        throw "64K small text readback mismatch!"
    }
    $results["sec64kBigSha256"] = $wantSha
    $results["sec64kWinFspRwOk"] = $true
} finally {
    Stop-Mount $m3
}

$outJson = Join-Path $WorkDir "phase8_vm_result.json"
$results | ConvertTo-Json -Depth 4 | Set-Content -Path $outJson -Encoding UTF8
Write-Host "VM_PHASE8_ALL_PASS"
