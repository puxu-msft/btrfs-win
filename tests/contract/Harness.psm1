Set-StrictMode -Version Latest

if (-not ('BtrfsContractNative' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Threading;

public sealed class BtrfsDirectReadResult
{
    public double MiBPerSec;
    public string Sha256Hex;
    public long BytesRead;
}

public sealed class BtrfsSeqWriteResult
{
    public double BufferedMiBPerSec;
    public double SyncMiBPerSec;
    public string Sha256Hex;
    public long BytesWritten;
}

public sealed class BtrfsW3SlowRound
{
    public int ThreadId;
    public int Round;
    public double TotalMs;
    public double CreateWriteMs;
    public double StatMs;
    public double MoveMs;
    public double DeleteMs;
}

public sealed class BtrfsW3StepPercentile
{
    public double CreateWriteMs;
    public double StatMs;
    public double MoveMs;
    public double DeleteMs;
}

public sealed class BtrfsW3Result
{
    public double Write4TMiBPerSec;
    public int MetaRounds;
    public double MetaP50Ms;
    public double MetaP99Ms;
    public double MetaMaxMs;
    public BtrfsW3StepPercentile StepP99Ms;
    public BtrfsW3StepPercentile StepMaxMs;
    public BtrfsW3SlowRound[] SlowRounds;
    public string[] Errors;
}

public sealed class BtrfsW4Result
{
    public double SmallFilesSec;
    public double SmallFilesPerSec;
    public double CiStatMs;
    public bool CiOk;
}

public sealed class BtrfsProcMemMiB
{
    public double WorkingSetMiB;
    public double PeakWorkingSetMiB;
    public double PrivateMiB;
}

public static class BtrfsContractNative
{
    private const uint GENERIC_READ = 0x80000000;
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint FILE_SHARE_READ = 0x00000001;
    private const uint FILE_SHARE_WRITE = 0x00000002;
    private const uint FILE_SHARE_DELETE = 0x00000004;
    private const uint CREATE_ALWAYS = 2;
    private const uint OPEN_EXISTING = 3;
    private const uint OPEN_ALWAYS = 4;
    private const uint FILE_ATTRIBUTE_NORMAL = 0x80;
    private const uint FILE_FLAG_NO_BUFFERING = 0x20000000;
    private const uint INVALID_FILE_ATTRIBUTES = 0xFFFFFFFF;
    private const uint MEM_COMMIT_RESERVE = 0x3000;
    private const uint MEM_RELEASE = 0x8000;
    private const uint PAGE_READWRITE = 0x04;
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint PROCESS_VM_READ = 0x0010;
    private static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_MEMORY_COUNTERS_EX
    {
        public uint cb;
        public uint PageFaultCount;
        public UIntPtr PeakWorkingSetSize;
        public UIntPtr WorkingSetSize;
        public UIntPtr QuotaPeakPagedPoolUsage;
        public UIntPtr QuotaPagedPoolUsage;
        public UIntPtr QuotaPeakNonPagedPoolUsage;
        public UIntPtr QuotaNonPagedPoolUsage;
        public UIntPtr PagefileUsage;
        public UIntPtr PeakPagefileUsage;
        public UIntPtr PrivateUsage;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFileAttributesW(string lpFileName);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(
        IntPtr hFile, IntPtr lpBuffer, uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ReadFile(
        IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool WriteFile(
        IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToWrite,
        out uint lpNumberOfBytesWritten, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool FlushFileBuffers(IntPtr hFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetFilePointerEx(
        IntPtr hFile, long liDistanceToMove, out long lpNewFilePointer, uint dwMoveMethod);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetEndOfFile(IntPtr hFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CopyFileW(string lpExistingFileName, string lpNewFileName, bool bFailIfExists);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool DeleteFileW(string lpFileName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr VirtualAlloc(IntPtr lpAddress, UIntPtr dwSize, uint flAllocationType, uint flProtect);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool VirtualFree(IntPtr lpAddress, UIntPtr dwSize, uint dwFreeType);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

    [DllImport("psapi.dll", SetLastError = true)]
    private static extern bool GetProcessMemoryInfo(IntPtr hProcess, out PROCESS_MEMORY_COUNTERS_EX ppsmemCounters, uint cb);

    public static bool DriveExists(string drive)
    {
        string p = drive.EndsWith("\\") ? drive : (drive + "\\");
        return GetFileAttributesW(p) != INVALID_FILE_ATTRIBUTES;
    }

    public static bool CopyFileNative(string src, string dst)
    {
        return CopyFileW(src, dst, false);
    }

    public static void DeletePath(string path)
    {
        if (!DeleteFileW(path))
        {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("DeleteFileW failed for " + path + " (win32=" + err + ")");
        }
    }

    public static void WritePathBytes(string path, byte[] data)
    {
        IntPtr h = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
            throw new IOException("CreateFileW(write) failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
        try
        {
            if (data != null && data.Length > 0)
            {
                uint written;
                if (!WriteFile(h, data, (uint)data.Length, out written, IntPtr.Zero) || written != (uint)data.Length)
                    throw new IOException("WriteFile failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
            }
            if (!FlushFileBuffers(h))
                throw new IOException("FlushFileBuffers failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static byte[] ReadPathBytes(string path)
    {
        IntPtr h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, IntPtr.Zero, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
            throw new IOException("CreateFileW(read) failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
        try
        {
            using (var ms = new MemoryStream())
            {
                byte[] buf = new byte[65536];
                while (true)
                {
                    uint read;
                    if (!ReadFile(h, buf, (uint)buf.Length, out read, IntPtr.Zero))
                        throw new IOException("ReadFile failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
                    if (read == 0) break;
                    ms.Write(buf, 0, (int)read);
                }
                return ms.ToArray();
            }
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static IntPtr OpenLiveHandle(string path, bool createAlways)
    {
        uint disp = createAlways ? CREATE_ALWAYS : OPEN_ALWAYS;
        IntPtr h = CreateFileW(
            path,
            GENERIC_READ | GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            IntPtr.Zero,
            disp,
            FILE_ATTRIBUTE_NORMAL,
            IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
            throw new IOException("OpenLiveHandle failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
        return h;
    }

    public static void WriteLiveHandle(IntPtr h, byte[] data, bool flush)
    {
        uint written;
        if (!WriteFile(h, data, (uint)data.Length, out written, IntPtr.Zero) || written != (uint)data.Length)
            throw new IOException("WriteLiveHandle failed (win32=" + Marshal.GetLastWin32Error() + ")");
        if (flush && !FlushFileBuffers(h))
            throw new IOException("FlushFileBuffers(live) failed (win32=" + Marshal.GetLastWin32Error() + ")");
    }

    public static void WriteLiveHandleAt(IntPtr h, long offset, byte[] data, bool flush)
    {
        long newPos;
        if (!SetFilePointerEx(h, offset, out newPos, 0))
            throw new IOException("SetFilePointerEx(write) failed (win32=" + Marshal.GetLastWin32Error() + ")");
        WriteLiveHandle(h, data, flush);
    }

    public static byte[] ReadLiveHandleAt(IntPtr h, long offset, int count)
    {
        long newPos;
        if (!SetFilePointerEx(h, offset, out newPos, 0))
            throw new IOException("SetFilePointerEx(read) failed (win32=" + Marshal.GetLastWin32Error() + ")");
        byte[] buf = new byte[count];
        int total = 0;
        while (total < count)
        {
            byte[] slice = (total == 0) ? buf : new byte[count - total];
            uint n;
            if (!ReadFile(h, slice, (uint)(count - total), out n, IntPtr.Zero))
                throw new IOException("ReadLiveHandleAt failed (win32=" + Marshal.GetLastWin32Error() + ")");
            if (n == 0) break;
            if (total > 0) Buffer.BlockCopy(slice, 0, buf, total, (int)n);
            total += (int)n;
        }
        if (total == count) return buf;
        byte[] trimmed = new byte[total];
        Buffer.BlockCopy(buf, 0, trimmed, 0, total);
        return trimmed;
    }

    public static void TruncateLiveHandle(IntPtr h, long newSize)
    {
        long newPos;
        if (!SetFilePointerEx(h, newSize, out newPos, 0))
            throw new IOException("SetFilePointerEx(trunc) failed (win32=" + Marshal.GetLastWin32Error() + ")");
        if (!SetEndOfFile(h))
            throw new IOException("SetEndOfFile failed (win32=" + Marshal.GetLastWin32Error() + ")");
    }

    public static void CloseLiveHandle(IntPtr h)
    {
        if (h != IntPtr.Zero && h != INVALID_HANDLE_VALUE)
            CloseHandle(h);
    }

    public static BtrfsProcMemMiB GetProcessMemoryMiB(int pid)
    {
        var res = new BtrfsProcMemMiB();
        if (pid <= 0) return res;
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ, false, (uint)pid);
        if (h == IntPtr.Zero) return res;
        try
        {
            PROCESS_MEMORY_COUNTERS_EX pmc;
            pmc.cb = (uint)Marshal.SizeOf(typeof(PROCESS_MEMORY_COUNTERS_EX));
            if (GetProcessMemoryInfo(h, out pmc, pmc.cb))
            {
                const double MiB = 1024.0 * 1024.0;
                res.WorkingSetMiB = pmc.WorkingSetSize.ToUInt64() / MiB;
                res.PeakWorkingSetMiB = pmc.PeakWorkingSetSize.ToUInt64() / MiB;
                res.PrivateMiB = pmc.PrivateUsage.ToUInt64() / MiB;
            }
        }
        finally
        {
            CloseHandle(h);
        }
        return res;
    }

    public static byte[] MakeHighEntropyChunk(int seed, int size)
    {
        byte[] output = new byte[size];
        byte[] block = new byte[65536];
        using (var sha = SHA256.Create())
        {
            byte[] h = sha.ComputeHash(System.Text.Encoding.UTF8.GetBytes("ent-" + seed));
            int off = 0;
            while (off < block.Length)
            {
                h = sha.ComputeHash(h);
                int take = Math.Min(h.Length, block.Length - off);
                Buffer.BlockCopy(h, 0, block, off, take);
                off += take;
            }
        }
        int pos = 0;
        int idx = 0;
        while (pos < size)
        {
            int take = Math.Min(block.Length, size - pos);
            byte xorB = (byte)((seed * 37 + idx * 131 + 17) & 0xFF);
            for (int i = 0; i < take; i++)
                output[pos + i] = (byte)(block[i] ^ xorB);
            pos += take;
            idx++;
        }
        return output;
    }

    public static byte[] MakeCompressibleChunk(int size)
    {
        byte[] line = System.Text.Encoding.ASCII.GetBytes(
            "{\"ts\":\"2026-12-10T00:00:00Z\",\"level\":\"INFO\",\"component\":\"btrfs-win-bench\",\"msg\":\"structured compressible log payload for zstd benchmark\",\"code\":200}\n");
        byte[] output = new byte[size];
        int pos = 0;
        while (pos < size)
        {
            int take = Math.Min(line.Length, size - pos);
            Buffer.BlockCopy(line, 0, output, pos, take);
            pos += take;
        }
        return output;
    }

    public static BtrfsSeqWriteResult SequentialWriteAndFlush(string path, byte[][] chunks, int chunkCount)
    {
        long totalBytes = 0;
        string expectedSha;
        using (var sha = SHA256.Create())
        {
            for (int i = 0; i < chunkCount; i++)
            {
                byte[] ch = chunks[i % chunks.Length];
                sha.TransformBlock(ch, 0, ch.Length, null, 0);
                totalBytes += ch.Length;
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            expectedSha = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
        }

        IntPtr h = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ, IntPtr.Zero, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
            throw new IOException("CreateFileW(seq) failed for " + path + " (win32=" + Marshal.GetLastWin32Error() + ")");
        try
        {
            var sw = Stopwatch.StartNew();
            for (int i = 0; i < chunkCount; i++)
            {
                byte[] ch = chunks[i % chunks.Length];
                uint written;
                if (!WriteFile(h, ch, (uint)ch.Length, out written, IntPtr.Zero) || written != (uint)ch.Length)
                    throw new IOException("WriteFile(seq) failed (win32=" + Marshal.GetLastWin32Error() + ")");
            }
            double dtBuf = sw.Elapsed.TotalSeconds;
            if (!FlushFileBuffers(h))
                throw new IOException("FlushFileBuffers(seq) failed (win32=" + Marshal.GetLastWin32Error() + ")");
            double dtSync = sw.Elapsed.TotalSeconds;

            double mib = totalBytes / (1024.0 * 1024.0);
            return new BtrfsSeqWriteResult
            {
                BufferedMiBPerSec = mib / Math.Max(dtBuf, 1e-6),
                SyncMiBPerSec = mib / Math.Max(dtSync, 1e-6),
                Sha256Hex = expectedSha,
                BytesWritten = totalBytes
            };
        }
        finally
        {
            CloseHandle(h);
        }
    }

    public static BtrfsDirectReadResult DirectReadSha256(string path, long totalBytes, int chunkSize)
    {
        IntPtr buf = VirtualAlloc(IntPtr.Zero, new UIntPtr((uint)chunkSize), MEM_COMMIT_RESERVE, PAGE_READWRITE);
        if (buf == IntPtr.Zero)
            throw new IOException("VirtualAlloc failed");
        IntPtr h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_NO_BUFFERING, IntPtr.Zero);
        if (h == INVALID_HANDLE_VALUE)
        {
            int err = Marshal.GetLastWin32Error();
            VirtualFree(buf, UIntPtr.Zero, MEM_RELEASE);
            throw new IOException("CreateFileW(NO_BUFFERING) failed: win32=" + err);
        }
        try
        {
            byte[] managed = new byte[chunkSize];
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
                        throw new IOException("ReadFile(NO_BUFFERING) failed: win32=" + Marshal.GetLastWin32Error());
                    if (n == 0) break;
                    int take = (int)Math.Min((long)n, totalBytes - done);
                    Marshal.Copy(buf, managed, 0, take);
                    sha.TransformBlock(managed, 0, take, null, 0);
                    done += take;
                }
                double dt = sw.Elapsed.TotalSeconds;
                sha.TransformFinalBlock(new byte[0], 0, 0);
                return new BtrfsDirectReadResult
                {
                    MiBPerSec = (done / (1024.0 * 1024.0)) / Math.Max(dt, 1e-6),
                    Sha256Hex = BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant(),
                    BytesRead = done
                };
            }
        }
        finally
        {
            CloseHandle(h);
            VirtualFree(buf, UIntPtr.Zero, MEM_RELEASE);
        }
    }

    public static BtrfsW3Result RunMixedStressW3(string drive, byte[][] uncompChunks, int writerThreads, int chunksPerWriter, int metaThreads, int metaRoundsPerThread)
    {
        string metaDir = drive + "\\conc_meta";
        Directory.CreateDirectory(metaDir);
        var errs = new List<string>();
        int cap = metaThreads * metaRoundsPerThread;
        var lats = new List<double>(cap);
        var cwLats = new List<double>(cap);
        var stLats = new List<double>(cap);
        var mvLats = new List<double>(cap);
        var dlLats = new List<double>(cap);
        var slowRounds = new List<BtrfsW3SlowRound>();
        object gate = new object();
        byte[] metaPayload = new byte[4096];
        for (int i = 0; i < metaPayload.Length; i++) metaPayload[i] = (byte)'M';

        var wThreads = new Thread[writerThreads];
        var mThreads = new Thread[metaThreads];
        var swWrite = Stopwatch.StartNew();

        for (int t = 0; t < writerThreads; t++)
        {
            int tid = t;
            wThreads[t] = new Thread(() =>
            {
                try
                {
                    string p = drive + "\\conc_w_" + tid + ".bin";
                    using (var fs = new FileStream(p, FileMode.Create, FileAccess.Write, FileShare.None, 4096, FileOptions.None))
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

        for (int t = 0; t < metaThreads; t++)
        {
            int tid = t;
            mThreads[t] = new Thread(() =>
            {
                var localTotal = new List<double>(metaRoundsPerThread);
                var localCw = new List<double>(metaRoundsPerThread);
                var localSt = new List<double>(metaRoundsPerThread);
                var localMv = new List<double>(metaRoundsPerThread);
                var localDl = new List<double>(metaRoundsPerThread);
                var localSlow = new List<BtrfsW3SlowRound>();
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
                            localSlow.Add(new BtrfsW3SlowRound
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
        foreach (var th in mThreads) th.Start();
        foreach (var th in wThreads) th.Join();
        double dtWrite = swWrite.Elapsed.TotalSeconds;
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
        return new BtrfsW3Result
        {
            Write4TMiBPerSec = (totalWriteBytes / (1024.0 * 1024.0)) / Math.Max(dtWrite, 1e-6),
            MetaRounds = lats.Count,
            MetaP50Ms = pct(lats, 0.50),
            MetaP99Ms = pct(lats, 0.99),
            MetaMaxMs = lats.Count > 0 ? lats[lats.Count - 1] : 0.0,
            StepP99Ms = new BtrfsW3StepPercentile
            {
                CreateWriteMs = pct(cwLats, 0.99),
                StatMs = pct(stLats, 0.99),
                MoveMs = pct(mvLats, 0.99),
                DeleteMs = pct(dlLats, 0.99)
            },
            StepMaxMs = new BtrfsW3StepPercentile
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

    public static BtrfsW4Result RunSmallFilesW4(string drive, int fileCount, int ciStatCount)
    {
        string smallDir = drive + "\\smalldir";
        Directory.CreateDirectory(smallDir);
        byte[] payload = new byte[2048];
        for (int i = 0; i < payload.Length; i++) payload[i] = (byte)'S';

        var sw = Stopwatch.StartNew();
        for (int i = 0; i < fileCount; i++)
        {
            File.WriteAllBytes(smallDir + "\\f_" + i.ToString("D4") + ".dat", payload);
        }
        double dtCreate = sw.Elapsed.TotalSeconds;

        int statCount = Math.Min(ciStatCount, fileCount);
        bool ciOk = true;
        sw.Restart();
        for (int i = 0; i < statCount; i++)
        {
            var fi = new FileInfo(drive + "\\SMALLDIR\\F_" + i.ToString("D4") + ".DAT");
            if (!fi.Exists || fi.Length != 2048) ciOk = false;
        }
        double dtCiMs = sw.Elapsed.TotalMilliseconds;

        return new BtrfsW4Result
        {
            SmallFilesSec = dtCreate,
            SmallFilesPerSec = fileCount / Math.Max(dtCreate, 1e-6),
            CiStatMs = dtCiMs,
            CiOk = ciOk
        };
    }
}
'@
}

function Test-WinFspAvailable {
    $candidates = @(
        "C:\Program Files (x86)\WinFsp\bin\winfsp-x64.dll",
        "C:\Program Files (x86)\WinFsp\bin\winfsp-a64.dll",
        "C:\Program Files\WinFsp\bin\winfsp-x64.dll",
        "C:\Program Files\WinFsp\bin\winfsp-a64.dll"
    )
    foreach ($p in $candidates) {
        if (Test-Path -LiteralPath $p) { return $true }
    }
    return $false
}

function Find-FreeDriveLetter {
    param(
        [string]$Preferred = "",
        [string[]]$Candidates = @("S:", "R:", "Q:", "U:", "W:")
    )

    if (-not [string]::IsNullOrWhiteSpace($Preferred)) {
        $d = $Preferred.Trim().TrimEnd('\').ToUpperInvariant()
        if ($d.Length -eq 1) { $d = "${d}:" }
        if ($d -notmatch '^[A-Z]:$' -or $d -eq 'D:' -or $d -eq 'C:') {
            throw "Refusing unsafe drive letter '$Preferred' (must be a non-C:/non-D: drive letter like S:)"
        }
        if ([BtrfsContractNative]::DriveExists($d)) {
            throw "Requested drive letter '$d' is already occupied"
        }
        return $d
    }

    foreach ($cand in $Candidates) {
        $d = $cand.Trim().TrimEnd('\').ToUpperInvariant()
        if ($d -eq 'D:' -or $d -eq 'C:') { continue }
        if (-not [BtrfsContractNative]::DriveExists($d)) {
            return $d
        }
    }
    throw "No free drive letter found in candidates: $($Candidates -join ', ')"
}

function New-ContractWorkspace {
    param(
        [string]$Prefix = "btrfs-contract",
        [string]$WorkRoot = ""
    )

    $runId = "{0}-{1}" -f (Get-Date -Format "yyyyMMdd-HHmmss"), ([Guid]::NewGuid().ToString("N").Substring(0, 6))
    if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
        $path = Join-Path $env:TEMP ("{0}-{1}" -f $Prefix, $runId)
    } else {
        $path = Join-Path $WorkRoot ("{0}-{1}" -f $Prefix, $runId)
    }
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    return [pscustomobject]@{
        RunId = $runId
        Root  = (Resolve-Path -LiteralPath $path).Path
    }
}

function Remove-ContractWorkspace {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) { return }
    for ($i = 0; $i -lt 10; $i++) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            return
        } catch {
            Start-Sleep -Milliseconds 250
        }
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Resolve-BtrfsEngines {
    param(
        [string[]]$Engines,
        [string]$RepoRoot = ""
    )

    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
    }

    $resolved = New-Object System.Collections.Generic.List[object]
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
            if (-not (Test-Path -LiteralPath $exe)) {
                throw "Engine binary not found for '$name': $exe"
            }
            $resolved.Add([pscustomobject]@{
                Name = $name
                Exe  = (Resolve-Path -LiteralPath $exe).Path
            })
        }
    } else {
        $autoCandidates = @(
            @{ Name = "go";     Paths = @((Join-Path $RepoRoot "go\bin\btrfs-win-go.exe")) },
            @{ Name = "csharp"; Paths = @((Join-Path $RepoRoot "csharp\bin\btrfs-win-csharp.exe")) },
            @{ Name = "zig";    Paths = @((Join-Path $RepoRoot "zig\bin\btrfs-win-zig.exe"), (Join-Path $RepoRoot "zig\zig-out\bin\btrfs-win-zig.exe")) }
        )
        foreach ($entry in $autoCandidates) {
            foreach ($p in $entry.Paths) {
                if (Test-Path -LiteralPath $p) {
                    $resolved.Add([pscustomobject]@{
                        Name = $entry.Name
                        Exe  = (Resolve-Path -LiteralPath $p).Path
                    })
                    break
                }
            }
        }
    }

    if ($resolved.Count -eq 0) {
        throw "No btrfs-win engine binaries found. Pass -Engines 'go=...,csharp=...,zig=...' or build binaries first."
    }
    return @($resolved.ToArray())
}

function Invoke-BtrfsCommand {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [int]$TimeoutSec = 120,
        [switch]$AllowFailure
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $escaped = New-Object System.Collections.Generic.List[string]
    foreach ($a in $Arguments) {
        if ($a -match '[\s"]') {
            $escaped.Add('"' + ($a -replace '"', '\"') + '"')
        } else {
            $escaped.Add($a)
        }
    }
    $psi.Arguments = ($escaped.ToArray() -join ' ')

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $exited = $proc.WaitForExit($TimeoutSec * 1000)
    $sw.Stop()
    if (-not $exited) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "Command timed out after ${TimeoutSec}s: $Exe $($psi.Arguments)"
    }
    $stdout = $outTask.GetAwaiter().GetResult().Trim()
    $stderr = $errTask.GetAwaiter().GetResult().Trim()
    $rc = $proc.ExitCode
    $proc.Dispose()

    $res = [pscustomobject]@{
        ExitCode  = $rc
        StdOut    = $stdout
        StdErr    = $stderr
        ElapsedMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
    }
    if (-not $AllowFailure -and $rc -ne 0) {
        throw "Command failed (exit=$rc): $Exe $($psi.Arguments)`nSTDOUT: $stdout`nSTDERR: $stderr"
    }
    return $res
}

function Get-KeyValueToken {
    param(
        [string]$Text,
        [string]$Key
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return "" }
    $prefix = "${Key}="
    foreach ($tok in ($Text -split '\s+')) {
        if ($tok.StartsWith($prefix)) {
            return $tok.Substring($prefix.Length)
        }
    }
    return ""
}

function Get-BtrfsMountStatus {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string]$ControlPipe
    )
    $r = Invoke-BtrfsCommand -Exe $Exe -Arguments @("upgrade", "-pipe", $ControlPipe, "-status") -TimeoutSec 20 -AllowFailure
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok     = $false
            Pid    = 0
            Raw    = ($r.StdOut + " " + $r.StdErr).Trim()
        }
    }
    $pidStr = Get-KeyValueToken -Text $r.StdOut -Key "pid"
    $pidVal = 0
    [void][int]::TryParse($pidStr, [ref]$pidVal)
    return [pscustomobject]@{
        Ok  = $true
        Pid = $pidVal
        Raw = $r.StdOut
    }
}

function Start-BtrfsMount {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string]$ImagePath,
        [Parameter(Mandatory = $true)][string]$Drive,
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [string]$ControlPipe = "",
        [string]$Profile = "ssd",
        [string]$Compress = "zstd",
        [string]$PostSbSync = "",
        [string]$VolName = "btrfs-test",
        [int]$MetricsIntervalSec = 1,
        [string[]]$ExtraArgs = @(),
        [int]$ReadyTimeoutSec = 25
    )

    $d = $Drive.Trim().TrimEnd('\').ToUpperInvariant()
    if ($d -eq 'D:' -or $d -eq 'C:') { throw "Refusing to mount on protected drive $d" }
    if ([BtrfsContractNative]::DriveExists($d)) { throw "Drive $d is already mounted before Start-BtrfsMount" }

    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    $readyFile = Join-Path $WorkDir "mount.ready"
    $stopFile = Join-Path $WorkDir "mount.stop"
    $metricsFile = Join-Path $WorkDir "metrics.json"
    $eventLog = Join-Path $WorkDir "events.jsonl"
    $logFile = Join-Path $WorkDir "mount.log"
    Remove-Item -Force -ErrorAction SilentlyContinue $readyFile, $stopFile, $metricsFile, $eventLog, $logFile

    if ([string]::IsNullOrWhiteSpace($ControlPipe)) {
        $ControlPipe = "btrfs-contract-" + ([Guid]::NewGuid().ToString("N").Substring(0, 10))
    }

    $args = New-Object System.Collections.Generic.List[string]
    $args.Add("mount")
    if (-not [string]::IsNullOrWhiteSpace($Profile)) { $args.Add("-profile"); $args.Add($Profile) }
    if (-not [string]::IsNullOrWhiteSpace($Compress)) { $args.Add("-compress"); $args.Add($Compress) }
    if (-not [string]::IsNullOrWhiteSpace($PostSbSync)) { $args.Add("-post-sb-sync"); $args.Add($PostSbSync) }
    if (-not [string]::IsNullOrWhiteSpace($VolName)) { $args.Add("-volname"); $args.Add($VolName) }
    $args.Add("-control-pipe"); $args.Add($ControlPipe)
    $args.Add("-ready-file"); $args.Add($readyFile)
    $args.Add("-stop-file"); $args.Add($stopFile)
    $args.Add("-metrics-file"); $args.Add($metricsFile)
    $args.Add("-metrics-interval-sec"); $args.Add([string]$MetricsIntervalSec)
    $args.Add("-event-log"); $args.Add($eventLog)
    foreach ($ea in $ExtraArgs) {
        if (-not [string]::IsNullOrWhiteSpace($ea)) { $args.Add($ea) }
    }
    $args.Add($ImagePath)
    $args.Add($d)

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $Exe -ArgumentList ($args.ToArray()) -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $logFile -RedirectStandardError (Join-Path $WorkDir "mount.err.log")

    $trackedPids = New-Object System.Collections.Generic.HashSet[int]
    [void]$trackedPids.Add($proc.Id)

    $deadline = [DateTime]::UtcNow.AddSeconds($ReadyTimeoutSec)
    $ready = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($proc.HasExited) {
            $errTxt = ""
            if (Test-Path $logFile) { $errTxt += (Get-Content $logFile -Raw -ErrorAction SilentlyContinue) }
            $errLog = Join-Path $WorkDir "mount.err.log"
            if (Test-Path $errLog) { $errTxt += "`n" + (Get-Content $errLog -Raw -ErrorAction SilentlyContinue) }
            throw "Mount process exited prematurely (exit=$($proc.ExitCode)): $errTxt"
        }
        if ((Test-Path -LiteralPath $readyFile) -and [BtrfsContractNative]::DriveExists($d)) {
            $ready = $true
            break
        }
        Start-Sleep -Milliseconds 50
    }
    $sw.Stop()
    if (-not $ready) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
        throw "Timed out after ${ReadyTimeoutSec}s waiting for mount ready on $d"
    }

    return [pscustomobject]@{
        Drive       = $d
        Exe         = $Exe
        ImagePath   = $ImagePath
        WorkDir     = $WorkDir
        ControlPipe = $ControlPipe
        ReadyFile   = $readyFile
        StopFile    = $stopFile
        MetricsFile = $metricsFile
        EventLog    = $eventLog
        LogFile     = $logFile
        Process     = $proc
        ActivePid   = $proc.Id
        TrackedPids = $trackedPids
        MountMs     = [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
    }
}

function Register-BtrfsMountPid {
    param(
        [Parameter(Mandatory = $true)]$Mount,
        [Parameter(Mandatory = $true)][int]$ProcessId
    )
    if ($ProcessId -gt 0) {
        [void]$Mount.TrackedPids.Add($ProcessId)
        $Mount.ActivePid = $ProcessId
    }
}

function Stop-BtrfsMount {
    param(
        [Parameter(Mandatory = $true)]$Mount,
        [int]$TimeoutSec = 20
    )

    if ($null -eq $Mount) { return 0.0 }

    # Discover latest active PID in case Option D live upgrade replaced the initial process.
    try {
        $st = Get-BtrfsMountStatus -Exe $Mount.Exe -ControlPipe $Mount.ControlPipe
        if ($st.Ok -and $st.Pid -gt 0) {
            Register-BtrfsMountPid -Mount $Mount -ProcessId $st.Pid
        }
    } catch {}

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        [System.IO.File]::WriteAllText($Mount.StopFile, "stop")
    } catch {}

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ([DateTime]::UtcNow -lt $deadline) {
        $driveUp = [BtrfsContractNative]::DriveExists($Mount.Drive)
        $anyAlive = $false
        foreach ($trackedPid in @($Mount.TrackedPids)) {
            $p = Get-Process -Id $trackedPid -ErrorAction SilentlyContinue
            if ($null -ne $p -and -not $p.HasExited) { $anyAlive = $true }
        }
        if (-not $driveUp -and -not $anyAlive) { break }
        Start-Sleep -Milliseconds 50
    }
    $sw.Stop()

    # Force-kill ONLY exact tracked PIDs if graceful unmount timed out.
    foreach ($trackedPid in @($Mount.TrackedPids)) {
        $p = Get-Process -Id $trackedPid -ErrorAction SilentlyContinue
        if ($null -ne $p -and -not $p.HasExited) {
            Stop-Process -Id $trackedPid -Force -ErrorAction SilentlyContinue
        }
    }

    # Wait briefly for drive letter detachment after cleanup.
    $cleanupDeadline = [DateTime]::UtcNow.AddSeconds(5)
    while ([BtrfsContractNative]::DriveExists($Mount.Drive) -and [DateTime]::UtcNow -lt $cleanupDeadline) {
        Start-Sleep -Milliseconds 100
    }
    return [Math]::Round($sw.Elapsed.TotalMilliseconds, 2)
}

function Read-BtrfsMetricsSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$MetricsFile,
        [int]$WaitMs = 1400,
        [int]$TimeoutSec = 10
    )
    if ($WaitMs -gt 0) { Start-Sleep -Milliseconds $WaitMs }
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $MetricsFile) {
            try {
                $raw = [System.IO.File]::ReadAllText($MetricsFile)
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    return ($raw | ConvertFrom-Json)
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 150
    }
    throw "Timed out waiting for valid metrics JSON at $MetricsFile"
}

function Wait-BtrfsMetricsDrained {
    param(
        [Parameter(Mandatory = $true)][string]$MetricsFile,
        [int]$TimeoutSec = 15,
        [DateTime]$AfterUtc = [DateTime]::MinValue
    )
    Start-Sleep -Milliseconds 1250
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $last = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $MetricsFile) {
            try {
                $fi = Get-Item -LiteralPath $MetricsFile -ErrorAction Stop
                $fresh = ($AfterUtc -eq [DateTime]::MinValue) -or ($fi.LastWriteTimeUtc -gt $AfterUtc)
                $m = ([System.IO.File]::ReadAllText($MetricsFile) | ConvertFrom-Json)
                $last = $m
                if ($fresh -and $m.writeback -and $m.writeback.dirty_bytes_current -eq 0 -and $m.writeback.flushing_bytes_current -eq 0) {
                    $m | Add-Member -NotePropertyName "_metrics_stale" -NotePropertyValue $false -Force
                    return $m
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 250
    }
    Write-Warning ("Wait-BtrfsMetricsDrained timed out after {0}s waiting for fresh drained snapshot at '{1}'; marking snapshot stale." -f $TimeoutSec, $MetricsFile)
    if ($null -ne $last) {
        $last | Add-Member -NotePropertyName "_metrics_stale" -NotePropertyValue $true -Force
    }
    return $last
}

function New-ContractReport {
    param(
        [Parameter(Mandatory = $true)][string]$SuiteName,
        [Parameter(Mandatory = $true)][object[]]$Engines,
        [string]$Drive = ""
    )
    return [pscustomobject]@{
        suite      = $SuiteName
        startedUtc = [DateTime]::UtcNow.ToString("o")
        drive      = $Drive
        winfsp     = (Test-WinFspAvailable)
        engines    = @($Engines | ForEach-Object { [pscustomobject]@{ name = $_.Name; exe = $_.Exe } })
        scenarios  = (New-Object System.Collections.Generic.List[object])
    }
}

function Invoke-ContractScenario {
    param(
        [Parameter(Mandatory = $true)]$Report,
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][scriptblock]$Body,
        [switch]$NeedsWinFsp,
        [switch]$RequireWinFsp,
        [string]$SkipReason = ""
    )

    if (-not [string]::IsNullOrWhiteSpace($SkipReason)) {
        $rec = [pscustomobject]@{
            id         = $Id
            status     = "SKIPPED"
            reason     = $SkipReason
            elapsed_ms = 0.0
            details    = $null
        }
        $Report.scenarios.Add($rec)
        Write-Host ("[SKIP] {0} — {1}" -f $Id, $SkipReason) -ForegroundColor Yellow
        return $rec
    }

    if ($NeedsWinFsp -and -not (Test-WinFspAvailable)) {
        if ($RequireWinFsp) {
            $rec = [pscustomobject]@{
                id         = $Id
                status     = "FAIL"
                reason     = "WinFsp is required (-RequireWinFsp) but not installed on this host"
                elapsed_ms = 0.0
                details    = $null
            }
            $Report.scenarios.Add($rec)
            Write-Host ("[FAIL] {0} — {1}" -f $Id, $rec.reason) -ForegroundColor Red
            return $rec
        }
        $rec = [pscustomobject]@{
            id         = $Id
            status     = "SKIPPED"
            reason     = "WinFsp not installed on this host (pass -RequireWinFsp to fail instead)"
            elapsed_ms = 0.0
            details    = $null
        }
        $Report.scenarios.Add($rec)
        Write-Host ("[SKIP] {0} — {1}" -f $Id, $rec.reason) -ForegroundColor Yellow
        return $rec
    }

    Write-Host ("[RUN ] {0}" -f $Id) -ForegroundColor Cyan
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $details = & $Body
        $sw.Stop()
        $rec = [pscustomobject]@{
            id         = $Id
            status     = "PASS"
            reason     = ""
            elapsed_ms = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
            details    = $details
        }
        $Report.scenarios.Add($rec)
        Write-Host ("[PASS] {0} ({1} ms)" -f $Id, $rec.elapsed_ms) -ForegroundColor Green
        return $rec
    } catch {
        $sw.Stop()
        $msg = $_.Exception.Message
        $rec = [pscustomobject]@{
            id         = $Id
            status     = "FAIL"
            reason     = $msg
            elapsed_ms = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
            details    = $null
        }
        $Report.scenarios.Add($rec)
        Write-Host ("[FAIL] {0} ({1} ms) — {2}" -f $Id, $rec.elapsed_ms, $msg) -ForegroundColor Red
        return $rec
    }
}

function Export-ContractReport {
    param(
        [Parameter(Mandatory = $true)]$Report,
        [string]$JsonOut = ""
    )

    $arr = @($Report.scenarios.ToArray())
    $passed = @($arr | Where-Object { $_.status -eq "PASS" }).Count
    $failed = @($arr | Where-Object { $_.status -eq "FAIL" }).Count
    $skipped = @($arr | Where-Object { $_.status -eq "SKIPPED" }).Count

    $final = [pscustomobject]@{
        suite       = $Report.suite
        startedUtc  = $Report.startedUtc
        finishedUtc = [DateTime]::UtcNow.ToString("o")
        drive       = $Report.drive
        winfsp      = $Report.winfsp
        engines     = $Report.engines
        summary     = [pscustomobject]@{
            total   = $arr.Count
            passed  = $passed
            failed  = $failed
            skipped = $skipped
        }
        scenarios   = $arr
    }

    if (-not [string]::IsNullOrWhiteSpace($JsonOut)) {
        $parent = Split-Path -Parent $JsonOut
        if (-not [string]::IsNullOrWhiteSpace($parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        $json = $final | ConvertTo-Json -Depth 12
        [System.IO.File]::WriteAllText($JsonOut, $json, [System.Text.UTF8Encoding]::new($false))
    }
    return $final
}

Export-ModuleMember -Function @(
    'Test-WinFspAvailable',
    'Find-FreeDriveLetter',
    'New-ContractWorkspace',
    'Remove-ContractWorkspace',
    'Resolve-BtrfsEngines',
    'Invoke-BtrfsCommand',
    'Get-KeyValueToken',
    'Get-BtrfsMountStatus',
    'Start-BtrfsMount',
    'Register-BtrfsMountPid',
    'Stop-BtrfsMount',
    'Read-BtrfsMetricsSnapshot',
    'Wait-BtrfsMetricsDrained',
    'New-ContractReport',
    'Invoke-ContractScenario',
    'Export-ContractReport'
)
