using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.Btrfs;
using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

public sealed unsafe partial class VhdxBlockDevice
{
    private const uint FsctlSetSparse = 0x000900C4u;
    private const uint FsctlSetZeroData = 0x000980C8u;
    private const uint FileAttributeSparseFile = 0x00000200u;

    [StructLayout(LayoutKind.Sequential)]
    private struct FileZeroDataInformation
    {
        public long FileOffset;
        public long BeyondFinalZero;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ByHandleFileInformation
    {
        public uint FileAttributes;
        public ulong CreationTime;
        public ulong LastAccessTime;
        public ulong LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(
        nint hFile,
        out ByHandleFileInformation lpFileInformation);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(
        nint hDevice,
        uint dwIoControlCode,
        void* lpInBuffer,
        uint nInBufferSize,
        void* lpOutBuffer,
        uint nOutBufferSize,
        uint* lpBytesReturned,
        void* lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetOverlappedResult(
        nint hFile,
        NativeOverlapped* lpOverlapped,
        uint* lpNumberOfBytesTransferred,
        [MarshalAs(UnmanagedType.Bool)] bool bWait);

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static bool DeviceIoControlSync(SafeFileHandle handle, nint rawHandle, uint ioControlCode, void* inBuf, uint inLen)
    {
        uint bytesReturned = 0;
        if (!handle.IsAsync)
            return DeviceIoControl(rawHandle, ioControlCode, inBuf, inLen, null, 0, &bytesReturned, null);

        using var ev = new ManualResetEvent(false);
        // Set bit 0 on EventHandle per Win32 GetQueuedCompletionStatus spec to suppress posting this
        // stack-allocated NativeOverlapped* to the .NET ThreadPool IOCP bound to FileOptions.Asynchronous handles,
        // while GetOverlappedResult still waits normally on the underlying event object.
        nint rawEvent = ev.SafeWaitHandle.DangerousGetHandle();
        var ov = new NativeOverlapped { EventHandle = (nint)((nuint)rawEvent | 1u) };
        if (DeviceIoControl(rawHandle, ioControlCode, inBuf, inLen, null, 0, &bytesReturned, &ov))
            return true;

        const int errorIoPending = 997;
        if (Marshal.GetLastPInvokeError() != errorIoPending)
            return false;

        return GetOverlappedResult(rawHandle, &ov, &bytesReturned, bWait: true);
    }

    private static bool IsHandleSparse(nint rawHandle) =>
        GetFileInformationByHandle(rawHandle, out var info) &&
        (info.FileAttributes & FileAttributeSparseFile) != 0;

    /// <summary>
    /// Punches a zero-data hole ONLY when the VHDX file already carries FILE_ATTRIBUTE_SPARSE_FILE.
    /// Never sets FILE_ATTRIBUTE_SPARSE_FILE on a normal VHDX, because Windows vhdmp.sys / Mount-DiskImage
    /// rejects sparse VHDX containers with 0xC03A001A (ERROR_VHD_SPARSE_HEADER_UNSUPPORTED).
    /// </summary>
    private bool TryPunchSparseHole(SafeFileHandle handle, long fileOffset, long length)
    {
        if (!OperatingSystem.IsWindows() || length <= 0)
            return false;

        bool addedRef = false;
        try
        {
            handle.DangerousAddRef(ref addedRef);
            nint rawHandle = handle.DangerousGetHandle();

            if (Interlocked.Exchange(ref _sparseAttempted, 1) == 0)
                Volatile.Write(ref _sparseSupported, IsHandleSparse(rawHandle) ? 1 : 0);

            if (Volatile.Read(ref _sparseSupported) == 0)
                return false;

            var info = new FileZeroDataInformation
            {
                FileOffset = fileOffset,
                BeyondFinalZero = fileOffset + length,
            };
            return DeviceIoControlSync(handle, rawHandle, FsctlSetZeroData, &info, (uint)sizeof(FileZeroDataInformation));
        }
        finally
        {
            if (addedRef)
                handle.DangerousRelease();
        }
    }

    internal static void WriteBothHeaders(SafeFileHandle handle, VhdxHeaderState hdr)
    {
        byte[] buf = new byte[4096];
        int slotA = hdr.ActiveSlot ^ 1;
        int slotB = hdr.ActiveSlot;

        hdr.SequenceNumber++;
        SerializeHeader(hdr, buf);
        RandomAccess.Write(handle, buf, slotA == 0 ? 0x10000L : 0x20000L);
        hdr.ActiveSlot = slotA;

        hdr.SequenceNumber++;
        SerializeHeader(hdr, buf);
        RandomAccess.Write(handle, buf, slotB == 0 ? 0x10000L : 0x20000L);
        hdr.ActiveSlot = slotB;
    }

    private static void SerializeHeader(VhdxHeaderState hdr, Span<byte> buf)
    {
        buf.Clear();
        HeaderSig.CopyTo(buf[0..4]);
        // [4..8] Checksum left 0 during CRC32C computation
        BinaryPrimitives.WriteUInt64LittleEndian(buf[8..16], hdr.SequenceNumber);
        hdr.FileWriteGuid.AsSpan(0, 16).CopyTo(buf[16..32]);
        hdr.DataWriteGuid.AsSpan(0, 16).CopyTo(buf[32..48]);
        hdr.LogGuid.AsSpan(0, 16).CopyTo(buf[48..64]);
        BinaryPrimitives.WriteUInt16LittleEndian(buf[64..66], hdr.LogVersion);
        BinaryPrimitives.WriteUInt16LittleEndian(buf[66..68], hdr.Version);
        BinaryPrimitives.WriteUInt32LittleEndian(buf[68..72], hdr.LogLength);
        BinaryPrimitives.WriteUInt64LittleEndian(buf[72..80], hdr.LogOffset);

        uint crc = Checksums.Crc32c(buf);
        BinaryPrimitives.WriteUInt32LittleEndian(buf[4..8], crc);
    }

    private void EnsureWriteGuidsRotatedLocked(SafeFileHandle handle, bool rotateDataGuid)
    {
        if (_fileWriteGuidRotated && (!rotateDataGuid || _dataWriteGuidRotated))
            return;

        if (!_fileWriteGuidRotated)
        {
            RandomNumberGenerator.Fill(_header.FileWriteGuid);
            _fileWriteGuidRotated = true;
        }
        if (rotateDataGuid && !_dataWriteGuidRotated)
        {
            RandomNumberGenerator.Fill(_header.DataWriteGuid);
            _dataWriteGuidRotated = true;
        }

        // vhdx-replay-guid: persist rotated FileWriteGuid/DataWriteGuid headers BEFORE modifying payload/metadata!
        WriteBothHeaders(handle, _header);
        RandomAccess.FlushToDisk(handle);
        if (_fileWriteGuidRotated && _dataWriteGuidRotated)
            Volatile.Write(ref _writeGuidsReady, 1);
    }

    // --- Parent Locator Parsing & Resolution ([MS-VHDX] §2.2.4.2.6) ---

    private sealed class ParentLocatorInfo
    {
        public Guid? ParentLinkage { get; set; }
        public Guid? ParentLinkage2 { get; set; }
        public string? RelativePath { get; set; }
        public string? VolumePath { get; set; }
        public string? AbsoluteWin32Path { get; set; }
    }

    private static ParentLocatorInfo ParseParentLocator(ReadOnlySpan<byte> itemData)
    {
        if (itemData.Length < 20)
            throw new IOException($"vhdx: parent locator metadata item too short ({itemData.Length} bytes)");

        if (!itemData[0..16].SequenceEqual(GuidParentLocatorVhdx))
            throw new NotSupportedException($"vhdx: unsupported parent locator type {new Guid(itemData[0..16])}");

        ushort kvCount = BinaryPrimitives.ReadUInt16LittleEndian(itemData[18..20]);
        var info = new ParentLocatorInfo();

        for (int i = 0; i < kvCount; i++)
        {
            int entryOff = 20 + i * 12;
            if (entryOff + 12 > itemData.Length)
                throw new IOException("vhdx: truncated parent locator entry table");

            uint keyOff = BinaryPrimitives.ReadUInt32LittleEndian(itemData.Slice(entryOff, 4));
            uint valOff = BinaryPrimitives.ReadUInt32LittleEndian(itemData.Slice(entryOff + 4, 4));
            ushort keyLen = BinaryPrimitives.ReadUInt16LittleEndian(itemData.Slice(entryOff + 8, 2));
            ushort valLen = BinaryPrimitives.ReadUInt16LittleEndian(itemData.Slice(entryOff + 10, 2));

            if (keyOff == 0 || valOff == 0 ||
                (ulong)keyOff + keyLen > (ulong)itemData.Length ||
                (ulong)valOff + valLen > (ulong)itemData.Length)
            {
                throw new IOException("vhdx: out-of-bounds parent locator key/value span");
            }

            string key = Encoding.Unicode.GetString(itemData.Slice((int)keyOff, keyLen)).TrimEnd('\0');
            string val = Encoding.Unicode.GetString(itemData.Slice((int)valOff, valLen)).TrimEnd('\0');

            switch (key.ToLowerInvariant())
            {
                case "parent_linkage":
                    if (Guid.TryParse(val, out Guid g1)) info.ParentLinkage = g1;
                    break;
                case "parent_linkage2":
                    if (Guid.TryParse(val, out Guid g2)) info.ParentLinkage2 = g2;
                    break;
                case "relative_path":
                    info.RelativePath = val;
                    break;
                case "volume_path":
                    info.VolumePath = val;
                    break;
                case "absolute_win32_path":
                    info.AbsoluteWin32Path = val;
                    break;
            }
        }

        // [MS-VHDX] §2.2.4.2.6: parent_linkage is mandatory (parent_linkage2 is only an additional merge-state key).
        if (info.ParentLinkage is null)
            throw new IOException("vhdx: parent locator missing required parent_linkage GUID");

        return info;
    }

    /// <summary>
    /// Evaluates ParentLocator candidates in [MS-VHDX] §2.2.4.2.6 order (relative_path -> volume_path -> absolute_win32_path),
    /// opening and verifying DataWriteGuid + VirtualDiskSize + LogicalSectorSize on each candidate so a stale file at an
    /// earlier path never blocks a valid parent at a subsequent path (vhdx-parent-locator).
    /// </summary>
    private static (VhdxBlockDevice Parent, string ResolvedPath) OpenValidatedParentChain(
        string childPath,
        ParentLocatorInfo loc,
        long expectedVirtualSize,
        int expectedSectorSize,
        int nextDepth)
    {
        string childDir = Path.GetDirectoryName(Path.GetFullPath(childPath)) ?? Environment.CurrentDirectory;
        var candidates = new List<string>(4);
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void AddCand(string? p)
        {
            if (string.IsNullOrWhiteSpace(p)) return;
            if (seen.Add(p)) candidates.Add(p);
        }

        if (!string.IsNullOrWhiteSpace(loc.RelativePath))
            AddCand(Path.GetFullPath(Path.Combine(childDir, loc.RelativePath)));
        if (!string.IsNullOrWhiteSpace(loc.VolumePath))
            AddCand(loc.VolumePath);
        if (!string.IsNullOrWhiteSpace(loc.AbsoluteWin32Path))
        {
            AddCand(loc.AbsoluteWin32Path);
            if (loc.AbsoluteWin32Path.StartsWith(@"\\?\", StringComparison.Ordinal) &&
                loc.AbsoluteWin32Path.Length >= 7 &&
                char.IsAsciiLetter(loc.AbsoluteWin32Path[4]) &&
                loc.AbsoluteWin32Path[5] == ':')
            {
                AddCand(loc.AbsoluteWin32Path[4..]);
            }
        }

        var errors = new List<string>(candidates.Count);
        foreach (string cand in candidates)
        {
            if (!File.Exists(cand))
            {
                errors.Add($"'{cand}' (not found)");
                continue;
            }

            VhdxBlockDevice? opened = null;
            try
            {
                opened = OpenInternal(cand, readOnly: true, VhdxOpenOptions.Default, nextDepth);
                Guid parentDataGuid = opened.DataWriteGuid;
                bool linkageOk =
                    loc.ParentLinkage!.Value == parentDataGuid ||
                    (loc.ParentLinkage2.HasValue && loc.ParentLinkage2.Value == parentDataGuid);
                if (!linkageOk)
                {
                    errors.Add($"'{cand}' (DataWriteGuid {parentDataGuid} != expected {loc.ParentLinkage})");
                    opened.Dispose();
                    continue;
                }
                if (opened.Size != expectedVirtualSize)
                {
                    errors.Add($"'{cand}' (size {opened.Size} != expected {expectedVirtualSize})");
                    opened.Dispose();
                    continue;
                }
                if (opened.SectorSize != expectedSectorSize)
                {
                    errors.Add($"'{cand}' (sectorSize {opened.SectorSize} != expected {expectedSectorSize})");
                    opened.Dispose();
                    continue;
                }
                return (opened, cand);
            }
            catch (Exception ex)
            {
                opened?.Dispose();
                errors.Add($"'{cand}' ({ex.Message})");
            }
        }

        throw new IOException(
            $"vhdx: unable to locate valid parent VHDX for '{childPath}' (expected linkage {loc.ParentLinkage}; candidates: {string.Join("; ", errors)})");
    }

    // --- Physical File Compaction (`vhdx compact`) ---

    private sealed class MovableBlock
    {
        public required bool IsSectorBitmap { get; init; }
        public required ulong BatIndex { get; init; }
        public required ulong State { get; init; }
        public long PhysOffset { get; set; }
        public required long Length { get; init; }
    }

    /// <summary>
    /// Compacts a dynamic or differencing VHDX file by pruning all-zero payload blocks, relocating tail blocks
    /// into lower 1 MiB-aligned holes, updating the BAT, rotating FileWriteGuid (preserving DataWriteGuid so
    /// child differencing disks remain linked), and truncating the host file.
    /// </summary>
    public static VhdxCompactReport Compact(string path, VhdxOpenOptions? options = null)
    {
        var effectiveOpts = options ?? new VhdxOpenOptions { EnableWriteLog = true };
        using var dev = Open(path, readOnly: false, effectiveOpts);
        return dev.CompactInPlace(journalBat: effectiveOpts.EnableWriteLog);
    }

    public VhdxCompactReport CompactInPlace() => CompactInPlace(journalBat: true);

    public VhdxCompactReport CompactInPlace(bool journalBat)
    {
        if (ReadOnly)
            throw new InvalidOperationException("vhdx: cannot compact read-only VHDX");

        _rwLock.EnterWriteLock();
        try
        {
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
            if (_pendingBatIndices.Count > 0)
                FlushPendingBatLocked(handle);
            long oldLen = RandomAccess.GetLength(handle);
            if (_leaveAllocated)
                return new VhdxCompactReport(oldLen, oldLen, 0, 0, 0);

            int zeroFreed = 0;
            int moved = 0;
            bool modified = false;

            // Step 1: Prune FullyPresent payload blocks whose entire content is all zero.
            byte[] blockBuf = new byte[checked((int)_blockSize)];
            ulong totalPayloadBlocks = ((ulong)_virtualSize + _blockSize - 1) / _blockSize;
            for (ulong blkIdx = 0; blkIdx < totalPayloadBlocks; blkIdx++)
            {
                ulong batIdx = PayloadBatIndex(blkIdx);
                ulong entry = _batEntries[batIdx];
                if ((entry & 0x7UL) != BatStateFullyPresent)
                    continue;

                long physOff = (long)((entry >> 20) << 20);
                if (physOff < VhdxMiB || physOff + (long)_blockSize > oldLen)
                    continue;

                ReadExact(handle, blockBuf, physOff);
                if (CpuCapabilities.IsAllZero(blockBuf))
                {
                    if (!modified)
                    {
                        EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: false);
                        modified = true;
                    }
                    // On differencing disks keep BatStateZero so zeros still shadow parent data;
                    // on standalone dynamic disks BatStateNotPresent is cleanest.
                    ulong newState = _parent is not null ? BatStateZero : BatStateNotPresent;
                    WriteBatEntryLocked(handle, batIdx, newState, forceLog: journalBat);
                    zeroFreed++;
                }
            }

            // Step 2: Build sorted occupied physical interval map (immovable regions + movable blocks).
            var occupied = new List<(long Start, long End)>();
            AddInterval(occupied, 0, VhdxMiB);
            if (_header.LogLength > 0 && _header.LogOffset >= (ulong)VhdxMiB)
                AddInterval(occupied, (long)_header.LogOffset, (long)(_header.LogOffset + _header.LogLength));
            foreach (var r in _fixedRegions)
                AddInterval(occupied, r.Start, r.End);

            var movables = new List<MovableBlock>();
            for (ulong blkIdx = 0; blkIdx < totalPayloadBlocks; blkIdx++)
            {
                ulong batIdx = PayloadBatIndex(blkIdx);
                ulong entry = _batEntries[batIdx];
                ulong state = entry & 0x7UL;
                if (state is BatStateFullyPresent or BatStatePartiallyPresent)
                {
                    long physOff = (long)((entry >> 20) << 20);
                    AddInterval(occupied, physOff, physOff + (long)_blockSize);
                    movables.Add(new MovableBlock
                    {
                        IsSectorBitmap = false,
                        BatIndex = batIdx,
                        State = state,
                        PhysOffset = physOff,
                        Length = (long)_blockSize,
                    });
                }
            }

            if (_hasParent)
            {
                ulong sbCount = totalPayloadBlocks > 0 ? (totalPayloadBlocks + _chunkRatio - 1) / _chunkRatio : 0;
                for (ulong c = 0; c < sbCount; c++)
                {
                    ulong sbBatIdx = SectorBitmapBatIndex(c);
                    if (sbBatIdx >= (ulong)_batEntries.Length)
                        break;
                    ulong entry = _batEntries[sbBatIdx];
                    ulong state = entry & 0x7UL;
                    if (state == SbBlockPresent)
                    {
                        long physOff = (long)((entry >> 20) << 20);
                        AddInterval(occupied, physOff, physOff + VhdxMiB);
                        movables.Add(new MovableBlock
                        {
                            IsSectorBitmap = true,
                            BatIndex = sbBatIdx,
                            State = state,
                            PhysOffset = physOff,
                            Length = VhdxMiB,
                        });
                    }
                }
            }

            // Step 3: Relocate highest-offset tail blocks ONLY into strictly NON-OVERLAPPING lower 1 MiB-aligned holes
            // (VHDX-COMPACT-OVERLAP + vhdx-unlogged-metadata):
            // Keep blk's original range in `occupied` while searching so target + blk.Length <= blk.PhysOffset,
            // flush relocated data BEFORE publishing the new BAT via crash-safe log, then release the old slot!
            movables.Sort((a, b) => b.PhysOffset.CompareTo(a.PhysOffset));

            foreach (var blk in movables)
            {
                long target = FindLowestFreeSlot(occupied, blk.Length, blk.PhysOffset);
                if (target >= 0 && target + blk.Length <= blk.PhysOffset)
                {
                    if (!modified)
                    {
                        EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: false);
                        modified = true;
                    }

                    byte[] copyBuf = blk.Length == blockBuf.Length ? blockBuf : new byte[checked((int)blk.Length)];
                    ReadExact(handle, copyBuf, blk.PhysOffset);
                    RandomAccess.Write(handle, copyBuf, target);
                    RandomAccess.FlushToDisk(handle);

                    ulong newEntry = (((ulong)target / (ulong)VhdxMiB) << 20) | blk.State;
                    WriteBatEntryLocked(handle, blk.BatIndex, newEntry, forceLog: journalBat);
                    if (_header.LogLength > 0 && _header.LogOffset >= (ulong)VhdxMiB)
                        AddInterval(occupied, (long)_header.LogOffset, (long)(_header.LogOffset + _header.LogLength));

                    RemoveExactInterval(occupied, blk.PhysOffset, blk.PhysOffset + blk.Length);
                    blk.PhysOffset = target;
                    AddInterval(occupied, blk.PhysOffset, blk.PhysOffset + blk.Length);
                    moved++;
                }
            }

            // Ensure any log region allocated lazily during Step 1/3 is included in occupied before computing truncation!
            if (_header.LogLength > 0 && _header.LogOffset >= (ulong)VhdxMiB)
                AddInterval(occupied, (long)_header.LogOffset, (long)(_header.LogOffset + _header.LogLength));

            // Step 4: Truncate host file to highest occupied 1 MiB boundary AFTER clearing log cleanly.
            long newEnd = VhdxMiB;
            foreach (var (_, end) in occupied)
            {
                if (end > newEnd)
                    newEnd = end;
            }
            long rem = newEnd % VhdxMiB;
            if (rem != 0)
                newEnd += VhdxMiB - rem;

            if (_logActive)
                ResetActiveLogLocked(handle);

            long curLen = RandomAccess.GetLength(handle);
            if (newEnd < curLen)
            {
                if (!modified)
                {
                    EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: false);
                    modified = true;
                }
                RandomAccess.FlushToDisk(handle);
                RandomAccess.SetLength(handle, newEnd);
                _fileEndOff = newEnd;
                RandomAccess.FlushToDisk(handle);
            }
            else if (modified)
            {
                RandomAccess.FlushToDisk(handle);
            }

            // Clear NTFS FILE_ATTRIBUTE_SPARSE_FILE if set, and accurately report whether sparse attribute remains!
            var (wasSparse, sparseCleared, stillSparse) = TryClearSparseFlag(handle, occupied, newEnd);

            long finalLen = RandomAccess.GetLength(handle);
            long reclaimed = Math.Max(0, oldLen - finalLen);
            return new VhdxCompactReport(oldLen, finalLen, reclaimed, zeroFreed, moved, wasSparse, sparseCleared, stillSparse);
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }

    private static (bool WasSparse, bool SparseCleared, bool StillSparse) TryClearSparseFlag(
        SafeFileHandle handle,
        List<(long Start, long End)> occupied,
        long newEnd)
    {
        if (!OperatingSystem.IsWindows())
            return (false, false, false);

        bool addedRef = false;
        try
        {
            handle.DangerousAddRef(ref addedRef);
            nint rawHandle = handle.DangerousGetHandle();
            if (!IsHandleSparse(rawHandle))
                return (false, false, false);

            byte setSparse = 0; // FILE_SET_SPARSE_BUFFER { BOOLEAN SetSparse = FALSE }

            if (DeviceIoControlSync(handle, rawHandle, FsctlSetSparse, &setSparse, 1) && !IsHandleSparse(rawHandle))
                return (true, true, false);

            // Materialize zeros across any unallocated interior gaps below newEnd and retry clearing FILE_ATTRIBUTE_SPARSE_FILE.
            byte[] zeroBuf = new byte[64 * 1024];
            long cursor = 0;
            foreach (var (s, e) in occupied)
            {
                if (s > cursor)
                    WriteZeros(handle, zeroBuf, cursor, Math.Min(s, newEnd) - cursor);
                if (e > cursor)
                    cursor = e;
                if (cursor >= newEnd)
                    break;
            }
            if (cursor < newEnd)
                WriteZeros(handle, zeroBuf, cursor, newEnd - cursor);

            RandomAccess.FlushToDisk(handle);
            bool cleared = DeviceIoControlSync(handle, rawHandle, FsctlSetSparse, &setSparse, 1) && !IsHandleSparse(rawHandle);
            return (true, cleared, !cleared);
        }
        finally
        {
            if (addedRef)
                handle.DangerousRelease();
        }
    }

    private static void WriteZeros(SafeFileHandle handle, byte[] zeroBuf, long offset, long length)
    {
        long rem = length;
        long pos = offset;
        while (rem > 0)
        {
            int n = (int)Math.Min(zeroBuf.Length, rem);
            RandomAccess.Write(handle, zeroBuf.AsSpan(0, n), pos);
            pos += n;
            rem -= n;
        }
    }

    private static void AddInterval(List<(long Start, long End)> intervals, long start, long end)
    {
        if (end <= start) return;
        intervals.Add((start, end));
        intervals.Sort((a, b) => a.Start != b.Start ? a.Start.CompareTo(b.Start) : a.End.CompareTo(b.End));
    }

    private static void RemoveExactInterval(List<(long Start, long End)> intervals, long start, long end)
    {
        for (int i = 0; i < intervals.Count; i++)
        {
            if (intervals[i].Start == start && intervals[i].End == end)
            {
                intervals.RemoveAt(i);
                return;
            }
        }
    }

    private static long FindLowestFreeSlot(List<(long Start, long End)> sortedOccupied, long neededLen, long maxExclusiveStart)
    {
        long cursor = VhdxMiB;
        foreach (var (s, e) in sortedOccupied)
        {
            if (cursor + neededLen <= s && cursor < maxExclusiveStart)
                return cursor;
            if (e > cursor)
            {
                cursor = e;
                long rem = cursor % VhdxMiB;
                if (rem != 0)
                    cursor += VhdxMiB - rem;
            }
            if (cursor >= maxExclusiveStart)
                return -1;
        }
        return cursor < maxExclusiveStart ? cursor : -1;
    }
}
