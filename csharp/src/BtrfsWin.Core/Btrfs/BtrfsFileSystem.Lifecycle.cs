using System.Buffers;
using System.Globalization;
using System.Security.Cryptography;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct ResizeReport(
    ulong DevId,
    ulong OldBytes,
    ulong NewBytes,
    ulong TotalBytes,
    int ChunksRelocated);

public readonly record struct DeviceAddReport(
    ulong DevId,
    byte[] Uuid,
    ulong DevBytes,
    ulong NumDevices,
    ulong TotalBytes);

public readonly record struct DeviceRemoveReport(
    ulong DevId,
    int ChunksRelocated,
    bool SuperblocksWiped,
    ulong NumDevices,
    ulong TotalBytes);

public sealed partial class BtrfsFileSystem
{
    private const ulong MinResizeDeviceBytes = 16UL * 1024 * 1024; // 16 MiB

    public static ulong ParseLifecycleByteSize(string raw)
    {
        string s = raw.Trim();
        if (string.IsNullOrEmpty(s))
            throw new ArgumentException("empty byte size", nameof(raw));
        string upper = s.ToUpperInvariant();
        ulong mult = 1;
        string numStr = upper;
        (string Suffix, ulong Factor)[] suffixes =
        [
            ("TIB", 1UL << 40), ("TB", 1UL << 40), ("T", 1UL << 40),
            ("GIB", 1UL << 30), ("GB", 1UL << 30), ("G", 1UL << 30),
            ("MIB", 1UL << 20), ("MB", 1UL << 20), ("M", 1UL << 20),
            ("KIB", 1UL << 10), ("KB", 1UL << 10), ("K", 1UL << 10),
            ("B", 1UL),
        ];
        foreach (var (suf, fac) in suffixes)
        {
            if (upper.EndsWith(suf, StringComparison.Ordinal))
            {
                mult = fac;
                numStr = upper[..^suf.Length].Trim();
                break;
            }
        }
        ulong val = ulong.Parse(numStr, CultureInfo.InvariantCulture);
        return checked(val * mult);
    }

    public static bool TrySplitResizeSpec(string raw, out ulong devId, out string sizeSpec)
    {
        string s = raw.Trim();
        int colon = s.IndexOf(':');
        if (colon > 0 &&
            ulong.TryParse(s[..colon].Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out ulong parsed) &&
            parsed > 0)
        {
            string rest = s[(colon + 1)..].Trim();
            if (!string.IsNullOrEmpty(rest))
            {
                devId = parsed;
                sizeSpec = rest;
                return true;
            }
        }
        devId = 0;
        sizeSpec = s;
        return false;
    }

    public static ulong ParseResizeTargetBytes(string spec, ulong curBytes, ulong actualDevBytes, ulong alignBytes)
    {
        string s = spec.Trim();
        if (string.IsNullOrEmpty(s))
            throw new ArgumentException("btrfs resize: empty size specification", nameof(spec));
        if (alignBytes == 0)
            alignBytes = 1024UL * 1024UL;

        ulong target;
        if (s.Equals("max", StringComparison.OrdinalIgnoreCase))
        {
            target = actualDevBytes;
        }
        else if (s.StartsWith('+'))
        {
            ulong delta = ParseLifecycleByteSize(s[1..]);
            if (curBytes > ulong.MaxValue - delta)
                throw new OverflowException($"btrfs resize: size overflow ({curBytes} + {delta})");
            target = curBytes + delta;
        }
        else if (s.StartsWith('-'))
        {
            ulong delta = ParseLifecycleByteSize(s[1..]);
            if (delta >= curBytes)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs resize: cannot shrink by {delta} bytes from current {curBytes} bytes");
            target = curBytes - delta;
        }
        else
        {
            target = ParseLifecycleByteSize(s);
        }

        target = (target / alignBytes) * alignBytes;
        if (target < MinResizeDeviceBytes)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs resize: target size {target} is below minimum {MinResizeDeviceBytes} bytes (16 MiB)");
        if (target > actualDevBytes)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs resize: target size {target} exceeds underlying device size {actualDevBytes} (grow the image or run 'vhdx resize' first)");
        return target;
    }

    private static byte[] GenerateRandomUuidV4()
    {
        byte[] u = RandomNumberGenerator.GetBytes(16);
        u[6] = (byte)((u[6] & 0x0F) | 0x40);
        u[8] = (byte)((u[8] & 0x3F) | 0x80);
        return u;
    }

