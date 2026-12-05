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
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows) || length <= 0)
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

            uint bytesReturned = 0;
            var info = new FileZeroDataInformation
            {
                FileOffset = fileOffset,
                BeyondFinalZero = fileOffset + length,
            };
            return DeviceIoControl(rawHandle, FsctlSetZeroData, &info, (uint)sizeof(FileZeroDataInformation), null, 0, &bytesReturned, null);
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

        WriteBothHeaders(handle, _header);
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

        if (info.ParentLinkage is null && info.ParentLinkage2 is null)
            throw new IOException("vhdx: parent locator missing required parent_linkage GUID");

        return info;
    }

    private static string ResolveParentPath(string childPath, ParentLocatorInfo loc)
    {
        string childDir = Path.GetDirectoryName(Path.GetFullPath(childPath)) ?? Environment.CurrentDirectory;
        var tried = new List<string>(3);

        // [MS-VHDX] §2.2.4.2.6 evaluation order: relative_path -> volume_path -> absolute_win32_path.
        if (!string.IsNullOrWhiteSpace(loc.RelativePath))
        {
            string candidate = Path.GetFullPath(Path.Combine(childDir, loc.RelativePath));
            tried.Add(candidate);
            if (File.Exists(candidate))
                return candidate;
        }

        if (!string.IsNullOrWhiteSpace(loc.VolumePath))
        {
            tried.Add(loc.VolumePath);
            if (File.Exists(loc.VolumePath))
                return loc.VolumePath;
        }

        if (!string.IsNullOrWhiteSpace(loc.AbsoluteWin32Path))
        {
            string abs = loc.AbsoluteWin32Path;
            tried.Add(abs);
            if (File.Exists(abs))
                return abs;
            if (abs.StartsWith(@"\\?\", StringComparison.Ordinal))
            {
                string stripped = abs[4..];
                if (File.Exists(stripped))
                    return stripped;
            }
        }

        throw new FileNotFoundException(
            $"vhdx: unable to locate parent VHDX for '{childPath}' (tried: {string.Join(", ", tried)})");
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
        using var dev = Open(path, readOnly: false, options);
        return dev.CompactInPlace();
    }

    public VhdxCompactReport CompactInPlace()
    {
        if (ReadOnly)
            throw new InvalidOperationException("vhdx: cannot compact read-only VHDX");

        _rwLock.EnterWriteLock();
        try
        {
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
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
                    WriteBatEntryLocked(handle, batIdx, newState);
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

            // Step 3: Relocate highest-offset tail blocks into lowest available 1 MiB-aligned holes.
            movables.Sort((a, b) => b.PhysOffset.CompareTo(a.PhysOffset));

            foreach (var blk in movables)
            {
                RemoveExactInterval(occupied, blk.PhysOffset, blk.PhysOffset + blk.Length);
                long target = FindLowestFreeSlot(occupied, blk.Length, blk.PhysOffset);
                if (target >= 0 && target < blk.PhysOffset)
                {
                    if (!modified)
                    {
                        EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: false);
                        modified = true;
                    }

                    byte[] copyBuf = blk.Length == blockBuf.Length ? blockBuf : new byte[checked((int)blk.Length)];
                    ReadExact(handle, copyBuf, blk.PhysOffset);
                    RandomAccess.Write(handle, copyBuf, target);
                    if (_enableWriteLog)
                        RandomAccess.FlushToDisk(handle);

                    ulong newEntry = (((ulong)target / (ulong)VhdxMiB) << 20) | blk.State;
                    WriteBatEntryLocked(handle, blk.BatIndex, newEntry);
                    blk.PhysOffset = target;
                    moved++;
                }
                AddInterval(occupied, blk.PhysOffset, blk.PhysOffset + blk.Length);
            }

            // Step 4: Truncate host file to highest occupied 1 MiB boundary.
            long newEnd = VhdxMiB;
            foreach (var (_, end) in occupied)
            {
                if (end > newEnd)
                    newEnd = end;
            }
            long rem = newEnd % VhdxMiB;
            if (rem != 0)
                newEnd += VhdxMiB - rem;

            if (newEnd < oldLen)
            {
                if (!modified)
                {
                    EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: false);
                    modified = true;
                }
                if (_logActive)
                    ResetActiveLogLocked(handle);
                RandomAccess.FlushToDisk(handle);
                RandomAccess.SetLength(handle, newEnd);
                _fileEndOff = newEnd;
                RandomAccess.FlushToDisk(handle);
            }
            else if (modified)
            {
                RandomAccess.FlushToDisk(handle);
            }

            // Clear NTFS FILE_ATTRIBUTE_SPARSE_FILE if set by prior Discard so Windows virtdisk.dll / Mount-DiskImage accepts the compacted VHDX.
            _ = TryClearSparseFlag(handle, occupied, newEnd);

            long finalLen = RandomAccess.GetLength(handle);
            long reclaimed = Math.Max(0, oldLen - finalLen);
            return new VhdxCompactReport(oldLen, finalLen, reclaimed, zeroFreed, moved);
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }

    private static bool TryClearSparseFlag(SafeFileHandle handle, List<(long Start, long End)> occupied, long newEnd)
    {
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
            return false;

        bool addedRef = false;
        try
        {
            handle.DangerousAddRef(ref addedRef);
            nint rawHandle = handle.DangerousGetHandle();
            if (!IsHandleSparse(rawHandle))
                return false;

            byte setSparse = 0; // FILE_SET_SPARSE_BUFFER { BOOLEAN SetSparse = FALSE }
            uint bytesReturned = 0;

            if (DeviceIoControl(rawHandle, FsctlSetSparse, &setSparse, 1, null, 0, &bytesReturned, null))
                return true;

            // If any unallocated interior sparse gap remains below newEnd, materialize zeros across those gaps
            // and retry clearing FILE_ATTRIBUTE_SPARSE_FILE so Windows virtdisk.dll / Mount-DiskImage accepts the file.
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
            return DeviceIoControl(rawHandle, FsctlSetSparse, &setSparse, 1, null, 0, &bytesReturned, null);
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
