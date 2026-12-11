using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;

namespace BtrfsWin.Core.BlockDev;

/// <summary>
/// Windows native SCSI ZBC passthrough backend via <c>IOCTL_SCSI_PASS_THROUGH_DIRECT</c> (0x0004D014).
/// Supports both Host-Managed SMR LUNs (<c>\\.\ScsiN:path:target:lun</c>) and Host-Aware SMR drives (<c>\\.\PhysicalDriveN</c>).
/// </summary>
[SupportedOSPlatform("windows")]
public sealed unsafe class WindowsZbcBlockDevice : IZonedBlockDevice
{
    private const uint IoctlScsiPassThroughDirect = 0x0004D014;
    private const uint GenericRead = 0x80000000;
    private const uint GenericWrite = 0x40000000;
    private const uint FileShareRead = 0x00000001;
    private const uint FileShareWrite = 0x00000002;
    private const uint OpenExisting = 3;

    private const byte ScsiIoctlDataOut = 0;
    private const byte ScsiIoctlDataIn = 1;
    private const byte ScsiIoctlDataUnspecified = 2;
    private const int SenseSize = 64;
    private const uint DefaultTimeoutSec = 30;
    private const int MaxTransferBytes = 512 * 1024;

    [StructLayout(LayoutKind.Sequential)]
    internal struct ScsiPassThroughDirect
    {
        public ushort Length;
        public byte ScsiStatus;
        public byte PathId;
        public byte TargetId;
        public byte Lun;
        public byte CdbLength;
        public byte SenseInfoLength;
        public byte DataIn;
        public byte Pad0;
        public byte Pad1;
        public byte Pad2;
        public uint DataTransferLength;
        public uint TimeOutValue;
        public nint DataBuffer;
        public uint SenseInfoOffset;
        public fixed byte Cdb[16];
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ScsiPassThroughDirectWithBuf
    {
        public ScsiPassThroughDirect Sptd;
        public fixed byte Sense[SenseSize];
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        nint lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        nint hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(
        SafeFileHandle hDevice,
        uint dwIoControlCode,
        void* lpInBuffer,
        uint nInBufferSize,
        void* lpOutBuffer,
        uint nOutBufferSize,
        out uint lpBytesReturned,
        nint lpOverlapped);

    private readonly Lock _lock = new();
    private readonly SafeFileHandle _handle;
    private readonly ScsiAddress _addr;
    private readonly bool _hasAddr;
    private readonly bool _readOnly;
    private long _size;
    private int _sectorSize;
    private ZonedInfo _info;
    private bool _disposed;

    private WindowsZbcBlockDevice(SafeFileHandle handle, ScsiAddress addr, bool hasAddr, bool readOnly)
    {
        _handle = handle;
        _addr = addr;
        _hasAddr = hasAddr;
        _readOnly = readOnly;
    }

    public static WindowsZbcBlockDevice Open(string path, bool readOnly)
    {
        bool isScsi = ScsiZbcCodec.TryParseScsiAddressPath(path, out var addr);
        string openPath = isScsi ? addr.PortPath : path;

        var handle = CreateFileW(
            openPath,
            GenericRead | GenericWrite,
            FileShareRead | FileShareWrite,
            0,
            OpenExisting,
            0,
            0);
        if (handle.IsInvalid)
        {
            int err = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw new IOException($"blockdev zbc: CreateFileW '{openPath}' failed: {new Win32Exception(err).Message}", err);
        }

        var dev = new WindowsZbcBlockDevice(handle, addr, isScsi, readOnly);
        try
        {
            dev.ProbeGeometry();
            return dev;
        }
        catch
        {
            dev.Dispose();
            throw;
        }
    }

    private void ExecScsiLocked(string op, ReadOnlySpan<byte> cdb, byte dataIn, Span<byte> dataBuf)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ScsiPassThroughDirectWithBuf req = default;
        req.Sptd.Length = (ushort)sizeof(ScsiPassThroughDirect);
        if (_hasAddr)
        {
            req.Sptd.PathId = _addr.PathId;
            req.Sptd.TargetId = _addr.TargetId;
            req.Sptd.Lun = _addr.Lun;
        }
        req.Sptd.CdbLength = (byte)cdb.Length;
        req.Sptd.SenseInfoLength = SenseSize;
        req.Sptd.DataIn = dataIn;
        req.Sptd.DataTransferLength = (uint)dataBuf.Length;
        req.Sptd.TimeOutValue = DefaultTimeoutSec;
        req.Sptd.SenseInfoOffset = (uint)Marshal.OffsetOf<ScsiPassThroughDirectWithBuf>(nameof(ScsiPassThroughDirectWithBuf.Sense));
        for (int i = 0; i < cdb.Length && i < 16; i++)
            req.Sptd.Cdb[i] = cdb[i];

        fixed (byte* pData = dataBuf)
        {
            if (dataBuf.Length > 0)
                req.Sptd.DataBuffer = (nint)pData;
            uint reqSize = (uint)sizeof(ScsiPassThroughDirectWithBuf);
            if (!DeviceIoControl(_handle, IoctlScsiPassThroughDirect, &req, reqSize, &req, reqSize, out _, 0))
            {
                int err = Marshal.GetLastWin32Error();
                throw new IOException($"blockdev zbc: {op} DeviceIoControl failed: {new Win32Exception(err).Message}", err);
            }
        }

        var senseSpan = new ReadOnlySpan<byte>(req.Sense, SenseSize);
        var mapped = ScsiZbcCodec.MapSenseError(op, req.Sptd.ScsiStatus, senseSpan);
        if (mapped is not null)
            throw mapped;
    }

