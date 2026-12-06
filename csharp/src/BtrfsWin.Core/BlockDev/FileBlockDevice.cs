using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// High-concurrency block device backed by a regular image file.
/// Maintains a lazy sharded pool of SafeFileHandles for reads so concurrent threads bypass
/// Windows' per-FILE_OBJECT synchronous I/O mutex while keeping the FastIoRead kernel path.
/// </summary>
public sealed unsafe class FileBlockDevice : IBlockDevice
{
    private const int ReadHandlePoolSize = 16;
    private const int ReadHandlePoolMask = ReadHandlePoolSize - 1;
    private const uint FsctlSetSparse = 0x000900C4u;
    private const uint FsctlSetZeroData = 0x000980C8u;

    [StructLayout(LayoutKind.Sequential)]
    private struct FileZeroDataInformation
    {
        public long FileOffset;
        public long BeyondFinalZero;
    }

    private readonly string _path;
    private readonly SafeFileHandle _primaryHandle;
    private readonly SafeFileHandle?[] _readPool = new SafeFileHandle?[ReadHandlePoolSize];
    private readonly Lock _poolLock = new();
    private int _sparseAttempted;
    private int _sparseSupported;
    private int _disposed;

    public long Size { get; }
    public int SectorSize => BlockDeviceFactory.DefaultSectorSize;
    public bool ReadOnly { get; }

    private FileBlockDevice(string path, SafeFileHandle handle, long size, bool readOnly)
    {
        _path = path;
        _primaryHandle = handle;
        _readPool[0] = handle;
        Size = size;
        ReadOnly = readOnly;
    }

    public static FileBlockDevice Open(string path, bool readOnly)
    {
        var access = readOnly ? FileAccess.Read : FileAccess.ReadWrite;
        // vhdx-multiwriter / OS single-writer lease: RW writers disallow concurrent FileShare.Write across processes!
        var share = readOnly ? FileShare.ReadWrite : FileShare.Read;
        var handle = File.OpenHandle(path, FileMode.Open, access, share, FileOptions.RandomAccess);
        try
        {
            long length = RandomAccess.GetLength(handle);
            return new FileBlockDevice(path, handle, length, readOnly);
        }
        catch
        {
            handle.Dispose();
            throw;
        }
    }

    private SafeFileHandle GetReadHandle()
    {
        int slot = Environment.CurrentManagedThreadId & ReadHandlePoolMask;
        var h = Volatile.Read(ref _readPool[slot]);
        if (h is not null)
            return h;

        lock (_poolLock)
        {
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
            h = _readPool[slot];
            if (h is not null)
                return h;
            h = File.OpenHandle(_path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, FileOptions.RandomAccess);
            Volatile.Write(ref _readPool[slot], h);
            return h;
        }
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (offset < 0 || offset + buffer.Length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: read out of bounds (off={offset}, len={buffer.Length}, size={Size})");

        SafeFileHandle handle = GetReadHandle();
        int total = 0;
        while (total < buffer.Length)
        {
            int n = RandomAccess.Read(handle, buffer[total..], offset + total);
            if (n == 0)
                throw new EndOfStreamException($"blockdev: unexpected EOF at off={offset + total}");
            total += n;
        }
        return total;
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        if (offset < 0 || offset + buffer.Length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: write out of bounds (off={offset}, len={buffer.Length}, size={Size})");

        RandomAccess.Write(_primaryHandle, buffer, offset);
        return buffer.Length;
    }

    public void Sync()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (!ReadOnly)
            RandomAccess.FlushToDisk(_primaryHandle);
    }

    public bool Discard(long offset, long length)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        if (length <= 0)
            return false;
        if (offset < 0 || offset + length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: discard out of bounds (off={offset}, len={length}, size={Size})");
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
            return false;

        bool addedRef = false;
        try
        {
            _primaryHandle.DangerousAddRef(ref addedRef);
            nint rawHandle = _primaryHandle.DangerousGetHandle();
            uint bytesReturned = 0;

            if (Interlocked.Exchange(ref _sparseAttempted, 1) == 0)
            {
                bool ok = DeviceIoControl(rawHandle, FsctlSetSparse, null, 0, null, 0, &bytesReturned, null);
                Volatile.Write(ref _sparseSupported, ok ? 1 : 0);
            }

            if (Volatile.Read(ref _sparseSupported) == 0)
                return false;

            var info = new FileZeroDataInformation
            {
                FileOffset = offset,
                BeyondFinalZero = offset + length,
            };
            return DeviceIoControl(rawHandle, FsctlSetZeroData, &info, (uint)sizeof(FileZeroDataInformation), null, 0, &bytesReturned, null);
        }
        finally
        {
            if (addedRef)
                _primaryHandle.DangerousRelease();
        }
    }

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

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;

        lock (_poolLock)
        {
            for (int i = 1; i < _readPool.Length; i++)
            {
                _readPool[i]?.Dispose();
                _readPool[i] = null;
            }
            _readPool[0] = null;
        }
        _primaryHandle.Dispose();
    }
}
