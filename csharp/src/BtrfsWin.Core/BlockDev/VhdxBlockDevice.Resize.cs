using System.Buffers.Binary;
using BtrfsWin.Core.Btrfs;
using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

public readonly record struct VhdxResizeReport(
    long OldVirtualSize,
    long NewVirtualSize,
    bool BatRelocated);

public sealed unsafe partial class VhdxBlockDevice
{
    /// <summary>
    /// Resizes a standalone dynamic [MS-VHDX] 1.0 container to <paramref name="newSize"/> bytes.
    /// Growing updates Metadata VirtualDiskSize and expands (or relocates when crossing BAT region capacity)
    /// the BAT per [MS-VHDX] 1.0 with GUID rotation and optional circular-log journaling.
    /// Shrinking fails closed if any allocated payload block overlaps [<paramref name="newSize"/>, oldSize).
    /// </summary>
    public static VhdxResizeReport Resize(string path, ulong newSize, bool enableWriteLog = false)
    {
        const ulong minSize = 4UL * (ulong)VhdxMiB;
        const ulong maxSize = 64UL * 1024 * 1024 * 1024 * 1024; // 64 TiB [MS-VHDX] spec limit

        using var dev = Open(path, readOnly: false, new VhdxOpenOptions { EnableWriteLog = enableWriteLog });
        return dev.ResizeInPlace(path, newSize, minSize, maxSize);
    }