    private void ProbeGeometry()
    {
        lock (_lock)
        {
            byte[] inqBuf = new byte[96];
            ExecScsiLocked("INQUIRY", ScsiZbcCodec.BuildInquiryCdb((ushort)inqBuf.Length), ScsiIoctlDataIn, inqBuf);
            var inq = ScsiZbcCodec.ParseInquiry(inqBuf);

            ZonedModel model = ZonedModel.None;
            if (inq.PeripheralDeviceType == ScsiZbcCodec.PdtHostManaged)
            {
                model = ZonedModel.HostManaged;
            }
            else if (inq.PeripheralDeviceType == ScsiZbcCodec.PdtDirectAccess)
            {
                try
                {
                    byte[] b1Buf = new byte[64];
                    ExecScsiLocked("INQUIRY(VPD 0xB1)", ScsiZbcCodec.BuildInquiryVpdCdb(ScsiZbcCodec.VpdBlockDeviceChars, (ushort)b1Buf.Length), ScsiIoctlDataIn, b1Buf);
                    if (ScsiZbcCodec.ParseVpdB1(b1Buf).ZonedField == 0x01)
                        model = ZonedModel.HostAware;
                }
                catch { }
            }
            if (model == ZonedModel.None)
                throw new ZonedDeviceException(ZonedErrorKind.NotZoned, $"PDT=0x{inq.PeripheralDeviceType:x2} '{inq.Vendor}' '{inq.Product}' is not a ZBC zoned device");

            uint maxOpen = 0;
            try
            {
                byte[] b6Buf = new byte[64];
                ExecScsiLocked("INQUIRY(VPD 0xB6)", ScsiZbcCodec.BuildInquiryVpdCdb(ScsiZbcCodec.VpdZonedBlockDeviceChars, (ushort)b6Buf.Length), ScsiIoctlDataIn, b6Buf);
                var b6 = ScsiZbcCodec.ParseVpdB6(b6Buf);
                if (b6.MaxOpenSwr != 0xFFFFFFFFu)
                    maxOpen = b6.MaxOpenSwr;
            }
            catch { }

            byte[] rcBuf = new byte[32];
            ExecScsiLocked("READ CAPACITY(16)", ScsiZbcCodec.BuildReadCapacity16Cdb((uint)rcBuf.Length), ScsiIoctlDataIn, rcBuf);
            var rc = ScsiZbcCodec.ParseReadCapacity16(rcBuf);
            _sectorSize = (int)rc.LogicalBlockLength;
            _size = (long)rc.TotalBytes;

            byte[] rzBuf = new byte[ScsiZbcCodec.ReportZonesHeaderSize + ScsiZbcCodec.ReportZonesDescSize * 64];
            ExecScsiLocked("REPORT ZONES", ScsiZbcCodec.BuildReportZonesCdb(0, (uint)rzBuf.Length), ScsiIoctlDataIn, rzBuf);
            var rz = ScsiZbcCodec.ParseReportZones(rzBuf, rc.LogicalBlockLength);
            if (rz.Zones.Length == 0)
                throw new InvalidDataException("blockdev zbc: REPORT ZONES returned 0 zones");

            ulong zoneSize = rz.Zones[0].Length;
            if (zoneSize == 0 || (zoneSize & (zoneSize - 1)) != 0)
                throw new InvalidDataException($"blockdev zbc: non-power-of-2 zone size {zoneSize}");
            uint nrZones = (uint)(((ulong)_size + zoneSize - 1) / zoneSize);
            _info = new ZonedInfo(model, zoneSize, nrZones, maxOpen, 0, Emulated: false);
        }
    }

