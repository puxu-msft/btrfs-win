using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text.Json;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

/// <summary>
/// Exact WinBtrfs v1.10 (maharmstone/btrfs src/btrfsioctl.h) and Windows FILE_LEVEL_TRIM IOCTL codes
/// and x64 binary struct layouts, plus WinFsp 2.2 forwardable METHOD_BUFFERED custom-device equivalents.
///
/// WinFsp 2.2 forwarding note:
/// winfsp-x64.sys FspFsvolDeviceControl only forwards IRP_MJ_DEVICE_CONTROL codes where
/// (DEVICE_TYPE &amp; 0x8000) != 0 and (Code &amp; 0x3) == METHOD_BUFFERED (0).
/// CbControl accepts BOTH native WinBtrfs/Windows FSCTL codes AND their WinFsp-forwardable
/// IOCTL_BTRFS_* counterparts using identical struct layouts.
/// </summary>
public static class WinBtrfsIoctl
{
    // WinBtrfs v1.10 native FSCTL_BTRFS_* codes (CTL_CODE(FILE_DEVICE_UNKNOWN=0x22, fn, method, FILE_ANY_ACCESS)).
    public const uint FsctlBtrfsStartBalance = 0x002220C1u;  // fn 0x830, METHOD_IN_DIRECT
    public const uint FsctlBtrfsQueryBalance = 0x002220C6u;  // fn 0x831, METHOD_OUT_DIRECT
    public const uint FsctlBtrfsPauseBalance = 0x002220C9u;  // fn 0x832, METHOD_IN_DIRECT
    public const uint FsctlBtrfsResumeBalance = 0x002220CDu; // fn 0x833, METHOD_IN_DIRECT
    public const uint FsctlBtrfsStopBalance = 0x002220D1u;   // fn 0x834, METHOD_IN_DIRECT
    public const uint FsctlBtrfsStartScrub = 0x002220E6u;    // fn 0x839, METHOD_OUT_DIRECT
    public const uint FsctlBtrfsQueryScrub = 0x002220EAu;    // fn 0x83a, METHOD_OUT_DIRECT
    public const uint FsctlBtrfsPauseScrub = 0x002220EEu;    // fn 0x83b, METHOD_OUT_DIRECT
    public const uint FsctlBtrfsResumeScrub = 0x002220F2u;   // fn 0x83c, METHOD_OUT_DIRECT
    public const uint FsctlBtrfsStopScrub = 0x002220F6u;     // fn 0x83d, METHOD_OUT_DIRECT

    // Standard Windows SDK FSCTL_FILE_LEVEL_TRIM (CTL_CODE(FILE_DEVICE_FILE_SYSTEM=0x09, 130, METHOD_BUFFERED, FILE_WRITE_DATA)).
    public const uint FsctlFileLevelTrim = 0x00098208u;

    // WinFsp 2.2 forwardable METHOD_BUFFERED equivalents (custom device bit 0x8000 set).
    public const uint IoctlBtrfsStartBalance = 0x802220C0u;
    public const uint IoctlBtrfsQueryBalance = 0x802220C4u;
    public const uint IoctlBtrfsPauseBalance = 0x802220C8u;
    public const uint IoctlBtrfsResumeBalance = 0x802220CCu;
    public const uint IoctlBtrfsStopBalance = 0x802220D0u;
    public const uint IoctlBtrfsStartScrub = 0x802220E4u;
    public const uint IoctlBtrfsQueryScrub = 0x802220E8u;
    public const uint IoctlBtrfsPauseScrub = 0x802220ECu;
    public const uint IoctlBtrfsResumeScrub = 0x802220F0u;
    public const uint IoctlBtrfsStopScrub = 0x802220F4u;
    public const uint IoctlBtrfsDiscard = 0x80098208u;

