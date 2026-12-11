Set-StrictMode -Version Latest

if (-not ('WinBtrfsComparisonNative' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public sealed class WinBtrfsCachedReadResult
{
    public double MiBPerSec;
    public double ElapsedMs;
    public string Sha256Hex;
    public long BytesRead;
}

public sealed class WinBtrfsMixedStepPercentile
{
    public double CreateWriteMs;
    public double StatMs;
    public double MoveMs;
    public double DeleteMs;
}

public sealed class WinBtrfsMixedSlowRound
{
    public int ThreadId;
    public int Round;
    public double TotalMs;
    public double CreateWriteMs;
    public double StatMs;
    public double MoveMs;
    public double DeleteMs;
}

public sealed class WinBtrfsMixedWorkloadResult
{
    public double WriteAggregateMiBPerSec;
    public double ReadAggregateMiBPerSec;
    public long TotalBytesWritten;
    public long TotalBytesRead;
    public bool ReadShaOk;
    public int MetaRounds;
    public double MetaP50Ms;
    public double MetaP99Ms;
    public double MetaMaxMs;
    public WinBtrfsMixedStepPercentile StepP99Ms;
    public WinBtrfsMixedStepPercentile StepMaxMs;
    public WinBtrfsMixedSlowRound[] SlowRounds;
    public string[] Errors;
}

public sealed class WinBtrfsSystemMemoryInfo
{
    public bool Available;
    public double PhysicalTotalMiB;
    public double PhysicalAvailableMiB;
    public double SystemCacheMiB;
    public double KernelTotalMiB;
    public double KernelPagedMiB;
    public double KernelNonpagedMiB;
    public uint PageSizeBytes;
}

public sealed class WinBtrfsPoolTagEntry
{
    public string Tag;
    public ulong PagedBytes;
    public ulong NonPagedBytes;
    public uint PagedAllocs;
    public uint PagedFrees;
    public uint NonPagedAllocs;
    public uint NonPagedFrees;
}

public sealed class WinBtrfsPoolTagQueryResult
{
    public bool Available;
    public string Note;
    public ulong TotalPagedBytes;
    public ulong TotalNonPagedBytes;
    public WinBtrfsPoolTagEntry[] Tags;
}

public static class WinBtrfsComparisonNative
{
    private const uint GENERIC_READ = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint FILE_SHARE_DELETE = 0x00000004;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;
    private const uint FILE_ATTRIBUTE_NORMAL = 0x80;
    private const uint FSCTL_DISMOUNT_VOLUME = 0x00090020;
    private const int SystemPoolTagInformation = 22;
    private const int STATUS_INFO_LENGTH_MISMATCH = unchecked((int)0xC0000004);
    private static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct PERFORMANCE_INFORMATION
    {
        public uint cb;
        public UIntPtr CommitTotal;
        public UIntPtr CommitLimit;
        public UIntPtr CommitPeak;
        public UIntPtr PhysicalTotal;
        public UIntPtr PhysicalAvailable;
        public UIntPtr SystemCache;
        public UIntPtr KernelTotal;
        public UIntPtr KernelPaged;
        public UIntPtr KernelNonpaged;
        public UIntPtr PageSize;
        public uint HandleCount;
        public uint ProcessCount;
        public uint ThreadCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SYSTEM_POOLTAG
    {
        public uint TagUlong;
        public uint PagedAllocs;
        public uint PagedFrees;
        public UIntPtr PagedUsed;
        public uint NonPagedAllocs;
        public uint NonPagedFrees;
        public UIntPtr NonPagedUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(
        IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(
        IntPtr hDevice, uint dwIoControlCode,
        IntPtr lpInBuffer, uint nInBufferSize,
        IntPtr lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetCompressedFileSizeW(string lpFileName, out uint lpFileSizeHigh);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool GetDiskFreeSpaceExW(
        string lpDirectoryName,
        out ulong lpFreeBytesAvailableToCaller,
        out ulong lpTotalNumberOfBytes,
        out ulong lpTotalNumberOfFreeBytes);

    [DllImport("psapi.dll", SetLastError = true)]
    private static extern bool GetPerformanceInfo(out PERFORMANCE_INFORMATION pPerformanceInformation, uint cb);

    [DllImport("ntdll.dll")]
    private static extern int NtQuerySystemInformation(
        int SystemInformationClass,
        IntPtr SystemInformation,
        uint SystemInformationLength,
        out uint ReturnLength);

    public static ulong GetAllocatedFileBytes(string filePath)
    {
        uint high;
        uint low = GetCompressedFileSizeW(filePath, out high);
        if (low == 0xFFFFFFFF && Marshal.GetLastWin32Error() != 0)
            return 0;
        return ((ulong)high << 32) | low;
    }

    public static ulong GetDiskUsedBytes(string dirPath)
    {
        ulong avail, total, free;
        if (!GetDiskFreeSpaceExW(dirPath, out avail, out total, out free))
            return 0;
        return total >= free ? (total - free) : 0;
    }

    public static bool TryDismountVolumeDevice(string volumeDevicePath, out int lastError)
    {
        lastError = 0;
        string trimmed = volumeDevicePath.TrimEnd('\\');
        IntPtr h = CreateFileW(
            trimmed,
            GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            IntPtr.Zero,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
        {
            lastError = Marshal.GetLastWin32Error();
            return false;
        }
        try
        {
            uint returned;
            bool ok = DeviceIoControl(h, FSCTL_DISMOUNT_VOLUME, IntPtr.Zero, 0, IntPtr.Zero, 0, out returned, IntPtr.Zero);
            if (!ok)
                lastError = Marshal.GetLastWin32Error();
            return ok;
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static WinBtrfsSystemMemoryInfo GetSystemMemoryInfo()
    {
        var res = new WinBtrfsSystemMemoryInfo();
        PERFORMANCE_INFORMATION pi = new PERFORMANCE_INFORMATION();
        pi.cb = (uint)Marshal.SizeOf(typeof(PERFORMANCE_INFORMATION));
        if (!GetPerformanceInfo(out pi, pi.cb))
            return res;

        double pageBytes = (double)pi.PageSize.ToUInt64();
        const double MiB = 1024.0 * 1024.0;
        res.Available = true;
        res.PageSizeBytes = (uint)pi.PageSize.ToUInt64();
        res.PhysicalTotalMiB = (pi.PhysicalTotal.ToUInt64() * pageBytes) / MiB;
        res.PhysicalAvailableMiB = (pi.PhysicalAvailable.ToUInt64() * pageBytes) / MiB;
        res.SystemCacheMiB = (pi.SystemCache.ToUInt64() * pageBytes) / MiB;
        res.KernelTotalMiB = (pi.KernelTotal.ToUInt64() * pageBytes) / MiB;
        res.KernelPagedMiB = (pi.KernelPaged.ToUInt64() * pageBytes) / MiB;
        res.KernelNonpagedMiB = (pi.KernelNonpaged.ToUInt64() * pageBytes) / MiB;
        return res;
    }

    public static WinBtrfsPoolTagQueryResult QueryKernelPoolTags(string tagPrefixIgnoreCase)
    {
        var result = new WinBtrfsPoolTagQueryResult
        {
            Available = false,
            Note = "",
            Tags = new WinBtrfsPoolTagEntry[0]
        };

        uint bufSize = 1024 * 1024;
        IntPtr buffer = IntPtr.Zero;
        try
        {
            int status = STATUS_INFO_LENGTH_MISMATCH;
            uint returned = 0;
            for (int attempt = 0; attempt < 5; attempt++)
            {
                if (buffer != IntPtr.Zero)
                {
                    Marshal.FreeHGlobal(buffer);
                    buffer = IntPtr.Zero;
                }
                buffer = Marshal.AllocHGlobal((int)bufSize);
                status = NtQuerySystemInformation(SystemPoolTagInformation, buffer, bufSize, out returned);
                if (status != STATUS_INFO_LENGTH_MISMATCH)
                    break;
                bufSize = Math.Max(bufSize * 2, returned + 65536);
            }

            if (status < 0)
            {
                result.Note = "NtQuerySystemInformation(SystemPoolTagInformation) returned NTSTATUS 0x" + status.ToString("X8");
                return result;
            }

            uint count = (uint)Marshal.ReadInt32(buffer, 0);
            int entrySize = Marshal.SizeOf(typeof(SYSTEM_POOLTAG));
            int headerOffset = IntPtr.Size; // 4-byte Count + padding to SIZE_T alignment
            if (headerOffset + (long)count * entrySize > bufSize)
            {
                result.Note = "Pool tag buffer smaller than reported count";
                return result;
            }

            string prefix = string.IsNullOrEmpty(tagPrefixIgnoreCase) ? "" : tagPrefixIgnoreCase.ToLowerInvariant();
            var matched = new List<WinBtrfsPoolTagEntry>();
            ulong sumPaged = 0;
            ulong sumNonPaged = 0;

            for (uint i = 0; i < count; i++)
            {
                IntPtr ptr = new IntPtr(buffer.ToInt64() + headerOffset + (long)i * entrySize);
                SYSTEM_POOLTAG st = (SYSTEM_POOLTAG)Marshal.PtrToStructure(ptr, typeof(SYSTEM_POOLTAG));
                byte[] tb = BitConverter.GetBytes(st.TagUlong);
                char[] chars = new char[4];
                for (int c = 0; c < 4; c++)
                {
                    chars[c] = (tb[c] >= 32 && tb[c] <= 126) ? (char)tb[c] : '.';
                }
                string tagStr = new string(chars);
                if (prefix.Length == 0 || tagStr.ToLowerInvariant().StartsWith(prefix))
                {
                    ulong pb = st.PagedUsed.ToUInt64();
                    ulong npb = st.NonPagedUsed.ToUInt64();
                    sumPaged += pb;
                    sumNonPaged += npb;
                    matched.Add(new WinBtrfsPoolTagEntry
                    {
                        Tag = tagStr,
                        PagedBytes = pb,
                        NonPagedBytes = npb,
                        PagedAllocs = st.PagedAllocs,
                        PagedFrees = st.PagedFrees,
                        NonPagedAllocs = st.NonPagedAllocs,
                        NonPagedFrees = st.NonPagedFrees
                    });
                }
            }

            result.Available = true;
            result.TotalPagedBytes = sumPaged;
            result.TotalNonPagedBytes = sumNonPaged;
            result.Tags = matched.ToArray();
            result.Note = matched.Count > 0 ? "Matched " + matched.Count + " pool tag(s)" : "Query succeeded; no matching pool tags currently active";
            return result;
        }
        catch (Exception ex)
        {
            result.Note = "Pool tag query failed: " + ex.Message;
            return result;
        }
        finally
        {
            if (buffer != IntPtr.Zero)
                Marshal.FreeHGlobal(buffer);
        }
    }

    public static WinBtrfsCachedReadResult CachedReadSha256(string path, long totalBytes, int chunkSize)
    {
        IntPtr h = CreateFileW(
            path,
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            IntPtr.Zero,
            OPEN_EXISTING,
            FILE_FLAG_SEQUENTIAL_SCAN,
            IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
            throw new IOException("CreateFileW(cached read) failed: win32=" + Marshal.GetLastWin32Error());

        try
        {
            byte[] buf = new byte[chunkSize];
            using (var sha = SHA256.Create())
            {
                long done = 0;
                var sw = new Stopwatch();
                while (done < totalBytes)
                {
                    uint n;
                    sw.Start();
                    bool ok = ReadFile(h, buf, (uint)chunkSize, out n, IntPtr.Zero);
                    sw.Stop();
                    if (!ok)
                        throw new IOException("ReadFile(cached) failed: win32=" + Marshal.GetLastWin32Error());
                    if (n == 0) break;
                    int take = (int)Math.Min((long)n, totalBytes - done);
                    sha.TransformBlock(buf, 0, take, null, 0);
                    done += take;
                }
                double dt = sw.Elapsed.TotalSeconds;
                sha.TransformFinalBlock(new byte[0], 0, 0);
                return new WinBtrfsCachedReadResult
                {
                    MiBPerSec = (done / (1024.0 * 1024.0)) / Math.Max(dt, 1e-6),
                    ElapsedMs = sw.Elapsed.TotalMilliseconds,
                    Sha256Hex = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant(),
                    BytesRead = done
                };
            }
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static WinBtrfsMixedWorkloadResult RunMixedReadWriteMetaW3(
        string drive,
        string readSourcePath,
        string expectedReadSha256,
        byte[][] uncompChunks,
        int writerThreads,
        int chunksPerWriter,
        int readerThreads,
        int metaThreads,
        int metaRoundsPerThread)
    {
        string metaDir = drive + "\\conc_meta";
        if (Directory.Exists(metaDir))
            Directory.Delete(metaDir, true);
        Directory.CreateDirectory(metaDir);

        var errs = new List<string>();
        int cap = Math.Max(1, metaThreads * metaRoundsPerThread);
        var lats = new List<double>(cap);
        var cwLats = new List<double>(cap);
        var stLats = new List<double>(cap);
        var mvLats = new List<double>(cap);
        var dlLats = new List<double>(cap);
        var slowRounds = new List<WinBtrfsMixedSlowRound>();
        object gate = new object();

        byte[] metaPayload = new byte[4096];
        for (int i = 0; i < metaPayload.Length; i++) metaPayload[i] = (byte)'M';

        long readSourceLen = (!string.IsNullOrEmpty(readSourcePath) && File.Exists(readSourcePath))
            ? new FileInfo(readSourcePath).Length
            : 0;
        int effectiveReaders = (readSourceLen > 0 && readerThreads > 0) ? readerThreads : 0;

        var wThreads = new Thread[writerThreads];
        var rThreads = new Thread[effectiveReaders];
        var mThreads = new Thread[metaThreads];
        var startGate = new ManualResetEventSlim(false);
        long totalReadBytes = 0;
        bool allReadShaOk = true;

        for (int t = 0; t < writerThreads; t++)
        {
            int tid = t;
            wThreads[t] = new Thread(() =>
            {
                startGate.Wait();
                try
                {
                    string p = drive + "\\conc_w_" + tid + ".bin";
                    using (var fs = new FileStream(p, FileMode.Create, FileAccess.Write, FileShare.None, 65536, FileOptions.None))
                    {
                        for (int j = 0; j < chunksPerWriter; j++)
                        {
                            byte[] ch = uncompChunks[(tid + j) % uncompChunks.Length];
                            fs.Write(ch, 0, ch.Length);
                        }
                        fs.Flush(true);
                    }
                }
                catch (Exception ex)
                {
                    lock (gate) { errs.Add("writer" + tid + ": " + ex.Message); }
                }
            });
        }

        for (int t = 0; t < effectiveReaders; t++)
        {
            int tid = t;
            rThreads[t] = new Thread(() =>
            {
                startGate.Wait();
                try
                {
                    var rr = CachedReadSha256(readSourcePath, readSourceLen, 1024 * 1024);
                    Interlocked.Add(ref totalReadBytes, rr.BytesRead);
                    if (!string.IsNullOrEmpty(expectedReadSha256) &&
                        !string.Equals(rr.Sha256Hex, expectedReadSha256, StringComparison.OrdinalIgnoreCase))
                    {
                        lock (gate)
                        {
                            allReadShaOk = false;
                            errs.Add("reader" + tid + ": SHA-256 mismatch");
                        }
                    }
                }
                catch (Exception ex)
                {
                    lock (gate)
                    {
                        allReadShaOk = false;
                        errs.Add("reader" + tid + ": " + ex.Message);
                    }
                }
            });
        }

        for (int t = 0; t < metaThreads; t++)
        {
            int tid = t;
            mThreads[t] = new Thread(() =>
            {
                startGate.Wait();
                var localTotal = new List<double>(metaRoundsPerThread);
                var localCw = new List<double>(metaRoundsPerThread);
                var localSt = new List<double>(metaRoundsPerThread);
                var localMv = new List<double>(metaRoundsPerThread);
                var localDl = new List<double>(metaRoundsPerThread);
                var localSlow = new List<WinBtrfsMixedSlowRound>();
                try
                {
                    var sw = new Stopwatch();
                    for (int i = 0; i < metaRoundsPerThread; i++)
                    {
                        string p1 = metaDir + "\\t" + tid + "_" + i + ".dat";
                        string p2 = metaDir + "\\t" + tid + "_" + i + "_r.dat";
                        sw.Restart();
                        File.WriteAllBytes(p1, metaPayload);
                        double t1 = sw.Elapsed.TotalMilliseconds;
                        long sz = new FileInfo(p1).Length;
                        if (sz != 4096) throw new IOException("unexpected meta file size " + sz);
                        double t2 = sw.Elapsed.TotalMilliseconds;
                        File.Move(p1, p2);
                        double t3 = sw.Elapsed.TotalMilliseconds;
                        File.Delete(p2);
                        double t4 = sw.Elapsed.TotalMilliseconds;

                        double cwMs = t1;
                        double stMs = t2 - t1;
                        double mvMs = t3 - t2;
                        double dlMs = t4 - t3;
                        localTotal.Add(t4);
                        localCw.Add(cwMs);
                        localSt.Add(stMs);
                        localMv.Add(mvMs);
                        localDl.Add(dlMs);
                        if (t4 >= 40.0)
                        {
                            localSlow.Add(new WinBtrfsMixedSlowRound
                            {
                                ThreadId = tid,
                                Round = i,
                                TotalMs = t4,
                                CreateWriteMs = cwMs,
                                StatMs = stMs,
                                MoveMs = mvMs,
                                DeleteMs = dlMs
                            });
                        }
                    }
                }
                catch (Exception ex)
                {
                    lock (gate) { errs.Add("meta" + tid + ": " + ex.Message); }
                }
                lock (gate)
                {
                    lats.AddRange(localTotal);
                    cwLats.AddRange(localCw);
                    stLats.AddRange(localSt);
                    mvLats.AddRange(localMv);
                    dlLats.AddRange(localDl);
                    slowRounds.AddRange(localSlow);
                }
            });
        }

        foreach (var th in wThreads) th.Start();
        foreach (var th in rThreads) th.Start();
        foreach (var th in mThreads) th.Start();

        var swWrite = Stopwatch.StartNew();
        var swRead = Stopwatch.StartNew();
        startGate.Set();

        foreach (var th in wThreads) th.Join();
        double dtWrite = swWrite.Elapsed.TotalSeconds;

        foreach (var th in rThreads) th.Join();
        double dtRead = swRead.Elapsed.TotalSeconds;

        foreach (var th in mThreads) th.Join();

        lats.Sort();
        cwLats.Sort();
        stLats.Sort();
        mvLats.Sort();
        dlLats.Sort();
        slowRounds.Sort((a, b) => b.TotalMs.CompareTo(a.TotalMs));

        Func<List<double>, double, double> pct = (list, q) =>
        {
            if (list.Count == 0) return 0.0;
            int idx = (int)(list.Count * q);
            if (idx >= list.Count) idx = list.Count - 1;
            return list[idx];
        };

        long totalWriteBytes = (long)writerThreads * chunksPerWriter * uncompChunks[0].Length;
        double readMiBs = (effectiveReaders > 0 && totalReadBytes > 0)
            ? (totalReadBytes / (1024.0 * 1024.0)) / Math.Max(dtRead, 1e-6)
            : 0.0;

        return new WinBtrfsMixedWorkloadResult
        {
            WriteAggregateMiBPerSec = (totalWriteBytes / (1024.0 * 1024.0)) / Math.Max(dtWrite, 1e-6),
            ReadAggregateMiBPerSec = readMiBs,
            TotalBytesWritten = totalWriteBytes,
            TotalBytesRead = totalReadBytes,
            ReadShaOk = allReadShaOk,
            MetaRounds = lats.Count,
            MetaP50Ms = pct(lats, 0.50),
            MetaP99Ms = pct(lats, 0.99),
            MetaMaxMs = lats.Count > 0 ? lats[lats.Count - 1] : 0.0,
            StepP99Ms = new WinBtrfsMixedStepPercentile
            {
                CreateWriteMs = pct(cwLats, 0.99),
                StatMs = pct(stLats, 0.99),
                MoveMs = pct(mvLats, 0.99),
                DeleteMs = pct(dlLats, 0.99)
            },
            StepMaxMs = new WinBtrfsMixedStepPercentile
            {
                CreateWriteMs = cwLats.Count > 0 ? cwLats[cwLats.Count - 1] : 0.0,
                StatMs = stLats.Count > 0 ? stLats[stLats.Count - 1] : 0.0,
                MoveMs = mvLats.Count > 0 ? mvLats[mvLats.Count - 1] : 0.0,
                DeleteMs = dlLats.Count > 0 ? dlLats[dlLats.Count - 1] : 0.0
            },
            SlowRounds = slowRounds.ToArray(),
            Errors = errs.ToArray()
        };
    }
}
'@
}

# ---------------------------------------------------------------------------
# 1. Statistical Helpers (Linear-interpolated R-7 Quantiles + Summary Stats)
# ---------------------------------------------------------------------------

function Get-PercentileValue {
    <#
    .SYNOPSIS
        Computes a percentile (0..100) using linear interpolation (R-7 / Excel PERCENTILE.INC).
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [double[]]$Values = @(),
        [Parameter(Mandatory = $true)]
        [ValidateRange(0.0, 100.0)]
        [double]$Percentile
    )

    $valid = New-Object 'System.Collections.Generic.List[double]'
    if ($null -ne $Values) {
        foreach ($v in $Values) {
            if (-not [double]::IsNaN($v) -and -not [double]::IsInfinity($v)) {
                [void]$valid.Add($v)
            }
        }
    }
    if ($valid.Count -eq 0) { return $null }

    $sorted = @($valid.ToArray() | Sort-Object)
    $n = $sorted.Count
    if ($n -eq 1) { return [double]$sorted[0] }
    if ($Percentile -le 0.0) { return [double]$sorted[0] }
    if ($Percentile -ge 100.0) { return [double]$sorted[$n - 1] }

    $rank = ($Percentile / 100.0) * ($n - 1)
    $lo = [int][Math]::Floor($rank)
    $hi = [int][Math]::Ceiling($rank)
    if ($lo -eq $hi) {
        return [double]$sorted[$lo]
    }
    $frac = $rank - $lo
    return [double]($sorted[$lo] + $frac * ($sorted[$hi] - $sorted[$lo]))
}

function Get-SampleStats {
    <#
    .SYNOPSIS
        Computes count, min, p50, p95, p99, max, mean, and sample stddev for numeric observations.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [double[]]$Values = @(),
        [int]$Decimals = 2
    )

    $valid = New-Object 'System.Collections.Generic.List[double]'
    if ($null -ne $Values) {
        foreach ($v in $Values) {
            if (-not [double]::IsNaN($v) -and -not [double]::IsInfinity($v)) {
                [void]$valid.Add($v)
            }
        }
    }

    if ($valid.Count -eq 0) {
        return [pscustomobject]@{
            count  = 0
            min    = $null
            p50    = $null
            p95    = $null
            p99    = $null
            max    = $null
            mean   = $null
            stddev = $null
        }
    }

    $arr = $valid.ToArray()
    $sorted = @($arr | Sort-Object)
    $n = $sorted.Count
    $sum = 0.0
    foreach ($x in $sorted) { $sum += $x }
    $mean = $sum / $n

    $stddev = 0.0
    if ($n -gt 1) {
        $sqSum = 0.0
        foreach ($x in $sorted) {
            $d = $x - $mean
            $sqSum += ($d * $d)
        }
        $stddev = [Math]::Sqrt($sqSum / ($n - 1))
    }

    return [pscustomobject]@{
        count  = $n
        min    = [Math]::Round($sorted[0], $Decimals)
        p50    = [Math]::Round((Get-PercentileValue -Values $sorted -Percentile 50), $Decimals)
        p95    = [Math]::Round((Get-PercentileValue -Values $sorted -Percentile 95), $Decimals)
        p99    = [Math]::Round((Get-PercentileValue -Values $sorted -Percentile 99), $Decimals)
        max    = [Math]::Round($sorted[$n - 1], $Decimals)
        mean   = [Math]::Round($mean, $Decimals)
        stddev = [Math]::Round($stddev, $Decimals)
    }
}

# ---------------------------------------------------------------------------
# 2. Safe Environment Fingerprinting & Preflight (Read-Only, Never Installs)
# ---------------------------------------------------------------------------

function Test-IsAdministrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WinBtrfsStatus {
    [CmdletBinding()]
    param(
        [string]$DriverPath = "C:\Windows\System32\drivers\btrfs.sys",
        [string]$ServiceName = "btrfs",
        [string]$RegistryPath = "HKLM:\SYSTEM\CurrentControlSet\Services\btrfs"
    )

    $svc = $null
    try {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    } catch {}

    $driverExists = Test-Path -LiteralPath $DriverPath
    $driverVersion = $null
    $signatureStatus = $null
    $signerSubject = $null
    if ($driverExists) {
        try {
            $fi = Get-Item -LiteralPath $DriverPath -ErrorAction Stop
            $driverVersion = $fi.VersionInfo.FileVersion
        } catch {}
        try {
            $sig = Get-AuthenticodeSignature -FilePath $DriverPath -ErrorAction Stop
            $signatureStatus = [string]$sig.Status
            if ($null -ne $sig.SignerCertificate) {
                $signerSubject = [string]$sig.SignerCertificate.Subject
            }
        } catch {}
    }

    $regExists = Test-Path -LiteralPath $RegistryPath
    $regSnapshot = [ordered]@{}
    if ($regExists) {
        try {
            $props = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction Stop
            foreach ($k in @("Compress", "CompressType", "CompressForce", "ZstdLevel", "FlushInterval", "NoBarrier", "Start")) {
                if ($null -ne $props.PSObject.Properties[$k]) {
                    $regSnapshot[$k] = $props.$k
                }
            }
        } catch {}
    }

    $mkbtrfsPath = $null
    $mkbtrfsCandidates = @(
        "C:\Windows\System32\mkbtrfs.exe",
        "C:\Program Files\WinBtrfs\mkbtrfs.exe",
        "C:\Program Files (x86)\WinBtrfs\mkbtrfs.exe"
    )
    $cmdMk = Get-Command -Name "mkbtrfs.exe" -ErrorAction SilentlyContinue
    if ($null -ne $cmdMk -and -not [string]::IsNullOrWhiteSpace($cmdMk.Source)) {
        $mkbtrfsPath = $cmdMk.Source
    } else {
        foreach ($cand in $mkbtrfsCandidates) {
            if (Test-Path -LiteralPath $cand) {
                $mkbtrfsPath = $cand
                break
            }
        }
    }

    $shellDll = Test-Path -LiteralPath "C:\Windows\System32\shellbtrfs.dll"
    $ubtrfsDll = Test-Path -LiteralPath "C:\Windows\System32\ubtrfs.dll"

    $serviceStatus = if ($null -ne $svc) { [string]$svc.Status } else { "NotInstalled" }
    $serviceStartType = if ($null -ne $svc) { [string]$svc.StartType } else { $null }
    $installed = ($null -ne $svc) -and $driverExists
    $running = ($null -ne $svc) -and ($svc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running)

    $guidance = New-Object 'System.Collections.Generic.List[string]'
    if (-not $installed) {
        $guidance.Add("WinBtrfs kernel driver (btrfs.sys / service 'btrfs') is not installed. This script never downloads or installs kernel drivers automatically.")
        $guidance.Add("To run a full WinBtrfs head-to-head benchmark, manually install a signed WinBtrfs release (e.g. maharmstone/btrfs v1.10 via INF in an elevated shell or dedicated test VM) and reboot if required.")
    } elseif (-not $running) {
        $guidance.Add("WinBtrfs service 'btrfs' is installed (status=$serviceStatus) but not running. Start it manually (e.g. 'sc start btrfs' in an elevated shell) or check Windows Code Integrity / HVCI driver policy.")
    }

    return [pscustomobject]@{
        installed          = $installed
        running            = $running
        service_name       = $ServiceName
        service_status     = $serviceStatus
        service_start_type = $serviceStartType
        driver_path        = $DriverPath
        driver_exists      = $driverExists
        driver_version     = $driverVersion
        signature_status   = $signatureStatus
        signer_subject     = $signerSubject
        registry_present   = $regExists
        registry_global    = [pscustomobject]$regSnapshot
        mkbtrfs_path       = $mkbtrfsPath
        shellbtrfs_present = $shellDll
        ubtrfs_present     = $ubtrfsDll
        guidance           = @($guidance.ToArray())
    }
}

function Get-WinFspStatus {
    [CmdletBinding()]
    param()

    $dllCandidates = @(
        "C:\Program Files (x86)\WinFsp\bin\winfsp-x64.dll",
        "C:\Program Files (x86)\WinFsp\bin\winfsp-a64.dll",
        "C:\Program Files\WinFsp\bin\winfsp-x64.dll",
        "C:\Program Files\WinFsp\bin\winfsp-a64.dll"
    )
    $foundPath = $null
    $fileVersion = $null
    foreach ($p in $dllCandidates) {
        if (Test-Path -LiteralPath $p) {
            $foundPath = $p
            try {
                $fileVersion = (Get-Item -LiteralPath $p -ErrorAction Stop).VersionInfo.FileVersion
            } catch {}
            break
        }
    }

    $launcher = $null
    try {
        $launcher = Get-Service -Name "WinFsp.Launcher" -ErrorAction SilentlyContinue
    } catch {}

    return [pscustomobject]@{
        available       = ($null -ne $foundPath)
        dll_path        = $foundPath
        file_version    = $fileVersion
        launcher_status = if ($null -ne $launcher) { [string]$launcher.Status } else { "NotInstalled" }
    }
}

function Get-DefenderStatusSnapshot {
    [CmdletBinding()]
    param(
        [bool]$IsAdmin = (Test-IsAdministrator)
    )

    $rtp = $null
    $avEnabled = $null
    $engineVersion = $null
    $exclusionCount = $null
    try {
        $mp = Get-MpComputerStatus -ErrorAction Stop
        if ($null -ne $mp) {
            if ($null -ne $mp.RealTimeProtectionEnabled) { $rtp = [bool]$mp.RealTimeProtectionEnabled }
            if ($null -ne $mp.AntivirusEnabled) { $avEnabled = [bool]$mp.AntivirusEnabled }
            if ($null -ne $mp.AMEngineVersion) { $engineVersion = [string]$mp.AMEngineVersion }
        }
    } catch {}

    try {
        $pref = Get-MpPreference -ErrorAction Stop
        if ($null -ne $pref -and $null -ne $pref.ExclusionPath) {
            $exclusionCount = @($pref.ExclusionPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
        } else {
            $exclusionCount = 0
        }
    } catch {}

    $filters = @()
    $filtersStatus = "requires_elevation"
    if ($IsAdmin) {
        try {
            $fltOut = & fltmc filters 2>&1
            if ($LASTEXITCODE -eq 0) {
                $parsed = New-Object 'System.Collections.Generic.List[string]'
                foreach ($line in @($fltOut)) {
                    $s = ([string]$line).Trim()
                    if ([string]::IsNullOrWhiteSpace($s)) { continue }
                    if ($s -match '^(Filter Name|-+)') { continue }
                    $toks = $s -split '\s+'
                    if ($toks.Count -ge 1 -and -not [string]::IsNullOrWhiteSpace($toks[0])) {
                        $parsed.Add($toks[0])
                    }
                }
                $filters = @($parsed.ToArray())
                $filtersStatus = "enumerated"
            } else {
                $filtersStatus = "fltmc_failed"
            }
        } catch {
            $filtersStatus = "fltmc_unavailable"
        }
    }

    return [pscustomobject]@{
        realtime_protection_enabled = $rtp
        antivirus_enabled           = $avEnabled
        engine_version              = $engineVersion
        existing_exclusion_count    = $exclusionCount
        filter_drivers_status       = $filtersStatus
        filter_drivers              = $filters
    }
}

function Convert-WindowsPathToWslPath {
    param([Parameter(Mandatory = $true)][string]$WindowsPath)
    $full = [System.IO.Path]::GetFullPath($WindowsPath).Replace('\', '/')
    if ($full -match '^([A-Za-z]):(.*)$') {
        return "/mnt/$($Matches[1].ToLowerInvariant())$($Matches[2])"
    }
    return $full
}

function Get-WslBtrfsStatus {
    [CmdletBinding()]
    param(
        [string]$PreferredDistro = ""
    )

    $wslCmd = Get-Command -Name "wsl.exe" -ErrorAction SilentlyContinue
    if ($null -eq $wslCmd) {
        return [pscustomobject]@{
            wsl_available       = $false
            distro              = $null
            available_distros   = @()
            kernel_release      = $null
            btrfs_progs_version = $null
            btrfs_available     = $false
            mkfs_btrfs_available = $false
            losetup_available   = $false
            sfdisk_available    = $false
            guidance            = @("wsl.exe not found; WSL2 Linux 6.18 btrfs check stage is unavailable.")
        }
    }

    $distros = New-Object 'System.Collections.Generic.List[string]'
    try {
        $rawList = & wsl.exe -l -q 2>&1
        foreach ($line in @($rawList)) {
            $clean = (([string]$line) -replace "`0", "").Trim()
            if ([string]::IsNullOrWhiteSpace($clean)) { continue }
            if ($clean -match '^(Windows Subsystem|Error code:|There are no installed)') { continue }
            $distros.Add($clean)
        }
    } catch {}

    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($PreferredDistro)) {
        $candidates.Add($PreferredDistro)
    } else {
        foreach ($d in $distros) {
            if ($d -notmatch '^docker-desktop') {
                $candidates.Add($d)
            }
        }
    }

    $chosen = $null
    $kernel = $null
    $btrfsVer = $null
    $hasBtrfs = $false
    $hasMkfs = $false
    $hasLosetup = $false
    $hasSfdisk = $false

    foreach ($cand in $candidates) {
        try {
            $probeOut = & wsl.exe -d $cand -u root -- bash -lc 'echo "KERNEL=$(uname -r)"; if command -v btrfs >/dev/null 2>&1; then echo "BTRFS=$(btrfs --version | head -n1)"; fi; if command -v mkfs.btrfs >/dev/null 2>&1; then echo "MKFS=1"; fi; if command -v losetup >/dev/null 2>&1; then echo "LOSETUP=1"; fi; if command -v sfdisk >/dev/null 2>&1; then echo "SFDISK=1"; fi' 2>&1
            if ($LASTEXITCODE -eq 0) {
                $k = $null; $bv = $null; $hb = $false; $hm = $false; $hl = $false; $hs = $false
                foreach ($ln in @($probeOut)) {
                    $s = (([string]$ln) -replace "`0", "").Trim()
                    if ($s -match '^KERNEL=(.+)$') { $k = $Matches[1].Trim() }
                    elseif ($s -match '^BTRFS=(.+)$') { $bv = $Matches[1].Trim(); $hb = $true }
                    elseif ($s -eq 'MKFS=1') { $hm = $true }
                    elseif ($s -eq 'LOSETUP=1') { $hl = $true }
                    elseif ($s -eq 'SFDISK=1') { $hs = $true }
                }
                if ($null -eq $chosen -or $hb) {
                    $chosen = $cand
                    $kernel = $k
                    $btrfsVer = $bv
                    $hasBtrfs = $hb
                    $hasMkfs = $hm
                    $hasLosetup = $hl
                    $hasSfdisk = $hs
                }
                if ($hb) { break }
            }
        } catch {}
    }

    $guidance = New-Object 'System.Collections.Generic.List[string]'
    if ($null -eq $chosen) {
        $guidance.Add("No usable WSL2 Linux distribution responded (found: $($distros -join ', ')). Pass -WslDistro <name> if needed.")
    } elseif (-not $hasBtrfs) {
        $guidance.Add("WSL2 distro '$chosen' (kernel $kernel) does not have btrfs-progs installed. Install with: wsl -d $chosen -u root -- apt-get update && apt-get install -y btrfs-progs")
    }

    return [pscustomobject]@{
        wsl_available        = ($null -ne $chosen)
        distro               = $chosen
        available_distros    = @($distros.ToArray())
        kernel_release       = $kernel
        btrfs_progs_version  = $btrfsVer
        btrfs_available      = $hasBtrfs
        mkfs_btrfs_available = $hasMkfs
        losetup_available    = $hasLosetup
        sfdisk_available     = $hasSfdisk
        guidance             = @($guidance.ToArray())
    }
}

function Get-BtrfsWinEngineInventory {
    [CmdletBinding()]
    param(
        [string[]]$Engines = @(),
        [string]$RepoRoot = ""
    )

    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
    }

    $found = New-Object 'System.Collections.Generic.List[object]'
    $missing = New-Object 'System.Collections.Generic.List[object]'

    if ($Engines -and $Engines.Count -gt 0) {
        foreach ($spec in $Engines) {
            if ([string]::IsNullOrWhiteSpace($spec)) { continue }
            $eq = $spec.IndexOf('=')
            if ($eq -gt 0) {
                $name = $spec.Substring(0, $eq).Trim().ToLowerInvariant()
                $exe = $spec.Substring($eq + 1).Trim()
            } else {
                $exe = $spec.Trim()
                $base = [System.IO.Path]::GetFileNameWithoutExtension($exe).ToLowerInvariant()
                if ($base -match 'csharp') { $name = 'csharp' }
                elseif ($base -match 'zig') { $name = 'zig' }
                elseif ($base -match 'go') { $name = 'go' }
                else { $name = $base }
            }
            if (Test-Path -LiteralPath $exe) {
                $resolvedPath = (Resolve-Path -LiteralPath $exe).Path
                $fi = Get-Item -LiteralPath $resolvedPath
                $sha = (Get-FileHash -LiteralPath $resolvedPath -Algorithm SHA256).Hash.ToLowerInvariant()
                $found.Add([pscustomobject]@{
                    name    = $name
                    exe     = $resolvedPath
                    size_mib = [Math]::Round($fi.Length / 1MB, 2)
                    sha256  = $sha
                })
            } else {
                $missing.Add([pscustomobject]@{
                    name           = $name
                    expected_paths = @($exe)
                    hint           = "Verify path passed via -Engines or build binary first."
                })
            }
        }
    } else {
        $defaults = @(
            @{ Name = "go";     Paths = @((Join-Path $RepoRoot "go\bin\btrfs-win-go.exe")); Hint = "cd go && go build -o bin\btrfs-win-go.exe .\cmd\btrfs-win-go" },
            @{ Name = "csharp"; Paths = @((Join-Path $RepoRoot "csharp\bin\btrfs-win-csharp.exe")); Hint = "dotnet publish csharp\src\BtrfsWin.Cli\BtrfsWin.Cli.csproj -c Release -r win-x64 -o csharp\bin" },
            @{ Name = "zig";    Paths = @((Join-Path $RepoRoot "zig\bin\btrfs-win-zig.exe"), (Join-Path $RepoRoot "zig\zig-out\bin\btrfs-win-zig.exe")); Hint = "cd zig && zig build -Doptimize=ReleaseFast" }
        )
        foreach ($entry in $defaults) {
            $hit = $null
            foreach ($p in $entry.Paths) {
                if (Test-Path -LiteralPath $p) {
                    $hit = (Resolve-Path -LiteralPath $p).Path
                    break
                }
            }
            if ($null -ne $hit) {
                $fi = Get-Item -LiteralPath $hit
                $sha = (Get-FileHash -LiteralPath $hit -Algorithm SHA256).Hash.ToLowerInvariant()
                $found.Add([pscustomobject]@{
                    name     = $entry.Name
                    exe      = $hit
                    size_mib = [Math]::Round($fi.Length / 1MB, 2)
                    sha256   = $sha
                })
            } else {
                $missing.Add([pscustomobject]@{
                    name           = $entry.Name
                    expected_paths = @($entry.Paths)
                    hint           = $entry.Hint
                })
            }
        }
    }

    return [pscustomobject]@{
        found   = @($found.ToArray())
        missing = @($missing.ToArray())
    }
}

function Get-ComparisonHostFingerprint {
    [CmdletBinding()]
    param(
        [string]$WorkPath = ""
    )

    $osCaption = $null; $osBuild = $null; $osVersion = $null; $totalMemGiB = $null
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $osCaption = [string]$os.Caption
        $osBuild = [string]$os.BuildNumber
        $osVersion = [string]$os.Version
        $totalMemGiB = [Math]::Round(([double]$os.TotalVisibleMemorySize / (1024.0 * 1024.0)), 1)
    } catch {}

    $cpuName = $null; $cores = $null; $logical = $null; $maxClockMHz = $null
    try {
        $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $cpu) {
            $cpuName = ([string]$cpu.Name).Trim()
            $cores = [int]$cpu.NumberOfCores
            $logical = [int]$cpu.NumberOfLogicalProcessors
            $maxClockMHz = [int]$cpu.MaxClockSpeed
        }
    } catch {}

    $storageDrives = New-Object 'System.Collections.Generic.List[object]'
    try {
        $disks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction Stop)
        foreach ($d in $disks) {
            $storageDrives.Add([pscustomobject]@{
                index          = [int]$d.Index
                model          = ([string]$d.Model).Trim()
                interface_type = [string]$d.InterfaceType
                size_gib       = [Math]::Round(([double]$d.Size / (1024.0 * 1024.0 * 1024.0)), 1)
            })
        }
    } catch {}

    $workDrive = if (-not [string]::IsNullOrWhiteSpace($WorkPath)) {
        [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($WorkPath))
    } else {
        [System.IO.Path]::GetPathRoot($env:TEMP)
    }

    return [pscustomobject]@{
        hostname             = $env:COMPUTERNAME
        os_caption           = $osCaption
        os_version           = $osVersion
        os_build             = $osBuild
        architecture         = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
        cpu_name             = $cpuName
        cpu_cores            = $cores
        cpu_logical          = $logical
        cpu_max_clock_mhz    = $maxClockMHz
        memory_total_gib     = $totalMemGiB
        powershell_version   = $PSVersionTable.PSVersion.ToString()
        is_admin             = (Test-IsAdministrator)
        work_drive           = $workDrive
        storage_drives       = @($storageDrives.ToArray())
        collected_utc        = [DateTime]::UtcNow.ToString("o")
    }
}

function Get-ComparisonPreflight {
    [CmdletBinding()]
    param(
        [string[]]$Engines = @(),
        [string]$WslDistro = "",
        [string]$WorkRoot = "",
        [string]$RepoRoot = "",
        [string[]]$Modes = @("raw-partition", "best-fit"),
        [string[]]$Targets = @("winbtrfs", "go", "csharp", "zig"),
        [switch]$IncludeLinuxSafetyCheck,
        [switch]$ExcludeBenchmarkDriveFromDefender
    )

    $hostFp = Get-ComparisonHostFingerprint -WorkPath $WorkRoot
    $winbtrfs = Get-WinBtrfsStatus
    $winfsp = Get-WinFspStatus
    $btrfsWin = Get-BtrfsWinEngineInventory -Engines $Engines -RepoRoot $RepoRoot
    $wsl = Get-WslBtrfsStatus -PreferredDistro $WslDistro
    $defender = Get-DefenderStatusSnapshot -IsAdmin $hostFp.is_admin

    $blockers = New-Object 'System.Collections.Generic.List[string]'
    $warnings = New-Object 'System.Collections.Generic.List[string]'

    $wantsWinBtrfs = @($Targets | Where-Object { $_ -eq "winbtrfs" }).Count -gt 0
    $wantsBtrfsWin = @($Targets | Where-Object { $_ -ne "winbtrfs" }).Count -gt 0
    $wantsRawPart = @($Modes | Where-Object { $_ -eq "raw-partition" }).Count -gt 0

    if ($wantsWinBtrfs -and (-not $winbtrfs.installed -or -not $winbtrfs.running)) {
        $blockers.Add("WinBtrfs driver/service is not installed and running (status=$($winbtrfs.service_status), driver_exists=$($winbtrfs.driver_exists)).")
    }
    if ($wantsBtrfsWin -and -not $winfsp.available) {
        $blockers.Add("WinFsp 2.2 DLL not found; required to mount btrfs-win targets.")
    }
    if ($wantsBtrfsWin -and @($btrfsWin.found).Count -eq 0) {
        $blockers.Add("No btrfs-win engine binaries found. Build binaries or pass -Engines 'go=...,csharp=...,zig=...'.")
    } elseif ($wantsBtrfsWin) {
        $foundNames = @($btrfsWin.found | ForEach-Object { $_.name })
        foreach ($t in @($Targets | Where-Object { $_ -ne "winbtrfs" })) {
            if ($foundNames -notcontains $t) {
                $warnings.Add("Requested btrfs-win engine '$t' binary was not found.")
            }
        }
    }
    if (($wantsRawPart -or $wantsWinBtrfs) -and -not $hostFp.is_admin) {
        $blockers.Add("Administrator elevation is required to attach/partition/format VHDX raw partitions and configure isolated per-volume WinBtrfs test keys.")
    }
    if ($ExcludeBenchmarkDriveFromDefender -and -not $hostFp.is_admin) {
        $blockers.Add("-ExcludeBenchmarkDriveFromDefender requires an elevated Administrator PowerShell session.")
    }
    if ($IncludeLinuxSafetyCheck -and -not $wsl.btrfs_available) {
        $blockers.Add("-IncludeLinuxSafetyCheck requested, but WSL2 btrfs-progs (btrfs check) is unavailable.")
    } elseif (-not $wsl.btrfs_available) {
        $warnings.Add("WSL2 btrfs-progs not detected; optional -IncludeLinuxSafetyCheck stage will not be available until btrfs-progs is installed in WSL2.")
    }

    $readyFull = ($blockers.Count -eq 0)
    $readyBtrfsWinBestFit = ($winfsp.available -and @($btrfsWin.found).Count -gt 0)

    return [pscustomobject]@{
        schema_version                = "1.0"
        checked_utc                   = [DateTime]::UtcNow.ToString("o")
        ready_for_requested_run       = $readyFull
        ready_for_btrfs_win_best_fit  = $readyBtrfsWinBestFit
        ready_for_winbtrfs_head2head  = ($winbtrfs.installed -and $winbtrfs.running -and $winfsp.available -and (@($btrfsWin.found).Count -gt 0) -and $hostFp.is_admin)
        host                          = $hostFp
        winbtrfs                      = $winbtrfs
        winfsp                        = $winfsp
        btrfs_win_engines             = $btrfsWin
        wsl2                          = $wsl
        defender                      = $defender
        blockers                      = @($blockers.ToArray())
        warnings                      = @($warnings.ToArray())
    }
}

# ---------------------------------------------------------------------------
# 3. Defender Explicit Opt-In Guard (Default OFF, Restored & Verified)
# ---------------------------------------------------------------------------

function Enter-OptInDefenderExclusions {
    <#
    .SYNOPSIS
        Adds temporary Defender path exclusions ONLY when explicitly opted in by the caller.
        Preserves pre-existing exclusions and records only newly added paths for exact cleanup.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$CandidatePaths,
        [switch]$OptIn,
        [scriptblock]$GetExistingExclusions = $null,
        [scriptblock]$AddExclusion = $null,
        [scriptblock]$CheckAdmin = $null
    )

    $added = New-Object 'System.Collections.Generic.List[string]'
    if (-not $OptIn) {
        return [pscustomobject]@{
            opt_in_requested = $false
            active           = $false
            added_paths      = $added
        }
    }

    $isAdmin = if ($null -ne $CheckAdmin) { [bool](& $CheckAdmin) } else { Test-IsAdministrator }
    if (-not $isAdmin) {
        throw "-ExcludeBenchmarkDriveFromDefender requires an elevated Administrator PowerShell session."
    }

    $existingRaw = if ($null -ne $GetExistingExclusions) {
        @(& $GetExistingExclusions)
    } else {
        $pref = Get-MpPreference -ErrorAction Stop
        if ($null -ne $pref -and $null -ne $pref.ExclusionPath) { @($pref.ExclusionPath) } else { @() }
    }

    $existingSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ep in $existingRaw) {
        if (-not [string]::IsNullOrWhiteSpace($ep)) {
            [void]$existingSet.Add($ep.Trim().TrimEnd('\'))
        }
    }

    foreach ($cand in $CandidatePaths) {
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        $norm = $cand.Trim().TrimEnd('\')
        if (-not $existingSet.Contains($norm)) {
            if ($null -ne $AddExclusion) {
                & $AddExclusion $cand
            } else {
                Add-MpPreference -ExclusionPath $cand -ErrorAction Stop
            }
            [void]$added.Add($cand)
            [void]$existingSet.Add($norm)
        }
    }

    return [pscustomobject]@{
        opt_in_requested = $true
        active           = $true
        added_paths      = $added
    }
}

function Exit-OptInDefenderExclusionsAndVerify {
    <#
    .SYNOPSIS
        Removes ONLY temporary exclusions added by Enter-OptInDefenderExclusions and re-reads
        Defender ExclusionPath to verify complete removal. Retains any remaining paths for retry.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.List[string]]$AddedPaths,
        [scriptblock]$RemoveExclusion = $null,
        [scriptblock]$GetCurrentExclusions = $null
    )

    if ($null -eq $AddedPaths -or $AddedPaths.Count -eq 0) {
        return $true
    }

    $toRemove = @($AddedPaths.ToArray())
    foreach ($exclPath in $toRemove) {
        try {
            if ($null -ne $RemoveExclusion) {
                & $RemoveExclusion $exclPath
            } else {
                Remove-MpPreference -ExclusionPath $exclPath -ErrorAction Stop
            }
        } catch {
            Write-Warning ("Failed to remove temporary Defender exclusion '{0}': {1}" -f $exclPath, $_.Exception.Message)
        }
    }

    $stillPresent = New-Object 'System.Collections.Generic.List[string]'
    try {
        $afterRaw = if ($null -ne $GetCurrentExclusions) {
            @(& $GetCurrentExclusions)
        } else {
            $prefAfter = Get-MpPreference -ErrorAction Stop
            if ($null -ne $prefAfter -and $null -ne $prefAfter.ExclusionPath) { @($prefAfter.ExclusionPath) } else { @() }
        }
        $afterSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($ep in $afterRaw) {
            if (-not [string]::IsNullOrWhiteSpace($ep)) {
                [void]$afterSet.Add($ep.Trim().TrimEnd('\'))
            }
        }
        foreach ($exclPath in $toRemove) {
            if ($afterSet.Contains($exclPath.Trim().TrimEnd('\'))) {
                [void]$stillPresent.Add($exclPath)
            }
        }
    } catch {
        Write-Warning ("Failed to re-read Defender ExclusionPath for restoration verification: {0}" -f $_.Exception.Message)
        return $false
    }

    $AddedPaths.Clear()
    foreach ($rem in $stillPresent) {
        [void]$AddedPaths.Add($rem)
    }

    if ($stillPresent.Count -gt 0) {
        Write-Warning ("Temporary Defender exclusion(s) STILL PRESENT after removal (retained for retry): {0}" -f ($stillPresent -join ", "))
        return $false
    }

    return $true
}

# ---------------------------------------------------------------------------
# 4. Resource & Memory Sampling with Explicit User vs Kernel Boundary
# ---------------------------------------------------------------------------

function Get-ResourceSample {
    [CmdletBinding()]
    param(
        [int]$ProcessId = 0,
        [string]$PoolTagPrefix = "btr"
    )

    $sysMem = [WinBtrfsComparisonNative]::GetSystemMemoryInfo()
    $poolTags = [WinBtrfsComparisonNative]::QueryKernelPoolTags($PoolTagPrefix)

    $procWs = $null
    $procPeakWs = $null
    $procPriv = $null
    $procCpuMs = $null
    if ($ProcessId -gt 0) {
        if ('BtrfsContractNative' -as [type]) {
            $pm = [BtrfsContractNative]::GetProcessMemoryMiB($ProcessId)
            $procWs = [Math]::Round($pm.WorkingSetMiB, 2)
            $procPeakWs = [Math]::Round($pm.PeakWorkingSetMiB, 2)
            $procPriv = [Math]::Round($pm.PrivateMiB, 2)
        }
        try {
            $p = Get-Process -Id $ProcessId -ErrorAction Stop
            if ($null -eq $procWs) { $procWs = [Math]::Round($p.WorkingSet64 / 1MB, 2) }
            if ($null -eq $procPeakWs) { $procPeakWs = [Math]::Round($p.PeakWorkingSet64 / 1MB, 2) }
            if ($null -eq $procPriv) { $procPriv = [Math]::Round($p.PrivateMemorySize64 / 1MB, 2) }
            $procCpuMs = [Math]::Round($p.TotalProcessorTime.TotalMilliseconds, 1)
        } catch {}
    }

    return [pscustomobject]@{
        captured_utc               = [DateTime]::UtcNow.ToString("o")
        process_id                 = $ProcessId
        process_ws_mib             = $procWs
        process_peak_ws_mib        = $procPeakWs
        process_private_mib        = $procPriv
        process_cpu_ms             = $procCpuMs
        sys_mem_available          = [bool]$sysMem.Available
        sys_kernel_paged_mib       = if ($sysMem.Available) { [Math]::Round($sysMem.KernelPagedMiB, 2) } else { $null }
        sys_kernel_nonpaged_mib    = if ($sysMem.Available) { [Math]::Round($sysMem.KernelNonpagedMiB, 2) } else { $null }
        sys_cache_mib              = if ($sysMem.Available) { [Math]::Round($sysMem.SystemCacheMiB, 2) } else { $null }
        sys_phys_avail_mib         = if ($sysMem.Available) { [Math]::Round($sysMem.PhysicalAvailableMiB, 2) } else { $null }
        pool_tags_available        = [bool]$poolTags.Available
        pool_tags_note             = $poolTags.Note
        pool_tags_prefix           = $PoolTagPrefix
        pool_tags_paged_mib        = if ($poolTags.Available) { [Math]::Round($poolTags.TotalPagedBytes / 1MB, 3) } else { $null }
        pool_tags_nonpaged_mib     = if ($poolTags.Available) { [Math]::Round($poolTags.TotalNonPagedBytes / 1MB, 3) } else { $null }
        pool_tags_count            = @($poolTags.Tags).Count
    }
}

function ConvertTo-ResourceSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$TargetKind, # "user-mode" | "kernel-fsd"
        [Parameter(Mandatory = $true)]$IdleSample,
        [Parameter(Mandatory = $true)]$PostStressSample
    )

    $deltaNonPaged = if ($null -ne $IdleSample.sys_kernel_nonpaged_mib -and $null -ne $PostStressSample.sys_kernel_nonpaged_mib) {
        [Math]::Round($PostStressSample.sys_kernel_nonpaged_mib - $IdleSample.sys_kernel_nonpaged_mib, 2)
    } else { $null }

    $deltaPaged = if ($null -ne $IdleSample.sys_kernel_paged_mib -and $null -ne $PostStressSample.sys_kernel_paged_mib) {
        [Math]::Round($PostStressSample.sys_kernel_paged_mib - $IdleSample.sys_kernel_paged_mib, 2)
    } else { $null }

    $deltaSysCache = if ($null -ne $IdleSample.sys_cache_mib -and $null -ne $PostStressSample.sys_cache_mib) {
        [Math]::Round($PostStressSample.sys_cache_mib - $IdleSample.sys_cache_mib, 2)
    } else { $null }

    $deltaTagNonPaged = if ($null -ne $IdleSample.pool_tags_nonpaged_mib -and $null -ne $PostStressSample.pool_tags_nonpaged_mib) {
        [Math]::Round($PostStressSample.pool_tags_nonpaged_mib - $IdleSample.pool_tags_nonpaged_mib, 3)
    } else { $null }

    $deltaTagPaged = if ($null -ne $IdleSample.pool_tags_paged_mib -and $null -ne $PostStressSample.pool_tags_paged_mib) {
        [Math]::Round($PostStressSample.pool_tags_paged_mib - $IdleSample.pool_tags_paged_mib, 3)
    } else { $null }

    $deltaCpuMs = if ($null -ne $IdleSample.process_cpu_ms -and $null -ne $PostStressSample.process_cpu_ms) {
        [Math]::Round($PostStressSample.process_cpu_ms - $IdleSample.process_cpu_ms, 1)
    } else { $null }

    $boundary = if ($TargetKind -eq "user-mode") {
        "User-mode WinFsp process Working Set / Private Bytes (GetProcessMemoryInfo); excludes Windows OS page cache and WinFsp kernel driver pool overhead."
    } else {
        "Kernel FSD (btrfs.sys) has no standalone user process; system-wide Kernel NonPaged/Paged Pool and OS SystemCache deltas (GetPerformanceInfo) plus best-effort 'btr*' pool-tag query (NtQuerySystemInformation) reflect host kernel pool & Cache Manager usage rather than isolated private bytes."
    }

    return [pscustomobject]@{
        target_kind                  = $TargetKind
        accounting_boundary          = $boundary
        idle_ws_mib                  = $IdleSample.process_ws_mib
        idle_private_mib             = $IdleSample.process_private_mib
        peak_ws_mib                  = $PostStressSample.process_peak_ws_mib
        post_stress_ws_mib           = $PostStressSample.process_ws_mib
        post_stress_private_mib      = $PostStressSample.process_private_mib
        process_cpu_delta_ms         = $deltaCpuMs
        sys_nonpaged_pool_delta_mib  = $deltaNonPaged
        sys_paged_pool_delta_mib     = $deltaPaged
        sys_cache_delta_mib          = $deltaSysCache
        pool_tags_available          = [bool]($IdleSample.pool_tags_available -and $PostStressSample.pool_tags_available)
        pool_tags_nonpaged_delta_mib = $deltaTagNonPaged
        pool_tags_paged_delta_mib    = $deltaTagPaged
        pool_tags_post_nonpaged_mib  = $PostStressSample.pool_tags_nonpaged_mib
        pool_tags_post_paged_mib     = $PostStressSample.pool_tags_paged_mib
        pool_tags_matched_count      = $PostStressSample.pool_tags_count
    }
}

# ---------------------------------------------------------------------------
# 5. Comparison Matrix & Plan Builder (Strict Mode Isolation)
# ---------------------------------------------------------------------------

function New-WinBtrfsComparisonPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("raw-partition", "best-fit")]
        [string[]]$Modes,

        [Parameter(Mandatory = $true)]
        [ValidateSet("winbtrfs", "go", "csharp", "zig")]
        [string[]]$Targets,

        [ValidateSet("crc32c", "blake2")]
        [string]$Checksum = "blake2",

        [ValidateSet("none", "zstd")]
        [string[]]$CompressModes = @("none", "zstd"),

        [ValidateRange(1, 50)]
        [int]$Iterations = 3,

        [int]$PayloadMiB = 256,
        [int]$VolumeSizeMiB = 2048,
        [int]$SmallFiles = 2000,
        [int]$CiStats = 1000,
        [int]$W3WriterThreads = 4,
        [int]$W3ChunksPerWriter = 8,
        [int]$W3ReaderThreads = 2,
        [int]$W3MetaThreads = 4,
        [int]$W3MetaRounds = 100,

        [ValidateSet("default", "hdd", "ssd", "low-mem")]
        [string]$Profile = "ssd",

        [ValidateSet("always", "on-flush")]
        [string]$PostSbSync = "always",

        [ValidateSet("auto", "btrfs-win", "mkbtrfs", "wsl")]
        [string]$RawFormatter = "auto",

        [ValidateSet("physical-drive", "vhdx-gpt")]
        [string]$RawPartitionBackend = "physical-drive",

        [string]$Drive = "S:",
        [switch]$RawVhdxFixed,
        [switch]$SkipColdRemount,
        [switch]$IncludeLinuxSafetyCheck,
        [switch]$ExcludeBenchmarkDriveFromDefender
    )

    if ($PayloadMiB -lt 8 -or ($PayloadMiB % 4) -ne 0) {
        throw "-PayloadMiB must be a multiple of 4 and >= 8 (got $PayloadMiB)."
    }
    $minVolMiB = [Math]::Max(1024, ($PayloadMiB * 4) + 512)
    if ($VolumeSizeMiB -lt $minVolMiB) {
        throw "-VolumeSizeMiB ($VolumeSizeMiB) is too small for -PayloadMiB ($PayloadMiB); require at least $minVolMiB MiB."
    }
    if ($SmallFiles -lt 10) {
        throw "-SmallFiles must be >= 10 (got $SmallFiles)."
    }
    if ($CiStats -lt 1 -or $CiStats -gt $SmallFiles) {
        throw "-CiStats ($CiStats) must be between 1 and -SmallFiles ($SmallFiles)."
    }

    $normDrive = $Drive.Trim().TrimEnd('\').ToUpperInvariant()
    if ($normDrive.Length -eq 1) { $normDrive = "${normDrive}:" }
    if ($normDrive -notmatch '^[A-Z]:$' -or $normDrive -eq 'C:' -or $normDrive -eq 'D:') {
        throw "Refusing unsafe benchmark drive letter '$Drive' (must be non-C:/non-D:, e.g. S:)."
    }

    # Deduplicate while preserving order
    $uniqModes = New-Object 'System.Collections.Generic.List[string]'
    foreach ($m in $Modes) { if (-not $uniqModes.Contains($m)) { $uniqModes.Add($m) } }

    $uniqTargets = New-Object 'System.Collections.Generic.List[string]'
    foreach ($t in $Targets) { if (-not $uniqTargets.Contains($t)) { $uniqTargets.Add($t) } }

    $uniqCompress = New-Object 'System.Collections.Generic.List[string]'
    foreach ($c in $CompressModes) { if (-not $uniqCompress.Contains($c)) { $uniqCompress.Add($c) } }

    $modePlans = [ordered]@{}
    $totalRuns = 0

    foreach ($mode in $uniqModes) {
        $cases = New-Object 'System.Collections.Generic.List[object]'
        foreach ($target in $uniqTargets) {
            $isKernel = ($target -eq "winbtrfs")
            $storageShape = if ($mode -eq "raw-partition") {
                if ($isKernel) {
                    "windows-vhdx-gpt-partition -> btrfs.sys native mount"
                } elseif ($RawPartitionBackend -eq "physical-drive") {
                    "windows-vhdx-gpt-partition -> btrfs-win -part 1 \\.\PhysicalDriveN"
                } else {
                    "gpt-partitioned-vhdx -> btrfs-win -part 1 <vhdx>"
                }
            } else {
                if ($isKernel) {
                    "windows-vhdx-gpt-partition -> btrfs.sys native mount (best-fit)"
                } else {
                    "native-dynamic-vhdx -> btrfs-win mount <vhdx> (best-fit)"
                }
            }

            foreach ($comp in $uniqCompress) {
                $workloads = New-Object 'System.Collections.Generic.List[string]'
                $workloads.Add("W1_incompressible_seq_write_direct_cold_warm_read")
                $workloads.Add("W2_compressible_text_write_ratio_direct_cold_warm_read")
                $workloads.Add("W3_mixed_rw_meta_contention_p50_p99")
                $workloads.Add("W4_small_files_and_ci_stat")
                if ($IncludeLinuxSafetyCheck) {
                    $workloads.Add("W5_linux618_alternating_rw_and_btrfs_check_csum")
                }

                $cases.Add([pscustomobject]@{
                    mode                  = $mode
                    target                = $target
                    target_kind           = if ($isKernel) { "kernel-fsd" } else { "user-mode" }
                    storage_shape         = $storageShape
                    checksum              = $Checksum
                    compression           = $comp
                    iterations            = $Iterations
                    cold_remount_enabled  = (-not [bool]$SkipColdRemount)
                    workloads             = @($workloads.ToArray())
                    btrfs_win_profile     = if ($isKernel) { $null } else { $Profile }
                    btrfs_win_post_sb_sync = if ($isKernel) { $null } else { $PostSbSync }
                })
                $totalRuns += $Iterations
            }
        }

        $modeDesc = if ($mode -eq "raw-partition") {
            "Same-shape raw GPT partition control: identical Windows-attached VHDX GPT partition layout formatted with matching Btrfs features & checksum, comparing WinBtrfs native driver vs btrfs-win -part raw partition mount."
        } else {
            "Best-fit deployment control: each project in its natural Windows deployment shape (btrfs-win native dynamic VHDX container vs WinBtrfs native partition mount). Never averaged with raw-partition."
        }

        $modePlans[$mode] = [pscustomobject]@{
            mode        = $mode
            description = $modeDesc
            isolated    = $true
            cases       = @($cases.ToArray())
        }
    }

    return [pscustomobject]@{
        schema_version   = "1.0"
        drive            = $normDrive
        modes            = @($uniqModes.ToArray())
        targets          = @($uniqTargets.ToArray())
        checksum         = $Checksum
        compress_modes   = @($uniqCompress.ToArray())
        iterations       = $Iterations
        payload_mib      = $PayloadMiB
        volume_size_mib  = $VolumeSizeMiB
        raw_vhdx_type    = if ($RawVhdxFixed) { "fixed" } else { "expandable" }
        raw_formatter    = $RawFormatter
        raw_part_backend = $RawPartitionBackend
        small_files      = $SmallFiles
        ci_stats         = $CiStats
        w3_config        = [pscustomobject]@{
            writer_threads     = $W3WriterThreads
            chunks_per_writer  = $W3ChunksPerWriter
            reader_threads     = $W3ReaderThreads
            meta_threads       = $W3MetaThreads
            meta_rounds        = $W3MetaRounds
        }
        btrfs_win_tuning = [pscustomobject]@{
            profile      = $Profile
            post_sb_sync = $PostSbSync
        }
        cold_remount_enabled              = (-not [bool]$SkipColdRemount)
        include_linux_safety_check        = [bool]$IncludeLinuxSafetyCheck
        defender_exclusion_opt_in         = [bool]$ExcludeBenchmarkDriveFromDefender
        cross_mode_aggregation_forbidden  = $true
        total_case_iterations             = $totalRuns
        mode_plans                        = [pscustomobject]$modePlans
    }
}

# ---------------------------------------------------------------------------
# 6. Case Iteration Aggregator (Produces P50/P99/Mean/Min/Max per Case)
# ---------------------------------------------------------------------------

function Measure-ComparisonCaseIterations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]]$IterationRecords
    )

    $metricKeys = @(
        "w1_buffered_write_mibs",
        "w1_sync_write_mibs",
        "w1_direct_read_mibs",
        "w1_cold_read_mibs",
        "w1_warm_read_mibs",
        "w2_buffered_write_mibs",
        "w2_sync_write_mibs",
        "w2_direct_read_mibs",
        "w2_cold_read_mibs",
        "w2_warm_read_mibs",
        "w2_compress_ratio",
        "w3_write_mibs",
        "w3_read_mibs",
        "w3_meta_p50_ms",
        "w3_meta_p99_ms",
        "w3_meta_max_ms",
        "w4_small_files_sec",
        "w4_small_files_fps",
        "w4_ci_stat_ms",
        "mount_ms",
        "unmount_ms"
    )

    $summary = [ordered]@{}
    foreach ($k in $metricKeys) {
        $vals = New-Object 'System.Collections.Generic.List[double]'
        foreach ($rec in $IterationRecords) {
            if ($null -ne $rec -and $null -ne $rec.PSObject.Properties[$k] -and $null -ne $rec.$k) {
                try {
                    [void]$vals.Add([double]$rec.$k)
                } catch {}
            }
        }
        $decimals = if ($k -match '_ms$|_ratio$|_sec$') { 2 } else { 1 }
        $summary[$k] = Get-SampleStats -Values ($vals.ToArray()) -Decimals $decimals
    }

    # Aggregate resource observations (preserve user-mode vs kernel-fsd boundary)
    $resKeys = @(
        "idle_ws_mib",
        "idle_private_mib",
        "peak_ws_mib",
        "post_stress_ws_mib",
        "post_stress_private_mib",
        "process_cpu_delta_ms",
        "sys_nonpaged_pool_delta_mib",
        "sys_paged_pool_delta_mib",
        "sys_cache_delta_mib",
        "pool_tags_nonpaged_delta_mib",
        "pool_tags_paged_delta_mib"
    )
    $resSummary = [ordered]@{}
    foreach ($rk in $resKeys) {
        $vals = New-Object 'System.Collections.Generic.List[double]'
        foreach ($rec in $IterationRecords) {
            if ($null -ne $rec -and $null -ne $rec.PSObject.Properties["resources"] -and $null -ne $rec.resources) {
                $rObj = $rec.resources
                if ($null -ne $rObj.PSObject.Properties[$rk] -and $null -ne $rObj.$rk) {
                    try { [void]$vals.Add([double]$rObj.$rk) } catch {}
                }
            }
        }
        $resSummary[$rk] = Get-SampleStats -Values ($vals.ToArray()) -Decimals 2
    }

    $allShaOk = $true
    $allCiOk = $true
    $errorCount = 0
    foreach ($rec in $IterationRecords) {
        if ($null -ne $rec.PSObject.Properties["w1_sha_ok"] -and $rec.w1_sha_ok -eq $false) { $allShaOk = $false }
        if ($null -ne $rec.PSObject.Properties["w2_sha_ok"] -and $rec.w2_sha_ok -eq $false) { $allShaOk = $false }
        if ($null -ne $rec.PSObject.Properties["w3_read_sha_ok"] -and $rec.w3_read_sha_ok -eq $false) { $allShaOk = $false }
        if ($null -ne $rec.PSObject.Properties["w4_ci_ok"] -and $rec.w4_ci_ok -eq $false) { $allCiOk = $false }
        if ($null -ne $rec.PSObject.Properties["errors"] -and $null -ne $rec.errors) {
            $errorCount += @($rec.errors).Count
        }
    }

    return [pscustomobject]@{
        iterations  = @($IterationRecords).Count
        all_sha_ok  = $allShaOk
        all_ci_ok   = $allCiOk
        error_count = $errorCount
        metrics     = [pscustomobject]$summary
        resources   = [pscustomobject]$resSummary
    }
}

# ---------------------------------------------------------------------------
# 7. Markdown Report Renderer (Ready to Backfill docs/vs-winbtrfs*.md §7)
# ---------------------------------------------------------------------------

function Format-StatCell {
    param(
        $StatObj,
        [int]$Decimals = 1,
        [string]$Suffix = "",
        [switch]$ShowP99
    )
    if ($null -eq $StatObj) { return "N/A" }
    $p50Prop = $StatObj.PSObject.Properties["p50"]
    if ($null -eq $p50Prop -or $null -eq $p50Prop.Value) { return "N/A" }

    $fmt = "N" + $Decimals
    $p50Str = ([double]$p50Prop.Value).ToString($fmt, [System.Globalization.CultureInfo]::InvariantCulture)
    $cnt = if ($null -ne $StatObj.PSObject.Properties["count"]) { [int]$StatObj.count } else { 1 }

    if ($ShowP99 -and $cnt -gt 1 -and $null -ne $StatObj.PSObject.Properties["p99"] -and $null -ne $StatObj.p99) {
        $p99Str = ([double]$StatObj.p99).ToString($fmt, [System.Globalization.CultureInfo]::InvariantCulture)
        return ("{0}{1} (P99 {2}{1})" -f $p50Str, $Suffix, $p99Str)
    }
    return ("{0}{1}" -f $p50Str, $Suffix)
}

function Format-PairCell {
    param(
        $StatA,
        $StatB,
        [int]$DecimalsA = 1,
        [int]$DecimalsB = 1
    )
    $a = Format-StatCell -StatObj $StatA -Decimals $DecimalsA
    $b = Format-StatCell -StatObj $StatB -Decimals $DecimalsB
    return ("{0} / {1}" -f $a, $b)
}

function Get-TargetDisplayName {
    param([string]$Target, [string]$Lang = "en")
    switch ($Target) {
        "winbtrfs" { return 'WinBtrfs (`btrfs.sys`)' }
        "go"       { return '`btrfs-win` Go' }
        "csharp"   { return '`btrfs-win` C# NativeAOT' }
        "zig"      { return '`btrfs-win` Zig' }
        default    { return $Target }
    }
}

function Get-PropSafe {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    if (($Default -is [string]) -and ($p.Value -is [string]) -and [string]::IsNullOrWhiteSpace($p.Value)) {
        return $Default
    }
    return $p.Value
}

function Render-ComparisonLanguageSection {
    param(
        [Parameter(Mandatory = $true)]$Report,
        [Parameter(Mandatory = $true)][ValidateSet("zh", "en")][string]$Lang,
        [switch]$ShowIterationP99
    )

    $sb = New-Object System.Text.StringBuilder
    $envObj = Get-PropSafe $Report "environment"
    $hostObj = Get-PropSafe $envObj "host"
    $winbtrfsObj = Get-PropSafe $envObj "winbtrfs"
    $winfspObj = Get-PropSafe $envObj "winfsp"
    $defObj = Get-PropSafe $envObj "defender"
    $wslObj = Get-PropSafe $envObj "wsl2"
    $planObj = Get-PropSafe $Report "plan"
    $modesObj = Get-PropSafe $Report "modes"

    $runId = Get-PropSafe $Report "run_id" "unknown"
    $finishedUtc = Get-PropSafe $Report "finished_utc" (Get-PropSafe $Report "generated_utc" "")
    $checksum = Get-PropSafe $planObj "checksum" "unknown"
    $iterations = Get-PropSafe $planObj "iterations" 1
    $payloadMiB = Get-PropSafe $planObj "payload_mib" 256
    $smallFiles = Get-PropSafe $planObj "small_files" 2000
    $ciStats = Get-PropSafe $planObj "ci_stats" 1000
    $postSbSync = Get-PropSafe (Get-PropSafe $planObj "btrfs_win_tuning") "post_sb_sync" "always"
    $profileName = Get-PropSafe (Get-PropSafe $planObj "btrfs_win_tuning") "profile" "ssd"
    $defRtp = Get-PropSafe $defObj "realtime_protection_enabled" "unknown"
    $defOptIn = Get-PropSafe $envObj "defender_bench_excluded" $false
    $defVerified = Get-PropSafe $envObj "defender_exclusions_restored_verified" $null

    if ($Lang -eq "zh") {
        [void]$sb.AppendLine('### 同机公平对跑实测报告（`btrfs-win` vs `WinBtrfs`）')
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("> **运行标识**：``$runId`` · **生成时间 (UTC)**：``$finishedUtc`` · **吞吐口径**：二进制 ``MiB/s``（``2^20 B/s``） · **校验和**：``$checksum`` · **每项重复次数**：``$iterations``（主表展示中位数 P50，多轮同时输出 P99 离散表）")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("#### 1. 宿主机指纹与受控变量")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("| 项目 | 记录值 |")
        [void]$sb.AppendLine("| --- | --- |")
        [void]$sb.AppendLine("| 操作系统 | $(Get-PropSafe $hostObj 'os_caption' 'N/A') (Build $(Get-PropSafe $hostObj 'os_build' 'N/A')) |")
        [void]$sb.AppendLine("| CPU / 内存 | $(Get-PropSafe $hostObj 'cpu_name' 'N/A') ($(Get-PropSafe $hostObj 'cpu_cores' '?')C/$(Get-PropSafe $hostObj 'cpu_logical' '?')T) / $(Get-PropSafe $hostObj 'memory_total_gib' '?') GiB |")
        [void]$sb.AppendLine("| WinBtrfs 驱动 | status=$(Get-PropSafe $winbtrfsObj 'service_status' 'N/A'), version=$(Get-PropSafe $winbtrfsObj 'driver_version' 'N/A'), sig=$(Get-PropSafe $winbtrfsObj 'signature_status' 'N/A') |")
        [void]$sb.AppendLine("| WinFsp 版本 | $(Get-PropSafe $winfspObj 'file_version' 'N/A') (launcher=$(Get-PropSafe $winfspObj 'launcher_status' 'N/A')) |")
        [void]$sb.AppendLine("| Windows Defender | RTP=``$defRtp``, 基准临时排除 opt-in=``$defOptIn``, 卸载后复读验证=``$(if ($null -eq $defVerified) { 'N/A (未启用)' } else { $defVerified })`` |")
        [void]$sb.AppendLine("| WSL2 Linux Oracle | distro=``$(Get-PropSafe $wslObj 'distro' 'N/A')``, kernel=``$(Get-PropSafe $wslObj 'kernel_release' 'N/A')``, ``$(Get-PropSafe $wslObj 'btrfs_progs_version' 'unavailable')`` |")
        [void]$sb.AppendLine("| 负载与持久性参数 | 顺序载荷 ``${payloadMiB} MiB``，小文件 ``$smallFiles`` + 大小写不敏感 Stat ``$ciStats``，``btrfs-win`` ``-profile $profileName -post-sb-sync $postSbSync`` |")
        [void]$sb.AppendLine("")
    } else {
        [void]$sb.AppendLine('### Same-Host Fair Head-to-Head Benchmark Report (`btrfs-win` vs `WinBtrfs`)')
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("> **Run ID**: ``$runId`` · **Generated (UTC)**: ``$finishedUtc`` · **Throughput Unit**: binary ``MiB/s`` (``2^20 B/s``) · **Checksum**: ``$checksum`` · **Iterations per Case**: ``$iterations`` (main tables report median P50; multi-iteration runs also include P99 dispersion)")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("#### 1. Host Fingerprint & Controlled Variables")
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("| Item | Recorded Value |")
        [void]$sb.AppendLine("| --- | --- |")
        [void]$sb.AppendLine("| Operating System | $(Get-PropSafe $hostObj 'os_caption' 'N/A') (Build $(Get-PropSafe $hostObj 'os_build' 'N/A')) |")
        [void]$sb.AppendLine("| CPU / Memory | $(Get-PropSafe $hostObj 'cpu_name' 'N/A') ($(Get-PropSafe $hostObj 'cpu_cores' '?')C/$(Get-PropSafe $hostObj 'cpu_logical' '?')T) / $(Get-PropSafe $hostObj 'memory_total_gib' '?') GiB |")
        [void]$sb.AppendLine("| WinBtrfs Driver | status=$(Get-PropSafe $winbtrfsObj 'service_status' 'N/A'), version=$(Get-PropSafe $winbtrfsObj 'driver_version' 'N/A'), sig=$(Get-PropSafe $winbtrfsObj 'signature_status' 'N/A') |")
        [void]$sb.AppendLine("| WinFsp Version | $(Get-PropSafe $winfspObj 'file_version' 'N/A') (launcher=$(Get-PropSafe $winfspObj 'launcher_status' 'N/A')) |")
        [void]$sb.AppendLine("| Windows Defender | RTP=``$defRtp``, opt-in temp exclusion=``$defOptIn``, restore verified=``$(if ($null -eq $defVerified) { 'N/A (not enabled)' } else { $defVerified })`` |")
        [void]$sb.AppendLine("| WSL2 Linux Oracle | distro=``$(Get-PropSafe $wslObj 'distro' 'N/A')``, kernel=``$(Get-PropSafe $wslObj 'kernel_release' 'N/A')``, ``$(Get-PropSafe $wslObj 'btrfs_progs_version' 'unavailable')`` |")
        [void]$sb.AppendLine("| Workload & Durability | Sequential payload ``${payloadMiB} MiB``, small files ``$smallFiles`` + CI Stat ``$ciStats``, ``btrfs-win`` ``-profile $profileName -post-sb-sync $postSbSync`` |")
        [void]$sb.AppendLine("")
    }

    # Strictly separate mode sections (NEVER merged!)
    $modeOrder = @("raw-partition", "best-fit")
    $secIdx = 2
    foreach ($modeKey in $modeOrder) {
        $modeData = Get-PropSafe $modesObj $modeKey
        if ($null -eq $modeData) { continue }
        $cases = @(Get-PropSafe $modeData "cases" @())

        if ($Lang -eq "zh") {
            $modeTitle = if ($modeKey -eq "raw-partition") {
                "#### ${secIdx}. 形态 A：``raw-partition``（同形态裸分区对照）"
            } else {
                "#### ${secIdx}. 形态 B：``best-fit``（各自最佳部署形态对照）"
            }
            $modeNote = if ($modeKey -eq "raw-partition") {
                "> 严格同构对照：相同 Windows 挂载的 VHDX GPT 分区，``WinBtrfs`` 原生挂载 vs ``btrfs-win -part`` 原始分区挂载；**不与 ``best-fit`` 混算**。"
            } else {
                "> 各自最佳部署形态：``btrfs-win`` 原生动态 VHDX 容器 vs ``WinBtrfs`` 原生分区挂载；**不与 ``raw-partition`` 混算**。"
            }
        } else {
            $modeTitle = if ($modeKey -eq "raw-partition") {
                "#### ${secIdx}. Mode A: ``raw-partition`` (Same-Shape Raw GPT Partition Control)"
            } else {
                "#### ${secIdx}. Mode B: ``best-fit`` (Each Project's Natural Best Deployment Shape)"
            }
            $modeNote = if ($modeKey -eq "raw-partition") {
                "> Strict apples-to-apples block layer: identical Windows-attached VHDX GPT partition mounted natively by ``WinBtrfs`` vs ``btrfs-win -part`` raw partition mount. **Never averaged with ``best-fit``.**"
            } else {
                "> Natural deployment shapes: ``btrfs-win`` native dynamic VHDX container vs ``WinBtrfs`` native partition mount. **Never averaged with ``raw-partition``.**"
            }
        }
        $secIdx++

        [void]$sb.AppendLine($modeTitle)
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine($modeNote)
        [void]$sb.AppendLine("")

        if ($cases.Count -eq 0) {
            $emptyModeMsg = if ($Lang -eq "zh") { "_本次未采集该形态的实测结果。_" } else { "_No results recorded for this mode in this run._" }
            [void]$sb.AppendLine($emptyModeMsg)
            [void]$sb.AppendLine("")
            continue
        }

        if ($Lang -eq "zh") {
            [void]$sb.AppendLine("| 目标 | 压缩 | W1 不可压缩 缓存写 / 同步写 (MiB/s) | W1 直读 / 冷读 / 热读 (MiB/s) | W2 可压缩 同步写 / 直读 / 压缩比 | W3 混合写 / 混合读 (MiB/s) | W3 元数据 P50 / P99 / Max (ms) | W4 小文件 (f/s) / CI-Stat (ms) | 校验 |")
        } else {
            [void]$sb.AppendLine("| Target | Compress | W1 Incomp Buf / Sync Write (MiB/s) | W1 Direct / Cold / Warm Read (MiB/s) | W2 Comp Sync / Direct / Ratio | W3 Mixed W / R (MiB/s) | W3 Meta P50 / P99 / Max (ms) | W4 Small (f/s) / CI-Stat (ms) | Verify |")
        }
        [void]$sb.AppendLine("| --- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |")

        foreach ($c in $cases) {
            $tName = Get-TargetDisplayName -Target (Get-PropSafe $c "target" "unknown") -Lang $Lang
            $comp = Get-PropSafe $c "compression" "none"
            $status = Get-PropSafe $c "status" "completed"
            $agg = Get-PropSafe $c "summary"

            if ($status -ne "completed" -or $null -eq $agg) {
                $reason = Get-PropSafe $c "skip_reason" (Get-PropSafe $c "error" $status)
                [void]$sb.AppendLine("| $tName | ``$comp`` | _${status}_ | _${reason}_ | — | — | — | — | — |")
                continue
            }

            $m = Get-PropSafe $agg "metrics"
            $w1Wr = Format-PairCell -StatA (Get-PropSafe $m "w1_buffered_write_mibs") -StatB (Get-PropSafe $m "w1_sync_write_mibs")
            $w1Rd = "{0} / {1} / {2}" -f `
                (Format-StatCell (Get-PropSafe $m "w1_direct_read_mibs") 1),
                (Format-StatCell (Get-PropSafe $m "w1_cold_read_mibs") 1),
                (Format-StatCell (Get-PropSafe $m "w1_warm_read_mibs") 1)
            $w2Cell = "{0} / {1} / {2}" -f `
                (Format-StatCell (Get-PropSafe $m "w2_sync_write_mibs") 1),
                (Format-StatCell (Get-PropSafe $m "w2_direct_read_mibs") 1),
                (Format-StatCell (Get-PropSafe $m "w2_compress_ratio") 2 "x")
            $w3Rw = Format-PairCell -StatA (Get-PropSafe $m "w3_write_mibs") -StatB (Get-PropSafe $m "w3_read_mibs")
            $w3Meta = "{0} / {1} / {2}" -f `
                (Format-StatCell (Get-PropSafe $m "w3_meta_p50_ms") 2),
                (Format-StatCell (Get-PropSafe $m "w3_meta_p99_ms") 2),
                (Format-StatCell (Get-PropSafe $m "w3_meta_max_ms") 2)
            $w4Cell = Format-PairCell -StatA (Get-PropSafe $m "w4_small_files_fps") -StatB (Get-PropSafe $m "w4_ci_stat_ms") -DecimalsA 1 -DecimalsB 1
            $okMark = if ((Get-PropSafe $agg "all_sha_ok" $false) -and (Get-PropSafe $agg "all_ci_ok" $false) -and ((Get-PropSafe $agg "error_count" 0) -eq 0)) { "PASS" } else { "FAIL" }

            [void]$sb.AppendLine("| $tName | ``$comp`` | $w1Wr | $w1Rd | $w2Cell | $w3Rw | $w3Meta | $w4Cell | $okMark |")
        }
        [void]$sb.AppendLine("")

        # Multi-iteration P50 / P99 dispersion sub-table when requested or iterations > 1
        $hasMultiIter = $false
        foreach ($c in $cases) {
            $agg = Get-PropSafe $c "summary"
            if ($null -ne $agg -and [int](Get-PropSafe $agg "iterations" 0) -gt 1) {
                $hasMultiIter = $true
                break
            }
        }
        if ($ShowIterationP99 -or $hasMultiIter) {
            if ($Lang -eq "zh") {
                [void]$sb.AppendLine("**多轮重复分位统计（${modeKey}，P50 / P99）：**")
                [void]$sb.AppendLine("")
                [void]$sb.AppendLine("| 目标 | 压缩 | 轮次 | W1 同步写 (MiB/s) | W1 直读 (MiB/s) | W2 同步写 (MiB/s) | W3 元数据 P99 (ms) | W4 小文件 (f/s) |")
            } else {
                [void]$sb.AppendLine("**Multi-Iteration Dispersion (${modeKey}, P50 / P99):**")
                [void]$sb.AppendLine("")
                [void]$sb.AppendLine("| Target | Compress | Runs | W1 Sync Write (MiB/s) | W1 Direct Read (MiB/s) | W2 Sync Write (MiB/s) | W3 Meta P99 (ms) | W4 Small Files (f/s) |")
            }
            [void]$sb.AppendLine("| --- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |")
            foreach ($c in $cases) {
                $tName = Get-TargetDisplayName -Target (Get-PropSafe $c "target" "unknown") -Lang $Lang
                $comp = Get-PropSafe $c "compression" "none"
                $status = Get-PropSafe $c "status" "completed"
                $agg = Get-PropSafe $c "summary"
                if ($status -ne "completed" -or $null -eq $agg) { continue }
                $m = Get-PropSafe $agg "metrics"
                $nRuns = Get-PropSafe $agg "iterations" 1
                [void]$sb.AppendLine("| $tName | ``$comp`` | $nRuns | $(Format-StatCell (Get-PropSafe $m 'w1_sync_write_mibs') 1 '' -ShowP99) | $(Format-StatCell (Get-PropSafe $m 'w1_direct_read_mibs') 1 '' -ShowP99) | $(Format-StatCell (Get-PropSafe $m 'w2_sync_write_mibs') 1 '' -ShowP99) | $(Format-StatCell (Get-PropSafe $m 'w3_meta_p99_ms') 2 '' -ShowP99) | $(Format-StatCell (Get-PropSafe $m 'w4_small_files_fps') 1 '' -ShowP99) |")
            }
            [void]$sb.AppendLine("")
        }

        # Resource accounting sub-table with explicit user vs kernel boundary
        if ($Lang -eq "zh") {
            [void]$sb.AppendLine("**资源占用（${modeKey}，口径边界分列）：**")
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine('| 目标 | 压缩 | 口径类型 | 用户态空闲 / 峰值 WS / 私有内存 (MiB) | 系统非分页池 / 分页池 / SystemCache 增量 (MiB) | `btr*` 池标签非分页 / 分页增量 (MiB) |')
        } else {
            [void]$sb.AppendLine("**Resource Footprint (${modeKey}, explicit accounting boundaries):**")
            [void]$sb.AppendLine("")
            [void]$sb.AppendLine('| Target | Compress | Scope | User Idle / Peak WS / Private (MiB) | Sys NonPaged / Paged / Cache Delta (MiB) | `btr*` Pool Tag NonPaged / Paged Delta (MiB) |')
        }
        [void]$sb.AppendLine("| --- | :---: | :---: | ---: | ---: | ---: |")

        foreach ($c in $cases) {
            $tName = Get-TargetDisplayName -Target (Get-PropSafe $c "target" "unknown") -Lang $Lang
            $comp = Get-PropSafe $c "compression" "none"
            $status = Get-PropSafe $c "status" "completed"
            $tKind = Get-PropSafe $c "target_kind" "user-mode"
            $agg = Get-PropSafe $c "summary"
            if ($status -ne "completed" -or $null -eq $agg) { continue }
            $r = Get-PropSafe $agg "resources"
            $userCell = if ($tKind -eq "user-mode") {
                "{0} / {1} / {2}" -f `
                    (Format-StatCell (Get-PropSafe $r "idle_ws_mib") 1),
                    (Format-StatCell (Get-PropSafe $r "peak_ws_mib") 1),
                    (Format-StatCell (Get-PropSafe $r "post_stress_private_mib") 1)
            } else {
                if ($Lang -eq "zh") { "N/A（内核驱动）" } else { "N/A (kernel driver)" }
            }
            $sysPoolCell = "{0} / {1} / {2}" -f `
                (Format-StatCell (Get-PropSafe $r "sys_nonpaged_pool_delta_mib") 2),
                (Format-StatCell (Get-PropSafe $r "sys_paged_pool_delta_mib") 2),
                (Format-StatCell (Get-PropSafe $r "sys_cache_delta_mib") 2)
            $tagCell = "{0} / {1}" -f `
                (Format-StatCell (Get-PropSafe $r "pool_tags_nonpaged_delta_mib") 3),
                (Format-StatCell (Get-PropSafe $r "pool_tags_paged_delta_mib") 3)
            [void]$sb.AppendLine("| $tName | ``$comp`` | ``$tKind`` | $userCell | $sysPoolCell | $tagCell |")
        }
        [void]$sb.AppendLine("")
    }

    # Linux 6.18 Safety Validation Matrix
    $safetyList = @(Get-PropSafe $Report "safety_validation" @())
    if ($Lang -eq "zh") {
        [void]$sb.AppendLine("#### ${secIdx}. 跨 Linux 6.18 交替读写与 ``btrfs check --readonly --check-data-csum`` 安全性验证")
        [void]$sb.AppendLine("")
    } else {
        [void]$sb.AppendLine("#### ${secIdx}. Cross-Linux 6.18 Alternating Read/Write & ``btrfs check --readonly --check-data-csum`` Safety Validation")
        [void]$sb.AppendLine("")
    }

    if ($safetyList.Count -eq 0) {
        $emptySafetyMsg = if ($Lang -eq "zh") { '_本次未启用 `-IncludeLinuxSafetyCheck` 阶段。_' } else { '_`-IncludeLinuxSafetyCheck` stage was not enabled for this run._' }
        [void]$sb.AppendLine($emptySafetyMsg)
        [void]$sb.AppendLine("")
    } else {
        if ($Lang -eq "zh") {
            [void]$sb.AppendLine('| 形态 | 目标 | 压测后 Linux `btrfs check` | Linux 写入 -> Windows 读回 SHA-256 | Windows 二次写入 -> 最终 `btrfs check` | 离线 `btrfs-win check -data` | 结论 |')
        } else {
            [void]$sb.AppendLine('| Mode | Target | Post-Bench Linux `btrfs check` | Linux Write -> Windows Read SHA-256 | Windows 2nd Write -> Final `btrfs check` | Offline `btrfs-win check -data` | Result |')
        }
        [void]$sb.AppendLine("| --- | --- | :---: | :---: | :---: | :---: | :---: |")
        foreach ($sv in $safetyList) {
            $m = Get-PropSafe $sv "mode" "N/A"
            $t = Get-TargetDisplayName -Target (Get-PropSafe $sv "target" "N/A") -Lang $Lang
            $c1 = if (Get-PropSafe $sv "post_bench_linux_check_ok" $false) { "PASS" } else { "FAIL" }
            $c2 = if (Get-PropSafe $sv "linux_to_windows_sha_ok" $false) { "PASS" } else { "FAIL" }
            $c3 = if (Get-PropSafe $sv "final_linux_check_ok" $false) { "PASS" } else { "FAIL" }
            $c4 = if ($null -eq (Get-PropSafe $sv "offline_btrfs_win_check_ok" $null)) { "N/A" } elseif (Get-PropSafe $sv "offline_btrfs_win_check_ok" $false) { "PASS" } else { "FAIL" }
            $ov = if (Get-PropSafe $sv "overall_ok" $false) { "PASS" } else { "FAIL" }
            [void]$sb.AppendLine("| ``$m`` | $t | $c1 | $c2 | $c3 | $c4 | **$ov** |")
        }
        [void]$sb.AppendLine("")
    }

    # Methodology & boundary footnote
    if ($Lang -eq "zh") {
        [void]$sb.AppendLine("> **方法学与口径说明**：(1) 所有吞吐均为二进制 ``MiB/s``（``1,048,576 B/s``），期望 SHA-256 均在计时窗外预计算，直读/缓存读计时器仅包裹 Win32 ``ReadFile`` 系统调用；(2) ``raw-partition`` 与 ``best-fit`` 为独立对照维度，绝不跨形态混算；(3) 用户态进程 Working Set/Private Bytes 不包含 Windows 系统页缓存与 WinFsp 内核开销，内核 FSD 池增量为宿主机级可观测值而非隔离私有字节，二者对比需连同 ``SystemCache`` 一并解读；(4) 本脚本默认不修改 Windows Defender 排除列表，仅在显式开启 ``-ExcludeBenchmarkDriveFromDefender`` 时临时添加并在 ``finally`` 中复读验证移除。")
    } else {
        [void]$sb.AppendLine("> **Methodology & Boundary Notes**: (1) All throughput figures use binary ``MiB/s`` (``1,048,576 B/s``); expected SHA-256 hashes are pre-computed outside timed windows, and direct/cached read timers strictly wrap Win32 ``ReadFile`` calls; (2) ``raw-partition`` and ``best-fit`` are strictly separated and never cross-averaged; (3) user-mode Working Set/Private Bytes exclude Windows OS page cache and WinFsp kernel overhead, whereas kernel FSD pool deltas reflect host-wide nonpaged/paged pool and ``SystemCache`` changes rather than isolated private bytes; (4) Windows Defender exclusions are never modified by default and are only applied temporarily when ``-ExcludeBenchmarkDriveFromDefender`` is explicitly opted in, then removed and re-read verified in ``finally``.")
    }

    return ($sb.ToString().Replace("`r`n", "`n").TrimEnd() + "`n")
}