    public long Size => _size;
    public int SectorSize => _sectorSize;
    public bool ReadOnly => _readOnly;
    public ZonedInfo ZonedInfo => _info;

    public ZoneInfo[] ReportZones(ulong startByte, uint maxZones)
    {
        lock (_lock)
        {
            uint target = maxZones == 0 || maxZones > _info.NumZones ? _info.NumZones : maxZones;
            var result = new List<ZoneInfo>((int)Math.Min(target, 1024));
            ulong curLba = startByte / (ulong)_sectorSize;
            ulong maxLba = (ulong)_size / (ulong)_sectorSize;
            const int batch = 512;
            byte[] buf = new byte[ScsiZbcCodec.ReportZonesHeaderSize + ScsiZbcCodec.ReportZonesDescSize * batch];

            while (result.Count < target && curLba < maxLba)
            {
                uint want = Math.Min(target - (uint)result.Count, (uint)batch);
                uint allocLen = (uint)(ScsiZbcCodec.ReportZonesHeaderSize + ScsiZbcCodec.ReportZonesDescSize * want);
                ExecScsiLocked("REPORT ZONES", ScsiZbcCodec.BuildReportZonesCdb(curLba, allocLen), ScsiIoctlDataIn, buf.AsSpan(0, (int)allocLen));
                var rz = ScsiZbcCodec.ParseReportZones(buf.AsSpan(0, (int)allocLen), (uint)_sectorSize);
                if (rz.Zones.Length == 0)
                    break;
                foreach (var z in rz.Zones)
                {
                    if (result.Count >= target) break;
                    result.Add(z);
                }
                var last = rz.Zones[^1];
                curLba = (last.Start + last.Length) / (ulong)_sectorSize;
            }
            return result.ToArray();
        }
    }