    // WinBtrfs v1.10 btrfs_balance_opts.flags bits.
    public const ulong BtrfsBalanceOptsEnabled = 0x001UL;
    public const ulong BtrfsBalanceOptsProfiles = 0x002UL;
    public const ulong BtrfsBalanceOptsDevId = 0x004UL;
    public const ulong BtrfsBalanceOptsDRange = 0x008UL;
    public const ulong BtrfsBalanceOptsVRange = 0x010UL;
    public const ulong BtrfsBalanceOptsLimit = 0x020UL;
    public const ulong BtrfsBalanceOptsStripes = 0x040UL;
    public const ulong BtrfsBalanceOptsUsage = 0x080UL;
    public const ulong BtrfsBalanceOptsConvert = 0x100UL;
    public const ulong BtrfsBalanceOptsSoft = 0x200UL;
    public const ulong BtrfsAvailAllocBitSingle = 0x1000000000000UL;

    // WinBtrfs v1.10 status flags.
    public const uint BtrfsBalanceStopped = 0u;
    public const uint BtrfsBalanceRunning = 1u;
    public const uint BtrfsBalancePaused = 2u;
    public const uint BtrfsBalanceRemoval = 4u;
    public const uint BtrfsBalanceError = 8u;
    public const uint BtrfsBalanceShrinking = 16u;

    public const uint BtrfsScrubStopped = 0u;
    public const uint BtrfsScrubRunning = 1u;
    public const uint BtrfsScrubPaused = 2u;

    public const uint BtrfsScrubFlagReadOnly = 0x00000001u;

    // Verified x64 C ABI sizes/offsets.
    public const int SizeofBtrfsBalanceOpts = 88;
    public const int SizeofBtrfsStartBalance = 264;
    public const int SizeofBtrfsQueryBalance = 296;
    public const int OffsetofBtrfsQueryScrubErrors = 64;
    public const int SizeofBtrfsScrubError = 72;
    public const int SizeofBtrfsQueryScrub = 136;
    public const int SizeofFileLevelTrimHeader = 8;
    public const int SizeofFileLevelTrimRange = 16;
    public const int SizeofFileLevelTrimOutput = 4;

    public static bool IsMaintenanceIoctl(uint code) => code is
        FsctlBtrfsStartBalance or IoctlBtrfsStartBalance or
        FsctlBtrfsQueryBalance or IoctlBtrfsQueryBalance or
        FsctlBtrfsPauseBalance or IoctlBtrfsPauseBalance or
        FsctlBtrfsResumeBalance or IoctlBtrfsResumeBalance or
        FsctlBtrfsStopBalance or IoctlBtrfsStopBalance or
        FsctlBtrfsStartScrub or IoctlBtrfsStartScrub or
        FsctlBtrfsQueryScrub or IoctlBtrfsQueryScrub or
        FsctlBtrfsPauseScrub or IoctlBtrfsPauseScrub or
        FsctlBtrfsResumeScrub or IoctlBtrfsResumeScrub or
        FsctlBtrfsStopScrub or IoctlBtrfsStopScrub or
        FsctlFileLevelTrim or IoctlBtrfsDiscard;

