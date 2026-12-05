using System.Buffers.Binary;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public sealed class MkfsOptions
{
    public string Label { get; set; } = string.Empty;
    public ushort CsumType { get; set; } = BtrfsConstants.CsumTypeCrc32c;
    public ulong DataProfile { get; set; }
    public bool HasDataProfile { get; set; }
    public ulong MetadataProfile { get; set; }
    public bool HasMetadataProfile { get; set; }
    public uint SectorSize { get; set; } = 4096;
    public uint NodeSize { get; set; } = 16384;
    public bool FreeSpaceTree { get; set; } = true;
    public bool BlockGroupTree { get; set; }
    public bool SimpleQuota { get; set; }
    public bool MixedBg { get; set; }
    public bool RaidStripeTree { get; set; }
    public bool NoHoles { get; set; } = true;
    public bool SkinnyMetadata { get; set; } = true;

    public static MkfsOptions Default() => new();
}

public sealed class MkfsReport
{
    public byte[] Fsid { get; init; } = new byte[16];
    public string Label { get; init; } = string.Empty;
    public int NumDevices { get; init; }
    public ulong TotalBytes { get; init; }
    public ulong BytesUsed { get; init; }
    public uint SectorSize { get; init; }
    public uint NodeSize { get; init; }
    public ushort CsumType { get; init; }
    public ulong CompatRoFlags { get; init; }
    public ulong IncompatFlags { get; init; }
    public string DataProfile { get; init; } = "single";
    public string MetaProfile { get; init; } = "dup";
    public string SysProfile { get; init; } = "dup";
}

/// <summary>
/// Native pure-C# Btrfs filesystem formatter (mkfs) compatible with Linux 6.x btrfs.ko and btrfs-progs.
/// Supports all 4 checksums, free-space-tree, block-group-tree, squota, mixed-bg, raid-stripe-tree,
/// multi-device RAID0/1/10/1C3/1C4, raw images, raw Windows disks, and unprivileged Windows VHDX 1.0 containers.
/// </summary>
public static class BtrfsMkfs
{
    private const ulong OneMiB = 1024UL * 1024UL;
    private const ulong MinDeviceBytes = 16UL * OneMiB;

    public static ushort ParseCsumType(string? name) => (name ?? string.Empty).Trim().ToLowerInvariant() switch
    {
        "" or "crc32c" or "crc32" => BtrfsConstants.CsumTypeCrc32c,
        "xxhash" or "xxhash64" or "xxh64" => BtrfsConstants.CsumTypeXxHash,
        "sha256" => BtrfsConstants.CsumTypeSha256,
        "blake2" or "blake2b" or "blake2b-256" => BtrfsConstants.CsumTypeBlake2,
        _ => throw new ArgumentException($"btrfs: unsupported csum type '{name}' (expected crc32c|xxhash|sha256|blake2)"),
    };

    public static void ParseFeatures(string? spec, MkfsOptions opts)
    {
        if (string.IsNullOrWhiteSpace(spec))
            return;
        foreach (string rawTok in spec.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            string tok = rawTok;
            bool enable = true;
            if (tok.StartsWith('^'))
            {
                enable = false;
                tok = tok[1..].Trim();
            }
            switch (tok.ToLowerInvariant())
            {
                case "free-space-tree":
                case "fst":
                    opts.FreeSpaceTree = enable;
                    break;
                case "block-group-tree":
                case "bgt":
                    opts.BlockGroupTree = enable;
                    break;
                case "squota":
                case "simple-quota":
                    opts.SimpleQuota = enable;
                    break;
                case "mixed-bg":
                case "mixed":
                    opts.MixedBg = enable;
                    break;
                case "raid-stripe-tree":
                case "rst":
                    opts.RaidStripeTree = enable;
                    break;
                case "no-holes":
                    opts.NoHoles = enable;
                    break;
                case "skinny-metadata":
                    opts.SkinnyMetadata = enable;
                    break;
                default:
                    throw new ArgumentException(
                        $"btrfs: unsupported mkfs feature '{tok}' (supported: free-space-tree,block-group-tree,squota,mixed-bg,raid-stripe-tree,no-holes,skinny-metadata)");
            }
        }
    }

    public static ulong ParseByteSize(string? s)
    {
        if (string.IsNullOrWhiteSpace(s))
            throw new ArgumentException("btrfs mkfs: empty size");
        string upper = s.Trim().ToUpperInvariant();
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

        foreach (var (suffix, factor) in suffixes)
        {
            if (upper.EndsWith(suffix, StringComparison.Ordinal))
            {
                mult = factor;
                numStr = upper[..^suffix.Length].Trim();
                break;
            }
        }

        if (!ulong.TryParse(numStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong val))
            throw new ArgumentException($"btrfs mkfs: invalid byte size '{s}'");
        return checked(val * mult);
    }

    private static int MinDevicesForProfile(ulong profile) => profile switch
    {
        0 or BtrfsConstants.BlockGroupDup => 1,
        BtrfsConstants.BlockGroupRaid0 or BtrfsConstants.BlockGroupRaid1 => 2,
        BtrfsConstants.BlockGroupRaid1C3 => 3,
        BtrfsConstants.BlockGroupRaid10 or BtrfsConstants.BlockGroupRaid1C4 => 4,
        _ => int.MaxValue,
    };

