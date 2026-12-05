param(
    [Parameter(Mandatory=$true)]
    [ValidateSet("ntfs", "refs", "refs_integrity", "refs_devdrive", "btrfs_go", "btrfs_go_zstd", "btrfs_zig", "btrfs_zig_zstd", "btrfs_csharp", "btrfs_csharp_zstd")]
    [string]$Target,

    [Parameter(Mandatory=$true)][string]$WorkDir,
    [Parameter(Mandatory=$true)][string]$ResultJson,

    [string]$BinaryPath = "",
    [string]$DriveLetter = "Z"
)

$ErrorActionPreference = "Stop"
$DriveLetter = $DriveLetter.TrimEnd(':').ToUpperInvariant()
$MountPoint = "${DriveLetter}:"
$DriveRoot  = "${DriveLetter}:\"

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

public static class FsCompareBench
{
    private const uint GENERIC_READ  = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint FILE_SHARE_READ  = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint OPEN_EXISTING = 3;
    private const uint CREATE_ALWAYS = 2;
    private const uint FILE_FLAG_NO_BUFFERING    = 0x20000000;
    private const uint FILE_FLAG_RANDOM_ACCESS   = 0x10000000;
    private const uint FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;

    public const uint FSCTL_DUPLICATE_EXTENTS_TO_FILE = 0x00098344;
    public const uint IOCTL_BTRFS_CLONE_RANGE         = 0x80422004;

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

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetCompressedFileSizeW(string lpFileName, out uint lpFileSizeHigh);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool GetDiskFreeSpaceExW(
        string lpDirectoryName,
        out ulong lpFreeBytesAvailableToCaller,
        out ulong lpTotalNumberOfBytes,
        out ulong lpTotalNumberOfFreeBytes);

    private sealed class AlignedBuffer : IDisposable
    {
        private IntPtr _raw;
        public IntPtr Ptr { get; private set; }
        public int Size { get; private set; }

        public AlignedBuffer(int size, int align = 65536)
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

    public static ulong GetDiskFreeBytes(string dirPath)
    {
        ulong avail, total, free;
        if (!GetDiskFreeSpaceExW(dirPath, out avail, out total, out free))
            return 0;
        return free;
    }

    public static ulong GetDiskUsedBytes(string dirPath)
    {
        ulong avail, total, free;
        if (!GetDiskFreeSpaceExW(dirPath, out avail, out total, out free))
            return 0;
        return total >= free ? (total - free) : 0;
    }

    public static ulong GetAllocatedFileBytes(string filePath)
    {
        uint high;
        uint low = GetCompressedFileSizeW(filePath, out high);
        if (low == 0xFFFFFFFF && Marshal.GetLastWin32Error() != 0)
            return 0;
        return ((ulong)high << 32) | low;
    }

    public static byte[] MakeRandomPattern(string seed, int size)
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

    public static byte[] MakeCompressiblePattern(int size)
    {
        // Realistic structured log + JSON + source-like text (~6x-12x compressible, non-zero).
        var sb = new StringBuilder(size + 256);
        int line = 0;
        while (sb.Length < size)
        {
            sb.AppendFormat(
                "2026-12-06T04:{0:D2}:{1:D2}.{2:D3}Z INFO btrfs.engine worker=pool-{3} subvol=256 op=extent_commit logical=0x{4:X8} len=65536 profile=\"SINGLE\" status=\"OK\" msg=\"contiguous writeback batch committed\"\n",
                (line / 60) % 60, line % 60, (line * 13) % 1000, line % 8, (line & 0xFF) * 4096);
            line++;
        }
        byte[] raw = Encoding.UTF8.GetBytes(sb.ToString());
        if (raw.Length == size) return raw;
        byte[] exact = new byte[size];
        Array.Copy(raw, exact, size);
        return exact;
    }

