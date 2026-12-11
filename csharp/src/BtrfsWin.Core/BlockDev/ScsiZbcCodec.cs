using System.Buffers.Binary;
using System.Globalization;
using System.Text;

namespace BtrfsWin.Core.BlockDev;

public readonly record struct ScsiAddress(string PortPath, byte PathId, byte TargetId, byte Lun);
public readonly record struct ScsiInquiryData(byte PeripheralDeviceType, string Vendor, string Product, string Revision);
public readonly record struct ScsiVpdB1(byte ZonedField);
public readonly record struct ScsiVpdB6(bool Urswrz, uint OptimalOpenSwp, uint OptimalNonSeqSwp, uint MaxOpenSwr);
public readonly record struct ScsiReadCapacity16(ulong LastLba, uint LogicalBlockLength, byte RcBasis)
{
    public ulong TotalBytes => (LastLba + 1UL) * LogicalBlockLength;
}
public readonly record struct ScsiReportZonesResult(uint ZoneListLength, byte Same, ulong MaximumLba, ZoneInfo[] Zones);
public readonly record struct ScsiSense(byte ResponseCode, byte SenseKey, byte Asc, byte Ascq)
{
    public override string ToString() => $"SK=0x{SenseKey:x2} ASC=0x{Asc:x2} ASCQ=0x{Ascq:x2}";
}

/// <summary>
/// Platform-independent T10 SCSI SPC-5 / SBC-4 / ZBC-2 CDB encoder, big-endian response decoder,
/// and SCSI Sense error mapper.
/// </summary>
public static class ScsiZbcCodec
{
    public const byte OpInquiry = 0x12;
    public const byte OpRead16 = 0x88;
    public const byte OpWrite16 = 0x8A;
    public const byte OpSyncCache16 = 0x91;
    public const byte OpZbcOut = 0x94;
    public const byte OpZbcIn = 0x95;
    public const byte OpServiceActionIn = 0x9E;

    public const byte SaReadCapacity16 = 0x10;
    public const byte SaReportZones = 0x00;
    public const byte SaCloseZone = 0x01;
    public const byte SaFinishZone = 0x02;
    public const byte SaOpenZone = 0x03;
    public const byte SaResetWritePointer = 0x04;

    public const byte VpdBlockDeviceChars = 0xB1;
    public const byte VpdZonedBlockDeviceChars = 0xB6;

    public const byte PdtDirectAccess = 0x00;
    public const byte PdtHostManaged = 0x14;

    public const byte StatusGood = 0x00;
    public const byte StatusCheckCondition = 0x02;

    public const int ReportZonesHeaderSize = 64;
    public const int ReportZonesDescSize = 64;

