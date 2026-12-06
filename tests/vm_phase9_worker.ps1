param(
    [Parameter(Mandatory = $true)][string]$BinaryPath,
    [Parameter(Mandatory = $true)][string]$LiveImagePath,
    [string]$MountPoint = "Z:",
    [string]$UncShare = "\btrfs\p9test",
    [string]$WorkDir = "C:\Windows\Temp\btrfs-phase9"
)

$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force $WorkDir | Out-Null
$DriveRoot = $MountPoint.TrimEnd('\') + "\"
$UncRoot = "\" + $UncShare.TrimEnd('\') + "\"

Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

public static class Phase9Win32
{
    private const uint GENERIC_READ = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint DELETE_ACCESS = 0x00010000;
    private const uint FILE_READ_EA = 0x00000008;
    private const uint FILE_WRITE_EA = 0x00000010;
    private const uint SYNCHRONIZE = 0x00100000;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint FILE_SHARE_DELETE = 0x00000004;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_OVERWRITE_IF = 5;
    private const uint FILE_SYNCHRONOUS_IO_NONALERT = 0x00000020;
    private const uint FILE_NON_DIRECTORY_FILE = 0x00000040;
    private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
    private const uint STATUS_NO_MORE_EAS = 0x80000012;
    private const uint STATUS_NO_EAS_ON_FILE = 0xC0000052;
    private const int FileDispositionInfoEx = 21;
    private const int FileRenameInfoEx = 22;
    private const uint FILE_DISPOSITION_DELETE = 0x00000001;
    private const uint FILE_DISPOSITION_POSIX_SEMANTICS = 0x00000002;
    private const uint FILE_RENAME_REPLACE_IF_EXISTS = 0x00000001;
    private const uint FILE_RENAME_POSIX_SEMANTICS = 0x00000002;

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_STATUS_BLOCK
    {
        public IntPtr Status;
        public IntPtr Information;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct UNICODE_STRING
    {
        public ushort Length;
        public ushort MaximumLength;
        public IntPtr Buffer;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct OBJECT_ATTRIBUTES
    {
        public int Length;
        public IntPtr RootDirectory;
        public IntPtr ObjectName;
        public uint Attributes;
        public IntPtr SecurityDescriptor;
        public IntPtr SecurityQualityOfService;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WIN32_FIND_STREAM_DATA
    {
        public long StreamSize;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)]
        public string cStreamName;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetVolumeLabelW(string lpRootPathName, string lpVolumeName);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes,
        uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFileInformationByHandle(
        SafeFileHandle hFile, int FileInformationClass, IntPtr lpFileInformation, uint dwBufferSize);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr FindFirstStreamW(
        string lpFileName, int InfoLevel, out WIN32_FIND_STREAM_DATA lpFindStreamData, uint dwFlags);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool FindNextStreamW(IntPtr hFindStream, out WIN32_FIND_STREAM_DATA lpFindStreamData);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool FindClose(IntPtr hFindFile);

    [DllImport("ntdll.dll")]
    private static extern uint NtCreateFile(
        out SafeFileHandle FileHandle,
        uint DesiredAccess,
        ref OBJECT_ATTRIBUTES ObjectAttributes,
        out IO_STATUS_BLOCK IoStatusBlock,
        IntPtr AllocationSize,
        uint FileAttributes,
        uint ShareAccess,
        uint CreateDisposition,
        uint CreateOptions,
        byte[] EaBuffer,
        uint EaLength);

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

    public static void SetLabel(string rootPath, string newLabel)
    {
        if (!SetVolumeLabelW(rootPath, newLabel))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "SetVolumeLabelW failed");
    }

    public static void PosixUnlink(string path)
    {
        using (var h = CreateFileW(path, DELETE_ACCESS,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateFileW(PosixUnlink) failed");
            IntPtr pFlags = Marshal.AllocHGlobal(4);
            try
            {
                Marshal.WriteInt32(pFlags, (int)(FILE_DISPOSITION_DELETE | FILE_DISPOSITION_POSIX_SEMANTICS));
                if (!SetFileInformationByHandle(h, FileDispositionInfoEx, pFlags, 4))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SetFileInformationByHandle(FileDispositionInfoEx) failed");
            }
            finally { Marshal.FreeHGlobal(pFlags); }
        }
    }

    public static void PosixRename(string srcPath, string dstPath)
    {
        using (var h = CreateFileW(srcPath, DELETE_ACCESS | SYNCHRONIZE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateFileW(PosixRename) failed");
            byte[] nameBytes = Encoding.Unicode.GetBytes(dstPath);
            // FILE_RENAME_INFO (64-bit): Flags (4) + pad (4) + RootDirectory (8) + FileNameLength (4) + FileName[] + NUL
            int size = 20 + nameBytes.Length + 2;
            IntPtr buf = Marshal.AllocHGlobal(size);
            try
            {
                for (int i = 0; i < size; i++) Marshal.WriteByte(buf, i, 0);
                Marshal.WriteInt32(buf, 0, (int)(FILE_RENAME_REPLACE_IF_EXISTS | FILE_RENAME_POSIX_SEMANTICS));
                Marshal.WriteIntPtr(buf, 8, IntPtr.Zero);
                Marshal.WriteInt32(buf, 16, nameBytes.Length);
                Marshal.Copy(nameBytes, 0, IntPtr.Add(buf, 20), nameBytes.Length);
                if (!SetFileInformationByHandle(h, FileRenameInfoEx, buf, (uint)size))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SetFileInformationByHandle(FileRenameInfoEx) failed");
            }
            finally { Marshal.FreeHGlobal(buf); }
        }
    }

    public static void CreateFileWithInitialEa(string dosPath, string eaName, byte[] eaVal)
    {
        string ntPath = @"\??\" + dosPath;
        byte[] ntBytes = Encoding.Unicode.GetBytes(ntPath);
        IntPtr pStr = Marshal.AllocHGlobal(ntBytes.Length + 2);
        IntPtr pUS = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(UNICODE_STRING)));
        try
        {
            Marshal.Copy(ntBytes, 0, pStr, ntBytes.Length);
            Marshal.WriteInt16(pStr, ntBytes.Length, 0);
            var us = new UNICODE_STRING
            {
                Length = (ushort)ntBytes.Length,
                MaximumLength = (ushort)(ntBytes.Length + 2),
                Buffer = pStr
            };
            Marshal.StructureToPtr(us, pUS, false);

            var oa = new OBJECT_ATTRIBUTES
            {
                Length = Marshal.SizeOf(typeof(OBJECT_ATTRIBUTES)),
                RootDirectory = IntPtr.Zero,
                ObjectName = pUS,
                Attributes = 0x00000040, // OBJ_CASE_INSENSITIVE
                SecurityDescriptor = IntPtr.Zero,
                SecurityQualityOfService = IntPtr.Zero
            };

            byte[] nameBytes = Encoding.ASCII.GetBytes(eaName);
            byte[] eaBuf = new byte[8 + nameBytes.Length + 1 + eaVal.Length];
            eaBuf[5] = (byte)nameBytes.Length;
            BitConverter.GetBytes((ushort)eaVal.Length).CopyTo(eaBuf, 6);
            Buffer.BlockCopy(nameBytes, 0, eaBuf, 8, nameBytes.Length);
            Buffer.BlockCopy(eaVal, 0, eaBuf, 8 + nameBytes.Length + 1, eaVal.Length);

            SafeFileHandle h;
            IO_STATUS_BLOCK iosb;
            uint st = NtCreateFile(out h,
                GENERIC_READ | GENERIC_WRITE | FILE_WRITE_EA | SYNCHRONIZE,
                ref oa, out iosb, IntPtr.Zero, 0x80,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                FILE_OVERWRITE_IF,
                FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
                eaBuf, (uint)eaBuf.Length);
            if (st != 0)
                throw new IOException(string.Format("NtCreateFile({0}) with EA failed: NTSTATUS=0x{1:X8}", dosPath, st));
            h.Dispose();
        }
        finally
        {
            Marshal.FreeHGlobal(pUS);
            Marshal.FreeHGlobal(pStr);
        }
    }

    public static Dictionary<string, byte[]> QueryAllEas(string filePath)
    {
        var result = new Dictionary<string, byte[]>(StringComparer.OrdinalIgnoreCase);
        using (var h = CreateFileW(filePath, GENERIC_READ | FILE_READ_EA,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateFileW(QueryEa) failed");
            byte[] buf = new byte[65536];
            IO_STATUS_BLOCK iosb;
            uint st = NtQueryEaFile(h, out iosb, buf, (uint)buf.Length, false, IntPtr.Zero, 0, IntPtr.Zero, true);
            if (st == STATUS_NO_MORE_EAS || st == STATUS_NO_EAS_ON_FILE) return result;
            if (st != 0) throw new IOException(string.Format("NtQueryEaFile failed: 0x{0:X8}", st));
            int n = (int)iosb.Information.ToInt64();
            int off = 0;
            while (off + 8 <= n)
            {
                uint nextOff = BitConverter.ToUInt32(buf, off);
                int nameLen = buf[off + 5];
                int valLen = BitConverter.ToUInt16(buf, off + 6);
                string eaName = Encoding.ASCII.GetString(buf, off + 8, nameLen);
                byte[] eaVal = new byte[valLen];
                if (valLen > 0) Buffer.BlockCopy(buf, off + 8 + nameLen + 1, eaVal, 0, valLen);
                result[eaName] = eaVal;
                if (nextOff == 0) break;
                off += (int)nextOff;
            }
        }
        return result;
    }

    public static List<string> EnumStreams(string filePath)
    {
        var list = new List<string>();
        WIN32_FIND_STREAM_DATA data;
        IntPtr h = FindFirstStreamW(filePath, 0, out data, 0);
        if (h == new IntPtr(-1))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "FindFirstStreamW failed");
        try
        {
            do { list.Add(data.cStreamName); }
            while (FindNextStreamW(h, out data));
        }
        finally { FindClose(h); }
        return list;
    }
}
'@

function Start-Mount([string]$Image, [string]$Tag, [string[]]$ExtraArgs = @(), [string]$TargetMountPoint = "") {
    $readyFile = Join-Path $WorkDir "p9_${Tag}_ready.txt"
    $stopFile  = Join-Path $WorkDir "p9_${Tag}_stop.txt"
    $outLog    = Join-Path $WorkDir "p9_${Tag}_stdout.log"
    $errLog    = Join-Path $WorkDir "p9_${Tag}_stderr.log"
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
    if (-not [string]::IsNullOrEmpty($TargetMountPoint)) {
        $argList.Add($TargetMountPoint)
    }

    $proc = Start-Process -FilePath $BinaryPath -ArgumentList $argList.ToArray() `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru -NoNewWindow
    # Touch .Handle while alive so Windows PowerShell 5.1 (.NET Framework) retains the process handle to read ExitCode.
    try { $null = $proc.Handle } catch {}

    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while (-not (Test-Path $readyFile)) {
        if ($proc.HasExited) {
            $errTxt = if (Test-Path $errLog) { Get-Content -Raw $errLog } else { "" }
            $outTxt = if (Test-Path $outLog) { Get-Content -Raw $outLog } else { "" }
            throw "Mount($Tag) exited early (exit=$($proc.ExitCode)):`nSTDOUT: $outTxt`nSTDERR: $errTxt"
        }
        if ([DateTime]::UtcNow -gt $deadline) {
            try { $proc.Kill() } catch {}
            throw "Mount($Tag) timed out waiting for ready-file"
        }
        Start-Sleep -Milliseconds 100
    }
    Start-Sleep -Milliseconds 300
    $readyLine = ((Get-Content $readyFile | Select-Object -First 1) -as [string]).Trim()
    return @{ Proc = $proc; StopFile = $stopFile; ErrLog = $errLog; Ready = $readyLine }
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
    Start-Sleep -Milliseconds 350
}

$results = [ordered]@{}

# =====================================================================
# Pass 1: WinFsp.Net UNC mount (-unc \btrfs\p9test, NO drive letter!)
# =====================================================================
Write-Host "=== [VM 1/5] WinFsp.Net UNC mount (-unc $UncShare, no drive letter) ==="
$m1 = Start-Mount $LiveImagePath "unc" @("-unc", $UncShare) ""
try {
    Write-Host "  Ready reported: $($m1.Ready)"
    if (Test-Path $DriveRoot) {
        throw "Drive $DriveRoot should NOT be occupied during UNC-only mount!"
    }
    $seed = [IO.File]::ReadAllText((Join-Path $UncRoot "seed.txt")).Trim()
    if ($seed -ne "seed-root-v1") { throw "UNC read mismatch: got '$seed'" }
    [IO.File]::WriteAllText((Join-Path $UncRoot "unc_written.txt"), "written-over-unc")
    $uncItems = (Get-ChildItem $UncRoot | Select-Object -ExpandProperty Name)
    if ($uncItems -notcontains "unc_written.txt") { throw "UNC directory listing missing unc_written.txt" }
    Write-Host "  UNC read/write/list OK ($($uncItems.Count) entries)"
    $results["uncMountOk"] = $true
} finally {
    Stop-Mount $m1
}

# =====================================================================
# Pass 2: Mount subvolume @work as root (-subvol @work)
# =====================================================================
Write-Host "=== [VM 2/5] Mount subvolume @work as root (-subvol @work) ==="
$m2 = Start-Mount $LiveImagePath "subvol" @("-subvol", "@work") $MountPoint
try {
    $workTxt = [IO.File]::ReadAllText((Join-Path $DriveRoot "work_only.txt")).Trim()
    if ($workTxt -ne "inside-at-work") { throw "Subvol mount read mismatch: got '$workTxt'" }
    if (Test-Path (Join-Path $DriveRoot "seed.txt")) {
        throw "Top-level seed.txt leaked into -subvol @work mount!"
    }
    [IO.File]::WriteAllText((Join-Path $DriveRoot "work_added.txt"), "added-via-subvol-mount")
    Write-Host "  Subvol @work isolation + write OK"
    $results["subvolMountOk"] = $true
} finally {
    Stop-Mount $m2
}

# =====================================================================
# Pass 3: Default mount — Symlinks, SetVolumeLabel, GetDirInfoByName,
#         POSIX unlink/rename, CreateEx initial EA, no-ACL default
# =====================================================================
Write-Host "=== [VM 3/5] Default mount: Symlinks + SetVolumeLabel + GetDirInfoByName + POSIX unlink/rename + CreateEx EA ==="
$m3 = Start-Mount $LiveImagePath "default" @() $MountPoint
try {
    # 3a. Native Symlinks (Linux -> Windows read + Windows mklink -> Linux verify)
    $lfItem = Get-Item (Join-Path $DriveRoot "linux_file_link")
    if ($lfItem.LinkType -ne "SymbolicLink") {
        throw "linux_file_link LinkType expected SymbolicLink, got '$($lfItem.LinkType)'"
    }
    $lfContent = [IO.File]::ReadAllText((Join-Path $DriveRoot "linux_file_link")).Trim()
    if ($lfContent -ne "symlink-target-payload") {
        throw "Transparent read through linux_file_link mismatch: '$lfContent'"
    }
    $ldItem = Get-Item (Join-Path $DriveRoot "linux_dir_link")
    if ($ldItem.LinkType -ne "SymbolicLink") {
        throw "linux_dir_link LinkType expected SymbolicLink, got '$($ldItem.LinkType)'"
    }
    $ldChild = [IO.File]::ReadAllText((Join-Path $DriveRoot "linux_dir_link\child.txt")).Trim()
    if ($ldChild -ne "inside-target-dir") {
        throw "Transparent read through linux_dir_link mismatch: '$ldChild'"
    }

    $mkOut1 = & cmd /c "mklink ${DriveRoot}win_file_link target_file.txt" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "mklink file failed: $($mkOut1 -join ' ')" }
    $mkOut2 = & cmd /c "mklink /D ${DriveRoot}win_dir_link target_dir" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "mklink /D failed: $($mkOut2 -join ' ')" }
    if ([IO.File]::ReadAllText((Join-Path $DriveRoot "win_file_link")).Trim() -ne "symlink-target-payload") {
        throw "Read through Windows-created win_file_link failed"
    }
    if ([IO.File]::ReadAllText((Join-Path $DriveRoot "win_dir_link\child.txt")).Trim() -ne "inside-target-dir") {
        throw "Read through Windows-created win_dir_link failed"
    }
    Write-Host "  Symlinks (Linux->Win & Win mklink->Linux, file+dir) OK"
    $results["symlinksOk"] = $true

    # 3b. SetVolumeLabel
    [Phase9Win32]::SetLabel($DriveRoot, "P9_RENAMED")
    Start-Sleep -Milliseconds 200
    $lbl = ([IO.DriveInfo]::new($MountPoint.TrimEnd(':'))).VolumeLabel
    if ($lbl -ne "P9_RENAMED") { throw "SetVolumeLabel readback expected P9_RENAMED, got '$lbl'" }
    Write-Host "  SetVolumeLabel -> P9_RENAMED OK"
    $results["setVolumeLabelOk"] = $true

    # 3c. GetDirInfoByName single-entry query
    $single = [IO.Directory]::GetFiles($DriveRoot, "seed.txt")
    if ($single.Length -ne 1 -or [IO.Path]::GetFileName($single[0]) -ne "seed.txt") {
        throw "GetDirInfoByName single-file lookup failed: $($single -join ',')"
    }
    Write-Host "  GetDirInfoByName single lookup OK"
    $results["getDirInfoByNameOk"] = $true

    # 3d. POSIX unlink while open + immediate recreate + POSIX rename over open target
    $pUnlink = Join-Path $DriveRoot "posix_unlink.txt"
    [IO.File]::WriteAllText($pUnlink, "old-open-content")
    $openReader = [IO.File]::Open($pUnlink, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        [Phase9Win32]::PosixUnlink($pUnlink)
        if (Test-Path $pUnlink) { throw "POSIX unlink did not immediately remove directory entry" }
        [IO.File]::WriteAllText($pUnlink, "brand-new-content")
        # Old open handle still reads original content
        $buf = New-Object byte[] 16
        $n = $openReader.Read($buf, 0, $buf.Length)
        $oldRead = [Text.Encoding]::UTF8.GetString($buf, 0, $n)
        if ($oldRead -ne "old-open-content") { throw "Open unlinked handle readback got '$oldRead'" }
    } finally {
        $openReader.Dispose()
    }
    if ([IO.File]::ReadAllText($pUnlink) -ne "brand-new-content") {
        throw "Recreated file after POSIX unlink mismatch"
    }

    $pDst = Join-Path $DriveRoot "posix_dst.txt"
    $pSrc = Join-Path $DriveRoot "posix_src.txt"
    [IO.File]::WriteAllText($pDst, "dst-old")
    [IO.File]::WriteAllText($pSrc, "src-new")
    $dstOpen = [IO.File]::Open($pDst, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        [Phase9Win32]::PosixRename($pSrc, $pDst)
        $dstBuf = New-Object byte[] 7
        $dn = $dstOpen.Read($dstBuf, 0, $dstBuf.Length)
        if ([Text.Encoding]::UTF8.GetString($dstBuf, 0, $dn) -ne "dst-old") {
            throw "Old open handle over POSIX rename did not keep old content"
        }
    } finally {
        $dstOpen.Dispose()
    }
    if ([IO.File]::ReadAllText($pDst) -ne "src-new") {
        throw "POSIX rename replacement target content mismatch"
    }
    Write-Host "  POSIX unlink-while-open & rename-over-open OK"
    $results["posixUnlinkRenameOk"] = $true

    # 3e. CreateEx atomic initial EA
    $pEa = Join-Path $DriveRoot "create_ex_ea.txt"
    [Phase9Win32]::CreateFileWithInitialEa($pEa, "INITATTR", [Text.Encoding]::UTF8.GetBytes("created-with-ea"))
    $eas = [Phase9Win32]::QueryAllEas($pEa)
    if (-not $eas.ContainsKey("INITATTR") -or [Text.Encoding]::UTF8.GetString($eas["INITATTR"]) -ne "created-with-ea") {
        throw "CreateEx initial EA missing/mismatch!"
    }
    Write-Host "  CreateEx atomic initial EA OK"
    $results["createExEaOk"] = $true

    # 3f. Confirm default mount SetAccessControl does not persist security.NTACL (verified in WSL2)
    $noAclPath = Join-Path $DriveRoot "default_noacl.txt"
    $acl0 = (Get-Item $noAclPath).GetAccessControl('Access')
    $acl0.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Users", "ReadAndExecute", "Allow")))
    [IO.File]::SetAccessControl($noAclPath, $acl0)
} finally {
    Stop-Mount $m3
}

# =====================================================================
# Pass 4: Case-sensitive mode (-case-sensitive)
# =====================================================================
Write-Host "=== [VM 4/5] Case-sensitive mount (-case-sensitive) ==="
$m4 = Start-Mount $LiveImagePath "casesens" @("-case-sensitive") $MountPoint
try {
    $fUpper = Join-Path $DriveRoot "CaseFile.txt"
    $fLower = Join-Path $DriveRoot "casefile.txt"
    [IO.File]::WriteAllText($fUpper, "UPPER-CASE")
    [IO.File]::WriteAllText($fLower, "lower-case")
    if ([IO.File]::ReadAllText($fUpper) -ne "UPPER-CASE") { throw "CaseFile.txt content mismatch" }
    if ([IO.File]::ReadAllText($fLower) -ne "lower-case") { throw "casefile.txt content mismatch" }
    if (Test-Path (Join-Path $DriveRoot "CASEFILE.TXT")) {
        throw "CASEFILE.TXT should NOT resolve in -case-sensitive mode!"
    }
    Write-Host "  Case-sensitive distinct CaseFile.txt / casefile.txt OK"
    $results["caseSensitiveOk"] = $true
} finally {
    Stop-Mount $m4
}

# =====================================================================
# Pass 5: Opt-in -streams (ADS) + -acl (Persistent NT ACL) + Remount check
# =====================================================================
Write-Host "=== [VM 5/5] Opt-in -streams + -acl (write -> unmount -> remount verify) ==="
$savedSddl = ""
$m5a = Start-Mount $LiveImagePath "streams_acl_1" @("-streams", "-acl") $MountPoint
try {
    # 5a. ADS write, read, enum, hidden from EA, delete
    $adsBase = Join-Path $DriveRoot "ads.txt"
    [IO.File]::WriteAllText($adsBase, "main-stream-body")
    Set-Content -Path $adsBase -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3" -NoNewline
    Set-Content -Path $adsBase -Stream "TempStream" -Value "temp-ads" -NoNewline

    $zi = Get-Content -Path $adsBase -Stream "Zone.Identifier" -Raw
    if ($zi -notmatch "ZoneId=3") { throw "ADS Zone.Identifier readback mismatch: '$zi'" }

    $streams = [Phase9Win32]::EnumStreams($adsBase)
    Write-Host "  Enumerated streams: $($streams -join ', ')"
    if ($streams -notcontains '::$DATA' -or $streams -notcontains ':Zone.Identifier:$DATA' -or $streams -notcontains ':TempStream:$DATA') {
        throw "EnumStreams missing expected streams: $($streams -join ', ')"
    }

    # Verify user.ads.* is NOT exposed via NtQueryEaFile
    $adsEas = [Phase9Win32]::QueryAllEas($adsBase)
    foreach ($k in $adsEas.Keys) {
        if ($k -like "ads.*") { throw "ADS xattr leaked into NT EA list: $k" }
    }

    Remove-Item -Path $adsBase -Stream "TempStream"
    $streamsAfter = [Phase9Win32]::EnumStreams($adsBase)
    if ($streamsAfter -contains ':TempStream:$DATA') { throw "Deleted ADS TempStream still present!" }
    if ($streamsAfter -notcontains ':Zone.Identifier:$DATA') { throw "ADS Zone.Identifier disappeared!" }

    # 5b. Opt-in persistent NT ACL (modify DACL via FileSecurity Access section)
    $aclPath = Join-Path $DriveRoot "acl_file.txt"
    [IO.File]::WriteAllText($aclPath, "acl-protected")
    $acl = (Get-Item $aclPath).GetAccessControl('Access')
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Administrators", "FullControl", "Allow")))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("NT AUTHORITY\SYSTEM", "FullControl", "Allow")))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule("BUILTIN\Users", "ReadAndExecute", "Allow")))
    [IO.File]::SetAccessControl($aclPath, $acl)
    $savedSddl = (Get-Acl $aclPath).Sddl
    Write-Host "  Persisted custom ACL SDDL: $savedSddl"
} finally {
    Stop-Mount $m5a
}

# Remount to prove label, ADS, and ACL all persisted cleanly!
$m5b = Start-Mount $LiveImagePath "streams_acl_2" @("-streams", "-acl") $MountPoint
try {
    $lbl2 = ([IO.DriveInfo]::new($MountPoint.TrimEnd(':'))).VolumeLabel
    if ($lbl2 -ne "P9_RENAMED") { throw "Remount volume label expected P9_RENAMED, got '$lbl2'" }

    $adsBase = Join-Path $DriveRoot "ads.txt"
    $zi2 = Get-Content -Path $adsBase -Stream "Zone.Identifier" -Raw
    if ($zi2 -notmatch "ZoneId=3") { throw "Remount ADS Zone.Identifier mismatch: '$zi2'" }

    $aclPath = Join-Path $DriveRoot "acl_file.txt"
    $reloadedSddl = (Get-Acl $aclPath).Sddl
    if ($reloadedSddl -ne $savedSddl) {
        throw "Remount ACL SDDL mismatch!`n  saved:    $savedSddl`n  reloaded: $reloadedSddl"
    }
    Write-Host "  Remount verified: label=P9_RENAMED, ADS persisted, ACL SDDL exact match!"
    $results["streamsAndAclPersistOk"] = $true
} finally {
    Stop-Mount $m5b
}

Write-Host "`nPHASE9_VM_JSON=$($results | ConvertTo-Json -Compress)"
