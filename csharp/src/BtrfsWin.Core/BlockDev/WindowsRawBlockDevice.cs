using System.Buffers.Binary;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace BtrfsWin.Core.BlockDev;

public sealed unsafe class WindowsRawBlockDevice : IBlockDevice
{
    private const uint GenericRead = 0x80000000u;
    private const uint GenericWrite = 0x40000000u;
    private const uint FileShareRead = 0x00000001u;
    private const uint FileShareWrite = 0x00000002u;
    private const uint OpenExisting = 3u;
    private const uint FileFlagNoBuffering = 0x20000000u;
    private const uint FileFlagWriteThrough = 0x80000000u;
    private const uint IoctlDiskGetDriveGeometryEx = 0x000700A0u;
    private const uint IoctlDiskGetLengthInfo = 0x0007405Cu;
    private const uint IoctlStorageManageDataSetAttributes = 0x002D5104u;
    private const uint DeviceDsmActionTrim = 1u;
    private const uint FileBegin = 0u;
    private static readonly nint InvalidHandleValue = new(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct DeviceManageDataSetAttributes
    {
        public uint Size;
        public uint Action;
        public uint Flags;
        public uint ParameterBlockOffset;
        public uint ParameterBlockLength;
        public uint DataSetRangesOffset;
        public uint DataSetRangesLength;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DeviceDataSetRange
    {
        public long StartingOffset;
        public ulong LengthInBytes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TrimRequest
    {
        public DeviceManageDataSetAttributes Header;
        public DeviceDataSetRange Range;
    }

    private readonly Lock _gate = new();
    private nint _handle;
    private bool _disposed;

    public long Size { get; }
    public int SectorSize { get; }
    public bool ReadOnly { get; }

    private WindowsRawBlockDevice(nint handle, long size, int sectorSize, bool readOnly)
    {
        _handle = handle;
        Size = size;
        SectorSize = sectorSize;
        ReadOnly = readOnly;
    }

    public static WindowsRawBlockDevice Open(string path, bool readOnly)
    {
        uint access = GenericRead;
        uint flags = FileFlagNoBuffering;
        uint share = FileShareRead | FileShareWrite;
        if (!readOnly)
        {
            access |= GenericWrite;
            flags |= FileFlagWriteThrough;
            share = FileShareRead; // Single-writer OS sharing guard for raw device RW access
        }

        nint handle;
        fixed (char* pPath = path)
        {
            handle = CreateFileW(pPath, access, share, null, OpenExisting, flags, 0);
        }
        if (handle == InvalidHandleValue || handle == 0)
        {
            int err = Marshal.GetLastPInvokeError();
            throw new IOException($"blockdev: CreateFileW({path}) failed: {new Win32Exception(err).Message}", new Win32Exception(err));
        }

        try
        {
            long size = QueryDiskLength(handle, path);
            int sectorSize = QuerySectorSize(handle);
            return new WindowsRawBlockDevice(handle, size, sectorSize, readOnly);
        }
        catch
        {
            CloseHandle(handle);
            throw;
        }
    }

    private static long QueryDiskLength(nint handle, string path)
    {
        Span<byte> buf = stackalloc byte[8];
        uint returned = 0;
        fixed (byte* pBuf = buf)
        {
            if (!DeviceIoControl(handle, IoctlDiskGetLengthInfo, null, 0, pBuf, (uint)buf.Length, &returned, null))
            {
                int err = Marshal.GetLastPInvokeError();
                throw new IOException($"blockdev: IOCTL_DISK_GET_LENGTH_INFO({path}) failed: {new Win32Exception(err).Message}", new Win32Exception(err));
            }
        }
        if (returned < 8)
            throw new IOException($"blockdev: short IOCTL_DISK_GET_LENGTH_INFO response ({returned} bytes)");
        return BinaryPrimitives.ReadInt64LittleEndian(buf);
    }

    private static int QuerySectorSize(nint handle)
    {
        Span<byte> buf = stackalloc byte[64];
        uint returned = 0;
        fixed (byte* pBuf = buf)
        {
            if (!DeviceIoControl(handle, IoctlDiskGetDriveGeometryEx, null, 0, pBuf, (uint)buf.Length, &returned, null) || returned < 24)
                return BlockDeviceFactory.DefaultSectorSize;
        }
        int bps = (int)BinaryPrimitives.ReadUInt32LittleEndian(buf[20..24]);
        if (bps < 512 || (bps & (bps - 1)) != 0)
            return BlockDeviceFactory.DefaultSectorSize;
        return bps;
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (buffer.Length == 0)
            return 0;
        if (offset < 0 || offset + buffer.Length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: read out of bounds (off={offset}, len={buffer.Length}, size={Size})");

        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            long ss = SectorSize;
            long alignedOff = (offset / ss) * ss;
            long end = offset + buffer.Length;
            long alignedEnd = ((end + ss - 1) / ss) * ss;
            int alignedLen = checked((int)(alignedEnd - alignedOff));

            byte* bounce = (byte*)NativeMemory.AlignedAlloc((nuint)alignedLen, (nuint)SectorSize);
            try
            {
                SeekAndReadAligned(bounce, alignedLen, alignedOff);
                int lead = (int)(offset - alignedOff);
                new ReadOnlySpan<byte>(bounce + lead, buffer.Length).CopyTo(buffer);
                return buffer.Length;
            }
            finally
            {
                NativeMemory.AlignedFree(bounce);
            }
        }
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        if (buffer.Length == 0)
            return 0;
        if (offset < 0 || offset + buffer.Length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: write out of bounds (off={offset}, len={buffer.Length}, size={Size})");

        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            long ss = SectorSize;
            long alignedOff = (offset / ss) * ss;
            long end = offset + buffer.Length;
            long alignedEnd = ((end + ss - 1) / ss) * ss;
            int alignedLen = checked((int)(alignedEnd - alignedOff));

            byte* bounce = (byte*)NativeMemory.AlignedAlloc((nuint)alignedLen, (nuint)SectorSize);
            try
            {
                if (alignedOff != offset || alignedEnd != end)
                    SeekAndReadAligned(bounce, alignedLen, alignedOff);

                int lead = (int)(offset - alignedOff);
                buffer.CopyTo(new Span<byte>(bounce + lead, buffer.Length));
                SeekAndWriteAligned(bounce, alignedLen, alignedOff);
                return buffer.Length;
            }
            finally
            {
                NativeMemory.AlignedFree(bounce);
            }
        }
    }

    private void SeekAndReadAligned(byte* buf, int length, long offset)
    {
        long newPos = 0;
        if (!SetFilePointerEx(_handle, offset, &newPos, FileBegin))
            throw new IOException($"blockdev: SetFilePointerEx({offset}) failed", new Win32Exception(Marshal.GetLastPInvokeError()));

        int total = 0;
        while (total < length)
        {
            uint done = 0;
            if (!ReadFile(_handle, buf + total, (uint)(length - total), &done, null))
                throw new IOException($"blockdev: ReadFile at {offset + total} failed", new Win32Exception(Marshal.GetLastPInvokeError()));
            if (done == 0)
                throw new EndOfStreamException($"blockdev: unexpected EOF on raw device at {offset + total}");
            total += (int)done;
        }
    }

    private void SeekAndWriteAligned(byte* buf, int length, long offset)
    {
        long newPos = 0;
        if (!SetFilePointerEx(_handle, offset, &newPos, FileBegin))
            throw new IOException($"blockdev: SetFilePointerEx({offset}) failed", new Win32Exception(Marshal.GetLastPInvokeError()));

        int total = 0;
        while (total < length)
        {
            uint done = 0;
            if (!WriteFile(_handle, buf + total, (uint)(length - total), &done, null))
                throw new IOException($"blockdev: WriteFile at {offset + total} failed", new Win32Exception(Marshal.GetLastPInvokeError()));
            if (done == 0)
                throw new IOException($"blockdev: short write on raw device at {offset + total}");
            total += (int)done;
        }
    }

    public void Sync()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (ReadOnly)
            return;
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (!FlushFileBuffers(_handle))
                throw new IOException("blockdev: FlushFileBuffers failed", new Win32Exception(Marshal.GetLastPInvokeError()));
        }
    }

    public bool Discard(long offset, long length)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (ReadOnly)
            throw new InvalidOperationException("blockdev: device is read-only");
        if (length <= 0)
            return false;
        if (offset < 0 || offset + length > Size)
            throw new ArgumentOutOfRangeException(nameof(offset), $"blockdev: discard out of bounds (off={offset}, len={length}, size={Size})");

        long ss = SectorSize;
        long alignedStart = ((offset + ss - 1) / ss) * ss;
        long alignedEnd = ((offset + length) / ss) * ss;
        if (alignedEnd <= alignedStart)
            return false;

        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            var req = new TrimRequest
            {
                Header = new DeviceManageDataSetAttributes
                {
                    Size = (uint)sizeof(DeviceManageDataSetAttributes),
                    Action = DeviceDsmActionTrim,
                    Flags = 0,
                    ParameterBlockOffset = 0,
                    ParameterBlockLength = 0,
                    DataSetRangesOffset = (uint)sizeof(DeviceManageDataSetAttributes),
                    DataSetRangesLength = (uint)sizeof(DeviceDataSetRange),
                },
                Range = new DeviceDataSetRange
                {
                    StartingOffset = alignedStart,
                    LengthInBytes = (ulong)(alignedEnd - alignedStart),
                },
            };
            uint returned = 0;
            return DeviceIoControl(_handle, IoctlStorageManageDataSetAttributes, &req, (uint)sizeof(TrimRequest), null, 0, &returned, null);
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (!_disposed)
            {
                _disposed = true;
                if (_handle != InvalidHandleValue && _handle != 0)
                {
                    CloseHandle(_handle);
                    _handle = InvalidHandleValue;
                }
            }
        }
    }

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    private static extern nint CreateFileW(
        char* lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        void* lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        nint hTemplateFile);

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
    private static extern bool SetFilePointerEx(
        nint hFile,
        long liDistanceToMove,
        long* lpNewFilePointer,
        uint dwMoveMethod);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ReadFile(
        nint hFile,
        void* lpBuffer,
        uint nNumberOfBytesToRead,
        uint* lpNumberOfBytesRead,
        void* lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WriteFile(
        nint hFile,
        void* lpBuffer,
        uint nNumberOfBytesToWrite,
        uint* lpNumberOfBytesWritten,
        void* lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool FlushFileBuffers(nint hFile);

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(nint hObject);
}
