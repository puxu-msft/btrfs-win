using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Tests;

/// <summary>
/// Reusable, extensible crash-simulation and fault-injection block device test harness.
/// Models two distinct storage layers:
/// - Volatile image (OS page cache): receives all <see cref="WriteAt"/> and <see cref="Discard"/> calls immediately.
/// - Durable image (physical platter/flash): updated ONLY on successful <see cref="Sync"/> barriers.
/// Supports:
/// - True zero-on-discard TRIM verification (catches any TRIM against live/reused/pinned extents)
/// - Deterministic barrier hooks (<see cref="OnPreSbSync"/>, <see cref="OnSync"/>) eliminating flaky Thread.Sleep races
/// - Process-crash reopen (<see cref="OpenVolatileView"/>) vs sudden machine power loss (<see cref="SimulatePowerLoss"/>)
/// - Partial superblock mirror flush (<see cref="SimulatePartialSuperblockMirrorFlush"/>)
/// </summary>
internal sealed class CrashSimBlockDevice : IBlockDevice
{
    private readonly Lock _lock = new();
    private readonly byte[] _volatileImage;
    private readonly byte[] _durableImage;
    private bool _hadUnflushedNonSbWrite;
    private bool _hadUnflushedSbWrite;

    public long Size => _volatileImage.LongLength;
    public int SectorSize { get; }
    public bool ReadOnly => false;

    public bool ZeroOnDiscard { get; set; }
    public bool FailNextWrite { get; set; }
    public bool FailNextSuperblockWrite { get; set; }
    public bool ShortNextSuperblockWrite { get; set; }
    public bool FailNextSync { get; set; }
    public bool FailNextPreSbSync { get; set; }
    public int SyncDelayMs { get; set; }

    /// <summary>
    /// Optional deterministic hook invoked right before a Sync() that flushes non-superblock writes (pre_sb_sync).
    /// </summary>
    public Action? OnPreSbSync { get; set; }

    /// <summary>
    /// Optional deterministic hook invoked on every Sync() before flushing the volatile image to durable storage.
    /// </summary>
    public Action? OnSync { get; set; }

    public int PreSbSyncCount { get; private set; }
    public int PostSbSyncCount { get; private set; }
    public int TotalSyncCount { get; private set; }
    public bool SawSbWriteBeforePreSync { get; private set; }
    public List<(long Offset, long Length)> Discards { get; } = [];

    public CrashSimBlockDevice(long sizeBytes, int sectorSize = 512, bool zeroOnDiscard = false)
    {
        _volatileImage = new byte[sizeBytes];
        _durableImage = new byte[sizeBytes];
        SectorSize = sectorSize;
        ZeroOnDiscard = zeroOnDiscard;
    }

    public CrashSimBlockDevice(byte[] initialDurableImage, int sectorSize = 512, bool zeroOnDiscard = false)
    {
        _volatileImage = (byte[])initialDurableImage.Clone();
        _durableImage = (byte[])initialDurableImage.Clone();
        SectorSize = sectorSize;
        ZeroOnDiscard = zeroOnDiscard;
    }

    public void ResetStats()
    {
        lock (_lock)
        {
            PreSbSyncCount = 0;
            PostSbSyncCount = 0;
            TotalSyncCount = 0;
            SawSbWriteBeforePreSync = false;
            Discards.Clear();
        }
    }

    /// <summary>
    /// Opens a fresh independent <see cref="IBlockDevice"/> handle viewing the current OS page cache
    /// (including unsynced writes), modeling a process crash + restart without machine power loss.
    /// Disposing the returned handle does NOT dispose this <see cref="CrashSimBlockDevice"/>.
    /// </summary>
    public IBlockDevice OpenVolatileView(bool readOnly = false) => new ViewHandle(this, readOnly);

    /// <summary>
    /// Opens a read-only snapshot of the durable (already Sync'd) disk image, modeling immediate machine power loss.
    /// </summary>
    public MemoryBlockDevice OpenDurableSnapshotReadOnly()
    {
        byte[] copy;
        lock (_lock)
            copy = (byte[])_durableImage.Clone();
        return new MemoryBlockDevice(copy, SectorSize, readOnly: true);
    }

    /// <summary>
    /// Discards all unsynced OS page cache writes by resetting the volatile image back to the durable image,
    /// modeling a sudden machine power loss.
    /// </summary>
    public void SimulatePowerLoss()
    {
        lock (_lock)
        {
            Buffer.BlockCopy(_durableImage, 0, _volatileImage, 0, _durableImage.Length);
            _hadUnflushedNonSbWrite = false;
            _hadUnflushedSbWrite = false;
        }
    }

    /// <summary>
    /// Models a torn superblock power loss where all non-superblock data/tree blocks were already durable
    /// (pre_sb_sync succeeded), ONLY the specified superblock mirror index reached durable storage,
    /// and the remaining superblock mirrors were lost on power failure.
    /// </summary>
    public void SimulatePartialSuperblockMirrorFlush(int flushedMirrorIndex)
    {
        lock (_lock)
        {
            long targetOff = BtrfsConstants.SuperblockOffsets[flushedMirrorIndex];
            if (targetOff + BtrfsConstants.SuperblockSize <= _durableImage.LongLength)
            {
                Buffer.BlockCopy(
                    _volatileImage,
                    checked((int)targetOff),
                    _durableImage,
                    checked((int)targetOff),
                    BtrfsConstants.SuperblockSize);
            }
            Buffer.BlockCopy(_durableImage, 0, _volatileImage, 0, _durableImage.Length);
            _hadUnflushedNonSbWrite = false;
            _hadUnflushedSbWrite = false;
        }
    }