    public static WinBtrfsBalanceOptsRecord DecodeBalanceOpts(ReadOnlySpan<byte> b) => new()
    {
        Flags = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(0, 8)),
        Profiles = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(8, 8)),
        DevId = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(16, 8)),
        DRangeStart = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(24, 8)),
        DRangeEnd = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(32, 8)),
        VRangeStart = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(40, 8)),
        VRangeEnd = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(48, 8)),
        LimitStart = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(56, 8)),
        LimitEnd = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(64, 8)),
        StripesStart = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(72, 2)),
        StripesEnd = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(74, 2)),
        UsageStart = b[76],
        UsageEnd = b[77],
        Convert = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(80, 8)),
    };

    public static void EncodeBalanceOpts(Span<byte> dst, in WinBtrfsBalanceOptsRecord o)
    {
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(0, 8), o.Flags);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(8, 8), o.Profiles);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(16, 8), o.DevId);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(24, 8), o.DRangeStart);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(32, 8), o.DRangeEnd);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(40, 8), o.VRangeStart);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(48, 8), o.VRangeEnd);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(56, 8), o.LimitStart);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(64, 8), o.LimitEnd);
        BinaryPrimitives.WriteUInt16LittleEndian(dst.Slice(72, 2), o.StripesStart);
        BinaryPrimitives.WriteUInt16LittleEndian(dst.Slice(74, 2), o.StripesEnd);
        dst[76] = o.UsageStart;
        dst[77] = o.UsageEnd;
        dst[78] = 0;
        dst[79] = 0;
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(80, 8), o.Convert);
    }

    private static bool TryDecodeConvertProfile(ulong convert, out string name)
    {
        if (convert == BtrfsAvailAllocBitSingle)
        {
            name = "single";
            return true;
        }
        name = convert switch
        {
            BtrfsConstants.BlockGroupDup => "dup",
            BtrfsConstants.BlockGroupRaid0 => "raid0",
            BtrfsConstants.BlockGroupRaid1 => "raid1",
            BtrfsConstants.BlockGroupRaid10 => "raid10",
            BtrfsConstants.BlockGroupRaid1C3 => "raid1c3",
            BtrfsConstants.BlockGroupRaid1C4 => "raid1c4",
            BtrfsConstants.BlockGroupRaid5 => "raid5",
            BtrfsConstants.BlockGroupRaid6 => "raid6",
            _ => string.Empty,
        };
        return name.Length > 0;
    }

    public static uint ParseStartBalance(ReadOnlySpan<byte> input, out MaintenanceStartRequest? req, out bool noop)
    {
        req = null;
        noop = false;
        if (input.Length < SizeofBtrfsStartBalance)
            return WinFspAbi.StatusInvalidParameter;

        var opts = new WinBtrfsBalanceOptsRecord[3];
        for (int i = 0; i < 3; i++)
            opts[i] = DecodeBalanceOpts(input.Slice(i * SizeofBtrfsBalanceOpts, SizeofBtrfsBalanceOpts));

        bool dataEnabled = (opts[0].Flags & BtrfsBalanceOptsEnabled) != 0;
        bool metaEnabled = (opts[1].Flags & BtrfsBalanceOptsEnabled) != 0;
        bool sysEnabled = (opts[2].Flags & BtrfsBalanceOptsEnabled) != 0;
        if (!dataEnabled && !metaEnabled && !sysEnabled)
        {
            noop = true;
            return WinFspAbi.StatusSuccess;
        }

        const ulong unsupportedFlags =
            BtrfsBalanceOptsProfiles | BtrfsBalanceOptsDevId | BtrfsBalanceOptsDRange |
            BtrfsBalanceOptsVRange | BtrfsBalanceOptsLimit | BtrfsBalanceOptsStripes | BtrfsBalanceOptsSoft;
        const ulong knownFlags = BtrfsBalanceOptsEnabled | unsupportedFlags | BtrfsBalanceOptsUsage | BtrfsBalanceOptsConvert;

        for (int i = 0; i < 3; i++)
        {
            var o = opts[i];
            if ((o.Flags & BtrfsBalanceOptsEnabled) == 0)
                continue;
            if ((o.Flags & ~knownFlags) != 0)
                return WinFspAbi.StatusInvalidParameter;
            if ((o.Flags & BtrfsBalanceOptsUsage) != 0)
            {
                if (o.UsageStart > o.UsageEnd || o.UsageEnd > 100)
                    return WinFspAbi.StatusInvalidParameter;
                if (o.UsageStart != 0 || i != 0)
                    return WinFspAbi.StatusNotSupported;
            }
            if ((o.Flags & unsupportedFlags) != 0)
                return WinFspAbi.StatusNotSupported;
        }

        if (sysEnabled)
        {
            if (!metaEnabled || (opts[2].Flags & BtrfsBalanceOptsConvert) == 0 || (opts[1].Flags & BtrfsBalanceOptsConvert) == 0 || opts[2].Convert != opts[1].Convert)
                return WinFspAbi.StatusNotSupported;
        }

        string? dConvert = null;
        string? mConvert = null;
        int? dUsage = null;

        if (dataEnabled)
        {
            if ((opts[0].Flags & BtrfsBalanceOptsConvert) != 0)
            {
                if (!TryDecodeConvertProfile(opts[0].Convert, out string dc))
                    return WinFspAbi.StatusInvalidParameter;
                dConvert = dc;
            }
            if ((opts[0].Flags & BtrfsBalanceOptsUsage) != 0)
                dUsage = opts[0].UsageEnd;
        }
        if (metaEnabled && (opts[1].Flags & BtrfsBalanceOptsConvert) != 0)
        {
            if (!TryDecodeConvertProfile(opts[1].Convert, out string mc))
                return WinFspAbi.StatusInvalidParameter;
            mConvert = mc;
        }

        req = new MaintenanceStartRequest
        {
            Type = OnlineMaintenanceManager.TypeBalance,
            Dconvert = dConvert,
            Mconvert = mConvert,
            Dusage = dUsage,
            BalanceData = dataEnabled,
            BalanceMeta = metaEnabled,
            RawWinBtrfsOpts = opts,
        };
        return WinFspAbi.StatusSuccess;
    }

    public static uint MarshalQueryBalance(Span<byte> dst, WinBtrfsBalanceQuerySnapshot snap, out uint transferred)
    {
        transferred = 0;
        if (dst.Length < SizeofBtrfsQueryBalance)
            return WinFspAbi.StatusInvalidParameter;
        dst.Slice(0, SizeofBtrfsQueryBalance).Clear();

        uint status = snap.Running ? BtrfsBalanceRunning : BtrfsBalanceStopped;
        uint errCode = WinFspAbi.StatusSuccess;
        if (snap.HasError && snap.Error is not null)
        {
            status |= BtrfsBalanceError;
            errCode = WinFspAbi.MapErrorToNtStatus(snap.Error);
        }

        BinaryPrimitives.WriteUInt32LittleEndian(dst.Slice(0, 4), status);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(8, 8), snap.ChunksLeft);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(16, 8), snap.TotalChunks);
        BinaryPrimitives.WriteUInt32LittleEndian(dst.Slice(24, 4), errCode);
        if (snap.Opts.Length >= 3)
        {
            EncodeBalanceOpts(dst.Slice(32, SizeofBtrfsBalanceOpts), snap.Opts[0]);
            EncodeBalanceOpts(dst.Slice(120, SizeofBtrfsBalanceOpts), snap.Opts[1]);
            EncodeBalanceOpts(dst.Slice(208, SizeofBtrfsBalanceOpts), snap.Opts[2]);
        }
        transferred = SizeofBtrfsQueryBalance;
        return WinFspAbi.StatusSuccess;
    }

    public static uint MarshalQueryScrub(Span<byte> dst, WinBtrfsScrubQuerySnapshot snap, out uint transferred)
    {
        transferred = 0;
        if (dst.Length < OffsetofBtrfsQueryScrubErrors)
            return WinFspAbi.StatusBufferTooSmall;
        int written = dst.Length >= SizeofBtrfsQueryScrub ? SizeofBtrfsQueryScrub : OffsetofBtrfsQueryScrubErrors;
        dst.Slice(0, written).Clear();

        uint status = snap.Running ? BtrfsScrubRunning : BtrfsScrubStopped;
        ulong startFt = snap.StartTimeUtc.HasValue ? WinFspAbi.DateTimeToFileTime(snap.StartTimeUtc.Value) : 0UL;
        ulong finishFt = snap.FinishTimeUtc.HasValue ? WinFspAbi.DateTimeToFileTime(snap.FinishTimeUtc.Value) : 0UL;
        ulong dur100ns = snap.Duration > TimeSpan.Zero ? (ulong)snap.Duration.Ticks : 0UL;
        uint errCode = snap.Error is not null ? WinFspAbi.MapErrorToNtStatus(snap.Error) : WinFspAbi.StatusSuccess;

        BinaryPrimitives.WriteUInt32LittleEndian(dst.Slice(0, 4), status);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(8, 8), startFt);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(16, 8), finishFt);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(24, 8), snap.ChunksLeft);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(32, 8), snap.TotalChunks);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(40, 8), snap.DataScrubbed);
        BinaryPrimitives.WriteUInt64LittleEndian(dst.Slice(48, 8), dur100ns);
        BinaryPrimitives.WriteUInt32LittleEndian(dst.Slice(56, 4), errCode);
        BinaryPrimitives.WriteUInt32LittleEndian(dst.Slice(60, 4), snap.NumErrors);
        transferred = (uint)written;
        return WinFspAbi.StatusSuccess;
    }

    public static uint ParseFileLevelTrim(ReadOnlySpan<byte> input, out uint numRanges, out bool fullVolume)
    {
        numRanges = 0;
        fullVolume = false;
        if (input.IsEmpty)
        {
            fullVolume = true;
            return WinFspAbi.StatusSuccess;
        }
        if (input.Length < SizeofFileLevelTrimHeader)
            return WinFspAbi.StatusInvalidParameter;
        uint n = BinaryPrimitives.ReadUInt32LittleEndian(input.Slice(4, 4));
        ulong needed = (ulong)SizeofFileLevelTrimHeader + (ulong)n * (ulong)SizeofFileLevelTrimRange;
        if (needed > (ulong)input.Length)
            return WinFspAbi.StatusInvalidParameter;
        numRanges = n;
        return WinFspAbi.StatusSuccess;
    }

    public static string FormatStatusLine(MaintenanceStatus st)
    {
        string line = $"maintenance: id={st.TaskId} type={st.Type} state={st.State} progress={st.ProgressPct}% chunks_left={st.ChunksLeft}/{st.TotalChunks} duration_ms={st.DurationMs}";
        if (st.CancelRequested) line += " cancel_requested=true";
        if (!string.IsNullOrEmpty(st.Summary)) line += $" | {st.Summary}";
        if (!string.IsNullOrEmpty(st.Error)) line += $" | error={st.Error}";
        return line;
    }
}