    public static string Sha256File(string path)
    {
        using (var sha = SHA256.Create())
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 65536))
        {
            byte[] h = sha.ComputeHash(fs);
            return BitConverter.ToString(h).Replace("-", "").ToLowerInvariant();
        }
    }

    public static Dictionary<string, object> SeqWrite(string path, byte[] pattern1MiB, int totalBytes, int chunkSize)
    {
        var sw = Stopwatch.StartNew();
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, chunkSize))
        {
            int rem = totalBytes;
            int off = 0;
            while (rem > 0)
            {
                int n = Math.Min(chunkSize, rem);
                fs.Write(pattern1MiB, off, n);
                off = (off + n) % pattern1MiB.Length;
                rem -= n;
            }
            fs.Flush(true);
        }
        sw.Stop();
        double sec = sw.Elapsed.TotalSeconds;
        double mbps = sec > 0 ? (totalBytes / (1024.0 * 1024.0)) / sec : 0;
        return new Dictionary<string, object>
        {
            { "bytes", totalBytes },
            { "chunkBytes", chunkSize },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "mbPerSec", Math.Round(mbps, 2) }
        };
    }

    public static Dictionary<string, object> SeqRead(string path, int chunkSize, bool noBuffering)
    {
        uint flags = noBuffering ? FILE_FLAG_NO_BUFFERING : FILE_FLAG_SEQUENTIAL_SCAN;
        long total = 0;
        uint xorAcc = 0;
        var sw = Stopwatch.StartNew();
        using (var h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, flags, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new IOException("CreateFileW SeqRead failed (" + path + "): win32=" + Marshal.GetLastWin32Error());
            using (var ab = new AlignedBuffer(chunkSize, 65536))
            {
                while (true)
                {
                    uint read;
                    if (!ReadFile(h, ab.Ptr, (uint)chunkSize, out read, IntPtr.Zero))
                        throw new IOException("ReadFile SeqRead failed: win32=" + Marshal.GetLastWin32Error());
                    if (read == 0) break;
                    total += read;
                    xorAcc ^= (uint)Marshal.ReadInt32(ab.Ptr);
                }
            }
        }
        sw.Stop();
        double sec = sw.Elapsed.TotalSeconds;
        double mbps = sec > 0 ? (total / (1024.0 * 1024.0)) / sec : 0;
        return new Dictionary<string, object>
        {
            { "bytes", total },
            { "chunkBytes", chunkSize },
            { "noBuffering", noBuffering },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "mbPerSec", Math.Round(mbps, 2) },
            { "xorCheck", xorAcc }
        };
    }

    public static Dictionary<string, object> RandRead4K(string path, int ops, bool noBuffering)
    {
        const int blk = 4096;
        long fileLen = new FileInfo(path).Length;
        long numBlocks = fileLen / blk;
        if (numBlocks <= 0) throw new InvalidOperationException("File too small for RandRead4K: " + path);

        long[] offsets = new long[ops];
        ulong st = 0x9E3779B97F4A7C15UL;
        for (int i = 0; i < ops; i++)
        {
            st ^= st >> 12; st ^= st << 25; st ^= st >> 27;
            offsets[i] = (long)((st * 2685821657736338717UL) % (ulong)numBlocks) * blk;
        }

        uint flags = noBuffering ? (FILE_FLAG_NO_BUFFERING | FILE_FLAG_RANDOM_ACCESS) : FILE_FLAG_RANDOM_ACCESS;
        uint xorAcc = 0;
        var sw = Stopwatch.StartNew();
        using (var h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, flags, IntPtr.Zero))
        {
            if (h.IsInvalid)
                throw new IOException("CreateFileW RandRead4K failed: win32=" + Marshal.GetLastWin32Error());
            using (var ab = new AlignedBuffer(blk, 4096))
            {
                for (int i = 0; i < ops; i++)
                {
                    long np;
                    if (!SetFilePointerEx(h, offsets[i], out np, 0))
                        throw new IOException("SetFilePointerEx RandRead4K failed: win32=" + Marshal.GetLastWin32Error());
                    uint read;
                    if (!ReadFile(h, ab.Ptr, blk, out read, IntPtr.Zero) || read != blk)
                        throw new IOException("ReadFile RandRead4K failed: win32=" + Marshal.GetLastWin32Error());
                    xorAcc ^= (uint)Marshal.ReadInt32(ab.Ptr);
                }
            }
        }
        sw.Stop();
        double sec = sw.Elapsed.TotalSeconds;
        double iops = sec > 0 ? ops / sec : 0;
        double mbps = (iops * blk) / (1024.0 * 1024.0);
        return new Dictionary<string, object>
        {
            { "ops", ops },
            { "noBuffering", noBuffering },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "iops", Math.Round(iops, 1) },
            { "mbPerSec", Math.Round(mbps, 2) },
            { "xorCheck", xorAcc }
        };
    }

    public static Dictionary<string, object> RandWrite4K(string path, int fileSize, int ops)
    {
        const int blk = 4096;
        byte[] seed1M = MakeRandomPattern("randwrite_base", 1024 * 1024);
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
        {
            int rem = fileSize;
            while (rem > 0)
            {
                int n = Math.Min(seed1M.Length, rem);
                fs.Write(seed1M, 0, n);
                rem -= n;
            }
            fs.Flush(true);
        }

        long numBlocks = fileSize / blk;
        long[] offsets = new long[ops];
        ulong st = 0xD1B54A32D192ED03UL;
        for (int i = 0; i < ops; i++)
        {
            st ^= st >> 12; st ^= st << 25; st ^= st >> 27;
            offsets[i] = (long)((st * 2685821657736338717UL) % (ulong)numBlocks) * blk;
        }
        byte[] page = MakeRandomPattern("randwrite_page", blk);

        var sw = Stopwatch.StartNew();
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None, blk))
        {
            for (int i = 0; i < ops; i++)
            {
                page[0] = (byte)(i & 0xFF);
                page[1] = (byte)((i >> 8) & 0xFF);
                fs.Seek(offsets[i], SeekOrigin.Begin);
                fs.Write(page, 0, blk);
            }
            fs.Flush(true);
        }
        sw.Stop();
        double sec = sw.Elapsed.TotalSeconds;
        double iops = sec > 0 ? ops / sec : 0;
        double mbps = (iops * blk) / (1024.0 * 1024.0);
        return new Dictionary<string, object>
        {
            { "ops", ops },
            { "fileBytes", fileSize },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "iops", Math.Round(iops, 1) },
            { "mbPerSec", Math.Round(mbps, 2) }
        };
    }

    public static Dictionary<string, object> ConcurrentRead4T(string path, int threads, int chunkSize, bool noBuffering)
    {
        long fileLen = new FileInfo(path).Length;
        Exception threadErr = null;
        long totalBytes = 0;
        var barrier = new ManualResetEventSlim(false);
        var workers = new Thread[threads];

        for (int t = 0; t < threads; t++)
        {
            workers[t] = new Thread(() =>
            {
                barrier.Wait();
                try
                {
                    uint flags = noBuffering ? FILE_FLAG_NO_BUFFERING : FILE_FLAG_SEQUENTIAL_SCAN;
                    using (var h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, flags, IntPtr.Zero))
                    {
                        if (h.IsInvalid)
                            throw new IOException("CreateFileW ConcurrentRead failed: win32=" + Marshal.GetLastWin32Error());
                        using (var ab = new AlignedBuffer(chunkSize, 65536))
                        {
                            long mine = 0;
                            while (true)
                            {
                                uint read;
                                if (!ReadFile(h, ab.Ptr, (uint)chunkSize, out read, IntPtr.Zero))
                                    throw new IOException("ReadFile ConcurrentRead failed: win32=" + Marshal.GetLastWin32Error());
                                if (read == 0) break;
                                mine += read;
                            }
                            Interlocked.Add(ref totalBytes, mine);
                        }
                    }
                }
                catch (Exception ex)
                {
                    Interlocked.CompareExchange(ref threadErr, ex, null);
                }
            });
            workers[t].Start();
        }

        var sw = Stopwatch.StartNew();
        barrier.Set();
        foreach (var w in workers) w.Join();
        sw.Stop();
        if (threadErr != null) throw threadErr;

        double sec = sw.Elapsed.TotalSeconds;
        double mbps = sec > 0 ? (totalBytes / (1024.0 * 1024.0)) / sec : 0;
        return new Dictionary<string, object>
        {
            { "threads", threads },
            { "noBuffering", noBuffering },
            { "totalBytes", totalBytes },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "mbPerSec", Math.Round(mbps, 2) }
        };
    }

    public static Dictionary<string, object> Metadata500(string dirPath, int count, int fileBytes)
    {
        if (Directory.Exists(dirPath)) Directory.Delete(dirPath, true);
        Directory.CreateDirectory(dirPath);
        byte[] payload = MakeRandomPattern("meta_1k", fileBytes);

        var swCreate = Stopwatch.StartNew();
        for (int i = 0; i < count; i++)
        {
            string p = Path.Combine(dirPath, string.Format("f_{0:D4}.dat", i));
            payload[0] = (byte)(i & 0xFF);
            payload[1] = (byte)((i >> 8) & 0xFF);
            File.WriteAllBytes(p, payload);
        }
        swCreate.Stop();

        var swEnum = Stopwatch.StartNew();
        var di = new DirectoryInfo(dirPath);
        var files = di.GetFiles();
        long sumLen = 0;
        foreach (var f in files) sumLen += f.Length;
        swEnum.Stop();
        if (files.Length != count)
            throw new IOException("Metadata500 enum mismatch: got " + files.Length + " want " + count);

        var swRead = Stopwatch.StartNew();
        for (int i = 0; i < count; i++)
        {
            string p = Path.Combine(dirPath, string.Format("f_{0:D4}.dat", i));
            byte[] got = File.ReadAllBytes(p);
            if (got.Length != fileBytes || got[0] != (byte)(i & 0xFF) || got[1] != (byte)((i >> 8) & 0xFF))
                throw new IOException("Metadata500 read verify failed at " + p);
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

        return new Dictionary<string, object>
        {
            { "fileCount", count },
            { "fileBytes", fileBytes },
            { "createMs", Math.Round(swCreate.Elapsed.TotalMilliseconds, 2) },
            { "createOpsPerSec", Math.Round(count / Math.Max(swCreate.Elapsed.TotalSeconds, 1e-6), 1) },
            { "enumStatMs", Math.Round(swEnum.Elapsed.TotalMilliseconds, 2) },
            { "enumStatOpsPerSec", Math.Round(count / Math.Max(swEnum.Elapsed.TotalSeconds, 1e-6), 1) },
            { "readMs", Math.Round(swRead.Elapsed.TotalMilliseconds, 2) },
            { "readOpsPerSec", Math.Round(count / Math.Max(swRead.Elapsed.TotalSeconds, 1e-6), 1) },
            { "deleteMs", Math.Round(swDel.Elapsed.TotalMilliseconds, 2) },
            { "deleteOpsPerSec", Math.Round(count / Math.Max(swDel.Elapsed.TotalSeconds, 1e-6), 1) }
        };
    }

    public static Dictionary<string, object> Clone32MiB(string rootDir, string srcPath, string dstPath, string mode, string btrfsRelSrcPath)
    {
        long size = new FileInfo(srcPath).Length;
        string srcSha = Sha256File(srcPath);
        if (File.Exists(dstPath)) File.Delete(dstPath);
        ulong usedBefore = GetDiskUsedBytes(rootDir);

        string methodUsed = mode;
        var sw = Stopwatch.StartNew();
        if (mode == "ntfs_copy")
        {
            methodUsed = "File.Copy";
            File.Copy(srcPath, dstPath, true);
            using (var fs = new FileStream(dstPath, FileMode.Open, FileAccess.ReadWrite, FileShare.ReadWrite))
                fs.Flush(true);
        }
        else if (mode == "refs_fsctl")
        {
            methodUsed = "FSCTL_DUPLICATE_EXTENTS_TO_FILE";
            using (var srcFs = new FileStream(srcPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var dstFs = new FileStream(dstPath, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite))
            {
                dstFs.SetLength(size);
                byte[] inBuf = new byte[32];
                long hVal = srcFs.SafeFileHandle.DangerousGetHandle().ToInt64();
                Array.Copy(BitConverter.GetBytes(hVal), 0, inBuf, 0, 8);
                Array.Copy(BitConverter.GetBytes(0L), 0, inBuf, 8, 8);
                Array.Copy(BitConverter.GetBytes(0L), 0, inBuf, 16, 8);
                Array.Copy(BitConverter.GetBytes(size), 0, inBuf, 24, 8);

                uint returned;
                if (!DeviceIoControl(dstFs.SafeFileHandle, FSCTL_DUPLICATE_EXTENTS_TO_FILE, inBuf, (uint)inBuf.Length, null, 0, out returned, IntPtr.Zero))
                {
                    throw new IOException("FSCTL_DUPLICATE_EXTENTS_TO_FILE failed: win32=" + Marshal.GetLastWin32Error());
                }
                dstFs.Flush(true);
            }
        }
        else if (mode == "btrfs_ioctl")
        {
            methodUsed = "IOCTL_BTRFS_CLONE_RANGE";
            byte[] pathBytes = Encoding.Unicode.GetBytes(btrfsRelSrcPath);
            byte[] inBuf = new byte[28 + pathBytes.Length];
            Array.Copy(BitConverter.GetBytes((ulong)0), 0, inBuf, 0, 8);
            Array.Copy(BitConverter.GetBytes((ulong)0), 0, inBuf, 8, 8);
            Array.Copy(BitConverter.GetBytes((ulong)size), 0, inBuf, 16, 8);
            Array.Copy(BitConverter.GetBytes((uint)pathBytes.Length), 0, inBuf, 24, 4);
            Array.Copy(pathBytes, 0, inBuf, 28, pathBytes.Length);

            using (var dstFs = new FileStream(dstPath, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite))
            {
                uint returned;
                if (!DeviceIoControl(dstFs.SafeFileHandle, IOCTL_BTRFS_CLONE_RANGE, inBuf, (uint)inBuf.Length, null, 0, out returned, IntPtr.Zero))
                {
                    throw new IOException("IOCTL_BTRFS_CLONE_RANGE failed: win32=" + Marshal.GetLastWin32Error());
                }
                dstFs.Flush(true);
            }
        }
        else
        {
            throw new ArgumentException("Unknown clone mode: " + mode);
        }
        sw.Stop();

        ulong usedAfter = GetDiskUsedBytes(rootDir);
        long extraBytes = (long)usedAfter - (long)usedBefore;
        if (extraBytes < 0) extraBytes = 0;

        string dstSha = Sha256File(dstPath);
        if (dstSha != srcSha)
            throw new IOException("Clone32MiB SHA-256 mismatch! src=" + srcSha + " dst=" + dstSha);

        return new Dictionary<string, object>
        {
            { "bytes", size },
            { "method", methodUsed },
            { "elapsedMs", Math.Round(sw.Elapsed.TotalMilliseconds, 2) },
            { "extraDiskBytes", extraBytes },
            { "sha256Verified", true }
        };
    }

    public static Dictionary<string, object> Compressible32MiB(string filePath, byte[] pattern1MiB, int totalBytes)
    {
        var w = SeqWrite(filePath, pattern1MiB, totalBytes, 65536);
        var rCached = SeqRead(filePath, 65536, false);
        var rDirect = SeqRead(filePath, 65536, true);
        ulong allocBytes = GetAllocatedFileBytes(filePath);
        double ratio = allocBytes > 0 ? Math.Round((double)totalBytes / allocBytes, 2) : 0;

        return new Dictionary<string, object>
        {
            { "logicalBytes", totalBytes },
            { "writeMs", w["elapsedMs"] },
            { "writeMbPerSec", w["mbPerSec"] },
            { "cachedReadMs", rCached["elapsedMs"] },
            { "cachedReadMbPerSec", rCached["mbPerSec"] },
            { "directReadMs", rDirect["elapsedMs"] },
            { "directReadMbPerSec", rDirect["mbPerSec"] },
            { "allocatedBytes", allocBytes },
            { "compressionRatio", ratio }
        };
    }
}
'@

function Invoke-Diskpart([string]$ScriptText) {
    $dpFile = Join-Path $WorkDir ("dp_" + [Guid]::NewGuid().ToString("N") + ".txt")
    [System.IO.File]::WriteAllText($dpFile, $ScriptText, [System.Text.Encoding]::ASCII)
    try {
        $out = & diskpart /s $dpFile 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "diskpart failed (exit=$LASTEXITCODE):`n$($out -join "`n")"
        }
        return ($out -join "`n")
    } finally {
        Remove-Item -Force -ErrorAction SilentlyContinue $dpFile
    }
}

function New-And-Format-NativeVhdx([string]$VhdxPath, [int]$SizeMiB, [string]$FsKind) {
    if (Test-Path $VhdxPath) {
        try { Dismount-DiskImage -ImagePath $VhdxPath -ErrorAction SilentlyContinue | Out-Null } catch {}
        Remove-Item -Force $VhdxPath
    }
    $dp = @"
create vdisk file="$VhdxPath" maximum=$SizeMiB type=expandable
attach vdisk
exit
"@
    $null = Invoke-Diskpart $dp

    Start-Sleep -Milliseconds 500
    $diskImg = Get-DiskImage -ImagePath $VhdxPath
    $disk = $diskImg | Get-Disk
    if (-not $disk) { throw "Failed to resolve Disk object for $VhdxPath" }
    $diskNum = $disk.Number

    if ($disk.IsOffline) { Set-Disk -Number $diskNum -IsOffline $false }
    if ($disk.IsReadOnly) { Set-Disk -Number $diskNum -IsReadOnly $false }

    Initialize-Disk -Number $diskNum -PartitionStyle GPT -Confirm:$false | Out-Null
    $part = New-Partition -DiskNumber $diskNum -UseMaximumSize -DriveLetter $DriveLetter

    if ($FsKind -eq "ntfs") {
        $vol = Format-Volume -Partition $part -FileSystem NTFS -NewFileSystemLabel "cmp-ntfs" -Confirm:$false
    } elseif ($FsKind -eq "refs") {
        $vol = Format-Volume -Partition $part -FileSystem ReFS -NewFileSystemLabel "cmp-refs" -Confirm:$false
    } elseif ($FsKind -eq "refs_integrity") {
        $vol = Format-Volume -Partition $part -FileSystem ReFS -SetIntegrityStreams $true -NewFileSystemLabel "cmp-refsi" -Confirm:$false
        Set-FileIntegrity -FileName $DriveRoot -Enable $true -Enforce $true | Out-Null
    } elseif ($FsKind -eq "refs_devdrive") {
        $vol = Format-Volume -Partition $part -FileSystem ReFS -DevDrive -NewFileSystemLabel "cmp-devdrv" -Confirm:$false
    } else {
        throw "Unknown native FsKind: $FsKind"
    }
    Start-Sleep -Milliseconds 300
    return @{ DiskNumber = $diskNum; Volume = $vol }
}

function Remount-NativeVhdxForColdRead([string]$VhdxPath) {
    Dismount-DiskImage -ImagePath $VhdxPath | Out-Null
    Start-Sleep -Milliseconds 400
    Mount-DiskImage -ImagePath $VhdxPath | Out-Null
    Start-Sleep -Milliseconds 400
    $disk = Get-DiskImage -ImagePath $VhdxPath | Get-Disk
    $part = Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -ne 'Reserved' } | Select-Object -First 1
    if ($part.DriveLetter -ne $DriveLetter) {
        Set-Partition -InputObject $part -NewDriveLetter $DriveLetter | Out-Null
        Start-Sleep -Milliseconds 300
    }
    if (-not (Test-Path $DriveRoot)) {
        throw "Drive $DriveRoot did not come back online after cold-read VHDX remount"
    }
}