function ConvertTo-WinBtrfsComparisonMarkdown {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Report,
        [ValidateSet("zh", "en", "both")]
        [string]$Language = "both",
        [switch]$ShowIterationP99
    )

    if ($Language -eq "zh") {
        return Render-ComparisonLanguageSection -Report $Report -Lang "zh" -ShowIterationP99:$ShowIterationP99
    }
    if ($Language -eq "en") {
        return Render-ComparisonLanguageSection -Report $Report -Lang "en" -ShowIterationP99:$ShowIterationP99
    }

    $zh = Render-ComparisonLanguageSection -Report $Report -Lang "zh" -ShowIterationP99:$ShowIterationP99
    $en = Render-ComparisonLanguageSection -Report $Report -Lang "en" -ShowIterationP99:$ShowIterationP99
    return ($zh + "`n---`n`n" + $en)
}

Export-ModuleMember -Function @(
    'Get-PercentileValue',
    'Get-SampleStats',
    'Test-IsAdministrator',
    'Get-WinBtrfsStatus',
    'Get-WinFspStatus',
    'Get-DefenderStatusSnapshot',
    'Convert-WindowsPathToWslPath',
    'Get-WslBtrfsStatus',
    'Get-BtrfsWinEngineInventory',
    'Get-ComparisonHostFingerprint',
    'Get-ComparisonPreflight',
    'Enter-OptInDefenderExclusions',
    'Exit-OptInDefenderExclusionsAndVerify',
    'Get-ResourceSample',
    'ConvertTo-ResourceSummary',
    'New-WinBtrfsComparisonPlan',
    'Measure-ComparisonCaseIterations',
    'ConvertTo-WinBtrfsComparisonMarkdown'
)
