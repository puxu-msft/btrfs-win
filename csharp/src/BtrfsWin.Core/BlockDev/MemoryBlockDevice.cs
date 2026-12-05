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

    public void Dispose()
    {
        _lock.Dispose();
    }
}