    private static ulong ClampMiB(ulong val, ulong lo, ulong hi)
    {
        ulong v = (val / OneMiB) * OneMiB;
        if (v < lo) return lo;
        if (v > hi) return hi;
        return v;
    }

    private static byte[] NewRandomUuid()
    {
        byte[] u = new byte[16];
        RandomNumberGenerator.Fill(u);
        u[6] = (byte)((u[6] & 0x0F) | 0x40); // RFC 4122 v4
        u[8] = (byte)((u[8] & 0x3F) | 0x80);
        return u;
    }

    private static DiskKey SubvolUuidKey(byte[] uuid)
    {
        ulong lo = BinaryPrimitives.ReadUInt64LittleEndian(uuid.AsSpan(0, 8));
        ulong hi = BinaryPrimitives.ReadUInt64LittleEndian(uuid.AsSpan(8, 8));
        return new DiskKey(lo, BtrfsConstants.UuidKeySubvol, hi);
    }

    /// <summary>
    /// Creates (if requested) and formats one or more image files, VHDX containers, or Windows raw disks.
    /// </summary>
    public static MkfsReport PrepareAndFormatPaths(
        IReadOnlyList<string> paths,
        ulong sizeBytes,
        bool useVhdx,
        bool vhdxFixed,
        bool force,
        MkfsOptions opts,
        VhdxOpenOptions? vhdxOptions = null)
    {
        if (paths.Count == 0)
            throw new ArgumentException("btrfs mkfs: at least one device path is required", nameof(paths));

        if (sizeBytes > 0 && sizeBytes % OneMiB != 0)
            sizeBytes = ((sizeBytes + OneMiB - 1) / OneMiB) * OneMiB;

        var devs = new List<IBlockDevice>(paths.Count);
        try
        {
            foreach (string rawPath in paths)
            {
                string p = rawPath.Trim();
                bool isRaw = BlockDeviceFactory.IsRawDevicePath(p);
                bool isVhdx = !isRaw && (useVhdx || vhdxFixed || VhdxBlockDevice.IsVhdxPath(p));

                if (isRaw)
                {
                    if (!force)
                        EnsureNoExistingBtrfs(p, isVhdx: false);
                    devs.Add(BlockDeviceFactory.Open(p, readOnly: false));
                    continue;
                }

                string full = Path.GetFullPath(p);
                string? parentDir = Path.GetDirectoryName(full);
                if (!string.IsNullOrEmpty(parentDir))
                    Directory.CreateDirectory(parentDir);

                bool exists = File.Exists(full);
                if (isVhdx)
                {
                    if (exists && !force && sizeBytes == 0)
                        EnsureNoExistingBtrfs(full, isVhdx: true);

                    if (!exists || sizeBytes > 0)
                    {
                        if (sizeBytes == 0)
                            throw new ArgumentException($"btrfs mkfs: -size is required to create new VHDX '{full}'");
                        VhdxNative.Create(full, sizeBytes, fixedSize: vhdxFixed, overwrite: force);
                    }
                    devs.Add(VhdxBlockDevice.Open(full, readOnly: false, vhdxOptions));
                    continue;
                }

                // Regular raw image file (.img)
                if (exists)
                {
                    if (!force && new FileInfo(full).Length > 0)
                        EnsureNoExistingBtrfs(full, isVhdx: false);
                    if (sizeBytes > 0)
                    {
                        using var f = new FileStream(full, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite);
                        f.SetLength(checked((long)sizeBytes));
                    }
                }
                else
                {
                    if (sizeBytes == 0)
                        throw new ArgumentException($"btrfs mkfs: -size is required to create new image '{full}'");
                    using var f = new FileStream(full, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite);
                    f.SetLength(checked((long)sizeBytes));
                }

                devs.Add(FileBlockDevice.Open(full, readOnly: false));
            }

            return Format(devs, opts);
        }
        finally
        {
            foreach (var d in devs)
            {
                try { d.Dispose(); } catch { }
            }
        }
    }

    private static void EnsureNoExistingBtrfs(string path, bool isVhdx)
    {
        bool hasBtrfs = false;
        try
        {
            using IBlockDevice probe = isVhdx
                ? VhdxBlockDevice.Open(path, readOnly: true)
                : BlockDeviceFactory.Open(path, readOnly: true);
            _ = BtrfsFileSystem.ReadBestSuperblock(probe);
            hasBtrfs = true;
        }
        catch
        {
            // Not a valid Btrfs filesystem -> safe to format.
        }
        if (hasBtrfs)
            throw new InvalidOperationException($"btrfs mkfs: '{path}' already contains a Btrfs filesystem (pass -force to overwrite)");
    }

    private sealed class AllocTreeSpec
    {
        public required ulong Owner { get; init; }
        public required ulong Bytenr { get; init; }
        public required TreeNode Node { get; init; }
    }

