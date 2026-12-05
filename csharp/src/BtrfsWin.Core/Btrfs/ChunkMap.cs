using System.Runtime.CompilerServices;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

[SkipLocalsInit]
public sealed class ChunkMap
{
    private readonly List<ChunkItem> _chunks;
    private readonly ulong _devId;

    public ChunkMap(ulong devId)
    {
        _devId = devId;
        _chunks = [];
    }

    private ChunkMap(ulong devId, List<ChunkItem> chunks)
    {
        _devId = devId;
        _chunks = chunks;
    }

    public ChunkMap Clone() => new(_devId, new List<ChunkItem>(_chunks));

    public void Add(ChunkItem chunk)
    {
        int lo = 0, hi = _chunks.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (_chunks[mid].Logical < chunk.Logical) lo = mid + 1;
            else hi = mid;
        }
        if (lo < _chunks.Count && _chunks[lo].Logical == chunk.Logical)
        {
            _chunks[lo] = chunk;
            return;
        }
        _chunks.Insert(lo, chunk);
    }

    public ChunkItem[] Chunks => _chunks.ToArray();

    public void LoadSysChunkArray(ReadOnlySpan<byte> raw)
    {
        int pos = 0;
        while (pos < raw.Length)
        {
            if (pos + BtrfsConstants.DiskKeySize > raw.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated key in sys_chunk_array at {pos}/{raw.Length}");
            var key = DiskKey.Parse(raw.Slice(pos, BtrfsConstants.DiskKeySize));
            pos += BtrfsConstants.DiskKeySize;
            if (key.Type != BtrfsConstants.ChunkItemKey)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: unexpected key type {key.Type} in sys_chunk_array");
            var chunk = ChunkItem.Parse(key.Offset, raw[pos..], out int consumed);
            pos += consumed;
            Add(chunk);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public ChunkItem FindChunk(ulong logical, ulong length)
    {
        int count = _chunks.Count;
        if (count == 0)
            throw new BtrfsException(BtrfsErrorKind.UnmappedLogical, $"btrfs: logical address 0x{logical:x} not mapped");

        int lo = 0, hi = count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (_chunks[mid].Logical <= logical) lo = mid + 1;
            else hi = mid;
        }
        int idx = lo - 1;
        if (idx < 0)
            throw new BtrfsException(BtrfsErrorKind.UnmappedLogical, $"btrfs: logical address 0x{logical:x} not mapped");

        var c = _chunks[idx];
        if (logical < c.Logical || logical + length > c.Logical + c.Length)
            throw new BtrfsException(
                BtrfsErrorKind.UnmappedLogical,
                $"btrfs: [0x{logical:x}, 0x{logical + length:x}) outside chunk [0x{c.Logical:x}, 0x{c.Logical + c.Length:x})");
        return c;
    }

    /// <summary>
    /// Zero-allocation mapping into a caller-provided stackalloc span (returns stripe count).
    /// </summary>
    public int MapPhysical(ulong logical, ulong length, Span<long> dest)
    {
        var c = FindChunk(logical, length);
        ulong profile = c.Type & BtrfsConstants.BlockGroupProfileMask;
        if (profile != 0 && profile != BtrfsConstants.BlockGroupDup)
            throw new BtrfsException(
                BtrfsErrorKind.UnsupportedProfile,
                $"btrfs: chunk at 0x{c.Logical:x} has unsupported profile {BtrfsFormatting.BlockGroupFlagsString(c.Type)}");
        if (c.Stripes.Length == 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: chunk at 0x{c.Logical:x} has no stripes");
        if (c.Stripes.Length > dest.Length)
            throw new BtrfsException(BtrfsErrorKind.UnsupportedProfile, $"btrfs: chunk has {c.Stripes.Length} stripes");

        ulong rel = logical - c.Logical;
        for (int i = 0; i < c.Stripes.Length; i++)
        {
            var s = c.Stripes[i];
            if (_devId != 0 && s.DevId != _devId)
                throw new BtrfsException(
                    BtrfsErrorKind.UnsupportedProfile,
                    $"btrfs: stripe references devid={s.DevId} (expected single device {_devId})");
            dest[i] = checked((long)(s.Offset + rel));
        }
        return c.Stripes.Length;
    }

    public long[] MapPhysical(ulong logical, ulong length)
    {
        Span<long> tmp = stackalloc long[4];
        int count = MapPhysical(logical, length, tmp);
        return tmp[..count].ToArray();
    }

    public void ReadLogical(IBlockDevice dev, ulong logical, Span<byte> buf, Action<ReadOnlySpan<byte>>? validate = null)
    {
        Span<long> offsets = stackalloc long[4];
        int count = MapPhysical(logical, (ulong)buf.Length, offsets);
        Exception? lastErr = null;
        for (int i = 0; i < count; i++)
        {
            try
            {
                dev.ReadAt(buf, offsets[i]);
                validate?.Invoke(buf);
                return;
            }
            catch (Exception ex)
            {
                lastErr = ex;
            }
        }
        throw lastErr ?? new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: failed to read logical 0x{logical:x}");
    }

    public void WriteLogical(IBlockDevice dev, ulong logical, ReadOnlySpan<byte> data)
    {
        Span<long> offsets = stackalloc long[4];
        int count = MapPhysical(logical, (ulong)data.Length, offsets);
        for (int i = 0; i < count; i++)
            dev.WriteAt(data, offsets[i]);
    }
}
