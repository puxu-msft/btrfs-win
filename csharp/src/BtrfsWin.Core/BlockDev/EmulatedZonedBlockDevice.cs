using System.Buffers;
using System.Text.Json;

namespace BtrfsWin.Core.BlockDev;

public sealed class EmulatedZonedOptions
{
    public ZonedModel Model { get; set; } = ZonedModel.HostManaged;
    public ulong ZoneSize { get; set; } = 16UL * 1024 * 1024;
    public int SectorSize { get; set; } = 4096;
    public uint ConvZones { get; set; }
    public uint MaxOpenZones { get; set; } = 16;
    public uint MaxActiveZones { get; set; }
}

/// <summary>
/// Strict virtual Host-Managed SMR backend backed by a pure raw image file + <c>&lt;path&gt;.zoned.json</c> sidecar
/// (or an in-memory buffer for unit tests). Uses zero-reflection Utf8JsonWriter/JsonDocument for NativeAOT safety.
/// </summary>
public sealed class EmulatedZonedBlockDevice : IZonedBlockDevice
{
    public const string SidecarSuffix = ".zoned.json";
    public const string EmuPrefix = "zoned-emu:";
    public const int DefaultSectorSize = 4096;

    private readonly Lock _lock = new();
    private readonly IBlockDevice _backing;
    private readonly string? _sidecarPath;
    private readonly int _sectorSize;
    private readonly bool _readOnly;
    private readonly ZonedInfo _info;
    private readonly ZoneInfo[] _zones;
    private bool _dirtyMeta;
    private bool _disposed;

    private EmulatedZonedBlockDevice(
        IBlockDevice backing,
        string? sidecarPath,
        int sectorSize,
        bool readOnly,
        ZonedInfo info,
        ZoneInfo[] zones)
    {
        _backing = backing;
        _sidecarPath = sidecarPath;
        _sectorSize = sectorSize;
        _readOnly = readOnly;
        _info = info;
        _zones = zones;
    }

    public static string GetSidecarPath(string dataPath) => dataPath + SidecarSuffix;

    public static bool HasSidecar(string dataPath)
    {
        if (string.IsNullOrWhiteSpace(dataPath) || BlockDeviceFactory.IsRawDevicePath(dataPath))
            return false;
        return File.Exists(GetSidecarPath(dataPath));
    }

    public static bool TryStripPrefix(string spec, out string cleanPath)
    {
        if (spec.StartsWith(EmuPrefix, StringComparison.OrdinalIgnoreCase))
        {
            cleanPath = spec[EmuPrefix.Length..];
            return true;
        }
        cleanPath = spec;
        return false;
    }

    public string? SidecarPath => _sidecarPath;
    public long Size => _backing.Size;
    public int SectorSize => _sectorSize;
    public bool ReadOnly => _readOnly;
    public ZonedInfo ZonedInfo => _info;

    private static (ZonedModel Model, int SectorSize, ulong ZoneSize, uint NumZones) ValidateOptions(ulong totalBytes, EmulatedZonedOptions opts)
    {
        var model = opts.Model == ZonedModel.None ? ZonedModel.HostManaged : opts.Model;
        int ss = opts.SectorSize <= 0 ? DefaultSectorSize : opts.SectorSize;
        if (ss < 512 || (ss & (ss - 1)) != 0)
            throw new ArgumentOutOfRangeException(nameof(opts), $"blockdev zoned: invalid sector size {ss}");
        ulong zs = opts.ZoneSize;
        if (zs == 0 || (zs & (zs - 1)) != 0 || zs < (ulong)ss)
            throw new ArgumentOutOfRangeException(nameof(opts), $"blockdev zoned: zone size {zs} must be a power of 2 >= {ss}");
        if (totalBytes < zs || totalBytes % zs != 0)
            throw new ArgumentOutOfRangeException(nameof(totalBytes), $"blockdev zoned: device size {totalBytes} must be a multiple of zone size {zs}");
        ulong nr64 = totalBytes / zs;
        if (nr64 == 0 || nr64 > uint.MaxValue)
            throw new ArgumentOutOfRangeException(nameof(totalBytes), $"blockdev zoned: invalid zone count {nr64}");
        uint nr = (uint)nr64;
        if (opts.ConvZones > nr)
            throw new ArgumentOutOfRangeException(nameof(opts), $"blockdev zoned: conv-zones {opts.ConvZones} exceeds total zones {nr}");
        return (model, ss, zs, nr);
    }