    /// <summary>
    /// Formats one or more writable block devices into a fresh Linux 6.x compatible Btrfs filesystem.
    /// </summary>
    public static MkfsReport Format(IReadOnlyList<IBlockDevice> devs, MkfsOptions opts)
    {
        if (devs.Count == 0)
            throw new ArgumentException("btrfs mkfs: no devices provided", nameof(devs));
        for (int i = 0; i < devs.Count; i++)
        {
            if (devs[i] is null)
                throw new ArgumentException($"btrfs mkfs: device[{i}] is null");
            if (devs[i].ReadOnly)
                throw new InvalidOperationException($"btrfs mkfs: device[{i}] is read-only");
        }

        _ = Checksums.CsumSize(opts.CsumType);

        uint sectorSize = opts.SectorSize == 0 ? 4096u : opts.SectorSize;
        if (sectorSize != 4096u)
            throw new ArgumentException($"btrfs mkfs: unsupported sector size {sectorSize} (only 4096 is supported)");

        uint nodeSizeU32 = opts.MixedBg ? sectorSize : (opts.NodeSize == 0 ? 16384u : opts.NodeSize);
        if (nodeSizeU32 < 4096u || nodeSizeU32 > 65536u || (nodeSizeU32 & (nodeSizeU32 - 1u)) != 0)
            throw new ArgumentException($"btrfs mkfs: invalid nodesize {nodeSizeU32} (must be power of 2 in 4096..65536)");

        byte[] labelBytes = Encoding.UTF8.GetBytes(opts.Label ?? string.Empty);
        if (labelBytes.Length > 255)
            throw new ArgumentException("btrfs mkfs: label exceeds 255 bytes");

        int numDevs = devs.Count;

        // Resolve default profiles matching Linux mkfs.btrfs conventions.
        ulong dataProf = opts.DataProfile;
        ulong metaProf = opts.MetadataProfile;
        if (!opts.HasDataProfile)
            dataProf = (numDevs == 1 || opts.MixedBg) ? 0UL : BtrfsConstants.BlockGroupRaid0;
        if (!opts.HasMetadataProfile)
        {
            if (opts.MixedBg) metaProf = dataProf;
            else metaProf = numDevs == 1 ? BtrfsConstants.BlockGroupDup : BtrfsConstants.BlockGroupRaid1;
        }
        if (opts.MixedBg)
        {
            if (opts.HasDataProfile && opts.HasMetadataProfile && dataProf != metaProf)
            {
                throw new ArgumentException(
                    $"btrfs mkfs: mixed-bg requires matching data and metadata profiles ({BtrfsOptions.ProfileName(dataProf)} vs {BtrfsOptions.ProfileName(metaProf)})");
            }
            if (opts.HasMetadataProfile && !opts.HasDataProfile)
                dataProf = metaProf;
            else
                metaProf = dataProf;
        }

        int reqData = MinDevicesForProfile(dataProf);
        if (numDevs < reqData)
            throw new ArgumentException($"btrfs mkfs: data profile {BtrfsOptions.ProfileName(dataProf)} requires at least {reqData} devices (have {numDevs})");
        int reqMeta = MinDevicesForProfile(metaProf);
        if (numDevs < reqMeta)
            throw new ArgumentException($"btrfs mkfs: metadata profile {BtrfsOptions.ProfileName(metaProf)} requires at least {reqMeta} devices (have {numDevs})");

        ulong sysProf = metaProf;
        if (sysProf is BtrfsConstants.BlockGroupRaid0 or BtrfsConstants.BlockGroupRaid10)
            sysProf = numDevs >= 2 ? BtrfsConstants.BlockGroupRaid1 : 0UL;

        var devTotals = new ulong[numDevs];
        ulong totalBytes = 0;
        for (int i = 0; i < numDevs; i++)
        {
            ulong sz = ((ulong)devs[i].Size / OneMiB) * OneMiB;
            if (sz < MinDeviceBytes)
                throw new ArgumentException($"btrfs mkfs: device[{i}] too small ({devs[i].Size} bytes; minimum 16 MiB)");
            devTotals[i] = sz;
            totalBytes += sz;
        }

        // Wipe any stale superblock copies on every device before formatting.
        byte[] zeroSb = new byte[BtrfsConstants.SuperblockSize];
        foreach (var d in devs)
        {
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize <= d.Size)
                    d.WriteAt(zeroSb, sbOff);
            }
        }

        byte[] fsid = NewRandomUuid();
        byte[] chunkTreeUuid = NewRandomUuid();
        byte[] fsSubvolUuid = NewRandomUuid();

        var devItems = new DevItem[numDevs];
        var devCursors = new ulong[numDevs];
        for (int i = 0; i < numDevs; i++)
        {
            devItems[i] = new DevItem
            {
                DevId = (ulong)(i + 1),
                TotalBytes = devTotals[i],
                BytesUsed = 0,
                IoAlign = sectorSize,
                IoWidth = sectorSize,
                SectorSize = sectorSize,
                Uuid = NewRandomUuid(),
                Fsid = (byte[])fsid.Clone(),
            };
            devCursors[i] = OneMiB; // reserve [0, 1 MiB) on every device
        }

        var cm = new ChunkMap(0);
        var allChunks = new List<ChunkItem>(3);
        var allDevExtents = new List<(ulong DevId, ulong Offset, DevExtent DevExt)>();
        ulong nextLogical = OneMiB;

        ChunkItem AllocInitialChunk(ulong kind, ulong profile, ulong desiredStripe)
        {
            int[] order = new int[numDevs];
            for (int i = 0; i < numDevs; i++) order[i] = i;
            Array.Sort(order, (a, b) =>
            {
                ulong remA = devTotals[a] - devCursors[a];
                ulong remB = devTotals[b] - devCursors[b];
                int cmp = remB.CompareTo(remA);
                return cmp != 0 ? cmp : a.CompareTo(b);
            });

            var stripes = new List<Stripe>();
            ulong stripeSize;
            ulong logicalLen;
            ushort subStripes = 1;

            switch (profile)
            {
                case 0: // SINGLE
                {
                    int idx = order[0];
                    ulong rem = ((devTotals[idx] - devCursors[idx]) / OneMiB) * OneMiB;
                    if (rem < OneMiB)
                        throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs mkfs: no space for SINGLE chunk");
                    stripeSize = Math.Min(desiredStripe, rem);
                    logicalLen = stripeSize;
                    ulong off = devCursors[idx];
                    devCursors[idx] += stripeSize;
                    stripes.Add(new Stripe { DevId = devItems[idx].DevId, Offset = off, DevUuid = (byte[])devItems[idx].Uuid.Clone() });
                    break;
                }
                case BtrfsConstants.BlockGroupDup:
                {
                    int idx = order[0];
                    ulong half = (((devTotals[idx] - devCursors[idx]) / 2) / OneMiB) * OneMiB;
                    if (half < OneMiB)
                        throw new BtrfsException(BtrfsErrorKind.NoSpace, "btrfs mkfs: no space for DUP chunk");
                    stripeSize = Math.Min(desiredStripe, half);
                    logicalLen = stripeSize;
                    ulong off1 = devCursors[idx];
                    ulong off2 = off1 + stripeSize;
                    devCursors[idx] += 2 * stripeSize;
                    stripes.Add(new Stripe { DevId = devItems[idx].DevId, Offset = off1, DevUuid = (byte[])devItems[idx].Uuid.Clone() });
                    stripes.Add(new Stripe { DevId = devItems[idx].DevId, Offset = off2, DevUuid = (byte[])devItems[idx].Uuid.Clone() });
                    break;
                }
                case BtrfsConstants.BlockGroupRaid0:
                {
                    stripeSize = desiredStripe;
                    foreach (int idx in order)
                    {
                        ulong rem = ((devTotals[idx] - devCursors[idx]) / OneMiB) * OneMiB;
                        if (rem < OneMiB)
                            throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs mkfs: insufficient space for RAID0 on device {idx + 1}");
                        if (rem < stripeSize) stripeSize = rem;
                    }
                    logicalLen = stripeSize * (ulong)order.Length;
                    foreach (int idx in order)
                    {
                        ulong off = devCursors[idx];
                        devCursors[idx] += stripeSize;
                        stripes.Add(new Stripe { DevId = devItems[idx].DevId, Offset = off, DevUuid = (byte[])devItems[idx].Uuid.Clone() });
                    }
                    break;
                }
                case BtrfsConstants.BlockGroupRaid1:
                case BtrfsConstants.BlockGroupRaid1C3:
                case BtrfsConstants.BlockGroupRaid1C4:
                {
                    int need = profile switch
                    {
                        BtrfsConstants.BlockGroupRaid1C3 => 3,
                        BtrfsConstants.BlockGroupRaid1C4 => 4,
                        _ => 2,
                    };
                    stripeSize = desiredStripe;
                    for (int i = 0; i < need; i++)
                    {
                        int idx = order[i];
                        ulong rem = ((devTotals[idx] - devCursors[idx]) / OneMiB) * OneMiB;
                        if (rem < OneMiB)
                            throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs mkfs: insufficient space for {BtrfsOptions.ProfileName(profile)} on device {idx + 1}");
                        if (rem < stripeSize) stripeSize = rem;
                    }
                    logicalLen = stripeSize;
                    for (int i = 0; i < need; i++)
                    {
                        int idx = order[i];
                        ulong off = devCursors[idx];
                        devCursors[idx] += stripeSize;
                        stripes.Add(new Stripe { DevId = devItems[idx].DevId, Offset = off, DevUuid = (byte[])devItems[idx].Uuid.Clone() });
                    }
                    break;
                }
                case BtrfsConstants.BlockGroupRaid10:
                {
                    int cnt = numDevs - (numDevs % 2);
                    stripeSize = desiredStripe;
                    for (int i = 0; i < cnt; i++)
                    {
                        int idx = order[i];
                        ulong rem = ((devTotals[idx] - devCursors[idx]) / OneMiB) * OneMiB;
                        if (rem < OneMiB)
                            throw new BtrfsException(BtrfsErrorKind.NoSpace, $"btrfs mkfs: insufficient space for RAID10 on device {idx + 1}");
                        if (rem < stripeSize) stripeSize = rem;
                    }
                    subStripes = 2;
                    logicalLen = stripeSize * (ulong)(cnt / 2);
                    for (int i = 0; i < cnt; i++)
                    {
                        int idx = order[i];
                        ulong off = devCursors[idx];
                        devCursors[idx] += stripeSize;
                        stripes.Add(new Stripe { DevId = devItems[idx].DevId, Offset = off, DevUuid = (byte[])devItems[idx].Uuid.Clone() });
                    }
                    break;
                }
                default:
                    throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs mkfs: unsupported profile {BtrfsOptions.ProfileName(profile)}");
            }

            var chunk = new ChunkItem
            {
                Logical = nextLogical,
                Length = logicalLen,
                Owner = BtrfsConstants.ExtentTreeObjectId,
                StripeLen = 65536,
                Type = kind | profile,
                IoAlign = 65536,
                IoWidth = 65536,
                SectorSize = sectorSize,
                NumStripes = (ushort)stripes.Count,
                SubStripes = subStripes,
                Stripes = stripes.ToArray(),
            };
            nextLogical = SpaceAllocator.AlignUp(nextLogical + logicalLen, OneMiB);
            cm.Add(chunk);
            allChunks.Add(chunk);

            foreach (var s in stripes)
            {
                devItems[(int)(s.DevId - 1)].BytesUsed += stripeSize;
                allDevExtents.Add((
                    s.DevId,
                    s.Offset,
                    new DevExtent
                    {
                        ChunkTree = BtrfsConstants.ChunkTreeObjectId,
                        ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
                        ChunkOffset = chunk.Logical,
                        Length = stripeSize,
                        ChunkTreeUuid = (byte[])chunkTreeUuid.Clone(),
                    }));
            }
            return chunk;
        }

        // Scale initial chunk sizes to smallest member device, leaving room for dynamic growth/balance.
        ulong minCap = devTotals[0];
        for (int i = 1; i < numDevs; i++)
            if (devTotals[i] < minCap) minCap = devTotals[i];

        ulong sysDesired = minCap >= 128 * OneMiB ? 8 * OneMiB : 4 * OneMiB;
        ulong metaDesired = ClampMiB(minCap / 8, 4 * OneMiB, 32 * OneMiB);
        ulong dataDesired = ClampMiB(minCap / 4, 8 * OneMiB, 64 * OneMiB);

        ChunkItem sysChunk = AllocInitialChunk(BtrfsConstants.BlockGroupSystem, sysProf, sysDesired);
        ChunkItem metaChunk;
        if (opts.MixedBg)
        {
            ulong mixedDesired = ClampMiB(minCap / 3, 8 * OneMiB, 32 * OneMiB);
            metaChunk = AllocInitialChunk(BtrfsConstants.BlockGroupData | BtrfsConstants.BlockGroupMetadata, dataProf, mixedDesired);
        }
        else
        {
            metaChunk = AllocInitialChunk(BtrfsConstants.BlockGroupMetadata, metaProf, metaDesired);
            _ = AllocInitialChunk(BtrfsConstants.BlockGroupData, dataProf, dataDesired);
        }

        // Allocate initial tree root leaves avoiding superblock windows.
        const ulong initGen = 6;
        ulong nodeSize = nodeSizeU32;
        Timespec now = Timespec.FromDateTime(DateTime.UtcNow);

        var bgAlloc = new Dictionary<ulong, List<ByteInterval>>(allChunks.Count);
        var bgCursor = new Dictionary<ulong, ulong>(allChunks.Count);
        foreach (var c in allChunks)
        {
            bgAlloc[c.Logical] = [];
            bgCursor[c.Logical] = c.Logical;
        }

        var allTreeNodes = new List<AllocTreeSpec>(12);

        AllocTreeSpec AllocLeafInChunk(ChunkItem c, ulong owner)
        {
            ulong cur = SpaceAllocator.AlignUp(bgCursor[c.Logical], nodeSize);
            while (cm.OverlapsSuperblock(cur, nodeSize))
                cur = SpaceAllocator.AlignUp(cur + BtrfsConstants.SuperblockSize, nodeSize);
            bgCursor[c.Logical] = cur + nodeSize;
            SpaceAllocator.InsertIntervalInPlace(bgAlloc[c.Logical], new ByteInterval(cur, cur + nodeSize));

            var node = new TreeNode
            {
                Header = new TreeHeader
                {
                    Fsid = (byte[])fsid.Clone(),
                    Bytenr = cur,
                    Flags = BtrfsConstants.HeaderFlagWritten | BtrfsConstants.HeaderBackrefRev1,
                    ChunkTreeUuid = (byte[])chunkTreeUuid.Clone(),
                    Generation = initGen,
                    Owner = owner,
                    Level = 0,
                },
            };
            var sp = new AllocTreeSpec { Owner = owner, Bytenr = cur, Node = node };
            allTreeNodes.Add(sp);
            return sp;
        }

        var chunkSpec = AllocLeafInChunk(sysChunk, BtrfsConstants.ChunkTreeObjectId);
        var rootSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.RootTreeObjectId);
        var extentSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.ExtentTreeObjectId);
        var devSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.DevTreeObjectId);
        var fsSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.FsTreeObjectId);
        var csumSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.CsumTreeObjectId);
        var uuidSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.UuidTreeObjectId);
        var dataRelocSpec = AllocLeafInChunk(metaChunk, BtrfsConstants.DataRelocTreeObjectId);

        AllocTreeSpec? fstSpec = opts.FreeSpaceTree ? AllocLeafInChunk(metaChunk, BtrfsConstants.FreeSpaceTreeObjectId) : null;
        AllocTreeSpec? bgtSpec = opts.BlockGroupTree ? AllocLeafInChunk(metaChunk, BtrfsConstants.BlockGroupTreeObjectId) : null;
        AllocTreeSpec? quotaSpec = opts.SimpleQuota ? AllocLeafInChunk(metaChunk, BtrfsConstants.QuotaTreeObjectId) : null;
        AllocTreeSpec? rstSpec = opts.RaidStripeTree ? AllocLeafInChunk(metaChunk, BtrfsConstants.RaidStripeTreeObjectId) : null;

        // 1. CHUNK_TREE: DEV_ITEMs + CHUNK_ITEMs
        foreach (var di in devItems)
        {
            byte[] buf = new byte[BtrfsConstants.DevItemSize];
            di.WriteTo(buf);
            chunkSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, di.DevId), buf));
        }
        foreach (var c in allChunks)
        {
            chunkSpec.Node.Items.Add(new LeafItem(
                new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, c.Logical),
                c.Marshal()));
        }

        // 2. DEV_TREE: DEV_EXTENTs
        foreach (var (devId, off, de) in allDevExtents)
        {
            devSpec.Node.Items.Add(new LeafItem(
                new DiskKey(devId, BtrfsConstants.DevExtentKey, off),
                de.Marshal()));
        }

        // 3. FS_TREE: root inode 256 + ".." INODE_REF
        var fsRootInode = new InodeItem
        {
            Generation = initGen,
            TransId = 0,
            Size = 0,
            NBytes = nodeSize,
            NLink = 1,
            Mode = BtrfsConstants.ModeDir | 0x1EDu,
            ATime = now,
            CTime = now,
            MTime = now,
            OTime = now,
        };
        fsSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeItemKey, 0), fsRootInode.Marshal()));
        fsSpec.Node.Items.Add(new LeafItem(
            new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeRefKey, BtrfsConstants.FirstFreeObjectId),
            InodeRef.MarshalAll([new InodeRef(0, "..")])));

        // 4. DATA_RELOC_TREE: empty root dir 256
        var relocInode = new InodeItem
        {
            Generation = initGen,
            NLink = 1,
            Mode = BtrfsConstants.ModeDir | 0x1EDu,
            ATime = now,
            CTime = now,
            MTime = now,
        };
        dataRelocSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeItemKey, 0), relocInode.Marshal()));
        dataRelocSpec.Node.Items.Add(new LeafItem(
            new DiskKey(BtrfsConstants.FirstFreeObjectId, BtrfsConstants.InodeRefKey, BtrfsConstants.FirstFreeObjectId),
            InodeRef.MarshalAll([new InodeRef(0, "..")])));

        // 5. UUID_TREE: FS_TREE subvol UUID -> 5
        byte[] sv5Val = new byte[8];
        BinaryPrimitives.WriteUInt64LittleEndian(sv5Val, BtrfsConstants.FsTreeObjectId);
        uuidSpec.Node.Items.Add(new LeafItem(SubvolUuidKey(fsSubvolUuid), sv5Val));

        // 6. QUOTA_TREE (if SimpleQuota)
        if (quotaSpec is not null)
        {
            var st = new QgroupStatusItem
            {
                Version = BtrfsConstants.QgroupStatusVersion,
                Generation = initGen,
                Flags = BtrfsConstants.QgroupStatusFlagOn | BtrfsConstants.QgroupStatusFlagSimpleMode,
                Rescan = 0,
                EnableGen = initGen,
            };
            var info5 = new QgroupInfoItem
            {
                Generation = initGen,
                Referenced = nodeSize,
                ReferencedCompressed = nodeSize,
                Exclusive = nodeSize,
                ExclusiveCompressed = nodeSize,
            };
            quotaSpec.Node.Items.Add(new LeafItem(new DiskKey(0, BtrfsConstants.QgroupStatusKey, 0), st.Marshal()));
            quotaSpec.Node.Items.Add(new LeafItem(new DiskKey(0, BtrfsConstants.QgroupInfoKey, BtrfsConstants.FsTreeObjectId), info5.Marshal()));
            quotaSpec.Node.Items.Add(new LeafItem(new DiskKey(0, BtrfsConstants.QgroupLimitKey, BtrfsConstants.FsTreeObjectId), new QgroupLimitItem().Marshal()));
        }

        // 7. FREE_SPACE_TREE (if FreeSpaceTree)
        if (fstSpec is not null)
        {
            foreach (var c in allChunks)
            {
                var bgState = new BlockGroupState(new BlockGroupItem { Start = c.Logical, Length = c.Length, Flags = c.Type })
                {
                    Allocated = bgAlloc[c.Logical],
                };
                var freeIvs = SpaceAllocator.FreeSpaceIntervals(bgState);
                fstSpec.Node.Items.Add(new LeafItem(
                    new DiskKey(c.Logical, BtrfsConstants.FreeSpaceInfoKey, c.Length),
                    new FreeSpaceInfo((uint)freeIvs.Count, 0).Marshal()));
                foreach (var iv in freeIvs)
                {
                    fstSpec.Node.Items.Add(new LeafItem(
                        new DiskKey(iv.Start, BtrfsConstants.FreeSpaceExtentKey, iv.End - iv.Start),
                        Array.Empty<byte>()));
                }
            }
        }

        // 8. ROOT_TREE
        RootItem MakeSysRootItem(ulong bytenr, ulong rootDirId, byte[]? uuid, bool withTimes)
        {
            var ri = new RootItem
            {
                Inode = new InodeItem
                {
                    Generation = 1,
                    Size = 3,
                    NBytes = nodeSize,
                    NLink = 1,
                    Mode = BtrfsConstants.ModeDir | 0x1EDu,
                },
                Generation = initGen,
                RootDirId = rootDirId,
                Bytenr = bytenr,
                BytesUsed = nodeSize,
                Refs = 1,
                Level = 0,
                IsV2 = true,
                GenerationV2 = initGen,
                Uuid = uuid is not null ? (byte[])uuid.Clone() : new byte[16],
            };
            if (withTimes)
            {
                ri.CTime = now;
                ri.OTime = now;
            }
            return ri;
        }

        var rootDirInode = new InodeItem
        {
            Generation = initGen,
            Size = 0,
            NBytes = nodeSize,
            NLink = 1,
            Mode = BtrfsConstants.ModeDir | 0x1EDu,
            ATime = now,
            CTime = now,
            MTime = now,
            OTime = now,
        };
        var defaultDirItem = new DirItem
        {
            Location = new DiskKey(BtrfsConstants.FsTreeObjectId, BtrfsConstants.RootItemKey, ulong.MaxValue),
            TransId = 0,
            Type = BtrfsConstants.FtDir,
            Name = "default",
        };

        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.ExtentTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(extentSpec.Bytenr, 0, null, false).Marshal()));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.DevTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(devSpec.Bytenr, 0, null, false).Marshal()));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.FsTreeObjectId, BtrfsConstants.InodeRefKey, BtrfsConstants.RootTreeDirObjectId), InodeRef.MarshalAll([new InodeRef(0, "default")])));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.FsTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(fsSpec.Bytenr, BtrfsConstants.FirstFreeObjectId, fsSubvolUuid, true).Marshal()));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.RootTreeDirObjectId, BtrfsConstants.InodeItemKey, 0), rootDirInode.Marshal()));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.RootTreeDirObjectId, BtrfsConstants.InodeRefKey, BtrfsConstants.RootTreeDirObjectId), InodeRef.MarshalAll([new InodeRef(0, "..")])));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.RootTreeDirObjectId, BtrfsConstants.DirItemKey, Checksums.NameHash("default"u8)), DirItem.MarshalAll([defaultDirItem])));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.CsumTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(csumSpec.Bytenr, 0, null, false).Marshal()));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.UuidTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(uuidSpec.Bytenr, 0, null, false).Marshal()));
        rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.DataRelocTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(dataRelocSpec.Bytenr, BtrfsConstants.FirstFreeObjectId, null, false).Marshal()));

        if (quotaSpec is not null)
            rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.QuotaTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(quotaSpec.Bytenr, 0, null, false).Marshal()));
        if (fstSpec is not null)
            rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.FreeSpaceTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(fstSpec.Bytenr, 0, null, false).Marshal()));
        if (bgtSpec is not null)
            rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.BlockGroupTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(bgtSpec.Bytenr, 0, null, false).Marshal()));
        if (rstSpec is not null)
            rootSpec.Node.Items.Add(new LeafItem(new DiskKey(BtrfsConstants.RaidStripeTreeObjectId, BtrfsConstants.RootItemKey, 0), MakeSysRootItem(rstSpec.Bytenr, 0, null, false).Marshal()));

        // Sort items in all non-EXTENT trees first so non-skinny FirstKey is exact.
        foreach (var sp in allTreeNodes)
        {
            if (sp.Owner == BtrfsConstants.ExtentTreeObjectId) continue;
            sp.Node.Items.Sort((a, b) => a.Key.CompareTo(b.Key));
        }

        // 9. BLOCK_GROUP_ITEMs into BLOCK_GROUP_TREE or EXTENT_TREE
        AllocTreeSpec bgTarget = bgtSpec ?? extentSpec;
        foreach (var c in allChunks)
        {
            ulong used = 0;
            foreach (var iv in bgAlloc[c.Logical])
                used += iv.End - iv.Start;
            var bgi = new BlockGroupItem
            {
                Start = c.Logical,
                Length = c.Length,
                Used = used,
                ChunkObjectId = BtrfsConstants.FirstChunkTreeObjectId,
                Flags = c.Type,
            };
            bgTarget.Node.Items.Add(new LeafItem(new DiskKey(c.Logical, BtrfsConstants.BlockGroupItemKey, c.Length), bgi.Marshal()));
        }
        bgtSpec?.Node.Items.Sort((a, b) => a.Key.CompareTo(b.Key));

        // 10. EXTENT_TREE metadata items for EVERY tree block (including EXTENT_TREE itself)
        foreach (var sp in allTreeNodes)
        {
            var ei = new ExtentItem
            {
                Bytenr = sp.Bytenr,
                Length = nodeSize,
                IsSkinny = opts.SkinnyMetadata,
                Refs = 1,
                Generation = initGen,
                Flags = BtrfsConstants.ExtentFlagTreeBlock,
                HasTreeBlockInfo = !opts.SkinnyMetadata,
                FirstKey = sp.Node.FirstKey(),
                TreeLevel = 0,
                InlineRefs = [new ExtentInlineRef { Type = BtrfsConstants.TreeBlockRefKey, Offset = sp.Owner }],
            };
            var (k, raw) = ei.Marshal();
            extentSpec.Node.Items.Add(new LeafItem(k, raw));
        }
        extentSpec.Node.Items.Sort((a, b) => a.Key.CompareTo(b.Key));

        if (!opts.SkinnyMetadata)
        {
            DiskKey extFk = extentSpec.Node.FirstKey();
            for (int i = 0; i < extentSpec.Node.Items.Count; i++)
            {
                var it = extentSpec.Node.Items[i];
                if (it.Key.ObjectId == extentSpec.Bytenr && it.Key.Type == BtrfsConstants.ExtentItemKey)
                {
                    var ei = ExtentItem.Parse(it.Key, it.Span, nodeSize);
                    ei.FirstKey = extFk;
                    var (_, raw) = ei.Marshal();
                    extentSpec.Node.Items[i] = new LeafItem(it.Key, raw);
                    break;
                }
            }
        }

        // 11. Serialize and write all initial tree blocks to every physical replica on every device.
        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        foreach (var sp in allTreeNodes)
        {
            byte[] raw = sp.Node.MarshalAndFreeze((int)nodeSizeU32, opts.CsumType);
            ulong pos = 0;
            while (pos < (ulong)raw.Length)
            {
                var c = cm.FindChunk(sp.Bytenr + pos, (ulong)raw.Length - pos);
                int repCount = ChunkMap.MapStripeSegment(c, sp.Bytenr + pos, (ulong)raw.Length - pos, reps, out ulong segLen);
                ReadOnlySpan<byte> slice = raw.AsSpan((int)pos, (int)segLen);
                for (int r = 0; r < repCount; r++)
                    devs[(int)(reps[r].DevId - 1)].WriteAt(slice, reps[r].PhysOffset);
                pos += segLen;
            }
        }
        foreach (var d in devs) d.Sync();

        // 12. Build and write Superblocks on every member device with each device's own DevItem.
        ulong bytesUsed = (ulong)allTreeNodes.Count * nodeSize;
        ulong compatRo = 0;
        ulong incompat = BtrfsConstants.IncompatMixedBackref | BtrfsConstants.IncompatExtendedIref;
        if (opts.SkinnyMetadata) incompat |= BtrfsConstants.IncompatSkinnyMetadata;
        if (opts.NoHoles) incompat |= BtrfsConstants.IncompatNoHoles;
        if (opts.MixedBg) incompat |= BtrfsConstants.IncompatMixedGroups;
        if (opts.SimpleQuota) incompat |= BtrfsConstants.IncompatSimpleQuota;
        if (opts.RaidStripeTree) incompat |= BtrfsConstants.IncompatRaidStripeTree;
        if (dataProf is BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid1C4 ||
            metaProf is BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid1C4 ||
            sysProf is BtrfsConstants.BlockGroupRaid1C3 or BtrfsConstants.BlockGroupRaid1C4)
        {
            incompat |= BtrfsConstants.IncompatRaid1C34;
        }
        if (opts.FreeSpaceTree) compatRo |= BtrfsConstants.CompatRoFreeSpaceTree | BtrfsConstants.CompatRoFreeSpaceTreeValid;
        if (opts.BlockGroupTree) compatRo |= BtrfsConstants.CompatRoBlockGroupTree;

        byte[] sysArr = new byte[2048];
        uint sysArrSz = cm.RebuildSysChunkArray(sysArr);

        var baseSb = new Superblock
        {
            Fsid = (byte[])fsid.Clone(),
            Flags = BtrfsConstants.HeaderFlagWritten,
            Magic = BtrfsConstants.SuperblockMagic.ToArray(),
            Generation = initGen,
            Root = rootSpec.Bytenr,
            ChunkRoot = chunkSpec.Bytenr,
            TotalBytes = totalBytes,
            BytesUsed = bytesUsed,
            RootDirObjectId = BtrfsConstants.RootTreeDirObjectId,
            NumDevices = (ulong)numDevs,
            SectorSize = sectorSize,
            NodeSize = nodeSizeU32,
            UnusedLeafSize = nodeSizeU32,
            StripeSize = sectorSize,
            SysChunkArraySize = sysArrSz,
            ChunkRootGeneration = initGen,
            CompatRoFlags = compatRo,
            IncompatFlags = incompat,
            CsumType = opts.CsumType,
            RootLevel = 0,
            ChunkRootLevel = 0,
            UuidTreeGeneration = initGen,
            SysChunkArray = sysArr,
        };
        labelBytes.CopyTo(baseSb.Label, 0);
        baseSb.SuperRoots[0] = new RootBackup
        {
            TreeRoot = rootSpec.Bytenr,
            TreeRootGen = initGen,
            ChunkRoot = chunkSpec.Bytenr,
            ChunkRootGen = initGen,
            ExtentRoot = extentSpec.Bytenr,
            ExtentRootGen = initGen,
            FsRoot = fsSpec.Bytenr,
            FsRootGen = initGen,
            DevRoot = devSpec.Bytenr,
            DevRootGen = initGen,
            CsumRoot = csumSpec.Bytenr,
            CsumRootGen = initGen,
            TotalBytes = totalBytes,
            BytesUsed = bytesUsed,
            NumDevices = (ulong)numDevs,
        };

        for (int i = 0; i < numDevs; i++)
        {
            var devSb = baseSb.Clone();
            devSb.DevItem = devItems[i].Clone();
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize > devs[i].Size)
                    continue;
                byte[] rawSb = devSb.Marshal((ulong)sbOff);
                devs[i].WriteAt(rawSb, sbOff);
            }
        }
        foreach (var d in devs) d.Sync();

        return new MkfsReport
        {
            Fsid = fsid,
            Label = opts.Label ?? string.Empty,
            NumDevices = numDevs,
            TotalBytes = totalBytes,
            BytesUsed = bytesUsed,
            SectorSize = sectorSize,
            NodeSize = nodeSizeU32,
            CsumType = opts.CsumType,
            CompatRoFlags = compatRo,
            IncompatFlags = incompat,
            DataProfile = BtrfsOptions.ProfileName(dataProf),
            MetaProfile = BtrfsOptions.ProfileName(metaProf),
            SysProfile = BtrfsOptions.ProfileName(sysProf),
        };
    }
}