    private List<ulong> CollectConflictingChunks(ulong devId, ulong limitOffset)
    {
        var snap = CurrentSnapshot();
        var seen = new HashSet<ulong>();
        var list = new List<ulong>();
        ScanRangeSnap(
            snap,
            snap.DevRoot.Bytenr,
            new DiskKey(devId, BtrfsConstants.DevExtentKey, 0),
            new DiskKey(devId, BtrfsConstants.DevExtentKey, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type != BtrfsConstants.DevExtentKey) return true;
                var de = DevExtent.Parse(item.Span);
                if (limitOffset == 0 || item.Key.Offset + de.Length > limitOffset)
                {
                    if (seen.Add(de.ChunkOffset))
                        list.Add(de.ChunkOffset);
                }
                return true;
            });
        list.Sort();
        return list;
    }

    private int EvacuateConflictingChunks(
        List<ulong> targetLogicals,
        HashSet<ulong>? excludedDevIds,
        Dictionary<ulong, ulong>? devMaxTotalBytes)
    {
        if (targetLogicals.Count == 0)
            return 0;

        var excludedBgs = new HashSet<ulong>(targetLogicals);
        var bgsByStart = BlockGroups().ToDictionary(b => b.Start);

        var sysTargets = new List<BlockGroupItem>();
        var mixedTargets = new List<BlockGroupItem>();
        var dataTargets = new List<BlockGroupItem>();
        var metaTargets = new List<BlockGroupItem>();

        foreach (ulong logical in targetLogicals)
        {
            if (!bgsByStart.TryGetValue(logical, out var bg))
                continue;
            bool isMixed = (bg.Flags & (BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata)) ==
                           (BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata);
            if ((bg.Flags & BtrfsConstants.BlockGroupSystem) != 0)
                sysTargets.Add(bg);
            else if (isMixed)
                mixedTargets.Add(bg);
            else if ((bg.Flags & BtrfsConstants.BlockGroupData) != 0)
                dataTargets.Add(bg);
            else if ((bg.Flags & BtrfsConstants.BlockGroupMetadata) != 0)
                metaTargets.Add(bg);
        }

        int relocated = 0;

        // 0. Evacuate SYSTEM chunks first so subsequent CHUNK_TREE updates never touch an excluded SYSTEM BG.
        foreach (var bg in sysTargets)
        {
            ulong prof = bg.Flags & BtrfsConstants.BlockGroupProfileMask;
            bool hasOtherSys = BlockGroups().Any(g =>
                (g.Flags & BtrfsConstants.BlockGroupSystem) != 0 &&
                !excludedBgs.Contains(g.Start) &&
                (g.Flags & BtrfsConstants.BlockGroupProfileMask) == prof);
            if (!hasOtherSys)
            {
                RunTx(tx =>
                {
                    tx.SkipQuotaEnforcement = true;
                    tx.ExcludedDevIds = excludedDevIds;
                    tx.DevMaxTotalBytes = devMaxTotalBytes;
                    tx.AllocateNewChunk(BtrfsConstants.BlockGroupSystem, prof);
                }, forceSync: true);
            }
            var sysExcl = new HashSet<ulong>(excludedBgs);
            RunTx(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = sysExcl;
                tx.RelocateTreeExcludedBgs = sysExcl;
                tx.ExcludedDevIds = excludedDevIds;
                tx.DevMaxTotalBytes = devMaxTotalBytes;
                tx.PreferredSystemProfile = prof;
                tx.Tree(BtrfsConstants.ChunkTreeObjectId).ForceRelocateNodesInExcludedBgs(sysExcl);
                tx.ChunkTreeDirty = true;
                tx.ForceCommit = true;
            }, forceSync: true);
            RunTx(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = sysExcl;
                tx.ExcludedDevIds = excludedDevIds;
                tx.DevMaxTotalBytes = devMaxTotalBytes;
                tx.PreferredSystemProfile = prof;
                var st = tx.Alloc.FindBg(bg.Start);
                if (st is not null && st.Item.Used == 0)
                {
                    tx.RemoveEmptyChunk(bg.Start);
                    relocated++;
                }
            }, forceSync: true);
        }

        // 1. Pre-allocate a clean METADATA chunk if ALL existing METADATA chunks are excluded.
        if (metaTargets.Count > 0)
        {
            ulong metaProf = metaTargets[0].Flags & BtrfsConstants.BlockGroupProfileMask;
            bool hasCleanMeta = BlockGroups().Any(g =>
                (g.Flags & BtrfsConstants.BlockGroupMetadata) != 0 &&
                (g.Flags & BtrfsConstants.BlockGroupData) == 0 &&
                !excludedBgs.Contains(g.Start));
            if (!hasCleanMeta)
            {
                RunTx(tx =>
                {
                    tx.SkipQuotaEnforcement = true;
                    tx.ExcludedDevIds = excludedDevIds;
                    tx.DevMaxTotalBytes = devMaxTotalBytes;
                    tx.AllocateNewChunk(BtrfsConstants.BlockGroupMetadata, metaProf);
                }, forceSync: true);
            }
        }

        // 2. Evacuate MIXED (DATA|METADATA) chunks.
        foreach (var bg in mixedTargets)
        {
            ulong prof = bg.Flags & BtrfsConstants.BlockGroupProfileMask;
            bool hasCleanMixed = BlockGroups().Any(g =>
                (g.Flags & (BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata)) ==
                (BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata) &&
                !excludedBgs.Contains(g.Start) &&
                (g.Flags & BtrfsConstants.BlockGroupProfileMask) == prof);
            if (!hasCleanMixed)
            {
                RunTx(tx =>
                {
                    tx.SkipQuotaEnforcement = true;
                    tx.ExcludedDevIds = excludedDevIds;
                    tx.DevMaxTotalBytes = devMaxTotalBytes;
                    tx.AllocateNewChunk(BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata, prof);
                }, forceSync: true);
            }

            RelocateMixedChunkWithConstraints(bg, prof, excludedBgs, excludedDevIds, devMaxTotalBytes);
            relocated++;
        }

        // 3. Evacuate DATA chunks one by one (releases physical space between chunks for tight shrinks).
        foreach (var bg in dataTargets)
        {
            ulong prof = bg.Flags & BtrfsConstants.BlockGroupProfileMask;
            RelocateDataChunkWithConstraints(bg, prof, excludedBgs, excludedDevIds, devMaxTotalBytes);
            relocated++;
        }

        // 4. Evacuate METADATA chunks.
        if (metaTargets.Count > 0)
        {
            ulong metaProf = metaTargets[0].Flags & BtrfsConstants.BlockGroupProfileMask;
            var metaExcl = new HashSet<ulong>(excludedBgs);
            RunTx(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = metaExcl;
                tx.RelocateTreeExcludedBgs = metaExcl;
                tx.ExcludedDevIds = excludedDevIds;
                tx.DevMaxTotalBytes = devMaxTotalBytes;
                tx.PreferredMetadataProfile = metaProf;

                foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                    tx.Tree(svId, allowReadOnlySubvol: true).ForceRelocateNodesInExcludedBgs(metaExcl);
                foreach (ulong extraId in tx.BaseSnap.ExtraRoots.Keys.Order())
                    tx.Tree(extraId).ForceRelocateNodesInExcludedBgs(metaExcl);

                tx.Tree(BtrfsConstants.CsumTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                tx.Tree(BtrfsConstants.DevTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                if (tx.BaseSnap.HasUuidTree)
                    tx.Tree(BtrfsConstants.UuidTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                if (tx.BaseSnap.HasQuotaTree)
                    tx.Tree(BtrfsConstants.QuotaTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                if (tx.BaseSnap.HasRaidStripeTree)
                    tx.Tree(BtrfsConstants.RaidStripeTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                if (tx.BaseSnap.HasFreeSpace)
                    tx.Tree(BtrfsConstants.FreeSpaceTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                if (tx.BaseSnap.HasBlockGroup)
                    tx.Tree(BtrfsConstants.BlockGroupTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                tx.Tree(BtrfsConstants.ExtentTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
                tx.Tree(BtrfsConstants.RootTreeObjectId).ForceRelocateNodesInExcludedBgs(metaExcl);
            }, forceSync: true);

            RunTx(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedBgs = metaExcl;
                tx.ExcludedDevIds = excludedDevIds;
                tx.DevMaxTotalBytes = devMaxTotalBytes;
                tx.PreferredMetadataProfile = metaProf;
                foreach (var bg in metaTargets)
                {
                    var st = tx.Alloc.FindBg(bg.Start);
                    if (st is not null && st.Item.Used == 0)
                    {
                        tx.RemoveEmptyChunk(bg.Start);
                        relocated++;
                    }
                }
            }, forceSync: true);
        }

        _compressedExtentCache.Clear();
        return relocated;
    }

    private void RelocateDataChunkWithConstraints(
        BlockGroupItem bgInfo,
        ulong targetProfile,
        HashSet<ulong> excludedBgs,
        HashSet<ulong>? excludedDevIds,
        Dictionary<ulong, ulong>? devMaxTotalBytes)
    {
        RunTx(tx =>
        {
            var bg = tx.Alloc.FindBg(bgInfo.Start);
            if (bg is null) return;

            tx.SkipQuotaEnforcement = true;
            tx.ExcludedBgs = excludedBgs;
            tx.ExcludedDevIds = excludedDevIds;
            tx.DevMaxTotalBytes = devMaxTotalBytes;
            tx.PreferredDataProfile = targetProfile;

            var extTree = tx.Tree(BtrfsConstants.ExtentTreeObjectId);
            var extentsToMove = new List<(ulong OldBytenr, ulong DiskLen)>();
            extTree.ScanRange(
                new DiskKey(bgInfo.Start, BtrfsConstants.ExtentItemKey, 0),
                new DiskKey(bgInfo.Start + bgInfo.Length - 1, BtrfsConstants.ExtentItemKey, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type != BtrfsConstants.ExtentItemKey) return true;
                    var ei = ExtentItem.Parse(item.Key, item.Span, tx.BaseSnap.Sb.NodeSize);
                    if ((ei.Flags & BtrfsConstants.ExtentFlagData) != 0)
                        extentsToMove.Add((item.Key.ObjectId, item.Key.Offset));
                    return true;
                });

            if (extentsToMove.Count > 0)
            {
                ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
                int csumSz = Checksums.CsumSize(tx.BaseSnap.Sb.CsumType);
                var oldToNew = new Dictionary<ulong, ulong>(extentsToMove.Count);

                foreach (var (oldBytenr, diskLen) in extentsToMove)
                {
                    int lenInt = checked((int)diskLen);
                    int numSectors = checked((int)(diskLen / sectorSize));
                    byte[] rawRented = ArrayPool<byte>.Shared.Rent(lenInt);
                    byte[] csumRented = ArrayPool<byte>.Shared.Rent(Math.Max(1, numSectors * csumSz));
                    try
                    {
                        Span<byte> rawSpan = rawRented.AsSpan(0, lenInt);
                        Span<byte> csumSpan = csumRented.AsSpan(0, numSectors * csumSz);
                        bool hasCsums = TryLookupDataCsumsSnap(tx.BaseSnap, oldBytenr, numSectors, csumSz, csumSpan);
                        ReadExtentVerifiedSnap(tx.BaseSnap, oldBytenr, rawSpan, verifyCsum: hasCsums);
                        oldToNew[oldBytenr] = tx.AllocRelocatedDataExtent(rawSpan, hasCsums ? csumSpan : ReadOnlySpan<byte>.Empty);
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(rawRented);
                        ArrayPool<byte>.Shared.Return(csumRented);
                    }
                }

                foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                {
                    var svTree = tx.Tree(svId, allowReadOnlySubvol: true);
                    var updates = new List<(DiskKey Key, FileExtent Fe, ulong OldAddr, ulong NewAddr)>();
                    svTree.ScanRange(
                        new DiskKey(0, 0, 0),
                        new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                        item =>
                        {
                            if (item.Key.Type != BtrfsConstants.ExtentDataKey) return true;
                            var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                            if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) &&
                                fe.DiskBytenr != 0 &&
                                oldToNew.TryGetValue(fe.DiskBytenr, out ulong newAddr))
                            {
                                updates.Add((item.Key, fe, fe.DiskBytenr, newAddr));
                            }
                            return true;
                        });
                    foreach (var (key, fe, oldAddr, newAddr) in updates)
                    {
                        fe.DiskBytenr = newAddr;
                        svTree.Put(key, fe.Marshal());
                        ulong origOff = unchecked(fe.FileOffset - fe.Offset);
                        tx.QueueDataRefAdd(newAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                        tx.QueueDataFree(oldAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                    }
                }
            }
        }, forceSync: true);

        RunTx(tx =>
        {
            var bg = tx.Alloc.FindBg(bgInfo.Start);
            if (bg is null) return;
            if (bg.Item.Used != 0 || bg.Allocated.Count != 0)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: DATA BG 0x{bgInfo.Start:x} still has {bg.Item.Used} bytes used after evacuation");
            tx.SkipQuotaEnforcement = true;
            tx.ExcludedBgs = excludedBgs;
            tx.ExcludedDevIds = excludedDevIds;
            tx.DevMaxTotalBytes = devMaxTotalBytes;
            tx.PreferredDataProfile = targetProfile;
            tx.RemoveEmptyChunk(bgInfo.Start);
        }, forceSync: true);
    }

    private void RelocateMixedChunkWithConstraints(
        BlockGroupItem bgInfo,
        ulong targetProfile,
        HashSet<ulong> excludedBgs,
        HashSet<ulong>? excludedDevIds,
        Dictionary<ulong, ulong>? devMaxTotalBytes)
    {
        RunTx(tx =>
        {
            tx.SkipQuotaEnforcement = true;
            tx.ExcludedBgs = excludedBgs;
            tx.RelocateTreeExcludedBgs = excludedBgs;
            tx.ExcludedDevIds = excludedDevIds;
            tx.DevMaxTotalBytes = devMaxTotalBytes;
            tx.PreferredDataProfile = targetProfile;
            tx.PreferredMetadataProfile = targetProfile;

            var extTree = tx.Tree(BtrfsConstants.ExtentTreeObjectId);
            var extentsToMove = new List<(ulong OldBytenr, ulong DiskLen)>();
            extTree.ScanRange(
                new DiskKey(bgInfo.Start, BtrfsConstants.ExtentItemKey, 0),
                new DiskKey(bgInfo.Start + bgInfo.Length - 1, BtrfsConstants.ExtentItemKey, ulong.MaxValue),
                item =>
                {
                    if (item.Key.Type != BtrfsConstants.ExtentItemKey) return true;
                    var ei = ExtentItem.Parse(item.Key, item.Span, tx.BaseSnap.Sb.NodeSize);
                    if ((ei.Flags & BtrfsConstants.ExtentFlagData) != 0)
                        extentsToMove.Add((item.Key.ObjectId, item.Key.Offset));
                    return true;
                });

            if (extentsToMove.Count > 0)
            {
                ulong sectorSize = tx.BaseSnap.Sb.SectorSize;
                int csumSz = Checksums.CsumSize(tx.BaseSnap.Sb.CsumType);
                var oldToNew = new Dictionary<ulong, ulong>(extentsToMove.Count);
                foreach (var (oldBytenr, diskLen) in extentsToMove)
                {
                    int lenInt = checked((int)diskLen);
                    int numSectors = checked((int)(diskLen / sectorSize));
                    byte[] rawRented = ArrayPool<byte>.Shared.Rent(lenInt);
                    byte[] csumRented = ArrayPool<byte>.Shared.Rent(Math.Max(1, numSectors * csumSz));
                    try
                    {
                        Span<byte> rawSpan = rawRented.AsSpan(0, lenInt);
                        Span<byte> csumSpan = csumRented.AsSpan(0, numSectors * csumSz);
                        bool hasCsums = TryLookupDataCsumsSnap(tx.BaseSnap, oldBytenr, numSectors, csumSz, csumSpan);
                        ReadExtentVerifiedSnap(tx.BaseSnap, oldBytenr, rawSpan, verifyCsum: hasCsums);
                        oldToNew[oldBytenr] = tx.AllocRelocatedDataExtent(rawSpan, hasCsums ? csumSpan : ReadOnlySpan<byte>.Empty);
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(rawRented);
                        ArrayPool<byte>.Shared.Return(csumRented);
                    }
                }
                foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                {
                    var svTree = tx.Tree(svId, allowReadOnlySubvol: true);
                    var updates = new List<(DiskKey Key, FileExtent Fe, ulong OldAddr, ulong NewAddr)>();
                    svTree.ScanRange(
                        new DiskKey(0, 0, 0),
                        new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
                        item =>
                        {
                            if (item.Key.Type != BtrfsConstants.ExtentDataKey) return true;
                            var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                            if ((fe.Type is BtrfsConstants.FileExtentReg or BtrfsConstants.FileExtentPrealloc) &&
                                fe.DiskBytenr != 0 &&
                                oldToNew.TryGetValue(fe.DiskBytenr, out ulong newAddr))
                            {
                                updates.Add((item.Key, fe, fe.DiskBytenr, newAddr));
                            }
                            return true;
                        });
                    foreach (var (key, fe, oldAddr, newAddr) in updates)
                    {
                        fe.DiskBytenr = newAddr;
                        svTree.Put(key, fe.Marshal());
                        ulong origOff = unchecked(fe.FileOffset - fe.Offset);
                        tx.QueueDataRefAdd(newAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                        tx.QueueDataFree(oldAddr, fe.DiskNumBytes, svId, key.ObjectId, origOff);
                    }
                }
            }

            foreach (ulong svId in tx.BaseSnap.Subvols.Keys.Order())
                tx.Tree(svId, allowReadOnlySubvol: true).ForceRelocateNodesInExcludedBgs(excludedBgs);
            foreach (ulong extraId in tx.BaseSnap.ExtraRoots.Keys.Order())
                tx.Tree(extraId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            tx.Tree(BtrfsConstants.CsumTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            tx.Tree(BtrfsConstants.DevTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            if (tx.BaseSnap.HasUuidTree) tx.Tree(BtrfsConstants.UuidTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            if (tx.BaseSnap.HasQuotaTree) tx.Tree(BtrfsConstants.QuotaTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            if (tx.BaseSnap.HasRaidStripeTree) tx.Tree(BtrfsConstants.RaidStripeTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            if (tx.BaseSnap.HasFreeSpace) tx.Tree(BtrfsConstants.FreeSpaceTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            if (tx.BaseSnap.HasBlockGroup) tx.Tree(BtrfsConstants.BlockGroupTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            tx.Tree(BtrfsConstants.ExtentTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
            tx.Tree(BtrfsConstants.RootTreeObjectId).ForceRelocateNodesInExcludedBgs(excludedBgs);
        }, forceSync: true);

        RunTx(tx =>
        {
            var bg = tx.Alloc.FindBg(bgInfo.Start);
            if (bg is null) return;
            if (bg.Item.Used != 0 || bg.Allocated.Count != 0)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: MIXED BG 0x{bgInfo.Start:x} still has {bg.Item.Used} bytes used after evacuation");
            tx.SkipQuotaEnforcement = true;
            tx.ExcludedBgs = excludedBgs;
            tx.ExcludedDevIds = excludedDevIds;
            tx.DevMaxTotalBytes = devMaxTotalBytes;
            tx.PreferredDataProfile = targetProfile;
            tx.PreferredMetadataProfile = targetProfile;
            tx.RemoveEmptyChunk(bgInfo.Start);
        }, forceSync: true);
    }

    /// <summary>
    /// Resizes a member device offline to <paramref name="sizeSpec"/> ("size", "+delta", "-delta", or "max").
    /// When shrinking, COW-relocates all DEV_EXTENTs beyond the new boundary and clears out-of-range backup superblocks.
    /// </summary>
    public ResizeReport ResizeDevice(ulong devId, string sizeSpec)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs resize: filesystem is read-only");
        if (Degraded)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs resize: cannot resize a degraded volume; run 'device remove missing' first");

        Flush();

        var snap = CurrentSnapshot();
        if (devId == 0)
        {
            if (Devices.Count == 1)
                devId = Devices.Members[0].DevId;
            else if (Devices.HasDevice(1))
                devId = 1;
            else
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs resize: multi-device volume has no devid=1; specify -devid ID");
        }

        if (!Devices.TryGetMember(devId, out var member) || member is null || !snap.DevItems.TryGetValue(devId, out var curDi))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs resize: device devid={devId} not found in volume");

        ulong oldBytes = curDi.TotalBytes;
        ulong actualBytes = (ulong)member.Device.Size;
        ulong align = Math.Max(1024UL * 1024UL, snap.Sb.SectorSize);
        ulong newBytes = ParseResizeTargetBytes(sizeSpec, oldBytes, actualBytes, align);

        if (newBytes == oldBytes)
            return new ResizeReport(devId, oldBytes, newBytes, snap.Sb.TotalBytes, 0);

        int chunksRelocated = 0;
        if (newBytes < oldBytes)
        {
            var devMax = new Dictionary<ulong, ulong> { [devId] = newBytes };
            for (int pass = 0; pass < 2; pass++)
            {
                var conflicts = CollectConflictingChunks(devId, newBytes);
                if (conflicts.Count == 0)
                    break;
                chunksRelocated += EvacuateConflictingChunks(conflicts, excludedDevIds: null, devMaxTotalBytes: devMax);
            }
            var remaining = CollectConflictingChunks(devId, newBytes);
            if (remaining.Count > 0)
                throw new BtrfsException(
                    BtrfsErrorKind.NoSpace,
                    $"btrfs resize: {remaining.Count} chunk(s) still have DEV_EXTENTs beyond {newBytes} on devid={devId}; refusing to truncate");
        }

        RunTx(tx =>
        {
            if (newBytes < oldBytes)
                tx.DevMaxTotalBytes = new Dictionary<ulong, ulong> { [devId] = newBytes };
            var di = tx.BaseSnap.DevItems[devId].Clone();
            di.TotalBytes = newBytes;
            tx.SetDevItem(di);

            ulong newTotal = 0;
            foreach (var (id, item) in tx.BaseSnap.DevItems)
                newTotal += id == devId ? newBytes : item.TotalBytes;
            tx.OverrideTotalBytes = newTotal;
            tx.ForceCommit = true;
        }, forceSync: true);

        if (newBytes < oldBytes)
            DeviceSet.WipeSuperblocksAbove(member.Device, newBytes);

        ulong finalTotal = Superblock.TotalBytes;
        Options.EventLog?.LogDeviceLifecycleOp("device_resize", w =>
        {
            w.WriteNumber("dev_id", devId);
            w.WriteNumber("old_bytes", oldBytes);
            w.WriteNumber("new_bytes", newBytes);
            w.WriteNumber("total_bytes", finalTotal);
            w.WriteNumber("chunks_relocated", chunksRelocated);
        });
        return new ResizeReport(devId, oldBytes, newBytes, finalTotal, chunksRelocated);
    }

    /// <summary>
    /// Adds a new block device offline: checks existing signatures unless <paramref name="force"/> is true,
    /// allocates a unique dev_id &amp; random dev_uuid, inserts DEV_ITEM into CHUNK_TREE, updates sb.NumDevices &amp; sb.TotalBytes,
    /// and commits consistent superblocks across all existing + new devices.
    /// </summary>
    public DeviceAddReport AddDevice(IBlockDevice newDev, string newDevPath, bool force = false, bool takeOwnership = false)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs device add: filesystem is read-only");
        if (Degraded)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs device add: cannot add device to a degraded volume; run 'device remove missing' first");
        if (newDev.ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs device add: target device is read-only");

        const ulong oneMiB = 1024UL * 1024UL;
        ulong actualSize = (ulong)newDev.Size;
        ulong alignedSize = (actualSize / oneMiB) * oneMiB;
        if (alignedSize < MinResizeDeviceBytes)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs device add: device too small ({actualSize} bytes; minimum 16 MiB)");

        if (!force)
        {
            string? sig = DeviceSet.DetectExistingFilesystemSignature(newDev);
            if (sig is not null)
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs device add: '{newDevPath}' appears to contain an existing {sig} (pass -force to overwrite)");
        }

        Flush();

        var snap = CurrentSnapshot();
        if (!string.IsNullOrEmpty(newDevPath))
        {
            string absNew = Path.GetFullPath(newDevPath);
            foreach (var m in Devices.Members)
            {
                if (!string.IsNullOrEmpty(m.Path) &&
                    string.Equals(Path.GetFullPath(m.Path), absNew, StringComparison.OrdinalIgnoreCase))
                {
                    throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs device add: '{newDevPath}' is already a member of this volume (devid={m.DevId})");
                }
            }
        }
        // Unconditionally reject adding any device that is already a live member of this volume
        // (even with -force, including via symlinks/hardlinks/aliases) by probing FSID + DevId.
        try
        {
            var candSb = ReadBestSuperblock(newDev);
            if (candSb.Fsid.AsSpan().SequenceEqual(snap.Sb.Fsid) && Devices.HasDevice(candSb.DevItem.DevId))
            {
                throw new BtrfsException(
                    BtrfsErrorKind.AlreadyExists,
                    $"btrfs device add: '{newDevPath}' is already a live member of this volume (fsid={BtrfsFormatting.FormatUuid(candSb.Fsid)} devid={candSb.DevItem.DevId}); refusing even with -force");
            }
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.AlreadyExists)
        {
            throw;
        }
        catch
        {
            // Non-Btrfs or unformatted candidate device: safe to proceed.
        }

        ulong maxDevId = 0;
        foreach (ulong id in snap.DevItems.Keys)
            if (id > maxDevId) maxDevId = id;
        foreach (var m in Devices.Members)
            if (m.DevId > maxDevId) maxDevId = m.DevId;
        ulong newDevId = maxDevId + 1;
        byte[] newUuid = GenerateRandomUuidV4();

        // Wipe reserved [0, 1 MiB) and any stale backup superblocks on newDev before superblock publication.
        byte[] zeros = new byte[128 * 1024];
        for (long off = 0; off < (long)oneMiB; off += zeros.Length)
            newDev.WriteAt(zeros, off);
        DeviceSet.WipeSuperblocksAbove(newDev, oneMiB);
        newDev.Sync();

        var newDevItem = new DevItem
        {
            DevId = newDevId,
            TotalBytes = alignedSize,
            BytesUsed = 0,
            IoAlign = snap.Sb.SectorSize,
            IoWidth = snap.Sb.SectorSize,
            SectorSize = snap.Sb.SectorSize,
            Uuid = newUuid,
            Fsid = (byte[])snap.Sb.Fsid.Clone(),
        };
        var placeholderSb = snap.Sb.Clone();
        placeholderSb.DevItem = newDevItem.Clone();
        var newMember = new MemberDevice(newDevId, newDev, newDevPath, placeholderSb);

        Devices.AddMember(newMember, takeOwnership);
        try
        {
            RunTx(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedDevIds = [newDevId];
                tx.PriorityFirstSbDevId = newDevId;
                tx.SetDevItem(newDevItem);
                tx.OverrideNumDevices = tx.BaseSnap.Sb.NumDevices + 1;
                tx.OverrideTotalBytes = tx.BaseSnap.Sb.TotalBytes + alignedSize;
                tx.ForceCommit = true;
            }, forceSync: true);
        }
        catch
        {
            Devices.RemoveMember(newDevId);
            throw;
        }

        var finalSb = Superblock;
        Options.EventLog?.LogDeviceLifecycleOp("device_add", w =>
        {
            w.WriteNumber("dev_id", newDevId);
            w.WriteString("dev_uuid", BtrfsFormatting.FormatUuid(newUuid));
            w.WriteNumber("dev_bytes", alignedSize);
            w.WriteNumber("num_devices", finalSb.NumDevices);
            w.WriteNumber("total_bytes", finalSb.TotalBytes);
        });
        return new DeviceAddReport(newDevId, newUuid, alignedSize, finalSb.NumDevices, finalSb.TotalBytes);
    }

    public (ulong DevId, bool IsMissing) ResolveDeviceTarget(string target)
    {
        string t = target.Trim();
        if (string.IsNullOrEmpty(t))
            throw new ArgumentException("btrfs device remove: empty target device", nameof(target));

        if (t.Equals("missing", StringComparison.OrdinalIgnoreCase))
        {
            if (_missingDevIds.Length == 0)
                throw new BtrfsException(BtrfsErrorKind.NotFound, "btrfs device remove: no missing devices found in volume");
            return (_missingDevIds[0], true);
        }

        var snap = CurrentSnapshot();
        if (ulong.TryParse(t, NumberStyles.None, CultureInfo.InvariantCulture, out ulong parsedId) && parsedId > 0)
        {
            if (Devices.HasDevice(parsedId))
                return (parsedId, false);
            if (snap.DevItems.ContainsKey(parsedId))
                return (parsedId, true);
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs device remove: devid={parsedId} not found in volume");
        }

        string absTarget = Path.GetFullPath(t);
        foreach (var m in Devices.Members)
        {
            if (string.IsNullOrEmpty(m.Path)) continue;
            if (string.Equals(Path.GetFullPath(m.Path), absTarget, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(m.Path, t, StringComparison.OrdinalIgnoreCase))
            {
                return (m.DevId, false);
            }
        }
        throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs device remove: target '{target}' does not match any member device path or devid");
    }

    /// <summary>
    /// Removes a present or missing member device offline: checks minimum device counts across all chunk profiles,
    /// COW-evacuates all DEV_EXTENTs on <paramref name="targetDevId"/>, deletes DEV_ITEM &amp; DEV_STATS,
    /// commits new superblocks on remaining members, and wipes superblock magic on removed writable devices.
    /// </summary>
    public DeviceRemoveReport RemoveDevice(ulong targetDevId, bool isMissing = false)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs device remove: filesystem is read-only");

        Flush();

        var snap = CurrentSnapshot();
        bool present = Devices.TryGetMember(targetDevId, out var targetMember) && targetMember is not null;
        if (!present && !snap.DevItems.ContainsKey(targetDevId))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs device remove: devid={targetDevId} not found in volume");
        if (!present)
            isMissing = true;

        int remainingHealthy = present ? Devices.Count - 1 : Devices.Count;
        if (remainingHealthy < 1)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs device remove: cannot remove the last healthy device (devid={targetDevId})");

        foreach (var ch in snap.ChunksMap.Chunks)
        {
            int minDevs = ChunkMap.MinDevicesForProfile(ch.Type);
            if (remainingHealthy < minDevs)
            {
                throw new BtrfsException(
                    BtrfsErrorKind.UnsupportedProfile,
                    $"btrfs device remove: cannot remove devid={targetDevId}: {remainingHealthy} remaining healthy device(s) cannot satisfy existing {BtrfsFormatting.BlockGroupFlagsString(ch.Type)} chunk 0x{ch.Logical:x} (requires >= {minDevs}); run 'balance -dconvert=.../-mconvert=...' first");
            }
        }

        var excludedDevs = new HashSet<ulong> { targetDevId };
        int chunksRelocated = 0;
        for (int pass = 0; pass < 2; pass++)
        {
            var conflicts = CollectConflictingChunks(targetDevId, 0);
            if (conflicts.Count == 0)
                break;
            chunksRelocated += EvacuateConflictingChunks(conflicts, excludedDevIds: excludedDevs, devMaxTotalBytes: null);
        }

        var leftover = CollectConflictingChunks(targetDevId, 0);
        if (leftover.Count > 0)
            throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs device remove: {leftover.Count} chunk(s) still reference devid={targetDevId} after evacuation");
        foreach (var ch in CurrentSnapshot().ChunksMap.Chunks)
        {
            foreach (var s in ch.Stripes)
            {
                if (s.DevId == targetDevId)
                    throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs device remove: chunk 0x{ch.Logical:x} still has stripe on devid={targetDevId}");
            }
        }

        MemberDevice? removedMember = present ? Devices.RemoveMember(targetDevId) : null;
        try
        {
            RunTx(tx =>
            {
                tx.SkipQuotaEnforcement = true;
                tx.ExcludedDevIds = excludedDevs;
                tx.RemoveDevItem(targetDevId);
                tx.Tree(BtrfsConstants.DevTreeObjectId).Delete(
                    new DiskKey(BtrfsConstants.DevStatsObjectId, BtrfsConstants.DevStatsKey, targetDevId));

                ulong newNumDevs = 0;
                ulong newTotal = 0;
                foreach (var (id, di) in tx.BaseSnap.DevItems)
                {
                    if (id == targetDevId) continue;
                    newNumDevs++;
                    newTotal += di.TotalBytes;
                }
                tx.OverrideNumDevices = newNumDevs;
                tx.OverrideTotalBytes = newTotal;
                tx.ForceCommit = true;
            }, forceSync: true);
        }
        catch
        {
            if (removedMember is not null)
                Devices.AddMember(removedMember);
            throw;
        }

        if (_missingDevIds.Length > 0)
        {
            _missingDevIds = _missingDevIds.Where(id => id != targetDevId).ToArray();
            if (_missingDevIds.Length == 0)
            {
                Degraded = false;
                DegradedRW = false;
                Devices.AllowDegradedWrite = false;
            }
        }

        bool wiped = false;
        if (!isMissing && removedMember is not null && !removedMember.Device.ReadOnly)
            wiped = DeviceSet.WipeSuperblocks(removedMember.Device);

        var finalSb = Superblock;
        Options.EventLog?.LogDeviceLifecycleOp("device_remove", w =>
        {
            w.WriteNumber("dev_id", targetDevId);
            w.WriteBoolean("was_missing", isMissing);
            w.WriteNumber("chunks_relocated", chunksRelocated);
            w.WriteBoolean("superblocks_wiped", wiped);
            w.WriteNumber("num_devices", finalSb.NumDevices);
            w.WriteNumber("total_bytes", finalSb.TotalBytes);
        });
        return new DeviceRemoveReport(targetDevId, chunksRelocated, wiped, finalSb.NumDevices, finalSb.TotalBytes);
    }
}