    private void ExecZoneMgmt(string op, byte sa, ulong zoneStart)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zbc: device is read-only");
        if (zoneStart % _info.ZoneSize != 0)
            throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, $"zone start 0x{zoneStart:x} not aligned to 0x{_info.ZoneSize:x}");
        lock (_lock)
        {
            ExecScsiLocked(op, ScsiZbcCodec.BuildZbcOutCdb(sa, zoneStart / (ulong)_sectorSize), ScsiIoctlDataUnspecified, Span<byte>.Empty);
        }
    }

    public void ResetZone(ulong zoneStart) => ExecZoneMgmt("RESET WRITE POINTER", ScsiZbcCodec.SaResetWritePointer, zoneStart);
    public void OpenZone(ulong zoneStart) => ExecZoneMgmt("OPEN ZONE", ScsiZbcCodec.SaOpenZone, zoneStart);
    public void CloseZone(ulong zoneStart) => ExecZoneMgmt("CLOSE ZONE", ScsiZbcCodec.SaCloseZone, zoneStart);
    public void FinishZone(ulong zoneStart) => ExecZoneMgmt("FINISH ZONE", ScsiZbcCodec.SaFinishZone, zoneStart);

    public int ReadAt(Span<byte> buffer, long offset)
    {
        if (buffer.IsEmpty) return 0;
        if (offset < 0 || offset + buffer.Length > _size)
            throw new ArgumentOutOfRangeException(nameof(offset));

        lock (_lock)
        {
            long ss = _sectorSize;
            long alignedOff = (offset / ss) * ss;
            long end = offset + buffer.Length;
            long alignedEnd = ((end + ss - 1) / ss) * ss;
            long totalAligned = alignedEnd - alignedOff;

            byte[] bounce = new byte[Math.Min(totalAligned, MaxTransferBytes)];
            long done = 0;
            while (done < totalAligned)
            {
                int step = (int)Math.Min(totalAligned - done, bounce.Length);
                ulong lba = (ulong)((alignedOff + done) / ss);
                uint blks = (uint)(step / ss);
                ExecScsiLocked("READ(16)", ScsiZbcCodec.BuildRead16Cdb(lba, blks), ScsiIoctlDataIn, bounce.AsSpan(0, step));
                long chunkStart = alignedOff + done;
                long chunkEnd = chunkStart + step;
                long ovStart = Math.Max(chunkStart, offset);
                long ovEnd = Math.Min(chunkEnd, end);
                if (ovEnd > ovStart)
                    bounce.AsSpan((int)(ovStart - chunkStart), (int)(ovEnd - ovStart)).CopyTo(buffer.Slice((int)(ovStart - offset), (int)(ovEnd - ovStart)));
                done += step;
            }
            return buffer.Length;
        }
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zbc: device is read-only");
        if (buffer.IsEmpty) return 0;
        if (offset < 0 || offset + buffer.Length > _size)
            throw new ArgumentOutOfRangeException(nameof(offset));
        long ss = _sectorSize;
        if (offset % ss != 0 || buffer.Length % ss != 0)
            throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, $"ZBC WRITE(16) off={offset} len={buffer.Length} not aligned to {ss}");

        lock (_lock)
        {
            byte[] bounce = new byte[Math.Min(buffer.Length, MaxTransferBytes)];
            int done = 0;
            while (done < buffer.Length)
            {
                int step = Math.Min(buffer.Length - done, bounce.Length);
                buffer.Slice(done, step).CopyTo(bounce);
                ulong lba = (ulong)((offset + done) / ss);
                uint blks = (uint)(step / ss);
                ExecScsiLocked("WRITE(16)", ScsiZbcCodec.BuildWrite16Cdb(lba, blks), ScsiIoctlDataOut, bounce.AsSpan(0, step));
                done += step;
            }
            return buffer.Length;
        }
    }

    public ulong ZoneAppend(ulong zoneStart, ReadOnlySpan<byte> data)
    {
        var zones = ReportZones(zoneStart, 1);
        if (zones.Length == 0 || zones[0].Start != zoneStart)
            throw new ArgumentOutOfRangeException(nameof(zoneStart));
        ulong wp = zones[0].WritePointer;
        WriteAt(data, (long)wp);
        return wp;
    }

    public void Sync()
    {
        if (_readOnly) return;
        lock (_lock)
        {
            ExecScsiLocked("SYNCHRONIZE CACHE(16)", ScsiZbcCodec.BuildSyncCache16Cdb(), ScsiIoctlDataUnspecified, Span<byte>.Empty);
        }
    }

    public bool Discard(long offset, long length) => false;

    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed) return;
            _handle.Dispose();
            _disposed = true;
        }
    }
}