/// <summary>Matches WinBtrfs v1.10 btrfs_balance_opts (88 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct WinBtrfsBalanceOpts
{
    public ulong Flags;
    public ulong Profiles;
    public ulong DevId;
    public ulong DRangeStart;
    public ulong DRangeEnd;
    public ulong VRangeStart;
    public ulong VRangeEnd;
    public ulong LimitStart;
    public ulong LimitEnd;
    public ushort StripesStart;
    public ushort StripesEnd;
    public byte UsageStart;
    public byte UsageEnd;
    private ushort _pad;
    public ulong Convert;
}

/// <summary>Matches WinBtrfs v1.10 btrfs_start_balance (264 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct WinBtrfsStartBalance
{
    public WinBtrfsBalanceOpts DataOpts;
    public WinBtrfsBalanceOpts MetadataOpts;
    public WinBtrfsBalanceOpts SystemOpts;
}

/// <summary>Matches WinBtrfs v1.10 btrfs_query_balance (296 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct WinBtrfsQueryBalance
{
    public uint Status;
    private uint _pad0;
    public ulong ChunksLeft;
    public ulong TotalChunks;
    public uint Error;
    private uint _pad1;
    public WinBtrfsBalanceOpts DataOpts;
    public WinBtrfsBalanceOpts MetadataOpts;
    public WinBtrfsBalanceOpts SystemOpts;
}

