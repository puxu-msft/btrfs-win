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
    private readonly MemberDevice[] _members;
    private readonly Dictionary<ulong, MemberDevice> _byDevId;
    private readonly MemberDevice _singleFast;
    private readonly bool _ownsDevices;
    private int _disposed;

    public IReadOnlyList<MemberDevice> Members => _members;
    public int Count => _members.Length;
    public bool ReadOnly { get; }
    public Superblock AuthoritativeSuperblock { get; }
    public ulong TotalSize { get; }
    public long OpenDurationTicks { get; internal set; }

    private DeviceSet(MemberDevice[] members, Superblock bestSb, bool ownsDevices)
    {
        Array.Sort(members, (a, b) => a.DevId.CompareTo(b.DevId));
        _members = members;
        _byDevId = new Dictionary<ulong, MemberDevice>(members.Length);
        ulong total = 0;
        bool ro = false;
        foreach (var m in members)
        {
            _byDevId[m.DevId] = m;
            total += (ulong)m.Device.Size;
            if (m.Device.ReadOnly) ro = true;
        }
        _singleFast = members[0];
        ReadOnly = ro;
        AuthoritativeSuperblock = bestSb;
        TotalSize = total;
        _ownsDevices = ownsDevices;
    }

    public static DeviceSet FromSingle(IBlockDevice dev, string path = "")
    {
        var sb = BtrfsFileSystem.ReadBestSuperblock(dev);
        if (sb.NumDevices != 1)
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: filesystem expects {sb.NumDevices} devices, but only 1 device was provided (pass comma-separated device paths)");
        var member = new MemberDevice(sb.DevItem.DevId, dev, path, sb);
        return new DeviceSet([member], sb, ownsDevices: false);
    }

    public static DeviceSet FromDevices(IReadOnlyList<IBlockDevice> devices, IReadOnlyList<string>? paths = null, bool ownsDevices = false)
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

        if ((ulong)members.Count != bestSb.NumDevices)
        {
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: incomplete multi-device volume {BtrfsFormatting.FormatUuid(bestSb.Fsid)}: found {members.Count} of {bestSb.NumDevices} devices");
        }

        return new DeviceSet(members.ToArray(), bestSb, ownsDevices);
    }

    /// <summary>
    /// Opens a comma-separated device specification (and optionally scans <paramref name="scanDir"/> for
    /// peer member images sharing the same FSID) and assembles the complete multi-device pool.
    /// </summary>
    public static DeviceSet Open(string deviceSpec, bool readOnly, string? scanDir = null, VhdxOpenOptions? vhdxOptions = null, int part = 0)
    {
        var paths = BlockDeviceFactory.SplitDeviceSpec(deviceSpec);
        return Open(paths, readOnly, scanDir, vhdxOptions, part);
    }

    public static DeviceSet Open(IReadOnlyList<string> paths, bool readOnly, string? scanDir = null, VhdxOpenOptions? vhdxOptions = null, int part = 0)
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

            if ((ulong)members.Count != bestSb.NumDevices)
            {
                throw new BtrfsException(
                    BtrfsErrorKind.CorruptData,
                    $"btrfs: incomplete multi-device volume {BtrfsFormatting.FormatUuid(bestSb.Fsid)}: found {members.Count} of {bestSb.NumDevices} devices");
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
            foreach (var m in _members)
            {
                try { m.Device.Dispose(); } catch { }
            }
        }
    }
}
