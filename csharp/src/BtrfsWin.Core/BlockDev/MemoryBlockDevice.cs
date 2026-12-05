namespace BtrfsWin.Core.BlockDev;

public sealed class MemoryBlockDevice : IBlockDevice
{
    private readonly ReaderWriterLockSlim _lock = new();
    private readonly byte[] _data;

    public long Size => _data.Length;
    public int SectorSize { get; }
    public bool ReadOnly { get; }

    public MemoryBlockDevice(byte[] data, int sectorSize = BlockDeviceFactory.DefaultSectorSize, bool readOnly = false)
    {
        _data = data ?? throw new ArgumentNullException(nameof(data));
        SectorSize = sectorSize > 0 ? sectorSize : BlockDeviceFactory.DefaultSectorSize;
        ReadOnly = readOnly;
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        _lock.EnterReadLock();
        try
        {
            if (offset < 0 || offset + buffer.Length > _data.Length)
                throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: read out of bounds (off={offset}, len={buffer.Length}, size={_data.Length})");
            _data.AsSpan((int)offset, buffer.Length).CopyTo(buffer);
            return buffer.Length;
        }
        finally
        {
            _lock.ExitReadLock();
        }
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        _lock.EnterWriteLock();
        try
        {
            if (offset < 0 || offset + buffer.Length > _data.Length)
                throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: write out of bounds (off={offset}, len={buffer.Length}, size={_data.Length})");
            buffer.CopyTo(_data.AsSpan((int)offset, buffer.Length));
            return buffer.Length;
        }
        finally
        {
            _lock.ExitWriteLock();
        }
    }

    public void Sync() { }

    public bool Discard(long offset, long length)
    {
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        if (length <= 0)
            return false;
        if (offset < 0 || offset + length > _data.Length)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: discard out of bounds (off={offset}, len={length}, size={_data.Length})");
        _lock.EnterWriteLock();
        try
        {
            _data.AsSpan((int)offset, (int)length).Clear();
            return true;
        }
        finally
        {
            _lock.ExitWriteLock();
        }
    }

    public void Dispose()
    {
        _lock.Dispose();
    }
}
