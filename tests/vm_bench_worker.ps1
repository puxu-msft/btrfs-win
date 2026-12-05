param(
    [Parameter(Mandatory=$true)]
    [ValidateSet("ntfs", "memfs", "btrfs")]
    [string]$Mode,

    [Parameter(Mandatory=$true)][string]$WorkDir,
    [Parameter(Mandatory=$true)][string]$ResultJson,

    [string]$BinaryPath = "",
    [string]$RoImage = "",
    [string]$RwImage = "",
    [string]$BenchManifest = "",
    [string]$MountPoint = "Z:",
    [string[]]$ExtraMountArgs = @()
)

$ErrorActionPreference = "Stop"

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class BenchEngine
{
    private const uint GENERIC_READ  = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint FILE_SHARE_READ  = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint OPEN_EXISTING = 3;
    private const uint CREATE_ALWAYS = 2;
    private const uint FILE_FLAG_NO_BUFFERING   = 0x20000000;
    private const uint FILE_FLAG_RANDOM_ACCESS  = 0x10000000;
    private const uint FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(
        SafeFileHandle hFile, IntPtr lpBuffer, uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool WriteFile(
        SafeFileHandle hFile, IntPtr lpBuffer, uint nNumberOfBytesToWrite,
        out uint lpNumberOfBytesWritten, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFilePointerEx(
        SafeFileHandle hFile, long liDistanceToMove, out long lpNewFilePointer, uint dwMoveMethod);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool FlushFileBuffers(SafeFileHandle hFile);

    private sealed class AlignedBuffer : IDisposable
    {
        private IntPtr _raw;
        public IntPtr Ptr { get; private set; }
        public int Size { get; private set; }

        public AlignedBuffer(int size, int align = 4096)
        {
            Size = size;
            _raw = Marshal.AllocHGlobal(size + align);
            long addr = _raw.ToInt64();
            long aligned = (addr + align - 1) & ~((long)align - 1);
            Ptr = new IntPtr(aligned);
        }

        public void Dispose()
        {
            if (_raw != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(_raw);
                _raw = IntPtr.Zero;
                Ptr = IntPtr.Zero;
            }
        }
    }

    public static byte[] MakeDeterministicBytes(string seed, int size)
    {
        byte[] buf = new byte[size];
        byte[] seedHash;
        using (var sha = SHA256.Create())
            seedHash = sha.ComputeHash(Encoding.UTF8.GetBytes(seed));
        ulong state = BitConverter.ToUInt64(seedHash, 0) | 1UL;
        const ulong mul = 2685821657736338717UL;
        int pos = 0;
        while (pos + 8 <= size)
        {
            state ^= state >> 12;
            state ^= state << 25;
            state ^= state >> 27;
            ulong v = state * mul;
            buf[pos + 0] = (byte)v;
            buf[pos + 1] = (byte)(v >> 8);
            buf[pos + 2] = (byte)(v >> 16);
            buf[pos + 3] = (byte)(v >> 24);
            buf[pos + 4] = (byte)(v >> 32);
            buf[pos + 5] = (byte)(v >> 40);
            buf[pos + 6] = (byte)(v >> 48);
            buf[pos + 7] = (byte)(v >> 56);
            pos += 8;
        }
        while (pos < size)
        {
            state ^= state >> 12;
            state ^= state << 25;
            state ^= state >> 27;
            buf[pos++] = (byte)(state * mul);
        }
        return buf;
    }

    public static string Sha256Hex(byte[] data)
    {
        using (var sha = SHA256.Create())
        {
            var h = sha.ComputeHash(data);
            return BitConverter.ToString(h).Replace("-", "").ToLowerInvariant();
        }
    }

    public static void CreateDeterministicFile(string path, string seed, int totalBytes)
    {
        byte[] block = MakeDeterministicBytes(seed, 1024 * 1024);
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
        {
            int rem = totalBytes;
            while (rem > 0)
            {
                int n = Math.Min(rem, block.Length);
                fs.Write(block, 0, n);
                rem -= n;
            }
            fs.Flush(true);
        }
    }

    // Sequential write (64 KiB chunks + explicit Flush(true))
    public static Dictionary<string, object> BenchSeqWrite(string path, int totalBytes, int chunkSize, string seed)
    {
        byte[] pattern = MakeDeterministicBytes(seed, chunkSize);
        var sw = Stopwatch.StartNew();
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, chunkSize))
        {
            int written = 0;
            while (written < totalBytes)
            {
                int n = Math.Min(chunkSize, totalBytes - written);
                fs.Write(pattern, 0, n);
                written += n;
            }
            fs.Flush(true);
        }
        sw.Stop();
        double sec = Math.Max(sw.Elapsed.TotalSeconds, 0.00001);
        double mb = totalBytes / (1024.0 * 1024.0);
        return new Dictionary<string, object>
        {
            { "bytes", totalBytes },
            { "chunkBytes", chunkSize },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "mbPerSec", Math.Round(mb / sec, 2) }
        };
    }

    public static void VerifyFileSha256(string path, string expectedSha256)
    {
        if (string.IsNullOrEmpty(expectedSha256)) return;
        byte[] buf = new byte[256 * 1024];
        using (var sha = SHA256.Create())
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, buf.Length))
        {
            int n;
            while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                sha.TransformBlock(buf, 0, n, null, 0);
            sha.TransformFinalBlock(new byte[0], 0, 0);
            string gotSha = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
            if (!string.Equals(gotSha, expectedSha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("SHA256 mismatch on " + path + ": got " + gotSha + " want " + expectedSha256);
        }
    }

    // Sequential read: pure read timing (no SHA-256 inside timed loop); optional expectedSha256 checked afterwards.
    public static Dictionary<string, object> BenchSeqRead(string path, int chunkSize, bool noBuffering, string expectedSha256)
    {
        long totalRead = 0;
        uint xorAcc = 0;
        var sw = Stopwatch.StartNew();
        if (noBuffering)
        {
            using (var h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, IntPtr.Zero, OPEN_EXISTING,
                FILE_FLAG_NO_BUFFERING | FILE_FLAG_SEQUENTIAL_SCAN, IntPtr.Zero))
            {
                if (h.IsInvalid)
                    throw new IOException("CreateFileW failed for " + path + ": win32=" + Marshal.GetLastWin32Error());
                using (var ab = new AlignedBuffer(chunkSize))
                {
                    while (true)
                    {
                        uint n;
                        if (!ReadFile(h, ab.Ptr, (uint)chunkSize, out n, IntPtr.Zero))
                            throw new IOException("ReadFile failed: win32=" + Marshal.GetLastWin32Error());
                        if (n == 0) break;
                        xorAcc ^= (uint)Marshal.ReadInt32(ab.Ptr);
                        totalRead += n;
                    }
                }
            }
        }
        else
        {
            byte[] buf = new byte[chunkSize];
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, chunkSize))
            {
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                {
                    if (n >= 4) xorAcc ^= BitConverter.ToUInt32(buf, 0);
                    totalRead += n;
                }
            }
        }
        sw.Stop();
        if (!string.IsNullOrEmpty(expectedSha256))
            VerifyFileSha256(path, expectedSha256);

        double sec = Math.Max(sw.Elapsed.TotalSeconds, 0.00001);
        double mb = totalRead / (1024.0 * 1024.0);
        return new Dictionary<string, object>
        {
            { "bytes", totalRead },
            { "chunkBytes", chunkSize },
            { "noBuffering", noBuffering },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "mbPerSec", Math.Round(mb / sec, 2) },
            { "xorCheck", xorAcc }
        };
    }

    // 4 KiB random read IOPS (direct via FILE_FLAG_NO_BUFFERING or cached)
    public static Dictionary<string, object> BenchRandRead4K(string path, int ops, bool noBuffering)
    {
        long fileLen = new FileInfo(path).Length;
        long totalBlocks = fileLen / 4096;
        if (totalBlocks <= 0) throw new InvalidOperationException("File too small for 4K random read: " + path);

        long[] offsets = new long[ops];
        ulong rng = 0x9E3779B97F4A7C15UL;
        for (int i = 0; i < ops; i++)
        {
            rng = rng * 6364136223846793005UL + 1442695040888963407UL;
            offsets[i] = (long)((rng >> 16) % (ulong)totalBlocks) * 4096L;
        }

        uint checksumAcc = 0;
        var sw = Stopwatch.StartNew();
        if (noBuffering)
        {
            using (var h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, IntPtr.Zero, OPEN_EXISTING,
                FILE_FLAG_NO_BUFFERING | FILE_FLAG_RANDOM_ACCESS, IntPtr.Zero))
            {
                if (h.IsInvalid)
                    throw new IOException("CreateFileW randread failed: win32=" + Marshal.GetLastWin32Error());
                using (var ab = new AlignedBuffer(4096))
                {
                    for (int i = 0; i < ops; i++)
                    {
                        long newPos;
                        if (!SetFilePointerEx(h, offsets[i], out newPos, 0))
                            throw new IOException("SetFilePointerEx failed: win32=" + Marshal.GetLastWin32Error());
                        uint n;
                        if (!ReadFile(h, ab.Ptr, 4096, out n, IntPtr.Zero) || n != 4096)
                            throw new IOException("ReadFile 4K failed: n=" + n + " win32=" + Marshal.GetLastWin32Error());
                        checksumAcc ^= (uint)Marshal.ReadInt32(ab.Ptr);
                    }
                }
            }
        }
        else
        {
            byte[] buf = new byte[4096];
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 4096, FileOptions.RandomAccess))
            {
                for (int i = 0; i < ops; i++)
                {
                    fs.Seek(offsets[i], SeekOrigin.Begin);
                    int n = fs.Read(buf, 0, 4096);
                    if (n != 4096) throw new IOException("Cached Read 4K short: " + n);
                    checksumAcc ^= BitConverter.ToUInt32(buf, 0);
                }
            }
        }
        sw.Stop();
        double sec = Math.Max(sw.Elapsed.TotalSeconds, 0.00001);
        double iops = ops / sec;
        double mbPerSec = (ops * 4096.0 / (1024.0 * 1024.0)) / sec;
        return new Dictionary<string, object>
        {
            { "ops", ops },
            { "noBuffering", noBuffering },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "iops", Math.Round(iops, 1) },
            { "mbPerSec", Math.Round(mbPerSec, 2) },
            { "xorCheck", checksumAcc }
        };
    }

    // 4 KiB random write IOPS on an existing 8 MiB file + trailing Flush(true)
    public static Dictionary<string, object> BenchRandWrite4K(string path, int targetFileBytes, int ops)
    {
        // Pre-create target file before timing random writes
        CreateDeterministicFile(path, "randw_init", targetFileBytes);
        long totalBlocks = targetFileBytes / 4096;

        long[] offsets = new long[ops];
        ulong rng = 0xD1B54A32D192ED03UL;
        for (int i = 0; i < ops; i++)
        {
            rng = rng * 6364136223846793005UL + 1442695040888963407UL;
            offsets[i] = (long)((rng >> 16) % (ulong)totalBlocks) * 4096L;
        }
        byte[] page = MakeDeterministicBytes("randw_page", 4096);

        var sw = Stopwatch.StartNew();
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None, 4096, FileOptions.RandomAccess))
        {
            for (int i = 0; i < ops; i++)
            {
                page[0] = (byte)(i & 0xFF);
                page[1] = (byte)((i >> 8) & 0xFF);
                fs.Seek(offsets[i], SeekOrigin.Begin);
                fs.Write(page, 0, 4096);
            }
            fs.Flush(true);
        }
        sw.Stop();
        double sec = Math.Max(sw.Elapsed.TotalSeconds, 0.00001);
        double iops = ops / sec;
        double mbPerSec = (ops * 4096.0 / (1024.0 * 1024.0)) / sec;
        return new Dictionary<string, object>
        {
            { "ops", ops },
            { "fileBytes", targetFileBytes },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "iops", Math.Round(iops, 1) },
            { "mbPerSec", Math.Round(mbPerSec, 2) }
        };
    }

    // Metadata workload: create N x 1 KiB files -> enumerate + stat -> read & verify -> delete N files
    public static Dictionary<string, object> BenchMetadata(string dirPath, int count)
    {
        Directory.CreateDirectory(dirPath);
        byte[] payload = MakeDeterministicBytes("meta_1k", 1024);

        var swCreate = Stopwatch.StartNew();
        for (int i = 0; i < count; i++)
        {
            payload[0] = (byte)(i & 0xFF);
            payload[1] = (byte)((i >> 8) & 0xFF);
            string p = Path.Combine(dirPath, string.Format("f_{0:D4}.dat", i));
            File.WriteAllBytes(p, payload);
        }
        swCreate.Stop();

        var swEnum = Stopwatch.StartNew();
        var di = new DirectoryInfo(dirPath);
        FileInfo[] fis = di.GetFiles();
        long sumLen = 0;
        foreach (var f in fis) sumLen += f.Length;
        swEnum.Stop();
        if (fis.Length != count || sumLen != (long)count * 1024L)
            throw new InvalidDataException("Metadata enum mismatch: count=" + fis.Length + " sumLen=" + sumLen);

        var swRead = Stopwatch.StartNew();
        for (int i = 0; i < count; i++)
        {
            string p = Path.Combine(dirPath, string.Format("f_{0:D4}.dat", i));
            byte[] got = File.ReadAllBytes(p);
            if (got.Length != 1024 || got[0] != (byte)(i & 0xFF) || got[1] != (byte)((i >> 8) & 0xFF))
                throw new InvalidDataException("Metadata readback mismatch at " + i);
        }
        swRead.Stop();

        var swDel = Stopwatch.StartNew();
        for (int i = 0; i < count; i++)
        {
            string p = Path.Combine(dirPath, string.Format("f_{0:D4}.dat", i));
            File.Delete(p);
        }
        swDel.Stop();
        Directory.Delete(dirPath, false);

        Func<Stopwatch, double> opsSec = (s) => Math.Round(count / Math.Max(s.Elapsed.TotalSeconds, 0.00001), 1);
        return new Dictionary<string, object>
        {
            { "fileCount", count },
            { "fileBytes", 1024 },
            { "createMs", Math.Round(swCreate.Elapsed.TotalMilliseconds, 2) },
            { "createOpsPerSec", opsSec(swCreate) },
            { "enumStatMs", Math.Round(swEnum.Elapsed.TotalMilliseconds, 2) },
            { "enumStatOpsPerSec", opsSec(swEnum) },
            { "readMs", Math.Round(swRead.Elapsed.TotalMilliseconds, 2) },
            { "readOpsPerSec", opsSec(swRead) },
            { "deleteMs", Math.Round(swDel.Elapsed.TotalMilliseconds, 2) },
            { "deleteOpsPerSec", opsSec(swDel) }
        };
    }

    // 4-thread concurrent unbuffered read (tests multi-threaded dispatcher + lock contention)
    public static Dictionary<string, object> BenchConcurrentRead(string[] paths, int chunkSize, bool noBuffering)
    {
        int threads = paths.Length;
        long[] bytesRead = new long[threads];
        Exception[] errs = new Exception[threads];
        var startGate = new ManualResetEventSlim(false);
        var workers = new Thread[threads];

        for (int t = 0; t < threads; t++)
        {
            int idx = t;
            workers[t] = new Thread(() =>
            {
                try
                {
                    startGate.Wait();
                    long total = 0;
                    if (noBuffering)
                    {
                        using (var h = CreateFileW(paths[idx], GENERIC_READ, FILE_SHARE_READ, IntPtr.Zero, OPEN_EXISTING,
                            FILE_FLAG_NO_BUFFERING | FILE_FLAG_SEQUENTIAL_SCAN, IntPtr.Zero))
                        {
                            if (h.IsInvalid)
                                throw new IOException("CreateFileW failed: " + Marshal.GetLastWin32Error());
                            using (var ab = new AlignedBuffer(chunkSize))
                            {
                                while (true)
                                {
                                    uint n;
                                    if (!ReadFile(h, ab.Ptr, (uint)chunkSize, out n, IntPtr.Zero))
                                        throw new IOException("ReadFile failed: " + Marshal.GetLastWin32Error());
                                    if (n == 0) break;
                                    total += n;
                                }
                            }
                        }
                    }
                    else
                    {
                        byte[] buf = new byte[chunkSize];
                        using (var fs = new FileStream(paths[idx], FileMode.Open, FileAccess.Read, FileShare.Read, chunkSize))
                        {
                            int n;
                            while ((n = fs.Read(buf, 0, buf.Length)) > 0) total += n;
                        }
                    }
                    bytesRead[idx] = total;
                }
                catch (Exception ex)
                {
                    errs[idx] = ex;
                }
            });
            workers[t].Start();
        }

        var sw = Stopwatch.StartNew();
        startGate.Set();
        for (int t = 0; t < threads; t++) workers[t].Join();
        sw.Stop();

        for (int t = 0; t < threads; t++)
            if (errs[t] != null) throw new AggregateException("Concurrent read worker " + t + " failed", errs[t]);

        long sumBytes = 0;
        for (int t = 0; t < threads; t++) sumBytes += bytesRead[t];
        double sec = Math.Max(sw.Elapsed.TotalSeconds, 0.00001);
        double mb = sumBytes / (1024.0 * 1024.0);
        return new Dictionary<string, object>
        {
            { "threads", threads },
            { "totalBytes", sumBytes },
            { "noBuffering", noBuffering },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "mbPerSec", Math.Round(mb / sec, 2) }
        };
    }
}
'@