    private static ZoneInfo[] BuildInitialZones(uint nrZones, ulong zoneSize, uint convZones)
    {
        var zones = new ZoneInfo[nrZones];
        for (uint i = 0; i < nrZones; i++)
        {
            ulong start = i * zoneSize;
            zones[i] = i < convZones
                ? new ZoneInfo(start, zoneSize, zoneSize, start + zoneSize, ZoneType.Conventional, ZoneCondition.NotWritePointer)
                : new ZoneInfo(start, zoneSize, zoneSize, start, ZoneType.SeqWriteRequired, ZoneCondition.Empty);
        }
        return zones;
    }

    public static EmulatedZonedBlockDevice CreateInMemory(ulong totalBytes, EmulatedZonedOptions opts)
    {
        var (model, ss, zs, nr) = ValidateOptions(totalBytes, opts);
        var mem = new MemoryBlockDevice(new byte[totalBytes], ss, readOnly: false);
        var info = new ZonedInfo(model, zs, nr, opts.MaxOpenZones, opts.MaxActiveZones, Emulated: true);
        return new EmulatedZonedBlockDevice(mem, null, ss, false, info, BuildInitialZones(nr, zs, opts.ConvZones));
    }

    public static EmulatedZonedBlockDevice Create(string path, ulong totalBytes, EmulatedZonedOptions opts)
    {
        var (model, ss, zs, nr) = ValidateOptions(totalBytes, opts);
        string? dir = Path.GetDirectoryName(Path.GetFullPath(path));
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.ReadWrite))
        {
            fs.SetLength((long)totalBytes);
        }
        var backing = FileBlockDevice.Open(path, readOnly: false);
        try
        {
            var info = new ZonedInfo(model, zs, nr, opts.MaxOpenZones, opts.MaxActiveZones, Emulated: true);
            var dev = new EmulatedZonedBlockDevice(backing, GetSidecarPath(path), ss, false, info, BuildInitialZones(nr, zs, opts.ConvZones));
            dev.PersistSidecarLocked(syncFile: true);
            return dev;
        }
        catch
        {
            backing.Dispose();
            throw;
        }
    }

    public static EmulatedZonedBlockDevice Open(string path, bool readOnly)
    {
        string sidecar = GetSidecarPath(path);
        if (!File.Exists(sidecar))
            throw new FileNotFoundException($"blockdev zoned: sidecar '{sidecar}' not found", sidecar);

        byte[] raw = File.ReadAllBytes(sidecar);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        int version = root.GetProperty("version").GetInt32();
        if (version != 1)
            throw new InvalidDataException($"blockdev zoned: unsupported sidecar version {version}");

        var model = ZonedFormatting.ParseModel(root.GetProperty("model").GetString());
        if (model == ZonedModel.None)
            throw new InvalidDataException("blockdev zoned: sidecar model cannot be none");
        int sectorSize = root.TryGetProperty("sector_size", out var ssProp) ? ssProp.GetInt32() : DefaultSectorSize;
        if (sectorSize <= 0) sectorSize = DefaultSectorSize;
        ulong zoneSize = root.GetProperty("zone_size").GetUInt64();
        if (zoneSize == 0 || (zoneSize & (zoneSize - 1)) != 0)
            throw new InvalidDataException($"blockdev zoned: invalid zone_size {zoneSize}");
        uint numZones = root.GetProperty("num_zones").GetUInt32();
        uint maxOpen = root.TryGetProperty("max_open_zones", out var moProp) ? moProp.GetUInt32() : 0u;
        uint maxActive = root.TryGetProperty("max_active_zones", out var maProp) ? maProp.GetUInt32() : 0u;

        var zonesArr = root.GetProperty("zones");
        if (zonesArr.GetArrayLength() != (int)numZones || numZones == 0)
            throw new InvalidDataException($"blockdev zoned: zones length mismatch ({zonesArr.GetArrayLength()} != {numZones})");

        var zones = new ZoneInfo[numZones];
        int idx = 0;
        foreach (var ze in zonesArr.EnumerateArray())
        {
            ulong start = ze.GetProperty("start").GetUInt64();
            ulong length = ze.GetProperty("length").GetUInt64();
            ulong capacity = ze.GetProperty("capacity").GetUInt64();
            ulong wp = ze.GetProperty("wp").GetUInt64();
            var zt = ZonedFormatting.ParseType(ze.GetProperty("type").GetString());
            var zc = ZonedFormatting.ParseCondition(ze.GetProperty("cond").GetString());
            if (start != (ulong)idx * zoneSize || length != zoneSize || capacity > length)
                throw new InvalidDataException($"blockdev zoned: zone[{idx}] geometry mismatch");
            zones[idx++] = new ZoneInfo(start, length, capacity, wp, zt, zc);
        }

        var backing = FileBlockDevice.Open(path, readOnly);
        long expectedSize = checked((long)zoneSize * numZones);
        if (backing.Size != expectedSize)
        {
            backing.Dispose();
            throw new InvalidDataException($"blockdev zoned: backing file '{path}' size {backing.Size} != geometry {expectedSize}");
        }

        var info = new ZonedInfo(model, zoneSize, numZones, maxOpen, maxActive, Emulated: true);
        return new EmulatedZonedBlockDevice(backing, sidecar, sectorSize, readOnly, info, zones);
    }

    private void PersistSidecarLocked(bool syncFile)
    {
        if (_sidecarPath is null)
            return;

        var buf = new ArrayBufferWriter<byte>(Math.Max(1024, _zones.Length * 96));
        using (var w = new Utf8JsonWriter(buf, new JsonWriterOptions { Indented = false }))
        {
            w.WriteStartObject();
            w.WriteNumber("version", 1);
            w.WriteString("model", ZonedFormatting.ModelToString(_info.Model));
            w.WriteNumber("sector_size", _sectorSize);
            w.WriteNumber("zone_size", _info.ZoneSize);
            w.WriteNumber("num_zones", _info.NumZones);
            w.WriteNumber("max_open_zones", _info.MaxOpenZones);
            w.WriteNumber("max_active_zones", _info.MaxActiveZones);
            w.WriteStartArray("zones");
            for (int i = 0; i < _zones.Length; i++)
            {
                ref readonly var z = ref _zones[i];
                w.WriteStartObject();
                w.WriteNumber("start", z.Start);
                w.WriteNumber("length", z.Length);
                w.WriteNumber("capacity", z.Capacity);
                w.WriteNumber("wp", z.WritePointer);
                w.WriteString("type", ZonedFormatting.TypeToString(z.Type));
                w.WriteString("cond", ZonedFormatting.ConditionToString(z.Condition));
                w.WriteEndObject();
            }
            w.WriteEndArray();
            w.WriteEndObject();
        }

        string tmpPath = $"{_sidecarPath}.tmp.{Environment.ProcessId}";
        using (var fs = new FileStream(tmpPath, FileMode.Create, FileAccess.Write, FileShare.None))
        {
            fs.Write(buf.WrittenSpan);
            if (syncFile)
                fs.Flush(flushToDisk: true);
        }
        try
        {
            File.Move(tmpPath, _sidecarPath, overwrite: true);
        }
        catch
        {
            try { File.Delete(tmpPath); } catch { }
            using var fallback = new FileStream(_sidecarPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite);
            fallback.Write(buf.WrittenSpan);
            if (syncFile)
                fallback.Flush(flushToDisk: true);
        }
        _dirtyMeta = !syncFile;
    }

    private (uint Open, uint Active) CountOpenActiveLocked()
    {
        uint open = 0, active = 0;
        for (int i = 0; i < _zones.Length; i++)
        {
            ref readonly var z = ref _zones[i];
            if (z.Type == ZoneType.Conventional)
                continue;
            if (z.IsOpen) open++;
            if (z.IsActive) active++;
        }
        return (open, active);
    }

    private int ZoneIndexLocked(ulong zoneStart)
    {
        if (zoneStart % _info.ZoneSize != 0)
            throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, $"zone start 0x{zoneStart:x} not aligned to zone size 0x{_info.ZoneSize:x}");
        ulong idx = zoneStart / _info.ZoneSize;
        if (idx >= (ulong)_zones.Length)
            throw new ArgumentOutOfRangeException(nameof(zoneStart), $"zone start 0x{zoneStart:x} out of bounds");
        return (int)idx;
    }

    private void CheckQuotasForOpenLocked(in ZoneInfo z)
    {
        var (open, active) = CountOpenActiveLocked();
        if (z.Condition == ZoneCondition.Empty)
        {
            if (_info.MaxActiveZones > 0 && active >= _info.MaxActiveZones)
                throw new ZonedDeviceException(ZonedErrorKind.ResourceLimit,
                    $"active zones={active} >= max_active_zones={_info.MaxActiveZones} (zone 0x{z.Start:x})");
            if (_info.MaxOpenZones > 0 && open >= _info.MaxOpenZones)
                throw new ZonedDeviceException(ZonedErrorKind.ResourceLimit,
                    $"open zones={open} >= max_open_zones={_info.MaxOpenZones} (zone 0x{z.Start:x})");
        }
        else if (z.Condition == ZoneCondition.Closed)
        {
            if (_info.MaxOpenZones > 0 && open >= _info.MaxOpenZones)
                throw new ZonedDeviceException(ZonedErrorKind.ResourceLimit,
                    $"open zones={open} >= max_open_zones={_info.MaxOpenZones} (zone 0x{z.Start:x})");
        }
    }

    public int ReadAt(Span<byte> buffer, long offset)
    {
        if (buffer.IsEmpty)
            return 0;
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            long totalSize = _backing.Size;
            if (offset < 0 || offset + buffer.Length > totalSize)
                throw new ArgumentOutOfRangeException(nameof(offset), $"read off={offset} len={buffer.Length} size={totalSize}");

            int done = 0;
            while (done < buffer.Length)
            {
                ulong curOff = (ulong)offset + (ulong)done;
                int zno = (int)(curOff / _info.ZoneSize);
                ref readonly var z = ref _zones[zno];
                if (z.Condition == ZoneCondition.Offline)
                    throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"cannot read offline zone {zno} (0x{z.Start:x})");

                ulong zoneEnd = z.Start + z.Length;
                int step = (int)Math.Min((ulong)(buffer.Length - done), zoneEnd - curOff);
                var dst = buffer.Slice(done, step);
                if (z.Type == ZoneType.Conventional)
                {
                    _backing.ReadAt(dst, (long)curOff);
                }
                else if (curOff >= z.WritePointer)
                {
                    dst.Clear();
                }
                else if (curOff + (ulong)step <= z.WritePointer)
                {
                    _backing.ReadAt(dst, (long)curOff);
                }
                else
                {
                    int validLen = (int)(z.WritePointer - curOff);
                    _backing.ReadAt(dst[..validLen], (long)curOff);
                    dst[validLen..].Clear();
                }
                done += step;
            }
            return done;
        }
    }

    public int WriteAt(ReadOnlySpan<byte> buffer, long offset)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zoned: device is read-only");
        if (buffer.IsEmpty)
            return 0;

        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            long totalSize = _backing.Size;
            if (offset < 0 || offset + buffer.Length > totalSize)
                throw new ArgumentOutOfRangeException(nameof(offset), $"write off={offset} len={buffer.Length} size={totalSize}");

            ulong uoff = (ulong)offset;
            ulong ulen = (ulong)buffer.Length;
            int zno = (int)(uoff / _info.ZoneSize);
            ref var z = ref _zones[zno];

            if (z.Type == ZoneType.Conventional)
            {
                int endZno = (int)((uoff + ulen - 1) / _info.ZoneSize);
                for (int zi = zno; zi <= endZno; zi++)
                {
                    if (_zones[zi].Type != ZoneType.Conventional)
                        throw new ZonedDeviceException(ZonedErrorKind.BoundaryViolation,
                            $"write [0x{uoff:x}, 0x{uoff + ulen:x}) crosses conventional into SWR zone {zi}");
                    if (_zones[zi].Condition is ZoneCondition.ReadOnly or ZoneCondition.Offline)
                        throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"zone {zi} is {_zones[zi].Condition}");
                }
                return _backing.WriteAt(buffer, offset);
            }

            ulong ss = (ulong)_sectorSize;
            if (uoff % ss != 0 || ulen % ss != 0)
                throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite,
                    $"SWR zone {zno} write off=0x{uoff:x} len={ulen} not aligned to sector size {ss}");
            if (uoff + ulen > z.Start + z.Length)
                throw new ZonedDeviceException(ZonedErrorKind.BoundaryViolation,
                    $"SWR zone {zno} write [0x{uoff:x}, 0x{uoff + ulen:x}) crosses zone end 0x{z.Start + z.Length:x}");
            if (z.Condition is ZoneCondition.Full or ZoneCondition.ReadOnly or ZoneCondition.Offline)
                throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline,
                    $"SWR zone {zno} (0x{z.Start:x}) condition is {z.Condition}");
            if (uoff != z.WritePointer)
                throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite,
                    $"UNALIGNED WRITE COMMAND: zone {zno} off=0x{uoff:x} != wp=0x{z.WritePointer:x}");
            if (uoff + ulen > z.Start + z.Capacity)
                throw new ZonedDeviceException(ZonedErrorKind.BoundaryViolation,
                    $"SWR zone {zno} write [0x{uoff:x}, 0x{uoff + ulen:x}) exceeds capacity end 0x{z.Start + z.Capacity:x}");
            CheckQuotasForOpenLocked(in z);

            int written = _backing.WriteAt(buffer, offset);
            ulong newWp = z.WritePointer + ulen;
            ZoneCondition newCond = z.Condition;
            if (newWp >= z.Start + z.Capacity)
            {
                newWp = z.Start + z.Capacity;
                newCond = ZoneCondition.Full;
            }
            else if (newCond is ZoneCondition.Empty or ZoneCondition.Closed)
            {
                newCond = ZoneCondition.ImplicitOpen;
            }
            z = z with { WritePointer = newWp, Condition = newCond };
            PersistSidecarLocked(syncFile: false);
            return written;
        }
    }

    public ulong ZoneAppend(ulong zoneStart, ReadOnlySpan<byte> data)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zoned: device is read-only");
        if (data.IsEmpty)
            throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, "empty ZoneAppend");

        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            int idx = ZoneIndexLocked(zoneStart);
            ref var z = ref _zones[idx];
            if (z.Type == ZoneType.Conventional)
                throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, $"ZoneAppend invalid on conventional zone {idx}");
            ulong ss = (ulong)_sectorSize;
            ulong ulen = (ulong)data.Length;
            if (ulen % ss != 0)
                throw new ZonedDeviceException(ZonedErrorKind.UnalignedWrite, $"ZoneAppend len={ulen} not aligned to {ss}");
            if (z.Condition is ZoneCondition.Full or ZoneCondition.ReadOnly or ZoneCondition.Offline)
                throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"zone {idx} condition is {z.Condition}");
            ulong wp = z.WritePointer;
            if (wp + ulen > z.Start + z.Capacity)
                throw new ZonedDeviceException(ZonedErrorKind.BoundaryViolation, $"ZoneAppend exceeds zone {idx} capacity");
            CheckQuotasForOpenLocked(in z);

            _backing.WriteAt(data, (long)wp);
            ulong newWp = wp + ulen;
            ZoneCondition newCond = newWp >= z.Start + z.Capacity
                ? ZoneCondition.Full
                : (z.Condition is ZoneCondition.Empty or ZoneCondition.Closed ? ZoneCondition.ImplicitOpen : z.Condition);
            z = z with { WritePointer = Math.Min(newWp, z.Start + z.Capacity), Condition = newCond };
            PersistSidecarLocked(syncFile: false);
            return wp;
        }
    }

    public ZoneInfo[] ReportZones(ulong startByte, uint maxZones)
    {
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            ulong first = startByte / _info.ZoneSize;
            if (first >= (ulong)_zones.Length)
                return [];
            ulong rem = (ulong)_zones.Length - first;
            int cnt = (int)(maxZones > 0 && maxZones < rem ? maxZones : rem);
            var outArr = new ZoneInfo[cnt];
            Array.Copy(_zones, (int)first, outArr, 0, cnt);
            return outArr;
        }
    }

    public void ResetZone(ulong zoneStart)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zoned: device is read-only");
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            int idx = ZoneIndexLocked(zoneStart);
            ref var z = ref _zones[idx];
            if (z.Type == ZoneType.Conventional)
                return;
            if (z.Condition is ZoneCondition.ReadOnly or ZoneCondition.Offline)
                throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"cannot reset {z.Condition} zone {idx}");

            if (z.WritePointer > z.Start)
            {
                ulong written = z.WritePointer - z.Start;
                _backing.Discard((long)z.Start, (long)written);
                const int chunk = 256 * 1024;
                byte[] zeros = ArrayPool<byte>.Shared.Rent((int)Math.Min((ulong)chunk, written));
                try
                {
                    zeros.AsSpan().Clear();
                    ulong off = 0;
                    while (off < written)
                    {
                        int step = (int)Math.Min((ulong)chunk, written - off);
                        _backing.WriteAt(zeros.AsSpan(0, step), (long)(z.Start + off));
                        off += (ulong)step;
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(zeros);
                }
            }
            z = z with { WritePointer = z.Start, Condition = ZoneCondition.Empty };
            PersistSidecarLocked(syncFile: false);
        }
    }

    public void OpenZone(ulong zoneStart)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zoned: device is read-only");
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            int idx = ZoneIndexLocked(zoneStart);
            ref var z = ref _zones[idx];
            if (z.Type == ZoneType.Conventional)
                return;
            if (z.Condition is ZoneCondition.Full or ZoneCondition.ReadOnly or ZoneCondition.Offline)
                throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"cannot open {z.Condition} zone {idx}");
            if (z.Condition == ZoneCondition.ExplicitOpen)
                return;
            if (z.Condition != ZoneCondition.ImplicitOpen)
                CheckQuotasForOpenLocked(in z);
            z = z with { Condition = ZoneCondition.ExplicitOpen };
            PersistSidecarLocked(syncFile: false);
        }
    }

    public void CloseZone(ulong zoneStart)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zoned: device is read-only");
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            int idx = ZoneIndexLocked(zoneStart);
            ref var z = ref _zones[idx];
            if (z.Type == ZoneType.Conventional)
                return;
            if (z.Condition is ZoneCondition.ReadOnly or ZoneCondition.Offline)
                throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"cannot close {z.Condition} zone {idx}");
            if (z.IsOpen)
            {
                z = z with { Condition = z.WritePointer == z.Start ? ZoneCondition.Empty : ZoneCondition.Closed };
                PersistSidecarLocked(syncFile: false);
            }
        }
    }

    public void FinishZone(ulong zoneStart)
    {
        if (_readOnly)
            throw new UnauthorizedAccessException("blockdev zoned: device is read-only");
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            int idx = ZoneIndexLocked(zoneStart);
            ref var z = ref _zones[idx];
            if (z.Type == ZoneType.Conventional)
                return;
            if (z.Condition is ZoneCondition.ReadOnly or ZoneCondition.Offline)
                throw new ZonedDeviceException(ZonedErrorKind.ReadOnlyOrOffline, $"cannot finish {z.Condition} zone {idx}");
            if (z.Condition == ZoneCondition.Full)
                return;
            z = z with { WritePointer = z.Start + z.Capacity, Condition = ZoneCondition.Full };
            PersistSidecarLocked(syncFile: false);
        }
    }

    public void Sync()
    {
        if (_readOnly)
            return;
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            _backing.Sync();
            if (_dirtyMeta || _sidecarPath is not null)
                PersistSidecarLocked(syncFile: true);
        }
    }

    public bool Discard(long offset, long length)
    {
        if (_readOnly || length <= 0)
            return false;
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (offset < 0 || offset + length > _backing.Size)
                throw new ArgumentOutOfRangeException(nameof(offset));
            bool any = false;
            ulong done = 0;
            ulong ulen = (ulong)length;
            while (done < ulen)
            {
                ulong cur = (ulong)offset + done;
                ref readonly var z = ref _zones[cur / _info.ZoneSize];
                ulong step = Math.Min(ulen - done, z.Start + z.Length - cur);
                if (z.Type == ZoneType.Conventional)
                    any |= _backing.Discard((long)cur, (long)step);
                done += step;
            }
            return any;
        }
    }

    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed)
                return;
            try
            {
                if (!_readOnly && _dirtyMeta)
                    PersistSidecarLocked(syncFile: true);
            }
            finally
            {
                _backing.Dispose();
                _disposed = true;
            }
        }
    }
}