    public static bool IsScsiAddressPath(string path)
    {
        if (string.IsNullOrEmpty(path) || !path.StartsWith(@"\\.\", StringComparison.Ordinal))
            return false;
        var rest = path.AsSpan(4);
        return rest.Length >= 5 && rest[..4].Equals("scsi", StringComparison.OrdinalIgnoreCase);
    }

    public static bool TryParseScsiAddressPath(string path, out ScsiAddress addr)
    {
        addr = default;
        if (!IsScsiAddressPath(path))
            return false;
        string[] parts = path[4..].Split(':');
        if (parts.Length != 4)
            throw new ArgumentException($@"blockdev zbc: invalid SCSI path '{path}' (expected \\.\ScsiN:path:target:lun)", nameof(path));
        if (!ushort.TryParse(parts[0].AsSpan(4), NumberStyles.Integer, CultureInfo.InvariantCulture, out _) ||
            !byte.TryParse(parts[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte pid) ||
            !byte.TryParse(parts[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte tid) ||
            !byte.TryParse(parts[3], NumberStyles.Integer, CultureInfo.InvariantCulture, out byte lun))
        {
            throw new ArgumentException($@"blockdev zbc: invalid SCSI address components in '{path}'", nameof(path));
        }
        addr = new ScsiAddress($@"\\.\{parts[0]}:", pid, tid, lun);
        return true;
    }

    public static byte[] BuildInquiryCdb(ushort allocLen)
    {
        var cdb = new byte[6];
        cdb[0] = OpInquiry;
        BinaryPrimitives.WriteUInt16BigEndian(cdb.AsSpan(3, 2), allocLen);
        return cdb;
    }

    public static byte[] BuildInquiryVpdCdb(byte pageCode, ushort allocLen)
    {
        var cdb = new byte[6];
        cdb[0] = OpInquiry;
        cdb[1] = 0x01;
        cdb[2] = pageCode;
        BinaryPrimitives.WriteUInt16BigEndian(cdb.AsSpan(3, 2), allocLen);
        return cdb;
    }

    public static byte[] BuildReadCapacity16Cdb(uint allocLen)
    {
        var cdb = new byte[16];
        cdb[0] = OpServiceActionIn;
        cdb[1] = SaReadCapacity16;
        BinaryPrimitives.WriteUInt32BigEndian(cdb.AsSpan(10, 4), allocLen);
        return cdb;
    }

    public static byte[] BuildReportZonesCdb(ulong startLba, uint allocLen, byte reportingOptions = 0, bool partial = true)
    {
        var cdb = new byte[16];
        cdb[0] = OpZbcIn;
        cdb[1] = SaReportZones;
        BinaryPrimitives.WriteUInt64BigEndian(cdb.AsSpan(2, 8), startLba);
        BinaryPrimitives.WriteUInt32BigEndian(cdb.AsSpan(10, 4), allocLen);
        cdb[14] = (byte)((reportingOptions & 0x3F) | (partial ? 0x80 : 0x00));
        return cdb;
    }

    public static byte[] BuildZbcOutCdb(byte serviceAction, ulong zoneStartLba, bool all = false)
    {
        var cdb = new byte[16];
        cdb[0] = OpZbcOut;
        cdb[1] = (byte)(serviceAction & 0x1F);
        BinaryPrimitives.WriteUInt64BigEndian(cdb.AsSpan(2, 8), zoneStartLba);
        if (all) cdb[14] = 0x01;
        return cdb;
    }

    public static byte[] BuildOpenZoneCdb(ulong zoneStartLba, bool all = false) => BuildZbcOutCdb(SaOpenZone, zoneStartLba, all);
    public static byte[] BuildCloseZoneCdb(ulong zoneStartLba, bool all = false) => BuildZbcOutCdb(SaCloseZone, zoneStartLba, all);
    public static byte[] BuildFinishZoneCdb(ulong zoneStartLba, bool all = false) => BuildZbcOutCdb(SaFinishZone, zoneStartLba, all);
    public static byte[] BuildResetWritePointerCdb(ulong zoneStartLba, bool all = false) => BuildZbcOutCdb(SaResetWritePointer, zoneStartLba, all);

    public static byte[] BuildRead16Cdb(ulong lba, uint numBlocks)
    {
        var cdb = new byte[16];
        cdb[0] = OpRead16;
        BinaryPrimitives.WriteUInt64BigEndian(cdb.AsSpan(2, 8), lba);
        BinaryPrimitives.WriteUInt32BigEndian(cdb.AsSpan(10, 4), numBlocks);
        return cdb;
    }

    public static byte[] BuildWrite16Cdb(ulong lba, uint numBlocks, bool fua = false)
    {
        var cdb = new byte[16];
        cdb[0] = OpWrite16;
        if (fua) cdb[1] = 0x08;
        BinaryPrimitives.WriteUInt64BigEndian(cdb.AsSpan(2, 8), lba);
        BinaryPrimitives.WriteUInt32BigEndian(cdb.AsSpan(10, 4), numBlocks);
        return cdb;
    }

    public static byte[] BuildSyncCache16Cdb()
    {
        var cdb = new byte[16];
        cdb[0] = OpSyncCache16;
        return cdb;
    }

    public static ScsiInquiryData ParseInquiry(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 36)
            throw new InvalidDataException($"blockdev zbc: short INQUIRY response ({buf.Length} < 36)");
        return new ScsiInquiryData(
            (byte)(buf[0] & 0x1F),
            Encoding.ASCII.GetString(buf.Slice(8, 8)).Trim(),
            Encoding.ASCII.GetString(buf.Slice(16, 16)).Trim(),
            Encoding.ASCII.GetString(buf.Slice(32, 4)).Trim());
    }

    public static ScsiVpdB1 ParseVpdB1(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 12)
            throw new InvalidDataException($"blockdev zbc: short VPD 0xB1 response ({buf.Length} < 12)");
        if (buf[1] != VpdBlockDeviceChars)
            throw new InvalidDataException($"blockdev zbc: unexpected VPD page 0x{buf[1]:x2} (want 0xB1)");
        return new ScsiVpdB1((byte)((buf[8] >> 4) & 0x03));
    }

    public static ScsiVpdB6 ParseVpdB6(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 20)
            throw new InvalidDataException($"blockdev zbc: short VPD 0xB6 response ({buf.Length} < 20)");
        if (buf[1] != VpdZonedBlockDeviceChars)
            throw new InvalidDataException($"blockdev zbc: unexpected VPD page 0x{buf[1]:x2} (want 0xB6)");
        return new ScsiVpdB6(
            (buf[4] & 0x01) != 0,
            BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(8, 4)),
            BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(12, 4)),
            BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(16, 4)));
    }

    public static ScsiReadCapacity16 ParseReadCapacity16(ReadOnlySpan<byte> buf)
    {
        if (buf.Length < 16)
            throw new InvalidDataException($"blockdev zbc: short READ CAPACITY(16) response ({buf.Length} < 16)");
        uint lbl = BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(8, 4));
        if (lbl < 512 || (lbl & (lbl - 1)) != 0)
            throw new InvalidDataException($"blockdev zbc: invalid logical block length {lbl}");
        return new ScsiReadCapacity16(
            BinaryPrimitives.ReadUInt64BigEndian(buf.Slice(0, 8)),
            lbl,
            (byte)((buf[12] >> 4) & 0x03));
    }

    public static ScsiReportZonesResult ParseReportZones(ReadOnlySpan<byte> buf, uint logicalBlockBytes)
    {
        if (buf.Length < ReportZonesHeaderSize)
            throw new InvalidDataException($"blockdev zbc: short REPORT ZONES header ({buf.Length} < 64)");
        if (logicalBlockBytes == 0)
            throw new ArgumentOutOfRangeException(nameof(logicalBlockBytes));

        uint listLen = BinaryPrimitives.ReadUInt32BigEndian(buf.Slice(0, 4));
        byte same = (byte)(buf[4] & 0x0F);
        ulong maxLba = BinaryPrimitives.ReadUInt64BigEndian(buf.Slice(8, 8));

        int avail = Math.Min(buf.Length - ReportZonesHeaderSize, (int)Math.Min(listLen, int.MaxValue));
        int count = Math.Max(0, avail / ReportZonesDescSize);
        var zones = new ZoneInfo[count];
        ulong blk = logicalBlockBytes;

        for (int i = 0; i < count; i++)
        {
            var desc = buf.Slice(ReportZonesHeaderSize + i * ReportZonesDescSize, ReportZonesDescSize);
            var zt = (ZoneType)(desc[0] & 0x0F);
            var zc = (ZoneCondition)((desc[1] >> 4) & 0x0F);
            ulong lenLba = BinaryPrimitives.ReadUInt64BigEndian(desc.Slice(8, 8));
            ulong startLba = BinaryPrimitives.ReadUInt64BigEndian(desc.Slice(16, 8));
            ulong wpLba = BinaryPrimitives.ReadUInt64BigEndian(desc.Slice(24, 8));

            ulong start = startLba * blk;
            ulong length = lenLba * blk;
            ulong wp = (zt == ZoneType.Conventional || zc == ZoneCondition.Full) ? start + length : wpLba * blk;
            zones[i] = new ZoneInfo(start, length, length, wp, zt, zc);
        }

        return new ScsiReportZonesResult(listLen, same, maxLba, zones);
    }

    public static bool TryParseSense(ReadOnlySpan<byte> buf, out ScsiSense sense)
    {
        sense = default;
        if (buf.Length < 4)
            return false;
        byte code = (byte)(buf[0] & 0x7F);
        if (code is 0x70 or 0x71)
        {
            if (buf.Length < 14) return false;
            sense = new ScsiSense(code, (byte)(buf[2] & 0x0F), buf[12], buf[13]);
            return true;
        }
        if (code is 0x72 or 0x73)
        {
            sense = new ScsiSense(code, (byte)(buf[1] & 0x0F), buf[2], buf[3]);
            return true;
        }
        return false;
    }

    public static ZonedDeviceException? MapSenseError(string op, byte scsiStatus, ReadOnlySpan<byte> senseBuf)
    {
        if (scsiStatus == StatusGood)
            return null;
        if (!TryParseSense(senseBuf, out var s))
            return new ZonedDeviceException(ZonedErrorKind.IoError, $"blockdev zbc: {op} failed with SCSI status 0x{scsiStatus:x2}");

        if (s.SenseKey == 0x05)
        {
            if (s.Asc == 0x21 && s.Ascq == 0x04)
                return new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, $"blockdev zbc: {op} ({s} UNALIGNED WRITE COMMAND)");
            if (s.Asc == 0x21 && s.Ascq == 0x05)
                return new ZonedDeviceException(ZonedErrorKind.BoundaryViolation, $"blockdev zbc: {op} ({s} WRITE BOUNDARY VIOLATION)");
            if (s.Asc == 0x21 && s.Ascq == 0x06)
                return new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"blockdev zbc: {op} ({s} ATTEMPT TO READ INVALID DATA)");
            if (s.Asc == 0x55 && s.Ascq == 0x0E)
                return new ZonedDeviceException(ZonedErrorKind.ResourceLimit, $"blockdev zbc: {op} ({s} INSUFFICIENT ZONE RESOURCES)");
        }
        if (s.SenseKey == 0x07 && s.Asc == 0x27)
            return new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"blockdev zbc: {op} ({s} WRITE PROTECTED)");

        return new ZonedDeviceException(ZonedErrorKind.IoError, $"blockdev zbc: {op} failed: SCSI status=0x{scsiStatus:x2} {s}");
    }
}