    private VhdxResizeReport ResizeInPlace(string path, ulong newSize, ulong minSize, ulong maxSize)
    {
        _rwLock.EnterWriteLock();
        try
        {
            var handle = _handle ?? throw new ObjectDisposedException(nameof(VhdxBlockDevice));
            if (_hasParent)
                throw new InvalidOperationException($"vhdx resize: cannot resize differencing VHDX '{path}'");
            if (_leaveAllocated)
                throw new NotSupportedException($"vhdx resize: fixed-size VHDX '{path}' resize is not supported (only dynamic VHDX containers are supported)");
            if (_vdsItemOff == 0 || _metaFileOff < VhdxMiB)
                throw new IOException($"vhdx resize: missing VirtualDiskSize metadata entry in '{path}'");
            if (newSize < minSize || newSize > maxSize)
                throw new ArgumentOutOfRangeException(nameof(newSize), $"vhdx resize: target size {newSize} out of range [{minSize}, {maxSize}]");
            if ((newSize % (ulong)_sectorSize) != 0)
                throw new ArgumentException($"vhdx resize: target size {newSize} must be a multiple of LogicalSectorSize ({_sectorSize})", nameof(newSize));

            ulong oldSize = (ulong)_virtualSize;
            if (newSize == oldSize)
                return new VhdxResizeReport((long)oldSize, (long)newSize, BatRelocated: false);

            if (_pendingBatIndices.Count > 0)
                FlushPendingBatLocked(handle);

            ulong oldPayloadBlocks = (oldSize + _blockSize - 1) / _blockSize;
            ulong newPayloadBlocks = (newSize + _blockSize - 1) / _blockSize;
            ulong oldBatEntries = oldPayloadBlocks > 0 ? oldPayloadBlocks + (oldPayloadBlocks - 1) / _chunkRatio : 0;
            ulong newBatEntries = newPayloadBlocks > 0 ? newPayloadBlocks + (newPayloadBlocks - 1) / _chunkRatio : 0;

            // Fail-closed shrink verification: refuse if any allocated block lies at or past newSize.
            if (newSize < oldSize)
            {
                for (ulong blkIdx = newPayloadBlocks; blkIdx < oldPayloadBlocks; blkIdx++)
                {
                    ulong batIdx = PayloadBatIndex(blkIdx);
                    if (batIdx >= (ulong)_batEntries.Length)
                        continue;
                    ulong state = _batEntries[batIdx] & 0x7UL;
                    if (state is BatStateFullyPresent or BatStatePartiallyPresent)
                    {
                        throw new InvalidOperationException(
                            $"vhdx resize: refusing to shrink '{path}' to {newSize}: payload block {blkIdx} (offset 0x{blkIdx * _blockSize:x}) is allocated; shrink filesystem and run 'vhdx compact' first");
                    }
                }
                ulong rem = newSize % _blockSize;
                if (rem != 0 && newPayloadBlocks > 0)
                {
                    ulong lastBlk = newPayloadBlocks - 1;
                    ulong batIdx = PayloadBatIndex(lastBlk);
                    if (batIdx < (ulong)_batEntries.Length)
                    {
                        ulong entry = _batEntries[batIdx];
                        ulong state = entry & 0x7UL;
                        if (state is BatStateFullyPresent or BatStatePartiallyPresent)
                        {
                            long physOff = (long)((entry >> 20) << 20);
                            byte[] tailBuf = new byte[checked((int)(_blockSize - rem))];
                            ReadExact(handle, tailBuf, physOff + (long)rem);
                            if (!CpuCapabilities.IsAllZero(tailBuf))
                            {
                                throw new InvalidOperationException(
                                    $"vhdx resize: refusing to shrink '{path}' to {newSize}: trailing block {lastBlk} contains non-zero data beyond target size");
                            }
                        }
                    }
                }
            }

            // Rotate FileWriteGuid & DataWriteGuid before container mutation.
            EnsureWriteGuidsRotatedLocked(handle, rotateDataGuid: true);

            // Build updated 4 KiB metadata sector containing VirtualDiskSize.
            long vdsFileOff = _metaFileOff + _vdsItemOff;
            long vdsSecOff = vdsFileOff & ~(VhdxLog.LogSectorSize - 1L);
            byte[] vdsSec = new byte[VhdxLog.LogSectorSize];
            ReadExact(handle, vdsSec, vdsSecOff);
            int inVdsSec = checked((int)(vdsFileOff - vdsSecOff));
            if (inVdsSec + 8 > VhdxLog.LogSectorSize)
                throw new IOException("vhdx resize: VirtualDiskSize crosses 4 KiB sector boundary");
            BinaryPrimitives.WriteUInt64LittleEndian(vdsSec.AsSpan(inVdsSec, 8), newSize);

            ulong neededBatBytes = newBatEntries * 8;
            bool batRelocated = false;

            if (neededBatBytes <= _batLen)
            {
                // Case 1: Existing BAT region accommodates all new BAT entries.
                var updates = new Dictionary<ulong, byte[]>();
                ulong startEntry = newBatEntries > oldBatEntries ? oldBatEntries : newBatEntries;
                ulong endEntry = newBatEntries > oldBatEntries ? newBatEntries : oldBatEntries;

                for (ulong idx = startEntry; idx < endEntry; idx++)
                {
                    long eOff = _batFileOff + (long)idx * 8;
                    ulong sOff = (ulong)(eOff & ~(VhdxLog.LogSectorSize - 1L));
                    if (!updates.TryGetValue(sOff, out byte[]? sec))
                    {
                        sec = new byte[VhdxLog.LogSectorSize];
                        ReadExact(handle, sec, (long)sOff);
                        updates[sOff] = sec;
                    }
                    int inS = (int)(eOff - (long)sOff);
                    BinaryPrimitives.WriteUInt64LittleEndian(sec.AsSpan(inS, 8), 0UL);
                }

                if (_enableWriteLog)
                {
                    // Commit BAT zeroing sectors FIRST (then checkpoint) whenever BAT updates exist,
                    // ensuring enlarged VirtualDiskSize can NEVER be committed before newly exposed BAT tail is zeroed
                    // even when updates span multiple circular-log chunks (CommitJournaledMetadataSectorsLocked sorts by FileOffset).
                    if (updates.Count > 0)
                    {
                        CommitJournaledMetadataSectorsLocked(handle, updates);
                        ResetActiveLogLocked(handle);
                    }
                    CommitJournaledMetadataSectorsLocked(handle, new Dictionary<ulong, byte[]> { [(ulong)vdsSecOff] = vdsSec });
                    ResetActiveLogLocked(handle);
                }
                else
                {
                    if (updates.Count > 0)
                    {
                        foreach (var (sOff, sec) in updates)
                            RandomAccess.Write(handle, sec, (long)sOff);
                        RandomAccess.FlushToDisk(handle);
                    }
                    RandomAccess.Write(handle, vdsSec, vdsSecOff);
                    RandomAccess.FlushToDisk(handle);
                }
            }
            else
            {
                // Case 2: New BAT exceeds existing BAT region length -> relocate BAT to a new 1 MiB-aligned
                // region at _fileEndOff, sync, then update both Region Tables (0x30000 & 0x40000) + VirtualDiskSize.
                ulong newBatLen64 = ((neededBatBytes + (ulong)VhdxMiB - 1) / (ulong)VhdxMiB) * (ulong)VhdxMiB;
                if (newBatLen64 > uint.MaxValue)
                    throw new IOException($"vhdx resize: required BAT length {newBatLen64} exceeds uint32");
                uint newBatLen = (uint)newBatLen64;

                long newBatOff = _fileEndOff;
                long remOff = newBatOff % VhdxMiB;
                if (remOff != 0)
                    newBatOff += VhdxMiB - remOff;
                long newFileEnd = newBatOff + newBatLen;

                RandomAccess.SetLength(handle, newFileEnd);
                byte[] oldBatRaw = new byte[checked((int)(oldBatEntries * 8))];
                if (oldBatRaw.Length > 0)
                {
                    ReadExact(handle, oldBatRaw, _batFileOff);
                    RandomAccess.Write(handle, oldBatRaw, newBatOff);
                }
                byte[] zeroChunk = new byte[128 * 1024];
                for (long pos = oldBatRaw.Length; pos < newBatLen;)
                {
                    int n = (int)Math.Min(zeroChunk.Length, newBatLen - pos);
                    RandomAccess.Write(handle, zeroChunk.AsSpan(0, n), newBatOff + pos);
                    pos += n;
                }
                RandomAccess.FlushToDisk(handle);
                _fileEndOff = newFileEnd;

                // Rebuild Region Table (64 KiB) with updated BAT offset/length and recomputed CRC32C.
                byte[] newReg = (byte[])_regTableBuf.Clone();
                uint entryCount = BinaryPrimitives.ReadUInt32LittleEndian(newReg.AsSpan(8, 4));
                bool foundBatEntry = false;
                for (uint i = 0; i < entryCount && 16 + (i + 1) * 32 <= newReg.Length; i++)
                {
                    int b = 16 + (int)(i * 32);
                    if (newReg.AsSpan(b, 16).SequenceEqual(GuidRegionBat))
                    {
                        BinaryPrimitives.WriteUInt64LittleEndian(newReg.AsSpan(b + 16, 8), (ulong)newBatOff);
                        BinaryPrimitives.WriteUInt32LittleEndian(newReg.AsSpan(b + 24, 4), newBatLen);
                        foundBatEntry = true;
                        break;
                    }
                }
                if (!foundBatEntry)
                    throw new IOException("vhdx resize: BAT entry not found in region table");

                BinaryPrimitives.WriteUInt32LittleEndian(newReg.AsSpan(4, 4), 0);
                uint regCrc = Checksums.Crc32c(newReg);
                BinaryPrimitives.WriteUInt32LittleEndian(newReg.AsSpan(4, 4), regCrc);

                var updates = new Dictionary<ulong, byte[]>();
                foreach (long regOff in new long[] { 0x30000L, 0x40000L })
                {
                    for (int s = 0; s < newReg.Length; s += VhdxLog.LogSectorSize)
                    {
                        byte[] sec = new byte[VhdxLog.LogSectorSize];
                        Buffer.BlockCopy(newReg, s, sec, 0, VhdxLog.LogSectorSize);
                        updates[(ulong)(regOff + s)] = sec;
                    }
                }
                updates[(ulong)vdsSecOff] = vdsSec;

                if (_enableWriteLog)
                {
                    CommitJournaledMetadataSectorsLocked(handle, updates);
                    ResetActiveLogLocked(handle);
                }
                else
                {
                    // Strict 3-barrier non-journaled ordering:
                    // Region Table 1 (0x30000) + Flush -> Region Table 2 (0x40000) + Flush -> VirtualDiskSize + Flush.
                    foreach (long regOff in new long[] { 0x30000L, 0x40000L })
                    {
                        RandomAccess.Write(handle, newReg, regOff);
                        RandomAccess.FlushToDisk(handle);
                    }
                    RandomAccess.Write(handle, vdsSec, vdsSecOff);
                    RandomAccess.FlushToDisk(handle);
                }
                batRelocated = true;
            }

            return new VhdxResizeReport((long)oldSize, (long)newSize, batRelocated);
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }
}