function Start-BtrfsMount([string]$Bin, [string]$VhdxPath, [string]$Tag, [string[]]$ExtraArgs = @()) {
    $readyFile = Join-Path $WorkDir "cmp_${Target}_${Tag}_ready.txt"
    $stopFile  = Join-Path $WorkDir "cmp_${Target}_${Tag}_stop.txt"
    $stdoutLog = Join-Path $WorkDir "cmp_${Target}_${Tag}_stdout.log"
    $stderrLog = Join-Path $WorkDir "cmp_${Target}_${Tag}_stderr.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $stdoutLog, $stderrLog

    $argList = New-Object System.Collections.Generic.List[string]
    $argList.Add("mount")
    if ($ExtraArgs) {
        foreach ($ea in $ExtraArgs) {
            if (-not [string]::IsNullOrEmpty($ea)) { $argList.Add($ea) }
        }
    }
    $argList.Add("-ready-file"); $argList.Add($readyFile)
    $argList.Add("-stop-file");  $argList.Add($stopFile)
    $argList.Add($VhdxPath)
    $argList.Add($MountPoint)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $Bin -ArgumentList $argList.ToArray() `
        -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog `
        -PassThru -NoNewWindow
    $null = $proc.Handle

    $ready = $false
    for ($i = 0; $i -lt 400; $i++) {
        if ($proc.HasExited) {
            $errTxt = if (Test-Path $stderrLog) { Get-Content -Raw $stderrLog } else { "" }
            throw "Btrfs mount ($Target/$Tag) exited early (code=$($proc.ExitCode)): $errTxt"
        }
        if ((Test-Path $readyFile) -and (Test-Path $DriveRoot)) {
            $ready = $true
            break
        }
        Start-Sleep -Milliseconds 50
    }
    $sw.Stop()
    if (-not $ready) {
        try { $proc.Kill() } catch {}
        throw "Timed out waiting for Btrfs mount ($Target/$Tag) at $MountPoint"
    }
    return @{ Proc = $proc; StopFile = $stopFile; StderrLog = $stderrLog; MountMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2) }
}

