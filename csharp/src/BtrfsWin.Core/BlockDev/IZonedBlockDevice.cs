namespace BtrfsWin.Core.BlockDev;

public enum ZonedModel : byte
{
    None = 0,
    HostAware = 1,
    HostManaged = 2,
}

public enum ZoneType : byte
{
    Conventional = 0x01,
    SeqWriteRequired = 0x02,
    SeqWritePreferred = 0x03,
}

public enum ZoneCondition : byte
{
    NotWritePointer = 0x00,
    Empty = 0x01,
    ImplicitOpen = 0x02,
    ExplicitOpen = 0x03,
    Closed = 0x04,
    ReadOnly = 0x0D,
    Full = 0x0E,
    Offline = 0x0F,
}

public enum ZonedErrorKind
{
    UnalignedWrite,
    BoundaryViolation,
    ReadOnlyOrOffline,
    ResourceLimit,
    NotZoned,
    IoError,
}

public sealed class ZonedDeviceException : IOException
{
    public ZonedErrorKind Kind { get; }

    public ZonedDeviceException(ZonedErrorKind kind, string message, Exception? inner = null)
        : base(message, inner)
    {
        Kind = kind;
    }
}

public readonly record struct ZoneInfo(
    ulong Start,
    ulong Length,
    ulong Capacity,
    ulong WritePointer,
    ZoneType Type,
    ZoneCondition Condition)
{
    public bool IsSequential => Type == ZoneType.SeqWriteRequired;
    public bool IsOpen => Condition is ZoneCondition.ImplicitOpen or ZoneCondition.ExplicitOpen;
    public bool IsActive => Condition is ZoneCondition.ImplicitOpen or ZoneCondition.ExplicitOpen or ZoneCondition.Closed;

    public ulong UsedBytes
    {
        get
        {
            if (Type == ZoneType.Conventional || Condition == ZoneCondition.Full)
                return Capacity;
            if (WritePointer <= Start)
                return 0;
            ulong used = WritePointer - Start;
            return used > Capacity ? Capacity : used;
        }
    }
}

public readonly record struct ZonedInfo(
    ZonedModel Model,
    ulong ZoneSize,
    uint NumZones,
    uint MaxOpenZones,
    uint MaxActiveZones,
    bool Emulated);

/// <summary>
/// Zoned Block Device interface (SCSI ZBC / Linux blk-zoned).
/// Non-zoned devices do not implement this interface (zero hot-path overhead).
/// </summary>
public interface IZonedBlockDevice : IBlockDevice
{
    ZonedInfo ZonedInfo { get; }
    ZoneInfo[] ReportZones(ulong startByte, uint maxZones);
    void ResetZone(ulong zoneStart);
    void OpenZone(ulong zoneStart);
    void CloseZone(ulong zoneStart);
    void FinishZone(ulong zoneStart);
    ulong ZoneAppend(ulong zoneStart, ReadOnlySpan<byte> data);
}

public static class ZonedFormatting
{
    public static string ModelToString(ZonedModel m) => m switch
    {
        ZonedModel.HostManaged => "host-managed",
        ZonedModel.HostAware => "host-aware",
        _ => "none",
    };

    public static ZonedModel ParseModel(string? s) => (s ?? string.Empty).Trim().ToLowerInvariant() switch
    {
        "" or "none" => ZonedModel.None,
        "host-aware" or "ha" => ZonedModel.HostAware,
        "host-managed" or "hm" or "hm-smr" => ZonedModel.HostManaged,
        _ => throw new FormatException($"blockdev zoned: unknown model '{s}'"),
    };

    public static string TypeToString(ZoneType t) => t switch
    {
        ZoneType.Conventional => "conventional",
        ZoneType.SeqWriteRequired => "swr",
        ZoneType.SeqWritePreferred => "swp",
        _ => $"unknown(0x{(byte)t:x2})",
    };

    public static ZoneType ParseType(string? s) => (s ?? string.Empty).Trim().ToLowerInvariant() switch
    {
        "conventional" or "conv" => ZoneType.Conventional,
        "swr" or "seq-write-required" or "sequential_write_required" => ZoneType.SeqWriteRequired,
        "swp" or "seq-write-preferred" or "sequential_write_preferred" => ZoneType.SeqWritePreferred,
        _ => throw new FormatException($"blockdev zoned: unknown zone type '{s}'"),
    };

    public static string ConditionToString(ZoneCondition c) => c switch
    {
        ZoneCondition.NotWritePointer => "not-wp",
        ZoneCondition.Empty => "empty",
        ZoneCondition.ImplicitOpen => "imp-open",
        ZoneCondition.ExplicitOpen => "exp-open",
        ZoneCondition.Closed => "closed",
        ZoneCondition.ReadOnly => "read-only",
        ZoneCondition.Full => "full",
        ZoneCondition.Offline => "offline",
        _ => $"unknown(0x{(byte)c:x2})",
    };

    public static ZoneCondition ParseCondition(string? s) => (s ?? string.Empty).Trim().ToLowerInvariant() switch
    {
        "not-wp" or "not_wp" => ZoneCondition.NotWritePointer,
        "empty" => ZoneCondition.Empty,
        "imp-open" or "implicit-open" or "imp_open" => ZoneCondition.ImplicitOpen,
        "exp-open" or "explicit-open" or "exp_open" => ZoneCondition.ExplicitOpen,
        "closed" => ZoneCondition.Closed,
        "read-only" or "readonly" or "ro" => ZoneCondition.ReadOnly,
        "full" => ZoneCondition.Full,
        "offline" => ZoneCondition.Offline,
        _ => throw new FormatException($"blockdev zoned: unknown zone condition '{s}'"),
    };

    public static IZonedBlockDevice? AsZoned(IBlockDevice? dev)
    {
        if (dev is IZonedBlockDevice zd && zd.ZonedInfo.Model != ZonedModel.None)
            return zd;
        return null;
    }
}
