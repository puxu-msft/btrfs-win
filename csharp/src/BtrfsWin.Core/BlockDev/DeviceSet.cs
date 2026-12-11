using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.BlockDev;

public sealed class MemberDevice
{
    public ulong DevId { get; }
    public IBlockDevice Device { get; }
    public string Path { get; }
    public Superblock InitialSuperblock { get; }

    public MemberDevice(ulong devId, IBlockDevice device, string path, Superblock initialSuperblock)
    {
        DevId = devId;
        Device = device;
        Path = path;
        InitialSuperblock = initialSuperblock;
    }
}

/// <summary>
/// Assembled multi-device Btrfs volume pool indexed by DevID with FSID consistency validation.
/// Zero-overhead fast path when operating on a single-device volume.
/// </summary>
public sealed class DeviceSet : IDisposable
{
    private MemberDevice[] _members;
    private readonly Dictionary<ulong, MemberDevice> _byDevId;
    private MemberDevice _singleFast;
    private readonly bool _ownsDevices;
    private readonly List<IBlockDevice> _ownedDevices;
    private int _disposed;

    public IReadOnlyList<MemberDevice> Members => _members;
    public int Count => _members.Length;
    public bool ReadOnly { get; private set; }
    public bool AllowDegradedWrite { get; set; }
    public Superblock AuthoritativeSuperblock { get; }
    public ulong TotalSize { get; private set; }
    public long OpenDurationTicks { get; internal set; }

    private DeviceSet(MemberDevice[] members, Superblock bestSb, bool ownsDevices)
    {
        Array.Sort(members, (a, b) => a.DevId.CompareTo(b.DevId));
        _members = members;
        _byDevId = new Dictionary<ulong, MemberDevice>(members.Length);
        _ownedDevices = new List<IBlockDevice>(members.Length);
        ulong total = 0;
        bool ro = false;
        foreach (var m in members)
        {
            _byDevId[m.DevId] = m;
            _ownedDevices.Add(m.Device);
            total += (ulong)m.Device.Size;
            if (m.Device.ReadOnly) ro = true;
        }
        _singleFast = members[0];
        ReadOnly = ro;
        AuthoritativeSuperblock = bestSb;
        TotalSize = total;
        _ownsDevices = ownsDevices;
    }

    internal static DeviceSet FromRawForMkfs(IReadOnlyList<IBlockDevice> devices)
    {
        var members = new MemberDevice[devices.Count];
        var dummySb = new Superblock();
        for (int i = 0; i < devices.Count; i++)
            members[i] = new MemberDevice((ulong)(i + 1), devices[i], $"mkfs#{i + 1}", dummySb);
        return new DeviceSet(members, dummySb, ownsDevices: false);
    }

    public static DeviceSet FromSingle(IBlockDevice dev, string path = "", bool allowDegraded = false)
    {
        var sb = BtrfsFileSystem.ReadBestSuperblock(dev);
        if (sb.NumDevices != 1 && !allowDegraded)
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: filesystem expects {sb.NumDevices} devices, but only 1 device was provided (pass comma-separated device paths or -degraded)");
        var member = new MemberDevice(sb.DevItem.DevId, dev, path, sb);
        return new DeviceSet([member], sb, ownsDevices: false);
    }