function Stop-BtrfsMount($Handle) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [System.IO.File]::WriteAllText($Handle.StopFile, "stop")
    $exited = $Handle.Proc.WaitForExit(20000)
    $sw.Stop()
    if (-not $exited) {
        try { $Handle.Proc.Kill() } catch {}
        throw "Btrfs mount did not unmount cleanly within 20s"
    }
    if ($Handle.Proc.ExitCode -ne 0) {
        $errTxt = if (Test-Path $Handle.StderrLog) { Get-Content -Raw $Handle.StderrLog } else { "" }
        throw "Btrfs mount exited with non-zero code $($Handle.Proc.ExitCode): $errTxt"
    }
    return [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
}

function Get-BtrfsBytesUsed([string]$Bin, [string]$VhdxPath) {
    $out = (& $Bin inspect $VhdxPath 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "inspect failed: $out" }
    if ($out -match 'BytesUsed:\s+(\d+)') {
        return [uint64]$Matches[1]
    }
    return [uint64]0
}

New-Item -ItemType Directory -Force $WorkDir | Out-Null

# Prepare 1 MiB random pattern and 1 MiB compressible pattern in memory (shared across every test).
$rand1M = [FsCompareBench]::MakeRandomPattern("fs_compare_random_v1", 1024 * 1024)
$comp1M = [FsCompareBench]::MakeCompressiblePattern(1024 * 1024)
$SIZE32M = 32 * 1024 * 1024
$SIZE8M  = 8 * 1024 * 1024