function Start-BtrfsMount {
    param([string]$Image, [bool]$ReadOnly, [string]$Tag)
    $readyFile = Join-Path $WorkDir "bench_ready_${Tag}.txt"
    $stopFile  = Join-Path $WorkDir "bench_stop_${Tag}.txt"
    $stdoutLog = Join-Path $WorkDir "bench_stdout_${Tag}.log"
    $stderrLog = Join-Path $WorkDir "bench_stderr_${Tag}.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $stdoutLog, $stderrLog

    $argList = @("mount")
    if ($ReadOnly) { $argList += "-ro" }
    if ($ExtraMountArgs.Count -gt 0) { $argList += $ExtraMountArgs }
    $argList += @("-ready-file", $readyFile, "-stop-file", $stopFile, $Image, $MountPoint)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $BinaryPath -ArgumentList $argList `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -PassThru -NoNewWindow
    $null = $proc.Handle

    $deadline = (Get-Date).AddSeconds(25)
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
                StderrLog = $stderrLog
                MountMs   = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
            }
        }
        Start-Sleep -Milliseconds 20
    }
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    throw "Timed out waiting for Btrfs mount $MountPoint ($Tag)"
}

function Stop-BtrfsMount($Handle) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [System.IO.File]::WriteAllText($Handle.StopFile, "stop")
    $exited = $Handle.Process.WaitForExit(30000)
    $sw.Stop()
    if (-not $exited) {
        Stop-Process -Id $Handle.Process.Id -Force -ErrorAction SilentlyContinue
        throw "Btrfs mount process PID=$($Handle.Process.Id) did not exit within 30s"
    }
    $Handle.Process.Refresh()
    if ($Handle.Process.ExitCode -ne 0) {
        $errTxt = if (Test-Path $Handle.StderrLog) { Get-Content -Raw $Handle.StderrLog } else { "" }
        throw "Btrfs mount exited with code $($Handle.Process.ExitCode)`nSTDERR: $errTxt"
    }
    $driveRoot = "$MountPoint\"
    for ($i = 0; $i -lt 60; $i++) {
        if (-not (Test-Path $driveRoot)) { break }
        Start-Sleep -Milliseconds 50
    }
    if (Test-Path $driveRoot) {
        throw "Mount point $driveRoot still exists after unmount"
    }
    return [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
}