    public static DeviceSet FromDevices(IReadOnlyList<IBlockDevice> devices, IReadOnlyList<string>? paths = null, bool ownsDevices = false, bool allowDegraded = false)
    {
        if (devices.Count == 0)
            throw new ArgumentException("btrfs: at least one block device is required", nameof(devices));

        var members = new List<MemberDevice>(devices.Count);
        byte[]? expectedFsid = null;
        Superblock? bestSb = null;
        var seenDevIds = new HashSet<ulong>();

        for (int i = 0; i < devices.Count; i++)
        {
            var dev = devices[i];
            string p = paths is not null && i < paths.Count ? paths[i] : $"dev#{i}";
            var sb = BtrfsFileSystem.ReadBestSuperblock(dev);
            if (expectedFsid is null)
            {
                expectedFsid = sb.Fsid;
            }
            else if (!sb.Fsid.AsSpan().SequenceEqual(expectedFsid))
            {
                throw new BtrfsException(
                    BtrfsErrorKind.CorruptData,
                    $"btrfs: device '{p}' has mismatched FSID {BtrfsFormatting.FormatUuid(sb.Fsid)} (expected {BtrfsFormatting.FormatUuid(expectedFsid)})");
            }

            ulong devId = sb.DevItem.DevId;
            if (!seenDevIds.Add(devId))
                continue; // Duplicate reference to same member device.

            members.Add(new MemberDevice(devId, dev, p, sb));
            if (bestSb is null || sb.Generation > bestSb.Generation ||
                (sb.Generation == bestSb.Generation && devId < bestSb.DevItem.DevId))
            {
                bestSb = sb;
            }
        }

        if (bestSb is null || members.Count == 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: no valid Btrfs devices found");

        if ((ulong)members.Count < bestSb.NumDevices && !allowDegraded)
        {
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: incomplete multi-device volume {BtrfsFormatting.FormatUuid(bestSb.Fsid)}: found {members.Count} of {bestSb.NumDevices} devices (pass -degraded for read-only degraded rescue)");
        }

        return new DeviceSet(members.ToArray(), bestSb, ownsDevices);
    }

    /// <summary>
    /// Opens a comma-separated device specification (and optionally scans <paramref name="scanDir"/> for
    /// peer member images sharing the same FSID) and assembles the complete multi-device pool.
    /// </summary>
    public static DeviceSet Open(string deviceSpec, bool readOnly, string? scanDir = null, VhdxOpenOptions? vhdxOptions = null, int part = 0, bool allowDegraded = false)
    {
        var paths = BlockDeviceFactory.SplitDeviceSpec(deviceSpec);
        return Open(paths, readOnly, scanDir, vhdxOptions, part, allowDegraded);
    }

    public static DeviceSet Open(IReadOnlyList<string> paths, bool readOnly, string? scanDir = null, VhdxOpenOptions? vhdxOptions = null, int part = 0, bool allowDegraded = false)
    {
        if (paths.Count == 0)
            throw new ArgumentException("btrfs: at least one device path is required", nameof(paths));

        long openT0 = Stopwatch.GetTimestamp();
        var opened = new List<(IBlockDevice Dev, string Path, Superblock? Sb)>(paths.Count);
        var openedFullPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        try
        {
            foreach (string rawPath in paths)
            {
                string key = BlockDeviceFactory.IsRawDevicePath(rawPath) ? rawPath : Path.GetFullPath(rawPath);
                if (!openedFullPaths.Add(key))
                    continue;
                opened.Add((BlockDeviceFactory.Open(rawPath, readOnly, vhdxOptions, part), rawPath, null));
            }

            // Determine target FSID and expected NumDevices from first device (reuse pre-read superblock below!).
            var firstSb = BtrfsFileSystem.ReadBestSuperblock(opened[0].Dev);
            opened[0] = (opened[0].Dev, opened[0].Path, firstSb);

            // Fast path for single-device volumes: skip redundant superblock re-read.
            if (opened.Count == 1 && firstSb.NumDevices == 1)
            {
                var member = new MemberDevice(firstSb.DevItem.DevId, opened[0].Dev, opened[0].Path, firstSb);
                return new DeviceSet([member], firstSb, ownsDevices: true)
                {
                    OpenDurationTicks = Stopwatch.GetTimestamp() - openT0,
                };
            }

            // Optional directory scan to auto-discover missing sibling member images sharing the same FSID.
            if (!string.IsNullOrWhiteSpace(scanDir) && (ulong)opened.Count < firstSb.NumDevices && Directory.Exists(scanDir))
            {
                var knownIds = new HashSet<ulong> { firstSb.DevItem.DevId };
                for (int i = 1; i < opened.Count; i++)
                {
                    try
                    {
                        var sbI = BtrfsFileSystem.ReadBestSuperblock(opened[i].Dev);
                        opened[i] = (opened[i].Dev, opened[i].Path, sbI);
                        knownIds.Add(sbI.DevItem.DevId);
                    }
                    catch { }
                }

                foreach (string candidate in Directory.EnumerateFiles(scanDir))
                {
                    if ((ulong)opened.Count >= firstSb.NumDevices)
                        break;
                    string full = Path.GetFullPath(candidate);
                    if (openedFullPaths.Contains(full))
                        continue;

                    IBlockDevice? probe = null;
                    try
                    {
                        var fi = new FileInfo(full);
                        if (fi.Length < BtrfsConstants.SuperblockOffset0 + BtrfsConstants.SuperblockSize)
                            continue;
                        probe = BlockDeviceFactory.Open(full, readOnly, vhdxOptions);
                        var candSb = BtrfsFileSystem.ReadBestSuperblock(probe);
                        if (candSb.Fsid.AsSpan().SequenceEqual(firstSb.Fsid) && knownIds.Add(candSb.DevItem.DevId))
                        {
                            openedFullPaths.Add(full);
                            opened.Add((probe, full, candSb));
                            probe = null;
                        }
                    }
                    catch
                    {
                        // Ignore non-Btrfs files during scan-dir discovery.
                    }
                    finally
                    {
                        probe?.Dispose();
                    }
                }
            }

            var members = new List<MemberDevice>(opened.Count);
            byte[] expectedFsid = firstSb.Fsid;
            Superblock bestSb = firstSb;
            var seenDevIds = new HashSet<ulong>();

            foreach (var (d, p, cachedSb) in opened)
            {
                var sb = cachedSb ?? BtrfsFileSystem.ReadBestSuperblock(d);
                if (!sb.Fsid.AsSpan().SequenceEqual(expectedFsid))
                {
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"btrfs: device '{p}' has mismatched FSID {BtrfsFormatting.FormatUuid(sb.Fsid)} (expected {BtrfsFormatting.FormatUuid(expectedFsid)})");
                }
                ulong devId = sb.DevItem.DevId;
                if (!seenDevIds.Add(devId))
                    continue;
                members.Add(new MemberDevice(devId, d, p, sb));
                if (sb.Generation > bestSb.Generation ||
                    (sb.Generation == bestSb.Generation && devId < bestSb.DevItem.DevId))
                {
                    bestSb = sb;
                }
            }

            if ((ulong)members.Count < bestSb.NumDevices && !allowDegraded)
            {
                throw new BtrfsException(
                    BtrfsErrorKind.CorruptData,
                    $"btrfs: incomplete multi-device volume {BtrfsFormatting.FormatUuid(bestSb.Fsid)}: found {members.Count} of {bestSb.NumDevices} devices (pass -degraded for read-only degraded rescue)");
            }

            return new DeviceSet(members.ToArray(), bestSb, ownsDevices: true)
            {
                OpenDurationTicks = Stopwatch.GetTimestamp() - openT0,
            };
        }
        catch
        {
            foreach (var (d, _, _) in opened)
            {
                try { d.Dispose(); } catch { }
            }
            throw;
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public bool HasDevice(ulong devId)
    {
        if (_members.Length == 1)
            return _singleFast.DevId == devId;
        return _byDevId.ContainsKey(devId);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public bool TryGetDevice(ulong devId, out IBlockDevice? device)
    {
        if (_members.Length == 1 && _singleFast.DevId == devId)
        {
            device = _singleFast.Device;
            return true;
        }
        if (_byDevId.TryGetValue(devId, out var m))
        {
            device = m.Device;
            return true;
        }
        device = null;
        return false;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public IBlockDevice GetDevice(ulong devId)
    {
        if (_members.Length == 1 && _singleFast.DevId == devId)
            return _singleFast.Device;
        if (_byDevId.TryGetValue(devId, out var m))
            return m.Device;
        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing member device devid={devId}");
    }

    public MemberDevice GetMember(ulong devId)
    {
        if (_members.Length == 1 && _singleFast.DevId == devId)
            return _singleFast;
        if (_byDevId.TryGetValue(devId, out var m))
            return m;
        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing member device devid={devId}");
    }

    public bool TryGetMember(ulong devId, out MemberDevice? member)
    {
        if (_members.Length == 1 && _singleFast.DevId == devId)
        {
            member = _singleFast;
            return true;
        }
        return _byDevId.TryGetValue(devId, out member);
    }

    internal void AddMember(MemberDevice member, bool takeOwnership = false)
    {
        _byDevId[member.DevId] = member;
        if (takeOwnership && !_ownedDevices.Contains(member.Device))
            _ownedDevices.Add(member.Device);
        RebuildMemberArray();
    }

    internal MemberDevice? RemoveMember(ulong devId)
    {
        if (!_byDevId.Remove(devId, out var removed))
            return null;
        RebuildMemberArray();
        return removed;
    }

    private void RebuildMemberArray()
    {
        var arr = _byDevId.Values.ToArray();
        Array.Sort(arr, (a, b) => a.DevId.CompareTo(b.DevId));
        _members = arr;
        if (arr.Length > 0)
            _singleFast = arr[0];
        ulong total = 0;
        bool ro = false;
        foreach (var m in arr)
        {
            total += (ulong)m.Device.Size;
            if (m.Device.ReadOnly) ro = true;
        }
        TotalSize = total;
        ReadOnly = ro;
    }

    public static string? DetectExistingFilesystemSignature(IBlockDevice dev)
    {
        long devSize = dev.Size;
        Span<byte> magicBuf = stackalloc byte[8];
        foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
        {
            if (sbOff + 0x48 <= devSize)
            {
                try
                {
                    dev.ReadAt(magicBuf, sbOff + 0x40);
                    if (magicBuf.SequenceEqual(BtrfsConstants.SuperblockMagic))
                        return $"Btrfs superblock at 0x{sbOff:x}";
                }
                catch { }
            }
        }
        int probeLen = (int)Math.Min(8192L, devSize);
        if (probeLen >= 512)
        {
            byte[] buf = new byte[probeLen];
            try
            {
                dev.ReadAt(buf, 0);
                if (buf.AsSpan(0, 4).SequenceEqual("XFSB"u8))
                    return "XFS filesystem";
                if (buf.AsSpan(3, 8).SequenceEqual("NTFS    "u8))
                    return "NTFS filesystem";
                if (buf.AsSpan(3, 8).SequenceEqual("EXFAT   "u8))
                    return "exFAT filesystem";
                if (buf.Length >= 0x52 + 8 && buf.AsSpan(0x52, 8).SequenceEqual("FAT32   "u8))
                    return "FAT32 filesystem";
                if (buf.Length >= 0x36 + 5 &&
                    (buf.AsSpan(0x36, 5).SequenceEqual("FAT16"u8) || buf.AsSpan(0x36, 5).SequenceEqual("FAT12"u8)))
                    return "FAT filesystem";
                if (buf.Length >= 0x43A && BinaryPrimitives.ReadUInt16LittleEndian(buf.AsSpan(0x438, 2)) == 0xEF53)
                    return "ext2/3/4 filesystem";
                if (buf.Length >= 0x208 && buf.AsSpan(0x200, 8).SequenceEqual("EFI PART"u8))
                    return "GPT partition table";
                if (buf.Length >= 0x1008 && buf.AsSpan(0x1000, 8).SequenceEqual("EFI PART"u8))
                    return "GPT partition table (4K)";
                if (buf[510] == 0x55 && buf[511] == 0xAA)
                {
                    for (int p = 0; p < 4; p++)
                    {
                        if (buf[446 + p * 16 + 4] != 0)
                            return "MBR partition table";
                    }
                }
            }
            catch { }
        }
        return null;
    }

    public static bool WipeSuperblocks(IBlockDevice dev)
    {
        if (dev.ReadOnly) return false;
        byte[] zeros = new byte[BtrfsConstants.SuperblockSize];
        bool wiped = false;
        foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
        {
            if (sbOff + BtrfsConstants.SuperblockSize > dev.Size)
                continue;
            dev.WriteAt(zeros, sbOff);
            wiped = true;
        }
        if (wiped) dev.Sync();
        return wiped;
    }

    public static void WipeSuperblocksAbove(IBlockDevice dev, ulong limitBytes)
    {
        if (dev.ReadOnly) return;
        byte[] zeros = new byte[BtrfsConstants.SuperblockSize];
        bool wiped = false;
        foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
        {
            if ((ulong)sbOff < limitBytes || sbOff + BtrfsConstants.SuperblockSize > dev.Size)
                continue;
            dev.WriteAt(zeros, sbOff);
            wiped = true;
        }
        if (wiped) dev.Sync();
    }

    public void SyncAll()
    {
        if (ReadOnly)
            return;
        foreach (var m in _members)
            m.Device.Sync();
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;
        if (_ownsDevices)
        {
            foreach (var d in _ownedDevices)
            {
                try { d.Dispose(); } catch { }
            }
        }
    }
}