$osInfo = Get-CimInstance Win32_OperatingSystem
$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$defPref = Get-MpPreference -ErrorAction SilentlyContinue

$meta = [ordered]@{
    target            = $Target
    mountPoint        = $MountPoint
    osCaption         = $osInfo.Caption
    osBuild           = $osInfo.BuildNumber
    cpuName           = $cpuInfo.Name
    logicalProcessors = [int]$cpuInfo.NumberOfLogicalProcessors
    defenderRealtime  = if ($defPref) { -not [bool]$defPref.DisableRealtimeMonitoring } else { $null }
    timestampUtc      = (Get-Date).ToUniversalTime().ToString("o")
}

$benchmarks = [ordered]@{}
$isBtrfs = $Target.StartsWith("btrfs_")
$vhdxPath = Join-Path $WorkDir ("cmp_" + $Target + ".vhdx")

if (-not $isBtrfs) {
    $sizeMiB = if ($Target -eq "refs_devdrive") { 51200 } else { 2048 }
    $meta["vhdxVirtualMiB"] = $sizeMiB
    Write-Host "=== [$Target] Creating & formatting ${sizeMiB} MiB dynamic VHDX on $MountPoint ==="
    $fmt = New-And-Format-NativeVhdx -VhdxPath $vhdxPath -SizeMiB $sizeMiB -FsKind $Target
    $meta["allocationUnitBytes"] = [int]$fmt.Volume.AllocationUnitSize
    $meta["fileSystem"] = [string]$fmt.Volume.FileSystem

    if ($Target -eq "refs_devdrive") {
        $devdrvOut = (& fsutil devdrv query $MountPoint 2>&1) -join " | "
        $meta["devDriveQuery"] = $devdrvOut
    }
    if ($Target -eq "refs_integrity") {
        $fiRoot = Get-FileIntegrity -FileName $DriveRoot
        $meta["rootIntegrityEnabled"] = [bool]$fiRoot.Enabled
        $meta["rootIntegrityEnforced"] = [bool]$fiRoot.Enforced
    }

    try {
        $seqFile = Join-Path $DriveRoot "seq32m.bin"
        Write-Host "=== [$Target] 1/7 SeqWrite 32 MiB (64K + Flush) ==="
        $benchmarks["seqWrite32MiB"] = [FsCompareBench]::SeqWrite($seqFile, $rand1M, $SIZE32M, 65536)

        if ($Target -eq "refs_integrity") {
            $fiFile = Get-FileIntegrity -FileName $seqFile
            $meta["fileIntegrityEnabled"] = [bool]$fiFile.Enabled
        }

        Write-Host "=== [$Target] 2/7 Cold-Remount VHDX -> SeqRead 32 MiB (Cold / Cached / Direct) ==="
        Remount-NativeVhdxForColdRead $vhdxPath
        $benchmarks["seqRead32MiBCold"]   = [FsCompareBench]::SeqRead($seqFile, 65536, $false)
        $benchmarks["seqRead32MiBCached"] = [FsCompareBench]::SeqRead($seqFile, 65536, $false)
        $benchmarks["seqRead32MiBDirect"] = [FsCompareBench]::SeqRead($seqFile, 65536, $true)

        Write-Host "=== [$Target] 3/7 RandRead 4K (Direct & Cached, 4000 ops) ==="
        $benchmarks["randRead4KDirect"] = [FsCompareBench]::RandRead4K($seqFile, 4000, $true)
        $benchmarks["randRead4KCached"] = [FsCompareBench]::RandRead4K($seqFile, 4000, $false)

        Write-Host "=== [$Target] 4/7 Concurrent 4T Read (4x32 MiB Cached & Direct) ==="
        $benchmarks["concurrentRead4TCached"] = [FsCompareBench]::ConcurrentRead4T($seqFile, 4, 65536, $false)
        $benchmarks["concurrentRead4TDirect"] = [FsCompareBench]::ConcurrentRead4T($seqFile, 4, 65536, $true)

        Write-Host "=== [$Target] 5/7 RandWrite 4K (2000 ops on 8 MiB) & Metadata 500x1K ==="
        $rwFile = Join-Path $DriveRoot "randw8m.bin"
        $benchmarks["randWrite4K"] = [FsCompareBench]::RandWrite4K($rwFile, $SIZE8M, 2000)
        $benchmarks["metadata500"] = [FsCompareBench]::Metadata500((Join-Path $DriveRoot "meta500"), 500, 1024)

        Write-Host "=== [$Target] 6/7 Clone 32 MiB ==="
        $cloneDst = Join-Path $DriveRoot "clone32m.bin"
        $cloneMode = if ($Target -eq "ntfs") { "ntfs_copy" } else { "refs_fsctl" }
        $benchmarks["clone32MiB"] = [FsCompareBench]::Clone32MiB($DriveRoot, $seqFile, $cloneDst, $cloneMode, "")

        Write-Host "=== [$Target] 7/7 Compressible 32 MiB ==="
        $compFile = Join-Path $DriveRoot "comp32m.bin"
        $benchmarks["compressible32MiB"] = [FsCompareBench]::Compressible32MiB($compFile, $comp1M, $SIZE32M)

        if ($Target -eq "ntfs") {
            Write-Host "=== [$Target] Bonus: NTFS compact /c compressed directory (32 MiB) ==="
            $compDir = Join-Path $DriveRoot "ntfs_comp"
            New-Item -ItemType Directory -Force $compDir | Out-Null
            $null = & compact /c $compDir 2>&1
            $compFileC = Join-Path $compDir "comp32m.bin"
            $benchmarks["ntfsCompressed32MiB"] = [FsCompareBench]::Compressible32MiB($compFileC, $comp1M, $SIZE32M)
        }
    } finally {
        try { Dismount-DiskImage -ImagePath $vhdxPath -ErrorAction SilentlyContinue | Out-Null } catch {}
        Start-Sleep -Milliseconds 300
        if (Test-Path $vhdxPath) {
            $meta["vhdxFinalHostBytes"] = (Get-Item $vhdxPath).Length
            Remove-Item -Force -ErrorAction SilentlyContinue $vhdxPath
        }
    }
} else {
    if (-not $BinaryPath -or -not (Test-Path $BinaryPath)) {
        throw "Btrfs binary not found: $BinaryPath"
    }
    $useZstd = $Target.EndsWith("_zstd")
    $extraMount = if ($useZstd) { @("-compress", "zstd") } else { @() }
    $meta["vhdxVirtualMiB"] = 2048
    $meta["binaryName"] = (Get-Item $BinaryPath).Name
    $meta["binaryBytes"] = (Get-Item $BinaryPath).Length
    $meta["compressionMount"] = if ($useZstd) { "zstd" } else { "none" }
    $meta["fileSystem"] = "Btrfs (WinFsp 2.2)"

    if (Test-Path $vhdxPath) { Remove-Item -Force $vhdxPath }
    Write-Host "=== [$Target] Formatting 2 GiB dynamic VHDX via $($meta.binaryName) mkfs -vhdx ==="
    $mkfsOut = (& $BinaryPath mkfs -vhdx -size 2G -label "cmp-btrfs" -force $vhdxPath 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "Btrfs mkfs -vhdx failed: $mkfsOut" }
    $meta["mkfsOutput"] = $mkfsOut.Trim()

    try {
        # Phase 1: Mount -> SeqWrite 32 MiB -> Clean unmount (forces complete COW flush + cold cache reset)
        Write-Host "=== [$Target] 1/7 SeqWrite 32 MiB (64K + Flush) ==="
        $m1 = Start-BtrfsMount -Bin $BinaryPath -VhdxPath $vhdxPath -Tag "p1" -ExtraArgs $extraMount
        $meta["mountMs"] = $m1.MountMs
        $seqFile = Join-Path $DriveRoot "seq32m.bin"
        try {
            $benchmarks["seqWrite32MiB"] = [FsCompareBench]::SeqWrite($seqFile, $rand1M, $SIZE32M, 65536)
        } finally {
            $meta["unmountMs"] = Stop-BtrfsMount $m1
        }

        # Phase 2: Fresh mount -> true Cold Read -> Cached Read -> Direct Read -> RandRead -> Concurrent 4T -> RandWrite -> Metadata -> Clone
        Write-Host "=== [$Target] 2/7 Cold-Remount WinFsp -> SeqRead 32 MiB (Cold / Cached / Direct) ==="
        $m2 = Start-BtrfsMount -Bin $BinaryPath -VhdxPath $vhdxPath -Tag "p2" -ExtraArgs $extraMount
        try {
            $benchmarks["seqRead32MiBCold"]   = [FsCompareBench]::SeqRead($seqFile, 65536, $false)
            $benchmarks["seqRead32MiBCached"] = [FsCompareBench]::SeqRead($seqFile, 65536, $false)
            $benchmarks["seqRead32MiBDirect"] = [FsCompareBench]::SeqRead($seqFile, 65536, $true)

            Write-Host "=== [$Target] 3/7 RandRead 4K (Direct & Cached, 4000 ops) ==="
            $benchmarks["randRead4KDirect"] = [FsCompareBench]::RandRead4K($seqFile, 4000, $true)
            $benchmarks["randRead4KCached"] = [FsCompareBench]::RandRead4K($seqFile, 4000, $false)

            Write-Host "=== [$Target] 4/7 Concurrent 4T Read (4x32 MiB Cached & Direct) ==="
            $benchmarks["concurrentRead4TCached"] = [FsCompareBench]::ConcurrentRead4T($seqFile, 4, 65536, $false)
            $benchmarks["concurrentRead4TDirect"] = [FsCompareBench]::ConcurrentRead4T($seqFile, 4, 65536, $true)

            Write-Host "=== [$Target] 5/7 RandWrite 4K (2000 ops on 8 MiB) & Metadata 500x1K ==="
            $rwFile = Join-Path $DriveRoot "randw8m.bin"
            $benchmarks["randWrite4K"] = [FsCompareBench]::RandWrite4K($rwFile, $SIZE8M, 2000)
            $benchmarks["metadata500"] = [FsCompareBench]::Metadata500((Join-Path $DriveRoot "meta500"), 500, 1024)

            Write-Host "=== [$Target] 6/7 Clone 32 MiB (IOCTL_BTRFS_CLONE_RANGE) ==="
            $cloneDst = Join-Path $DriveRoot "clone32m.bin"
            $benchmarks["clone32MiB"] = [FsCompareBench]::Clone32MiB($DriveRoot, $seqFile, $cloneDst, "btrfs_ioctl", "\seq32m.bin")
        } finally {
            $null = Stop-BtrfsMount $m2
        }

        # Measure exact Btrfs BytesUsed before and after writing 32 MiB compressible file!
        $usedBeforeComp = Get-BtrfsBytesUsed -Bin $BinaryPath -VhdxPath $vhdxPath
        $hostBeforeComp = (Get-Item $vhdxPath).Length

        Write-Host "=== [$Target] 7/7 Compressible 32 MiB (measuring exact Btrfs BytesUsed delta) ==="
        $m3 = Start-BtrfsMount -Bin $BinaryPath -VhdxPath $vhdxPath -Tag "p3" -ExtraArgs $extraMount
        $compRes = $null
        try {
            $compFile = Join-Path $DriveRoot "comp32m.bin"
            $compRes = [FsCompareBench]::Compressible32MiB($compFile, $comp1M, $SIZE32M)
        } finally {
            $null = Stop-BtrfsMount $m3
        }

        $usedAfterComp = Get-BtrfsBytesUsed -Bin $BinaryPath -VhdxPath $vhdxPath
        $hostAfterComp = (Get-Item $vhdxPath).Length
        $deltaUsed = if ($usedAfterComp -ge $usedBeforeComp) { [uint64]($usedAfterComp - $usedBeforeComp) } else { [uint64]0 }
        $compRes["btrfsBytesUsedDelta"] = $deltaUsed
        $compRes["vhdxHostBytesDelta"]  = [int64]($hostAfterComp - $hostBeforeComp)
        $compRes["allocatedBytes"]      = $deltaUsed
        $compRes["compressionRatio"]    = if ($deltaUsed -gt 0) { [Math]::Round($SIZE32M / [double]$deltaUsed, 2) } else { 0 }
        $benchmarks["compressible32MiB"] = $compRes

        Write-Host "=== [$Target] Running post-benchmark Btrfs verify ==="
        $verOut = (& $BinaryPath verify $vhdxPath 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            throw "Post-benchmark verify FAILED for ${Target}: $verOut"
        }
        $meta["verifyResult"] = $verOut.Trim()
    } finally {
        if (Test-Path $vhdxPath) {
            $meta["vhdxFinalHostBytes"] = (Get-Item $vhdxPath).Length
            Remove-Item -Force -ErrorAction SilentlyContinue $vhdxPath
        }
    }
}

$payload = [ordered]@{
    meta       = $meta
    benchmarks = $benchmarks
}
[System.IO.File]::WriteAllText($ResultJson, ($payload | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "VM_FS_COMPARE_DONE ($Target)"
