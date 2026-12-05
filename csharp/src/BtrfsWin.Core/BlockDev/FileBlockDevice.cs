using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

public sealed class FileBlockDevice : IBlockDevice
{
    private readonly SafeFileHandle _handle;
    private bool _disposed;

    public long Size { get; }
    public int SectorSize => BlockDeviceFactory.DefaultSectorSize;
    public bool ReadOnly { get; }

    private FileBlockDevice(SafeFileHandle handle, long size, bool readOnly)
    {
        _handle = handle;
        Size = size;
        ReadOnly = readOnly;
    }

    public static FileBlockDevice Open(string path, bool readOnly)
    {
        var access = readOnly ? FileAccess.Read : FileAccess.ReadWrite;
        var handle = File.OpenHandle(path, FileMode.Open, access, FileShare.ReadWrite, FileOptions.RandomAccess);
        try
        {
            long length = RandomAccess.GetLength(handle);
            return new FileBlockDevice(handle, length, readOnly);
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (offset < 0 || offset + buffer.Length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: read out of bounds (off={offset}, len={buffer.Length}, size={Size})");

        int total = 0;
        while (total < buffer.Length)
        {
            int n = RandomAccess.Read(_handle, buffer[total..], offset + total);
            if (n == 0)
                throw new EndOfStreamException($"blockdev: unexpected EOF at off={offset + total}");
            total += n;
        }
        return total;
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        if (offset < 0 || offset + buffer.Length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: write out of bounds (off={offset}, len={buffer.Length}, size={Size})");

        RandomAccess.Write(_handle, buffer, offset);
        return buffer.Length;
    }

    public void Sync()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (!ReadOnly)
            RandomAccess.FlushToDisk(_handle);
    }

    public void Dispose()
    {
        if (!_disposed)
        {
            _disposed = true;
            _handle.Dispose();
        }
    }
}