function Start-MemfsMount {
    $memfsExe = (Get-ChildItem "C:\Program Files (x86)\WinFsp" -Recurse -Filter "memfs-x64.exe" -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
    if (-not $memfsExe) {
        throw "memfs-x64.exe not found under C:\Program Files (x86)\WinFsp"
    }
    $stdoutLog = Join-Path $WorkDir "bench_stdout_memfs.log"
    $stderrLog = Join-Path $WorkDir "bench_stderr_memfs.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $stdoutLog, $stderrLog

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $memfsExe -ArgumentList @("-m", $MountPoint, "-s", "268435456") `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -PassThru -NoNewWindow
    $null = $proc.Handle

    $deadline = (Get-Date).AddSeconds(20)
    $driveRoot = "$MountPoint\"
    while ((Get-Date) -lt $deadline) {
        if ($proc.HasExited) {
            $errTxt = if (Test-Path $stderrLog) { Get-Content -Raw $stderrLog } else { "" }
            throw "memfs-x64.exe exited prematurely (code=$($proc.ExitCode)): $errTxt"
        }
        if (Test-Path $driveRoot) {
            $sw.Stop()
            return [PSCustomObject]@{ Process = $proc; MountMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2) }
        }
        Start-Sleep -Milliseconds 20
    }
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    throw "Timed out waiting for memfs at $MountPoint"
}

function Stop-MemfsMount($Handle) {
    if (-not $Handle.Process.HasExited) {
        Stop-Process -Id $Handle.Process.Id -Force -ErrorAction SilentlyContinue
        $Handle.Process.WaitForExit(10000) | Out-Null
    }
    $driveRoot = "$MountPoint\"
    for ($i = 0; $i -lt 60; $i++) {
        if (-not (Test-Path $driveRoot)) { break }
        Start-Sleep -Milliseconds 50
    }
}

$results = [ordered]@{
    mode       = $Mode
    mountPoint = $MountPoint
    cpuCount   = [Environment]::ProcessorCount
    benchmarks = [ordered]@{}
}

$seqBytes   = 32 * 1024 * 1024
$chunkBytes = 64 * 1024
$randFile   = 8 * 1024 * 1024
$randROps   = 4000
$randWOps   = 2000
$metaCount  = 500

if ($Mode -eq "ntfs" -or $Mode -eq "memfs") {
    $memHandle = $null
    if ($Mode -eq "ntfs") {
        $root = Join-Path $WorkDir "ntfs_bench_root"
        if (Test-Path $root) { Remove-Item -Recurse -Force $root }
        New-Item -ItemType Directory -Force $root | Out-Null
    } else {
        Write-Host "=== Mounting memfs-x64.exe at $MountPoint ==="
        $memHandle = Start-MemfsMount
        $results["mountMs"] = $memHandle.MountMs
        $root = "$MountPoint\"
    }

    try {
        $seqFileA = Join-Path $root "seq_32m.bin"
        $seqFileB = Join-Path $root "seq_32m_b.bin"
        $rwSeqFile = Join-Path $root "seq_write_32m.bin"
        $rwRandFile = Join-Path $root "rand_write_8m.bin"
        $metaDir = Join-Path $root "meta_500"

        # Tiny warmup file so mount-time OS notifications / first-file overhead don't skew SeqWrite
        $warm = Join-Path $root "_warmup.tmp"
        [System.IO.File]::WriteAllBytes($warm, (New-Object byte[] 4096))
        [System.IO.File]::Delete($warm)

        Write-Host "=== [$Mode] Sequential Write 32 MiB (64 KiB + Flush) ==="
        $results.benchmarks["seqWrite32MiB"] = [BenchEngine]::BenchSeqWrite($rwSeqFile, $seqBytes, $chunkBytes, "bench_seq_w")

        Write-Host "=== [$Mode] Preparing read fixtures ==="
        [BenchEngine]::CreateDeterministicFile($seqFileA, "bench_seq_a", $seqBytes)
        [BenchEngine]::CreateDeterministicFile($seqFileB, "bench_seq_b", $seqBytes)

        Write-Host "=== [$Mode] Sequential Read 32 MiB (Direct/Cold & Cached/Hot) ==="
        $results.benchmarks["seqRead32MiBDirect"] = [BenchEngine]::BenchSeqRead($seqFileA, $chunkBytes, $true, "")
        # Warm cache first, then measure cached hot read
        $null = [BenchEngine]::BenchSeqRead($seqFileA, $chunkBytes, $false, "")
        $results.benchmarks["seqRead32MiBCached"] = [BenchEngine]::BenchSeqRead($seqFileA, $chunkBytes, $false, "")

        Write-Host "=== [$Mode] Random Read 4 KiB ($randROps ops: Direct & Cached) ==="
        $results.benchmarks["randRead4KDirect"] = [BenchEngine]::BenchRandRead4K($seqFileB, $randROps, $true)
        $results.benchmarks["randRead4KCached"] = [BenchEngine]::BenchRandRead4K($seqFileA, $randROps, $false)

        Write-Host "=== [$Mode] Random Write 4 KiB ($randWOps ops on 8 MiB + Flush) ==="
        $results.benchmarks["randWrite4K"] = [BenchEngine]::BenchRandWrite4K($rwRandFile, $randFile, $randWOps)

        Write-Host "=== [$Mode] Metadata $metaCount x 1 KiB (Create / Enum+Stat / Read / Delete) ==="
        $results.benchmarks["metadata500"] = [BenchEngine]::BenchMetadata($metaDir, $metaCount)

        Write-Host "=== [$Mode] 4-Thread Concurrent Read (4 x 32 MiB Direct) ==="
        $results.benchmarks["concurrentRead4TDirect"] = [BenchEngine]::BenchConcurrentRead(@($seqFileA, $seqFileB, $seqFileA, $seqFileB), $chunkBytes, $true)
    } finally {
        if ($Mode -eq "ntfs") {
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $root
        } elseif ($memHandle) {
            Stop-MemfsMount $memHandle
        }
    }
} else {
    # Mode == btrfs
    $manifest = Get-Content -Raw -Encoding UTF8 $BenchManifest | ConvertFrom-Json
    $roSpec = $manifest.bench_ro
    $root = "$MountPoint\"

    Write-Host "=== [btrfs] Phase 1: RO Mount bench_ro.img ==="
    $hRo = Start-BtrfsMount -Image $RoImage -ReadOnly $true -Tag "ro"
    try {
        $results["roMountMs"] = $hRo.MountMs
        $seqFileA = Join-Path $root "seq_32m.bin"
        $seqFileB = Join-Path $root "seq_32m_b.bin"

        Write-Host "=== [btrfs] Sequential Read 32 MiB (Cold First-Read, Cached Hot-Read, Direct) ==="
        # seqFileA: buffered Cold -> buffered Cached -> cached 4K random read
        $results.benchmarks["seqRead32MiBCold"] = [BenchEngine]::BenchSeqRead($seqFileA, $chunkBytes, $false, "")
        $results.benchmarks["seqRead32MiBCached"] = [BenchEngine]::BenchSeqRead($seqFileA, $chunkBytes, $false, "")
        $results.benchmarks["randRead4KCached"] = [BenchEngine]::BenchRandRead4K($seqFileA, $randROps, $false)

        # seqFileB: kept strictly unbuffered (never opened cached) so WinFsp does not trigger
        # FspFileNodeFlushAndPurgeCache on DataSectionObject during NO_BUFFERING measurements.
        $results.benchmarks["seqRead32MiBDirect"] = [BenchEngine]::BenchSeqRead($seqFileB, $chunkBytes, $true, "")

        Write-Host "=== [btrfs] Random Read 4 KiB Direct ($randROps ops) ==="
        $results.benchmarks["randRead4KDirect"] = [BenchEngine]::BenchRandRead4K($seqFileB, $randROps, $true)

        Write-Host "=== [btrfs] 4-Thread Concurrent Read (4 x 32 MiB Direct) ==="
        $results.benchmarks["concurrentRead4TDirect"] = [BenchEngine]::BenchConcurrentRead(@($seqFileA, $seqFileB, $seqFileA, $seqFileB), $chunkBytes, $true)

        Write-Host "=== [btrfs] Compressed 2 MiB Chunked Read (64 KiB Direct: zlib/zstd/lzo) ==="
        $compRes = [ordered]@{}
        foreach ($algo in @("zlib", "zstd", "lzo")) {
            $rel = "comp/${algo}_2m.bin"
            $p = Join-Path $root ($rel.Replace("/", "\"))
            $compRes[$algo] = [BenchEngine]::BenchSeqRead($p, $chunkBytes, $true, "")
        }
        $results.benchmarks["compressedRead2MiB"] = $compRes

        # Verify exact SHA-256 of all RO benchmark files after timing completes
        [BenchEngine]::VerifyFileSha256($seqFileA, $roSpec."seq_32m.bin".sha256)
        [BenchEngine]::VerifyFileSha256($seqFileB, $roSpec."seq_32m_b.bin".sha256)
        foreach ($algo in @("zlib", "zstd", "lzo")) {
            $rel = "comp/${algo}_2m.bin"
            [BenchEngine]::VerifyFileSha256((Join-Path $root ($rel.Replace("/", "\"))), $roSpec.$rel.sha256)
        }

        $results["roUnmountMs"] = Stop-BtrfsMount $hRo
    } catch {
        Stop-Process -Id $hRo.Process.Id -Force -ErrorAction SilentlyContinue
        throw
    }

    Write-Host "=== [btrfs] Phase 2: RW Mount bench_rw.img ==="
    $hRw = Start-BtrfsMount -Image $RwImage -ReadOnly $false -Tag "rw"
    try {
        $results["rwMountMs"] = $hRw.MountMs
        $rwSeqFile = Join-Path $root "seq_write_32m.bin"
        $rwRandFile = Join-Path $root "rand_write_8m.bin"
        $metaDir = Join-Path $root "meta_500"

        Write-Host "=== [btrfs] Sequential Write 32 MiB (64 KiB + Flush) ==="
        $results.benchmarks["seqWrite32MiB"] = [BenchEngine]::BenchSeqWrite($rwSeqFile, $seqBytes, $chunkBytes, "bench_seq_w")

        Write-Host "=== [btrfs] Random Write 4 KiB ($randWOps ops on 8 MiB + Flush) ==="
        $results.benchmarks["randWrite4K"] = [BenchEngine]::BenchRandWrite4K($rwRandFile, $randFile, $randWOps)

        Write-Host "=== [btrfs] Metadata $metaCount x 1 KiB (Create / Enum+Stat / Read / Delete) ==="
        $results.benchmarks["metadata500"] = [BenchEngine]::BenchMetadata($metaDir, $metaCount)

        $results["rwUnmountMs"] = Stop-BtrfsMount $hRw
    } catch {
        Stop-Process -Id $hRw.Process.Id -Force -ErrorAction SilentlyContinue
        throw
    }

    # Verify zero leftover processes
    $procName = [System.IO.Path]::GetFileNameWithoutExtension($BinaryPath)
    $leftover = Get-Process -Name $procName -ErrorAction SilentlyContinue
    if ($leftover) {
        throw "Residual process(es) after benchmark: $($leftover.Id -join ', ')"
    }
}

$json = $results | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($ResultJson, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "VM_BENCH_DONE"
