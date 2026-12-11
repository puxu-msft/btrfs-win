using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct ZeroLogOptions(
    bool DryRun = false,
    bool Confirm = false,
    bool UnderstandDataLoss = false);

public sealed class ZeroLogReport
{
    public required byte[] Fsid { get; init; }
    public required string Label { get; init; }
    public ulong Generation { get; init; }
    public ushort CsumType { get; init; }
    public ulong NumDevices { get; init; }
    public ulong PreviousLogRoot { get; set; }
    public ulong PreviousLogRootTransId { get; set; }
    public byte PreviousLogRootLevel { get; set; }
    public bool AlreadyClean { get; set; }
    public bool DryRun { get; init; }
    public int TargetDevices { get; init; }
    public int TargetSuperblocks { get; set; }
    public int DevicesUpdated { get; set; }
    public int SuperblocksUpdated { get; set; }
}

/// <summary>
/// High-risk offline Btrfs rescue operations requiring explicit double confirmation.
/// </summary>
public static class BtrfsRescue
{
    /// <summary>
    /// Inspects all member devices of a Btrfs volume and (only when both <c>Confirm</c> and
    /// <c>UnderstandDataLoss</c> are set and <c>DryRun</c> is false) clears superblock
    /// <c>LogRoot</c>/<c>LogRootTransId</c>/<c>LogRootLevel</c> across every superblock mirror
    /// on every member device, recomputing each mirror's checksum and flushing with full barriers.
    /// </summary>
    public static ZeroLogReport ZeroLog(DeviceSet devices, ZeroLogOptions options)
    {
        ArgumentNullException.ThrowIfNull(devices);
        var sb = devices.AuthoritativeSuperblock;

        if ((ulong)devices.Count != sb.NumDevices)
        {
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: incomplete multi-device volume (provided {devices.Count} of {sb.NumDevices} devices)");
        }

        ulong unknownIncompat = sb.IncompatFlags & ~BtrfsConstants.SupportedIncompatFlags;
        if (unknownIncompat != 0)
        {
            throw new BtrfsException(
                BtrfsErrorKind.Unsupported,
                $"btrfs: unsupported incompat_flags 0x{unknownIncompat:x}; refusing offline zero-log");
        }

        ulong unknownCompatRo = sb.CompatRoFlags & ~BtrfsConstants.SupportedCompatRoFlags;
        if (unknownCompatRo != 0)
        {
            throw new BtrfsException(
                BtrfsErrorKind.Unsupported,
                $"btrfs: unsupported compat_ro_flags 0x{unknownCompatRo:x}; refusing offline zero-log");
        }

        _ = Checksums.CsumSize(sb.CsumType);

        var report = new ZeroLogReport
        {
            Fsid = (byte[])sb.Fsid.Clone(),
            Label = sb.LabelString,
            Generation = sb.Generation,
            CsumType = sb.CsumType,
            NumDevices = sb.NumDevices,
            PreviousLogRoot = sb.LogRoot,
            PreviousLogRootTransId = sb.LogRootTransId,
            PreviousLogRootLevel = sb.LogRootLevel,
            DryRun = options.DryRun,
            TargetDevices = devices.Count,
        };

        bool hasNonZeroLog = sb.LogRoot != 0 || sb.LogRootTransId != 0 || sb.LogRootLevel != 0;
        byte[] buf = new byte[BtrfsConstants.SuperblockSize];
        foreach (var member in devices.Members)
        {
            long devSize = member.Device.Size;
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize > devSize)
                    continue;
                report.TargetSuperblocks++;
                try
                {
                    member.Device.ReadAt(buf, sbOff);
                    var mirrorSb = Superblock.Parse(buf, (ulong)sbOff);
                    if (mirrorSb.LogRoot != 0 || mirrorSb.LogRootTransId != 0 || mirrorSb.LogRootLevel != 0)
                    {
                        hasNonZeroLog = true;
                        if (report.PreviousLogRoot == 0 && mirrorSb.LogRoot != 0)
                        {
                            report.PreviousLogRoot = mirrorSb.LogRoot;
                            report.PreviousLogRootTransId = mirrorSb.LogRootTransId;
                            report.PreviousLogRootLevel = mirrorSb.LogRootLevel;
                        }
                    }
                }
                catch
                {
                    // Stale/corrupt backup mirror will be repaired when rewriting all mirror slots.
                }
            }
        }

        if (!hasNonZeroLog)
        {
            report.AlreadyClean = true;
            return report;
        }

        if (options.DryRun)
            return report;

        if (!options.Confirm || !options.UnderstandDataLoss)
        {
            throw new BtrfsException(
                BtrfsErrorKind.ConfirmationRequired,
                "btrfs: explicit double confirmation (-confirm and -i-understand-data-loss) required to zero log_root");
        }

        if (devices.ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: devices are opened read-only");

        // Barrier 1: flush all member devices before rewriting superblocks.
        devices.SyncAll();

        var cleanSb = sb.Clone();
        cleanSb.LogRoot = 0;
        cleanSb.LogRootTransId = 0;
        cleanSb.LogRootLevel = 0;

        // Write backup mirrors first, then primary (0x10000) last, across every member device,
        // preserving each member's DevItem and recomputing each mirror's csum_type checksum.
        foreach (var member in devices.Members)
        {
            var devSb = cleanSb.Clone();
            devSb.DevItem = member.InitialSuperblock.DevItem.Clone();
            long devSize = member.Device.Size;
            bool wroteMember = false;

            for (int i = BtrfsConstants.SuperblockOffsets.Length - 1; i >= 0; i--)
            {
                long sbOff = BtrfsConstants.SuperblockOffsets[i];
                if (sbOff + BtrfsConstants.SuperblockSize > devSize)
                    continue;
                byte[] raw = devSb.Marshal((ulong)sbOff);
                member.Device.WriteAt(raw, sbOff);
                report.SuperblocksUpdated++;
                wroteMember = true;
            }

            if (wroteMember)
                report.DevicesUpdated++;
        }

        // Barrier 2: durably sync all updated superblocks across all members.
        devices.SyncAll();

        // Keep in-memory DeviceSet superblock snapshots coherent so reusing this DeviceSet
        // for BtrfsFileSystem.Open(devices) or a follow-up ZeroLog sees the cleared state.
        devices.AuthoritativeSuperblock.LogRoot = 0;
        devices.AuthoritativeSuperblock.LogRootTransId = 0;
        devices.AuthoritativeSuperblock.LogRootLevel = 0;
        foreach (var member in devices.Members)
        {
            member.InitialSuperblock.LogRoot = 0;
            member.InitialSuperblock.LogRootTransId = 0;
            member.InitialSuperblock.LogRootLevel = 0;
        }
        return report;
    }
}