/// <summary>Matches fixed 64-byte header of WinBtrfs v1.10 btrfs_query_scrub on x64.</summary>
[StructLayout(LayoutKind.Sequential)]
public struct WinBtrfsQueryScrubHeader
{
    public uint Status;
    private uint _pad0;
    public long StartTime;
    public long FinishTime;
    public ulong ChunksLeft;
    public ulong TotalChunks;
    public ulong DataScrubbed;
    public ulong Duration;
    public uint Error;
    public uint NumErrors;
}

/// <summary>Matches WinBtrfs v1.10 btrfs_scrub_error (72 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public unsafe struct WinBtrfsScrubError
{
    public uint NextEntry;
    private uint _pad0;
    public ulong Address;
    public ulong Device;
    public int Recovered;
    public int IsMetadata;
    public int Parity;
    private uint _pad1;
    public fixed byte Payload[32];
}

/// <summary>Matches WinBtrfs v1.10 btrfs_query_scrub (136 bytes on x64).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct WinBtrfsQueryScrub
{
    public WinBtrfsQueryScrubHeader Header;
    public WinBtrfsScrubError Errors;
}

/// <summary>Matches Win32 FILE_LEVEL_TRIM header (8 bytes).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FileLevelTrimHeader
{
    public uint Key;
    public uint NumRanges;
}

