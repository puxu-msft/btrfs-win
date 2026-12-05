namespace BtrfsWin.Core.Btrfs;

public sealed class LeafItem
{
    public DiskKey Key { get; set; }
    public byte[] Data { get; set; } = [];

    public LeafItem(DiskKey key, byte[] data)
    {
        Key = key;
        Data = data;
    }
}

public sealed class TreeNode
{
    public TreeHeader Header { get; set; } = new();
    public List<LeafItem> Items { get; set; } = [];
    public List<KeyPtr> KeyPtrs { get; set; } = [];

    public TreeNode Clone()
    {
        var dst = new TreeNode { Header = Header.Clone() };
        if (Header.Level == 0)
        {
            dst.Items = new List<LeafItem>(Items.Count);
            foreach (var it in Items)
                dst.Items.Add(new LeafItem(it.Key, it.Data.Length > 0 ? (byte[])it.Data.Clone() : []));
        }
        else
        {
            dst.KeyPtrs = new List<KeyPtr>(KeyPtrs);
        }
        return dst;
    }

    public DiskKey FirstKey()
    {
        if (Header.Level == 0)
            return Items.Count > 0 ? Items[0].Key : default;
        return KeyPtrs.Count > 0 ? KeyPtrs[0].Key : default;
    }

    public static TreeNode Parse(ReadOnlySpan<byte> raw, ushort csumType, ReadOnlySpan<byte> expectedUuid, ulong expectedBytenr)
    {
        if (raw.Length < BtrfsConstants.HeaderSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block too short ({raw.Length})");

        Checksums.VerifyCsum(csumType, raw[0x20..], raw[0x00..0x20], $"tree block 0x{expectedBytenr:x}");
        var hdr = TreeHeader.Parse(raw);
        if (expectedBytenr != 0 && hdr.Bytenr != expectedBytenr)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block bytenr mismatch: got 0x{hdr.Bytenr:x} want 0x{expectedBytenr:x}");
        if (!hdr.Fsid.AsSpan().SequenceEqual(expectedUuid))
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: tree block 0x{hdr.Bytenr:x} fsid mismatch: got {BtrfsFormatting.FormatUuid(hdr.Fsid)} want {BtrfsFormatting.FormatUuid(expectedUuid)}");

        var node = new TreeNode { Header = hdr };
        int nodeSize = raw.Length;

        if (hdr.Level == 0)
        {
            int headersEnd = BtrfsConstants.HeaderSize + checked((int)hdr.NrItems) * BtrfsConstants.ItemSize;
            if (headersEnd > nodeSize)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: leaf 0x{hdr.Bytenr:x} nritems={hdr.NrItems} overflows nodesize={nodeSize}");
            node.Items = new List<LeafItem>((int)hdr.NrItems);
            for (int i = 0; i < hdr.NrItems; i++)
            {
                int off = BtrfsConstants.HeaderSize + i * BtrfsConstants.ItemSize;
                var ih = ItemHeader.Parse(raw.Slice(off, BtrfsConstants.ItemSize));
                int dataStart = BtrfsConstants.HeaderSize + checked((int)ih.Offset);
                int dataEnd = dataStart + checked((int)ih.Size);
                if (dataStart < headersEnd || dataEnd > nodeSize || dataStart > dataEnd)
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"btrfs: leaf 0x{hdr.Bytenr:x} item {i} bounds [{dataStart},{dataEnd}) invalid (headersEnd={headersEnd} nodeSize={nodeSize})");
                byte[] data = ih.Size > 0 ? raw.Slice(dataStart, (int)ih.Size).ToArray() : [];
                node.Items.Add(new LeafItem(ih.Key, data));
            }
        }
        else
        {
            int ptrsEnd = BtrfsConstants.HeaderSize + checked((int)hdr.NrItems) * BtrfsConstants.KeyPtrSize;
            if (ptrsEnd > nodeSize)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: node 0x{hdr.Bytenr:x} nritems={hdr.NrItems} overflows nodesize={nodeSize}");
            node.KeyPtrs = new List<KeyPtr>((int)hdr.NrItems);
            for (int i = 0; i < hdr.NrItems; i++)
            {
                int off = BtrfsConstants.HeaderSize + i * BtrfsConstants.KeyPtrSize;
                node.KeyPtrs.Add(KeyPtr.Parse(raw.Slice(off, BtrfsConstants.KeyPtrSize)));
            }
        }
        return node;
    }

    public byte[] Marshal(int nodeSize, ushort csumType)
    {
        var raw = new byte[nodeSize];
        Span<byte> s = raw;
        var hdr = Header.Clone();

        if (hdr.Level == 0)
        {
            hdr.NrItems = (uint)Items.Count;
            int headersEnd = BtrfsConstants.HeaderSize + Items.Count * BtrfsConstants.ItemSize;
            int dataCursor = nodeSize;
            for (int i = 0; i < Items.Count; i++)
            {
                var item = Items[i];
                dataCursor -= item.Data.Length;
                if (dataCursor < headersEnd)
                    throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: leaf 0x{hdr.Bytenr:x} overflow at item {i} (nodesize={nodeSize})");
                item.Data.CopyTo(s.Slice(dataCursor, item.Data.Length));
                var ih = new ItemHeader(item.Key, (uint)(dataCursor - BtrfsConstants.HeaderSize), (uint)item.Data.Length);
                ih.WriteTo(s.Slice(BtrfsConstants.HeaderSize + i * BtrfsConstants.ItemSize, BtrfsConstants.ItemSize));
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
        return raw;
    }
}