    /// <summary>
    /// Corrupts a single byte in BOTH volatile and durable images (e.g., simulating silent bit-rot on a DUP replica).
    /// </summary>
    public void CorruptByte(long offset, byte xorMask = 0xFF)
    {
        lock (_lock)
        {
            _volatileImage[offset] ^= xorMask;
            _durableImage[offset] ^= xorMask;
        }
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        if (offset < 0 || offset + buffer.Length > _volatileImage.LongLength)
            throw new ArgumentOutOfRangeException(nameof(offset));
        lock (_lock)
        {
            _volatileImage.AsSpan(checked((int)offset), buffer.Length).CopyTo(buffer);
            return buffer.Length;
        }
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        if (offset < 0 || offset + buffer.Length > _volatileImage.LongLength)
            throw new ArgumentOutOfRangeException(nameof(offset));

        bool isSb = IsSuperblockOffset(offset);
        lock (_lock)
        {
            if (FailNextWrite && !isSb)
            {
                FailNextWrite = false;
                throw new IOException("crash-sim: injected non-superblock write failure");
            }
            if (FailNextSuperblockWrite && isSb)
            {
                FailNextSuperblockWrite = false;
                throw new IOException("crash-sim: injected superblock write failure");
            }
            if (ShortNextSuperblockWrite && isSb)
            {
                ShortNextSuperblockWrite = false;
                int partial = Math.Max(1, buffer.Length / 2);
                buffer[..partial].CopyTo(_volatileImage.AsSpan(checked((int)offset), partial));
                return partial;
            }

            if (isSb)
            {
                if (_hadUnflushedNonSbWrite)
                    SawSbWriteBeforePreSync = true;
                _hadUnflushedSbWrite = true;
            }
            else
            {
                _hadUnflushedNonSbWrite = true;
            }

            buffer.CopyTo(_volatileImage.AsSpan(checked((int)offset), buffer.Length));
            return buffer.Length;
        }
    }

    public void Sync()
    {
        bool isPreSb;
        Action? preSbHook;
        Action? syncHook;
        int delayMs;
        lock (_lock)
        {
            isPreSb = _hadUnflushedNonSbWrite;
            preSbHook = isPreSb ? OnPreSbSync : null;
            syncHook = OnSync;
            delayMs = SyncDelayMs;
        }

        // Invoke synchronization hooks outside _lock so concurrent threads can still issue reads/writes cleanly.
        preSbHook?.Invoke();
        syncHook?.Invoke();
        if (delayMs > 0)
            Thread.Sleep(delayMs);

        lock (_lock)
        {
            if (FailNextPreSbSync && _hadUnflushedNonSbWrite)
            {
                FailNextPreSbSync = false;
                throw new IOException("crash-sim: injected pre_sb_sync failure");
            }
            if (FailNextSync)
            {
                FailNextSync = false;
                throw new IOException("crash-sim: injected sync failure");
            }

            Buffer.BlockCopy(_volatileImage, 0, _durableImage, 0, _volatileImage.Length);
            TotalSyncCount++;
            if (_hadUnflushedNonSbWrite)
            {
                PreSbSyncCount++;
                _hadUnflushedNonSbWrite = false;
            }
            if (_hadUnflushedSbWrite)
            {
                PostSbSyncCount++;
                _hadUnflushedSbWrite = false;
            }
        }
    }

    public bool Discard(long offset, long length)
    {
        if (length <= 0)
            return false;
        if (offset < 0 || offset + length > _volatileImage.LongLength)
            throw new ArgumentOutOfRangeException(nameof(offset));

        lock (_lock)
        {
            Discards.Add((offset, length));
            if (ZeroOnDiscard)
            {
                Array.Clear(_volatileImage, checked((int)offset), checked((int)length));
                _hadUnflushedNonSbWrite = true;
            }
        }
        return true;
    }

    public void Dispose()
    {
        // Backing buffers remain inspectable across simulated process restarts until GC collects CrashSimBlockDevice.
    }

    private static bool IsSuperblockOffset(long offset)
    {
        foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
        {
            if (offset == sbOff)
                return true;
        }
        return false;
    }

    private sealed class ViewHandle(CrashSimBlockDevice owner, bool readOnly) : IBlockDevice
    {
        public long Size => owner.Size;
        public int SectorSize => owner.SectorSize;
        public bool ReadOnly => readOnly;

        public int ReadAt(Span<byte> buffer, long offset) => owner.ReadAt(buffer, offset);

        public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
        {
            if (readOnly)
                throw new InvalidOperationException("crash-sim: view handle is read-only");
            return owner.WriteAt(buffer, offset);
        }

        public void Sync()
        {
            if (!readOnly)
                owner.Sync();
        }

        public bool Discard(long offset, long length)
        {
            if (readOnly)
                throw new InvalidOperationException("crash-sim: view handle is read-only");
            return owner.Discard(offset, length);
        }

        public void Dispose() { }
    }
}