/// <summary>Matches Win32 FILE_LEVEL_TRIM_RANGE (16 bytes).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FileLevelTrimRange
{
    public ulong Offset;
    public ulong Length;
}

/// <summary>Matches Win32 FILE_LEVEL_TRIM_OUTPUT (4 bytes).</summary>
[StructLayout(LayoutKind.Sequential)]
public struct FileLevelTrimOutput
{
    public uint NumRangesProcessed;
}

public sealed class MaintenancePipeException : Exception
{
    public string Code { get; }

    public MaintenancePipeException(string code, string message) : base($"{code}: {message}")
    {
        Code = code;
    }
}

/// <summary>
/// Cross-engine compatible control-pipe RPC helpers for MAINT_START / MAINT_STATUS / MAINT_CANCEL.
/// Shared by both BtrfsWin.Cli and BtrfsWin.Core.Web.
/// </summary>
public static class WinFspMaintenancePipe
{
    private static string SanitizeLine(string s) =>
        s.Replace('\r', ' ').Replace('\n', ' ').Replace('\t', ' ');

    private static string? ParseOptionalTypeArg(string arg)
    {
        string trimmed = (arg ?? string.Empty).Trim();
        if (trimmed.Length == 0)
            return null;
        if (trimmed.StartsWith('{'))
        {
            try
            {
                var f = JsonSerializer.Deserialize(trimmed, BtrfsMaintenanceJsonContext.Default.MaintenanceFilterRequest);
                return string.IsNullOrWhiteSpace(f?.Type) ? null : f.Type.Trim();
            }
            catch
            {
                return null;
            }
        }
        return trimmed;
    }

    public static bool TryHandleControlCommand(BtrfsFileSystem? fs, string cmd, string arg, out string reply)
    {
        if (cmd is not ("MAINT_START" or "MAINT_STATUS" or "MAINT_CANCEL"))
        {
            reply = string.Empty;
            return false;
        }
        if (fs is null)
        {
            reply = "ERR\tUNAVAILABLE\tmounted filesystem is unavailable";
            return true;
        }

        try
        {
            if (cmd == "MAINT_START")
            {
                var req = JsonSerializer.Deserialize(arg, BtrfsMaintenanceJsonContext.Default.MaintenanceStartRequest);
                if (req is null)
                {
                    reply = "ERR\tINVALID\tempty maintenance request";
                    return true;
                }
                var st = fs.Maintenance.Start(req, "pipe");
                reply = "OK\t" + JsonSerializer.Serialize(st, BtrfsMaintenanceJsonContext.Default.MaintenanceStatus);
                return true;
            }
            if (cmd == "MAINT_STATUS")
            {
                var st = fs.Maintenance.Status(ParseOptionalTypeArg(arg));
                reply = "OK\t" + JsonSerializer.Serialize(st, BtrfsMaintenanceJsonContext.Default.MaintenanceStatus);
                return true;
            }
            // MAINT_CANCEL
            var cSt = fs.Maintenance.Cancel(ParseOptionalTypeArg(arg));
            reply = "OK\t" + JsonSerializer.Serialize(cSt, BtrfsMaintenanceJsonContext.Default.MaintenanceStatus);
            return true;
        }
        catch (BtrfsException be)
        {
            string code = be.Kind switch
            {
                BtrfsErrorKind.Busy => "BUSY",
                BtrfsErrorKind.ReadOnlyFs => "READ_ONLY",
                BtrfsErrorKind.NotRunning => "NOT_RUNNING",
                BtrfsErrorKind.InvalidPath or BtrfsErrorKind.UnsupportedProfile => "INVALID",
                _ => "FAILED",
            };
            reply = $"ERR\t{code}\t{SanitizeLine(be.Message)}";
            return true;
        }
        catch (Exception ex)
        {
            reply = $"ERR\tINVALID\t{SanitizeLine(ex.Message)}";
            return true;
        }
    }

