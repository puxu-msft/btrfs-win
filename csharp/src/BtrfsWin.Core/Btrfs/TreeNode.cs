using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

/// <summary>
/// Zero-copy value-type view over a B-tree leaf item.
/// For cached on-disk nodes, Data slices directly into the parent TreeNode's RawBlock with zero per-item allocation.
/// </summary>
public readonly struct LeafItem
{
    public readonly DiskKey Key;
    public readonly ReadOnlyMemory<byte> Data;

    public ReadOnlySpan<byte> Span
    {
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        get => Data.Span;
    }

    public int Length
    {
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        get => Data.Length;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public LeafItem(DiskKey key, ReadOnlyMemory<byte> data)
    {
        Key = key;
        Data = data;
    }
}

[SkipLocalsInit]
public sealed class TreeNode
{
    public TreeHeader Header { get; set; } = new();
    public List<LeafItem> Items { get; set; } = [];
    public List<KeyPtr> KeyPtrs { get; set; } = [];

    // Immutable backing buffer shared by all LeafItem slices when parsed or frozen for the node cache.
    internal byte[]? RawBlock { get; set; }

    public TreeNode Clone()
    {
        var dst = new TreeNode { Header = Header.Clone() };
        if (Header.Level == 0)
        {
            // All ReadOnlyMemory<byte> slices are immutable, so cloning only copies the compact struct list.
            dst.Items = new List<LeafItem>(Items);
        }
        else
        {
            dst.KeyPtrs = new List<KeyPtr>(KeyPtrs);
        }
        return dst;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public DiskKey FirstKey()
    {
        if (Header.Level == 0)
            return Items.Count > 0 ? Items[0].Key : default;
        return KeyPtrs.Count > 0 ? KeyPtrs[0].Key : default;
    }

    /// <summary>
    /// Parses and validates an owned raw node buffer in-place with zero per-item byte[] allocations.
    /// Ownership of <paramref name="raw"/> transfers to the returned immutable TreeNode.
    /// </summary>
    public static TreeNode ParseOwned(byte[] raw, ushort csumType, ReadOnlySpan<byte> expectedUuid, ulong expectedBytenr)
    {
        if (raw.Length < BtrfsConstants.HeaderSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block too short ({raw.Length})");

        ReadOnlySpan<byte> span = raw;
        Checksums.VerifyCsum(csumType, span[0x20..], span[0x00..0x20], $"tree block 0x{expectedBytenr:x}");
        var hdr = TreeHeader.Parse(span);
        if (expectedBytenr != 0 && hdr.Bytenr != expectedBytenr)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block bytenr mismatch: got 0x{hdr.Bytenr:x} want 0x{expectedBytenr:x}");
        if (!hdr.Fsid.AsSpan().SequenceEqual(expectedUuid))
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: tree block 0x{hdr.Bytenr:x} fsid mismatch: got {BtrfsFormatting.FormatUuid(hdr.Fsid)} want {BtrfsFormatting.FormatUuid(expectedUuid)}");

        var node = new TreeNode { Header = hdr, RawBlock = raw };
        int nodeSize = raw.Length;

        if (hdr.Level == 0)
        {
            int count = checked((int)hdr.NrItems);
            int headersEnd = BtrfsConstants.HeaderSize + count * BtrfsConstants.ItemSize;
            if (headersEnd > nodeSize)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: leaf 0x{hdr.Bytenr:x} nritems={hdr.NrItems} overflows nodesize={nodeSize}");
            var items = new List<LeafItem>(count);
            for (int i = 0; i < count; i++)
            {
                int off = BtrfsConstants.HeaderSize + i * BtrfsConstants.ItemSize;
                var ih = ItemHeader.Parse(span.Slice(off, BtrfsConstants.ItemSize));
                int dataStart = BtrfsConstants.HeaderSize + checked((int)ih.Offset);
                int dataLen = checked((int)ih.Size);
                int dataEnd = dataStart + dataLen;
                if (dataStart < headersEnd || dataEnd > nodeSize || dataStart > dataEnd)
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"btrfs: leaf 0x{hdr.Bytenr:x} item {i} bounds [{dataStart},{dataEnd}) invalid (headersEnd={headersEnd} nodeSize={nodeSize})");
                ReadOnlyMemory<byte> slice = dataLen > 0
                    ? new ReadOnlyMemory<byte>(raw, dataStart, dataLen)
                    : ReadOnlyMemory<byte>.Empty;
                items.Add(new LeafItem(ih.Key, slice));
            }
            node.Items = items;
        }
        else
        {
            int count = checked((int)hdr.NrItems);
            int ptrsEnd = BtrfsConstants.HeaderSize + count * BtrfsConstants.KeyPtrSize;
            if (ptrsEnd > nodeSize)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: node 0x{hdr.Bytenr:x} nritems={hdr.NrItems} overflows nodesize={nodeSize}");
            var ptrs = new List<KeyPtr>(count);
            for (int i = 0; i < count; i++)
            {
                int off = BtrfsConstants.HeaderSize + i * BtrfsConstants.KeyPtrSize;
                ptrs.Add(KeyPtr.Parse(span.Slice(off, BtrfsConstants.KeyPtrSize)));
            }
            node.KeyPtrs = ptrs;
        }
        return node;
    }

    /// <summary>
    /// Serializes this node into a fresh immutable raw buffer and rebinds all LeafItem slices onto it
    /// so the node can be written to disk and inserted directly into the concurrent LRU node cache.
    /// </summary>
    public byte[] MarshalAndFreeze(int nodeSize, ushort csumType)
    {
        var raw = new byte[nodeSize];
        Span<byte> s = raw;
        var hdr = Header;

        if (hdr.Level == 0)
        {
            hdr.NrItems = (uint)Items.Count;
            int headersEnd = BtrfsConstants.HeaderSize + Items.Count * BtrfsConstants.ItemSize;
            int dataCursor = nodeSize;
            for (int i = 0; i < Items.Count; i++)
            {
                var item = Items[i];
                int len = item.Length;
                dataCursor -= len;
                if (dataCursor < headersEnd)
                    throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: leaf 0x{hdr.Bytenr:x} overflow at item {i} (nodesize={nodeSize})");
                if (len > 0)
                    item.Span.CopyTo(s.Slice(dataCursor, len));
                var ih = new ItemHeader(item.Key, (uint)(dataCursor - BtrfsConstants.HeaderSize), (uint)len);
                ih.WriteTo(s.Slice(BtrfsConstants.HeaderSize + i * BtrfsConstants.ItemSize, BtrfsConstants.ItemSize));
                Items[i] = new LeafItem(item.Key, len > 0 ? new ReadOnlyMemory<byte>(raw, dataCursor, len) : ReadOnlyMemory<byte>.Empty);
            }
        }
        else
        {
            hdr.NrItems = (uint)KeyPtrs.Count;
            if (BtrfsConstants.HeaderSize + KeyPtrs.Count * BtrfsConstants.KeyPtrSize > nodeSize)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: internal node 0x{hdr.Bytenr:x} overflow ({KeyPtrs.Count} ptrs)");
            for (int i = 0; i < KeyPtrs.Count; i++)
                KeyPtrs[i].WriteTo(s.Slice(BtrfsConstants.HeaderSize + i * BtrfsConstants.KeyPtrSize, BtrfsConstants.KeyPtrSize));
        }

        hdr.WriteTo(s[..BtrfsConstants.HeaderSize]);
        Checksums.ComputeCsum(csumType, s[0x20..], s[0x00..0x20]);
        s[0x00..0x20].CopyTo(hdr.Csum);
        RawBlock = raw;
        return raw;
    }

    /// <summary>
    /// Thread-safe, non-mutating serialization for off-lock disk commit:
    /// produces both the raw on-disk block bytes and a fresh frozen <see cref="TreeNode"/> ready for
    /// <see cref="ShardedLruCache{TKey,TValue}"/> without mutating <c>this</c> (which may still be read
    /// concurrently via in-flight snapshot nodes).
    /// </summary>
    public TreeNode MarshalToFrozenCopy(int nodeSize, ushort csumType, out byte[] raw)
    {
        raw = new byte[nodeSize];
        Span<byte> s = raw;
        var hdr = Header.Clone();
        var frozen = new TreeNode { Header = hdr, RawBlock = raw };

        if (hdr.Level == 0)
        {
            int count = Items.Count;
            hdr.NrItems = (uint)count;
            int headersEnd = BtrfsConstants.HeaderSize + count * BtrfsConstants.ItemSize;
            int dataCursor = nodeSize;
            var frozenItems = new List<LeafItem>(count);
            for (int i = 0; i < count; i++)
            {
                var item = Items[i];
                int len = item.Length;
                dataCursor -= len;
                if (dataCursor < headersEnd)
                    throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: leaf 0x{hdr.Bytenr:x} overflow at item {i} (nodesize={nodeSize})");
                if (len > 0)
                    item.Span.CopyTo(s.Slice(dataCursor, len));
                var ih = new ItemHeader(item.Key, (uint)(dataCursor - BtrfsConstants.HeaderSize), (uint)len);
                ih.WriteTo(s.Slice(BtrfsConstants.HeaderSize + i * BtrfsConstants.ItemSize, BtrfsConstants.ItemSize));
                frozenItems.Add(new LeafItem(item.Key, len > 0 ? new ReadOnlyMemory<byte>(raw, dataCursor, len) : ReadOnlyMemory<byte>.Empty));
            }
            frozen.Items = frozenItems;
        }
        else
        {
            int count = KeyPtrs.Count;
            hdr.NrItems = (uint)count;
            if (BtrfsConstants.HeaderSize + count * BtrfsConstants.KeyPtrSize > nodeSize)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: internal node 0x{hdr.Bytenr:x} overflow ({count} ptrs)");
            var frozenPtrs = new List<KeyPtr>(count);
            for (int i = 0; i < count; i++)
            {
                var kp = KeyPtrs[i];
                kp.WriteTo(s.Slice(BtrfsConstants.HeaderSize + i * BtrfsConstants.KeyPtrSize, BtrfsConstants.KeyPtrSize));
                frozenPtrs.Add(kp);
            }
            frozen.KeyPtrs = frozenPtrs;
        }

        hdr.WriteTo(s[..BtrfsConstants.HeaderSize]);
        Checksums.ComputeCsum(csumType, s[0x20..], s[0x00..0x20]);
        s[0x00..0x20].CopyTo(hdr.Csum);
        return frozen;
    }
}