    private static MaintenanceStatus ParseReply(string reply)
    {
        if (reply.StartsWith("OK\t", StringComparison.Ordinal))
        {
            return JsonSerializer.Deserialize(reply[3..], BtrfsMaintenanceJsonContext.Default.MaintenanceStatus)
                ?? throw new InvalidDataException("winfsp: empty maintenance status response");
        }
        if (reply.StartsWith("ERR\t", StringComparison.Ordinal))
        {
            string rest = reply[4..];
            int tab = rest.IndexOf('\t');
            if (tab >= 0)
                throw new MaintenancePipeException(rest[..tab], rest[(tab + 1)..]);
            throw new MaintenancePipeException("ERROR", rest);
        }
        throw new IOException($"winfsp: unexpected maintenance pipe reply '{reply}'");
    }

    private static MaintenanceStatus SendFrame(string pipeName, string frame, int timeoutMs)
    {
        using var pipe = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, Math.Max(1000, timeoutMs));
        WinFspLiveUpgrade.WriteFrame(pipe, frame);
        string reply = WinFspLiveUpgrade.ReadFrame(pipe)
            ?? throw new EndOfStreamException($"winfsp: control pipe '{pipeName}' closed without reply");
        return ParseReply(reply);
    }

    public static MaintenanceStatus SendStart(string pipeName, MaintenanceStartRequest req, int timeoutMs = 15_000)
    {
        string body = JsonSerializer.Serialize(req, BtrfsMaintenanceJsonContext.Default.MaintenanceStartRequest);
        return SendFrame(pipeName, "MAINT_START\t" + body, timeoutMs);
    }

    public static MaintenanceStatus SendStatus(string pipeName, string? filterType = null, int timeoutMs = 10_000)
    {
        string frame = string.IsNullOrWhiteSpace(filterType)
            ? "MAINT_STATUS"
            : "MAINT_STATUS\t" + JsonSerializer.Serialize(new MaintenanceFilterRequest { Type = filterType.Trim() }, BtrfsMaintenanceJsonContext.Default.MaintenanceFilterRequest);
        return SendFrame(pipeName, frame, timeoutMs);
    }

    public static MaintenanceStatus SendCancel(string pipeName, string? filterType = null, int timeoutMs = 10_000)
    {
        string frame = string.IsNullOrWhiteSpace(filterType)
            ? "MAINT_CANCEL"
            : "MAINT_CANCEL\t" + JsonSerializer.Serialize(new MaintenanceFilterRequest { Type = filterType.Trim() }, BtrfsMaintenanceJsonContext.Default.MaintenanceFilterRequest);
        return SendFrame(pipeName, frame, timeoutMs);
    }

    public static MaintenanceStatus RunViaPipe(string pipeName, MaintenanceStartRequest req, TimeSpan waitTimeout)
    {
        var st = SendStart(pipeName, req, 15_000);
        DateTime deadline = DateTime.UtcNow + (waitTimeout > TimeSpan.Zero ? waitTimeout : TimeSpan.FromMinutes(10));
        while (st.State == OnlineMaintenanceManager.StateRunning)
        {
            if (DateTime.UtcNow > deadline)
                throw new TimeoutException($"winfsp: timed out waiting for online {req.Type} on pipe '{pipeName}'");
            Thread.Sleep(40);
            st = SendStatus(pipeName, req.Type, 10_000);
        }
        return st;
    }
}
