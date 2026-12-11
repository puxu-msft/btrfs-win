using System.Buffers.Binary;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct DiskKey(ulong ObjectId, byte Type, ulong Offset) : IComparable<DiskKey>
{
    public int CompareTo(DiskKey other)
    {
        int c = ObjectId.CompareTo(other.ObjectId);
        if (c != 0) return c;
        c = Type.CompareTo(other.Type);
        if (c != 0) return c;
        return Offset.CompareTo(other.Offset);
    }

    public static DiskKey Parse(ReadOnlySpan<byte> b) => new(
        BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
        b[8],
        BinaryPrimitives.ReadUInt64LittleEndian(b[9..17]));

    public void WriteTo(Span<byte> b)
    {
        BinaryPrimitives.WriteUInt64LittleEndian(b[0..8], ObjectId);
        b[8] = Type;
        BinaryPrimitives.WriteUInt64LittleEndian(b[9..17], Offset);
    }

    public override string ToString() => $"({ObjectId}, {Type}, {Offset})";
}

public readonly record struct Timespec(long Sec, uint Nsec)
{
    public DateTime ToDateTimeUtc()
    {
        try
        {
            long ticks = checked(DateTime.UnixEpoch.Ticks + Sec * TimeSpan.TicksPerSecond + Nsec / 100);
            if (ticks < DateTime.MinValue.Ticks) return DateTime.SpecifyKind(DateTime.MinValue, DateTimeKind.Utc);
            if (ticks > DateTime.MaxValue.Ticks) return DateTime.SpecifyKind(DateTime.MaxValue, DateTimeKind.Utc);
            return new DateTime(ticks, DateTimeKind.Utc);
        }
        catch (OverflowException)
        {
            return DateTime.UnixEpoch;
        }
    }

    public static Timespec FromDateTime(DateTime dt)
    {
        DateTime utc = dt.Kind == DateTimeKind.Utc ? dt : dt.ToUniversalTime();
        long ticksSinceEpoch = utc.Ticks - DateTime.UnixEpoch.Ticks;
        long sec = Math.DivRem(ticksSinceEpoch, TimeSpan.TicksPerSecond, out long remTicks);
        if (remTicks < 0)
        {
            sec -= 1;
            remTicks += TimeSpan.TicksPerSecond;
        }
        return new Timespec(sec, (uint)(remTicks * 100));
    }

    public static Timespec Parse(ReadOnlySpan<byte> b) => new(
        BinaryPrimitives.ReadInt64LittleEndian(b[0..8]),
        BinaryPrimitives.ReadUInt32LittleEndian(b[8..12]));

    public void WriteTo(Span<byte> b)
    {
        BinaryPrimitives.WriteInt64LittleEndian(b[0..8], Sec);
        BinaryPrimitives.WriteUInt32LittleEndian(b[8..12], Nsec);
    }
}

public sealed class DevItem
{
    public ulong DevId { get; set; }
    public ulong TotalBytes { get; set; }
    public ulong BytesUsed { get; set; }
    public uint IoAlign { get; set; }
    public uint IoWidth { get; set; }
    public uint SectorSize { get; set; }
    public ulong Type { get; set; }
    public ulong Generation { get; set; }
    public ulong StartOffset { get; set; }
    public uint DevGroup { get; set; }
    public byte SeekSpeed { get; set; }
    public byte Bandwidth { get; set; }
    public byte[] Uuid { get; set; } = new byte[16];
    public byte[] Fsid { get; set; } = new byte[16];

    public DevItem Clone() => new()
    {
        DevId = DevId,
        TotalBytes = TotalBytes,
        BytesUsed = BytesUsed,
        IoAlign = IoAlign,
        IoWidth = IoWidth,
        SectorSize = SectorSize,
        Type = Type,
        Generation = Generation,
        StartOffset = StartOffset,
        DevGroup = DevGroup,
        SeekSpeed = SeekSpeed,
        Bandwidth = Bandwidth,
        Uuid = (byte[])Uuid.Clone(),
        Fsid = (byte[])Fsid.Clone(),
    };

    public static DevItem Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.DevItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: dev item too short ({b.Length})");
        var d = new DevItem
        {
            DevId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x00..0x08]),
            TotalBytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x08..0x10]),
            BytesUsed = BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]),
            IoAlign = BinaryPrimitives.ReadUInt32LittleEndian(b[0x18..0x1c]),
            IoWidth = BinaryPrimitives.ReadUInt32LittleEndian(b[0x1c..0x20]),
            SectorSize = BinaryPrimitives.ReadUInt32LittleEndian(b[0x20..0x24]),
            Type = BinaryPrimitives.ReadUInt64LittleEndian(b[0x24..0x2c]),
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[0x2c..0x34]),
            StartOffset = BinaryPrimitives.ReadUInt64LittleEndian(b[0x34..0x3c]),
            DevGroup = BinaryPrimitives.ReadUInt32LittleEndian(b[0x3c..0x40]),
            SeekSpeed = b[0x40],
            Bandwidth = b[0x41],
        };
        b[0x42..0x52].CopyTo(d.Uuid);
        b[0x52..0x62].CopyTo(d.Fsid);
        return d;
    }

    public void WriteTo(Span<byte> b)
    {
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x00..0x08], DevId);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x08..0x10], TotalBytes);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x10..0x18], BytesUsed);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x18..0x1c], IoAlign);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x1c..0x20], IoWidth);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x20..0x24], SectorSize);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x24..0x2c], Type);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x2c..0x34], Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x34..0x3c], StartOffset);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x3c..0x40], DevGroup);
        b[0x40] = SeekSpeed;
        b[0x41] = Bandwidth;
        Uuid.AsSpan(0, 16).CopyTo(b[0x42..0x52]);
        Fsid.AsSpan(0, 16).CopyTo(b[0x52..0x62]);
    }
}

public sealed class RootBackup
{
    public ulong TreeRoot { get; set; }
    public ulong TreeRootGen { get; set; }
    public ulong ChunkRoot { get; set; }
    public ulong ChunkRootGen { get; set; }
    public ulong ExtentRoot { get; set; }
    public ulong ExtentRootGen { get; set; }
    public ulong FsRoot { get; set; }
    public ulong FsRootGen { get; set; }
    public ulong DevRoot { get; set; }
    public ulong DevRootGen { get; set; }
    public ulong CsumRoot { get; set; }
    public ulong CsumRootGen { get; set; }
    public ulong TotalBytes { get; set; }
    public ulong BytesUsed { get; set; }
    public ulong NumDevices { get; set; }
    public ulong[] Unused64 { get; set; } = new ulong[4];
    public byte TreeRootLevel { get; set; }
    public byte ChunkRootLevel { get; set; }
    public byte ExtentRootLevel { get; set; }
    public byte FsRootLevel { get; set; }
    public byte DevRootLevel { get; set; }
    public byte CsumRootLevel { get; set; }
    public byte[] Unused8 { get; set; } = new byte[10];

    public RootBackup Clone() => new()
    {
        TreeRoot = TreeRoot,
        TreeRootGen = TreeRootGen,
        ChunkRoot = ChunkRoot,
        ChunkRootGen = ChunkRootGen,
        ExtentRoot = ExtentRoot,
        ExtentRootGen = ExtentRootGen,
        FsRoot = FsRoot,
        FsRootGen = FsRootGen,
        DevRoot = DevRoot,
        DevRootGen = DevRootGen,
        CsumRoot = CsumRoot,
        CsumRootGen = CsumRootGen,
        TotalBytes = TotalBytes,
        BytesUsed = BytesUsed,
        NumDevices = NumDevices,
        Unused64 = (ulong[])Unused64.Clone(),
        TreeRootLevel = TreeRootLevel,
        ChunkRootLevel = ChunkRootLevel,
        ExtentRootLevel = ExtentRootLevel,
        FsRootLevel = FsRootLevel,
        DevRootLevel = DevRootLevel,
        CsumRootLevel = CsumRootLevel,
        Unused8 = (byte[])Unused8.Clone(),
    };

    public static RootBackup Parse(ReadOnlySpan<byte> b)
    {
        var r = new RootBackup
        {
            TreeRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x00..0x08]),
            TreeRootGen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x08..0x10]),
            ChunkRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]),
            ChunkRootGen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x18..0x20]),
            ExtentRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x20..0x28]),
            ExtentRootGen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x28..0x30]),
            FsRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x30..0x38]),
            FsRootGen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x38..0x40]),
            DevRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x40..0x48]),
            DevRootGen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x48..0x50]),
            CsumRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x50..0x58]),
            CsumRootGen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x58..0x60]),
            TotalBytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x60..0x68]),
            BytesUsed = BinaryPrimitives.ReadUInt64LittleEndian(b[0x68..0x70]),
            NumDevices = BinaryPrimitives.ReadUInt64LittleEndian(b[0x70..0x78]),
            TreeRootLevel = b[0x98],
            ChunkRootLevel = b[0x99],
            ExtentRootLevel = b[0x9a],
            FsRootLevel = b[0x9b],
            DevRootLevel = b[0x9c],
            CsumRootLevel = b[0x9d],
        };
        for (int i = 0; i < 4; i++)
            r.Unused64[i] = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(0x78 + i * 8, 8));
        b[0x9e..0xa8].CopyTo(r.Unused8);
        return r;
    }

    public void WriteTo(Span<byte> b)
    {
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x00..0x08], TreeRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x08..0x10], TreeRootGen);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x10..0x18], ChunkRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x18..0x20], ChunkRootGen);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x20..0x28], ExtentRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x28..0x30], ExtentRootGen);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x30..0x38], FsRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x38..0x40], FsRootGen);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x40..0x48], DevRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x48..0x50], DevRootGen);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x50..0x58], CsumRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x58..0x60], CsumRootGen);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x60..0x68], TotalBytes);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x68..0x70], BytesUsed);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x70..0x78], NumDevices);
        for (int i = 0; i < 4; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(b.Slice(0x78 + i * 8, 8), Unused64[i]);
        b[0x98] = TreeRootLevel;
        b[0x99] = ChunkRootLevel;
        b[0x9a] = ExtentRootLevel;
        b[0x9b] = FsRootLevel;
        b[0x9c] = DevRootLevel;
        b[0x9d] = CsumRootLevel;
        Unused8.AsSpan(0, 10).CopyTo(b[0x9e..0xa8]);
    }
}

public sealed class Superblock
{
    public byte[] Csum { get; set; } = new byte[32];
    public byte[] Fsid { get; set; } = new byte[16];
    public ulong Bytenr { get; set; }
    public ulong Flags { get; set; }
    public byte[] Magic { get; set; } = new byte[8];
    public ulong Generation { get; set; }
    public ulong Root { get; set; }
    public ulong ChunkRoot { get; set; }
    public ulong LogRoot { get; set; }
    public ulong LogRootTransId { get; set; }
    public ulong TotalBytes { get; set; }
    public ulong BytesUsed { get; set; }
    public ulong RootDirObjectId { get; set; }
    public ulong NumDevices { get; set; }
    public uint SectorSize { get; set; }
    public uint NodeSize { get; set; }
    public uint UnusedLeafSize { get; set; }
    public uint StripeSize { get; set; }
    public uint SysChunkArraySize { get; set; }
    public ulong ChunkRootGeneration { get; set; }
    public ulong CompatFlags { get; set; }
    public ulong CompatRoFlags { get; set; }
    public ulong IncompatFlags { get; set; }
    public ushort CsumType { get; set; }
    public byte RootLevel { get; set; }
    public byte ChunkRootLevel { get; set; }
    public byte LogRootLevel { get; set; }
    public DevItem DevItem { get; set; } = new();
    public byte[] Label { get; set; } = new byte[256];
    public ulong CacheGeneration { get; set; }
    public ulong UuidTreeGeneration { get; set; }
    public byte[] MetadataUuid { get; set; } = new byte[16];
    public byte[] Reserved { get; set; } = new byte[224];
    public byte[] SysChunkArray { get; set; } = new byte[2048];
    public RootBackup[] SuperRoots { get; set; } = [new(), new(), new(), new()];
    public byte[] RawTail { get; set; } = new byte[565];

    public byte[] EffectiveMetadataUuid =>
        (IncompatFlags & BtrfsConstants.IncompatMetadataUuid) != 0 ? MetadataUuid : Fsid;

    public string LabelString
    {
        get
        {
            int idx = Array.IndexOf(Label, (byte)0);
            int len = idx < 0 ? Label.Length : idx;
            return Encoding.UTF8.GetString(Label, 0, len);
        }
    }

    public Superblock Clone()
    {
        var copy = new Superblock
        {
            Csum = (byte[])Csum.Clone(),
            Fsid = (byte[])Fsid.Clone(),
            Bytenr = Bytenr,
            Flags = Flags,
            Magic = (byte[])Magic.Clone(),
            Generation = Generation,
            Root = Root,
            ChunkRoot = ChunkRoot,
            LogRoot = LogRoot,
            LogRootTransId = LogRootTransId,
            TotalBytes = TotalBytes,
            BytesUsed = BytesUsed,
            RootDirObjectId = RootDirObjectId,
            NumDevices = NumDevices,
            SectorSize = SectorSize,
            NodeSize = NodeSize,
            UnusedLeafSize = UnusedLeafSize,
            StripeSize = StripeSize,
            SysChunkArraySize = SysChunkArraySize,
            ChunkRootGeneration = ChunkRootGeneration,
            CompatFlags = CompatFlags,
            CompatRoFlags = CompatRoFlags,
            IncompatFlags = IncompatFlags,
            CsumType = CsumType,
            RootLevel = RootLevel,
            ChunkRootLevel = ChunkRootLevel,
            LogRootLevel = LogRootLevel,
            DevItem = DevItem.Clone(),
            Label = (byte[])Label.Clone(),
            CacheGeneration = CacheGeneration,
            UuidTreeGeneration = UuidTreeGeneration,
            MetadataUuid = (byte[])MetadataUuid.Clone(),
            Reserved = (byte[])Reserved.Clone(),
            SysChunkArray = (byte[])SysChunkArray.Clone(),
            RawTail = (byte[])RawTail.Clone(),
        };
        for (int i = 0; i < 4; i++)
            copy.SuperRoots[i] = SuperRoots[i].Clone();
        return copy;
    }

    public static Superblock Parse(ReadOnlySpan<byte> raw, ulong expectedBytenr)
    {
        if (raw.Length != BtrfsConstants.SuperblockSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid superblock length {raw.Length}");

        if (!raw[0x040..0x048].SequenceEqual(BtrfsConstants.SuperblockMagic))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: invalid superblock magic");

        ulong bytenr = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x030..0x038]);
        if (bytenr != expectedBytenr)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: superblock bytenr mismatch: got {bytenr} want {expectedBytenr}");

        ushort csumType = BinaryPrimitives.ReadUInt16LittleEndian(raw[0x0c4..0x0c6]);
        Checksums.VerifyCsum(csumType, raw[0x020..BtrfsConstants.SuperblockSize], raw[0x000..0x020], $"superblock at 0x{expectedBytenr:x}");

        var sb = new Superblock
        {
            Bytenr = bytenr,
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x038..0x040]),
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x048..0x050]),
            Root = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x050..0x058]),
            ChunkRoot = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x058..0x060]),
            LogRoot = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x060..0x068]),
            LogRootTransId = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x068..0x070]),
            TotalBytes = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x070..0x078]),
            BytesUsed = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x078..0x080]),
            RootDirObjectId = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x080..0x088]),
            NumDevices = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x088..0x090]),
            SectorSize = BinaryPrimitives.ReadUInt32LittleEndian(raw[0x090..0x094]),
            NodeSize = BinaryPrimitives.ReadUInt32LittleEndian(raw[0x094..0x098]),
            UnusedLeafSize = BinaryPrimitives.ReadUInt32LittleEndian(raw[0x098..0x09c]),
            StripeSize = BinaryPrimitives.ReadUInt32LittleEndian(raw[0x09c..0x0a0]),
            SysChunkArraySize = BinaryPrimitives.ReadUInt32LittleEndian(raw[0x0a0..0x0a4]),
            ChunkRootGeneration = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x0a4..0x0ac]),
            CompatFlags = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x0ac..0x0b4]),
            CompatRoFlags = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x0b4..0x0bc]),
            IncompatFlags = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x0bc..0x0c4]),
            CsumType = csumType,
            RootLevel = raw[0x0c6],
            ChunkRootLevel = raw[0x0c7],
            LogRootLevel = raw[0x0c8],
            DevItem = DevItem.Parse(raw[0x0c9..0x12b]),
            CacheGeneration = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x22b..0x233]),
            UuidTreeGeneration = BinaryPrimitives.ReadUInt64LittleEndian(raw[0x233..0x23b]),
        };

        raw[0x000..0x020].CopyTo(sb.Csum);
        raw[0x020..0x030].CopyTo(sb.Fsid);
        raw[0x040..0x048].CopyTo(sb.Magic);
        raw[0x12b..0x22b].CopyTo(sb.Label);
        raw[0x23b..0x24b].CopyTo(sb.MetadataUuid);
        raw[0x24b..0x32b].CopyTo(sb.Reserved);
        if (sb.SysChunkArraySize > sb.SysChunkArray.Length)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: sys_chunk_array_size too large: {sb.SysChunkArraySize}");
        raw[0x32b..0xb2b].CopyTo(sb.SysChunkArray);
        for (int i = 0; i < 4; i++)
        {
            int off = 0xb2b + i * BtrfsConstants.RootBackupSize;
            sb.SuperRoots[i] = RootBackup.Parse(raw.Slice(off, BtrfsConstants.RootBackupSize));
        }
        raw[0xdcb..0x1000].CopyTo(sb.RawTail);

        if (sb.SectorSize == 0 || (sb.SectorSize & (sb.SectorSize - 1)) != 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid sectorsize {sb.SectorSize}");
        if (sb.NodeSize < BtrfsConstants.HeaderSize || (sb.NodeSize & (sb.NodeSize - 1)) != 0)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid nodesize {sb.NodeSize}");
        return sb;
    }

    public byte[] Marshal(ulong targetBytenr)
    {
        var raw = new byte[BtrfsConstants.SuperblockSize];
        Span<byte> s = raw;
        Fsid.AsSpan(0, 16).CopyTo(s[0x020..0x030]);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x030..0x038], targetBytenr);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x038..0x040], Flags);
        BtrfsConstants.SuperblockMagic.CopyTo(s[0x040..0x048]);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x048..0x050], Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x050..0x058], Root);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x058..0x060], ChunkRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x060..0x068], LogRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x068..0x070], LogRootTransId);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x070..0x078], TotalBytes);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x078..0x080], BytesUsed);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x080..0x088], RootDirObjectId);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x088..0x090], NumDevices);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x090..0x094], SectorSize);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x094..0x098], NodeSize);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x098..0x09c], UnusedLeafSize);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x09c..0x0a0], StripeSize);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x0a0..0x0a4], SysChunkArraySize);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0a4..0x0ac], ChunkRootGeneration);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0ac..0x0b4], CompatFlags);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0b4..0x0bc], CompatRoFlags);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0bc..0x0c4], IncompatFlags);
        BinaryPrimitives.WriteUInt16LittleEndian(s[0x0c4..0x0c6], CsumType);
        s[0x0c6] = RootLevel;
        s[0x0c7] = ChunkRootLevel;
        s[0x0c8] = LogRootLevel;
        DevItem.WriteTo(s[0x0c9..0x12b]);
        Label.AsSpan(0, 256).CopyTo(s[0x12b..0x22b]);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x22b..0x233], CacheGeneration);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x233..0x23b], UuidTreeGeneration);
        MetadataUuid.AsSpan(0, 16).CopyTo(s[0x23b..0x24b]);
        Reserved.AsSpan(0, 224).CopyTo(s[0x24b..0x32b]);
        SysChunkArray.AsSpan(0, 2048).CopyTo(s[0x32b..0xb2b]);
        for (int i = 0; i < 4; i++)
        {
            int off = 0xb2b + i * BtrfsConstants.RootBackupSize;
            SuperRoots[i].WriteTo(s.Slice(off, BtrfsConstants.RootBackupSize));
        }
        RawTail.AsSpan(0, 565).CopyTo(s[0xdcb..0x1000]);

        Checksums.ComputeCsum(CsumType, s[0x020..BtrfsConstants.SuperblockSize], s[0x000..0x020]);
        return raw;
    }
}

public sealed class TreeHeader
{
    public byte[] Csum { get; set; } = new byte[32];
    public byte[] Fsid { get; set; } = new byte[16];
    public ulong Bytenr { get; set; }
    public ulong Flags { get; set; }
    public byte[] ChunkTreeUuid { get; set; } = new byte[16];
    public ulong Generation { get; set; }
    public ulong Owner { get; set; }
    public uint NrItems { get; set; }
    public byte Level { get; set; }

    public TreeHeader Clone() => new()
    {
        Csum = (byte[])Csum.Clone(),
        Fsid = (byte[])Fsid.Clone(),
        Bytenr = Bytenr,
        Flags = Flags,
        ChunkTreeUuid = (byte[])ChunkTreeUuid.Clone(),
        Generation = Generation,
        Owner = Owner,
        NrItems = NrItems,
        Level = Level,
    };

    public static TreeHeader Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.HeaderSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: header too short ({b.Length})");
        var h = new TreeHeader
        {
            Bytenr = BinaryPrimitives.ReadUInt64LittleEndian(b[0x30..0x38]),
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[0x38..0x40]),
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[0x50..0x58]),
            Owner = BinaryPrimitives.ReadUInt64LittleEndian(b[0x58..0x60]),
            NrItems = BinaryPrimitives.ReadUInt32LittleEndian(b[0x60..0x64]),
            Level = b[0x64],
        };
        b[0x00..0x20].CopyTo(h.Csum);
        b[0x20..0x30].CopyTo(h.Fsid);
        b[0x40..0x50].CopyTo(h.ChunkTreeUuid);
        return h;
    }

    public void WriteTo(Span<byte> b)
    {
        Csum.AsSpan(0, 32).CopyTo(b[0x00..0x20]);
        Fsid.AsSpan(0, 16).CopyTo(b[0x20..0x30]);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x30..0x38], Bytenr);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x38..0x40], Flags);
        ChunkTreeUuid.AsSpan(0, 16).CopyTo(b[0x40..0x50]);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x50..0x58], Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x58..0x60], Owner);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x60..0x64], NrItems);
        b[0x64] = Level;
    }
}

public readonly record struct ItemHeader(DiskKey Key, uint Offset, uint Size)
{
    public static ItemHeader Parse(ReadOnlySpan<byte> b) => new(
        DiskKey.Parse(b[0..17]),
        BinaryPrimitives.ReadUInt32LittleEndian(b[17..21]),
        BinaryPrimitives.ReadUInt32LittleEndian(b[21..25]));

    public void WriteTo(Span<byte> b)
    {
        Key.WriteTo(b[0..17]);
        BinaryPrimitives.WriteUInt32LittleEndian(b[17..21], Offset);
        BinaryPrimitives.WriteUInt32LittleEndian(b[21..25], Size);
    }
}

public readonly record struct KeyPtr(DiskKey Key, ulong BlockPtr, ulong Generation)
{
    public static KeyPtr Parse(ReadOnlySpan<byte> b) => new(
        DiskKey.Parse(b[0..17]),
        BinaryPrimitives.ReadUInt64LittleEndian(b[17..25]),
        BinaryPrimitives.ReadUInt64LittleEndian(b[25..33]));

    public void WriteTo(Span<byte> b)
    {
        Key.WriteTo(b[0..17]);
        BinaryPrimitives.WriteUInt64LittleEndian(b[17..25], BlockPtr);
        BinaryPrimitives.WriteUInt64LittleEndian(b[25..33], Generation);
    }
}

public sealed class Stripe
{
    public ulong DevId { get; set; }
    public ulong Offset { get; set; }
    public byte[] DevUuid { get; set; } = new byte[16];
}

public sealed class ChunkItem
{
    public ulong Logical { get; set; }
    public ulong Length { get; set; }
    public ulong Owner { get; set; }
    public ulong StripeLen { get; set; }
    public ulong Type { get; set; }
    public uint IoAlign { get; set; }
    public uint IoWidth { get; set; }
    public uint SectorSize { get; set; }
    public ushort NumStripes { get; set; }
    public ushort SubStripes { get; set; }
    public Stripe[] Stripes { get; set; } = [];

    /// <summary>
    /// Physical length of each individual stripe (matching the corresponding DEV_EXTENT length on disk).
    /// </summary>
    public ulong PhysicalStripeLength
    {
        get
        {
            ulong profile = Type & BtrfsConstants.BlockGroupProfileMask;
            if (profile == BtrfsConstants.BlockGroupRaid0 && Stripes.Length > 0)
                return Length / (ulong)Stripes.Length;
            if (profile == BtrfsConstants.BlockGroupRaid10 && Stripes.Length > 0)
            {
                int sub = Math.Max(1, (int)SubStripes);
                int sets = Math.Max(1, Stripes.Length / sub);
                return Length / (ulong)sets;
            }
            if (profile == BtrfsConstants.BlockGroupRaid5 && Stripes.Length >= 2)
                return Length / (ulong)(Stripes.Length - 1);
            if (profile == BtrfsConstants.BlockGroupRaid6 && Stripes.Length >= 3)
                return Length / (ulong)(Stripes.Length - 2);
            return Length;
        }
    }

    public static ChunkItem Parse(ulong logical, ReadOnlySpan<byte> b, out int consumed)
    {
        if (b.Length < BtrfsConstants.ChunkFixedSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: chunk item too short ({b.Length})");
        ushort numStripes = BinaryPrimitives.ReadUInt16LittleEndian(b[0x2c..0x2e]);
        int totalLen = BtrfsConstants.ChunkFixedSize + numStripes * BtrfsConstants.StripeSize;
        if (b.Length < totalLen)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: chunk item truncated for {numStripes} stripes ({b.Length} < {totalLen})");

        var stripes = new Stripe[numStripes];
        for (int i = 0; i < numStripes; i++)
        {
            int off = BtrfsConstants.ChunkFixedSize + i * BtrfsConstants.StripeSize;
            var s = new Stripe
            {
                DevId = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(off, 8)),
                Offset = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(off + 8, 8)),
            };
            b.Slice(off + 16, 16).CopyTo(s.DevUuid);
            stripes[i] = s;
        }

        consumed = totalLen;
        return new ChunkItem
        {
            Logical = logical,
            Length = BinaryPrimitives.ReadUInt64LittleEndian(b[0x00..0x08]),
            Owner = BinaryPrimitives.ReadUInt64LittleEndian(b[0x08..0x10]),
            StripeLen = BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]),
            Type = BinaryPrimitives.ReadUInt64LittleEndian(b[0x18..0x20]),
            IoAlign = BinaryPrimitives.ReadUInt32LittleEndian(b[0x20..0x24]),
            IoWidth = BinaryPrimitives.ReadUInt32LittleEndian(b[0x24..0x28]),
            SectorSize = BinaryPrimitives.ReadUInt32LittleEndian(b[0x28..0x2c]),
            NumStripes = numStripes,
            SubStripes = BinaryPrimitives.ReadUInt16LittleEndian(b[0x2e..0x30]),
            Stripes = stripes,
        };
    }

    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.ChunkFixedSize + Stripes.Length * BtrfsConstants.StripeSize];
        Span<byte> s = b;
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x00..0x08], Length);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x08..0x10], Owner);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x10..0x18], StripeLen);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x18..0x20], Type);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x20..0x24], IoAlign);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x24..0x28], IoWidth);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x28..0x2c], SectorSize);
        BinaryPrimitives.WriteUInt16LittleEndian(s[0x2c..0x2e], (ushort)Stripes.Length);
        BinaryPrimitives.WriteUInt16LittleEndian(s[0x2e..0x30], SubStripes);
        for (int i = 0; i < Stripes.Length; i++)
        {
            int off = BtrfsConstants.ChunkFixedSize + i * BtrfsConstants.StripeSize;
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(off, 8), Stripes[i].DevId);
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(off + 8, 8), Stripes[i].Offset);
            Stripes[i].DevUuid.AsSpan(0, 16).CopyTo(s.Slice(off + 16, 16));
        }
        return b;
    }
}

public sealed class InodeItem
{
    public ulong Generation { get; set; }
    public ulong TransId { get; set; }
    public ulong Size { get; set; }
    public ulong NBytes { get; set; }
    public ulong BlockGroup { get; set; }
    public uint NLink { get; set; }
    public uint Uid { get; set; }
    public uint Gid { get; set; }
    public uint Mode { get; set; }
    public ulong RDev { get; set; }
    public ulong Flags { get; set; }
    public ulong Sequence { get; set; }
    public ulong[] Reserved { get; set; } = new ulong[4];
    public Timespec ATime { get; set; }
    public Timespec CTime { get; set; }
    public Timespec MTime { get; set; }
    public Timespec OTime { get; set; }

    public bool IsDir => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeDir;
    public bool IsRegular => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeReg;
    public bool IsSymlink => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeSymlink;

    public static InodeItem Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.InodeItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inode item too short ({b.Length})");
        var item = new InodeItem
        {
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[0x00..0x08]),
            TransId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x08..0x10]),
            Size = BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]),
            NBytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x18..0x20]),
            BlockGroup = BinaryPrimitives.ReadUInt64LittleEndian(b[0x20..0x28]),
            NLink = BinaryPrimitives.ReadUInt32LittleEndian(b[0x28..0x2c]),
            Uid = BinaryPrimitives.ReadUInt32LittleEndian(b[0x2c..0x30]),
            Gid = BinaryPrimitives.ReadUInt32LittleEndian(b[0x30..0x34]),
            Mode = BinaryPrimitives.ReadUInt32LittleEndian(b[0x34..0x38]),
            RDev = BinaryPrimitives.ReadUInt64LittleEndian(b[0x38..0x40]),
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[0x40..0x48]),
            Sequence = BinaryPrimitives.ReadUInt64LittleEndian(b[0x48..0x50]),
            ATime = Timespec.Parse(b[0x70..0x7c]),
            CTime = Timespec.Parse(b[0x7c..0x88]),
            MTime = Timespec.Parse(b[0x88..0x94]),
            OTime = Timespec.Parse(b[0x94..0xa0]),
        };
        for (int i = 0; i < 4; i++)
            item.Reserved[i] = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(0x50 + i * 8, 8));
        return item;
    }

    public void WriteTo(Span<byte> b)
    {
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x00..0x08], Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x08..0x10], TransId);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x10..0x18], Size);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x18..0x20], NBytes);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x20..0x28], BlockGroup);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x28..0x2c], NLink);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x2c..0x30], Uid);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x30..0x34], Gid);
        BinaryPrimitives.WriteUInt32LittleEndian(b[0x34..0x38], Mode);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x38..0x40], RDev);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x40..0x48], Flags);
        BinaryPrimitives.WriteUInt64LittleEndian(b[0x48..0x50], Sequence);
        for (int i = 0; i < 4; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(b.Slice(0x50 + i * 8, 8), Reserved[i]);
        ATime.WriteTo(b[0x70..0x7c]);
        CTime.WriteTo(b[0x7c..0x88]);
        MTime.WriteTo(b[0x88..0x94]);
        OTime.WriteTo(b[0x94..0xa0]);
    }

    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.InodeItemSize];
        WriteTo(b);
        return b;
    }
}

public sealed class RootItem
{
    public InodeItem Inode { get; set; } = new();
    public ulong Generation { get; set; }
    public ulong RootDirId { get; set; }
    public ulong Bytenr { get; set; }
    public ulong ByteLimit { get; set; }
    public ulong BytesUsed { get; set; }
    public ulong LastSnapshot { get; set; }
    public ulong Flags { get; set; }
    public uint Refs { get; set; }
    public DiskKey DropProgress { get; set; }
    public byte DropLevel { get; set; }
    public byte Level { get; set; }

    public bool IsV2 { get; set; }
    public ulong GenerationV2 { get; set; }
    public byte[] Uuid { get; set; } = new byte[16];
    public byte[] ParentUuid { get; set; } = new byte[16];
    public byte[] ReceivedUuid { get; set; } = new byte[16];
    public ulong CTransId { get; set; }
    public ulong OTransId { get; set; }
    public ulong STransId { get; set; }
    public ulong RTransId { get; set; }
    public Timespec CTime { get; set; }
    public Timespec OTime { get; set; }
    public Timespec STime { get; set; }
    public Timespec RTime { get; set; }
    public ulong[] Reserved { get; set; } = new ulong[8];

    public static RootItem Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.RootItemSizeV1)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: root item too short ({b.Length})");
        var r = new RootItem
        {
            Inode = InodeItem.Parse(b[0x000..0x0a0]),
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0a0..0x0a8]),
            RootDirId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0a8..0x0b0]),
            Bytenr = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0b0..0x0b8]),
            ByteLimit = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0b8..0x0c0]),
            BytesUsed = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0c0..0x0c8]),
            LastSnapshot = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0c8..0x0d0]),
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0d0..0x0d8]),
            Refs = BinaryPrimitives.ReadUInt32LittleEndian(b[0x0d8..0x0dc]),
            DropProgress = DiskKey.Parse(b[0x0dc..0x0ed]),
            DropLevel = b[0x0ed],
            Level = b[0x0ee],
        };
        if (b.Length >= BtrfsConstants.RootItemSizeV2)
        {
            r.IsV2 = true;
            r.GenerationV2 = BinaryPrimitives.ReadUInt64LittleEndian(b[0x0ef..0x0f7]);
            b[0x0f7..0x107].CopyTo(r.Uuid);
            b[0x107..0x117].CopyTo(r.ParentUuid);
            b[0x117..0x127].CopyTo(r.ReceivedUuid);
            r.CTransId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x127..0x12f]);
            r.OTransId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x12f..0x137]);
            r.STransId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x137..0x13f]);
            r.RTransId = BinaryPrimitives.ReadUInt64LittleEndian(b[0x13f..0x147]);
            r.CTime = Timespec.Parse(b[0x147..0x153]);
            r.OTime = Timespec.Parse(b[0x153..0x15f]);
            r.STime = Timespec.Parse(b[0x15f..0x16b]);
            r.RTime = Timespec.Parse(b[0x16b..0x177]);
            for (int i = 0; i < 8; i++)
                r.Reserved[i] = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(0x177 + i * 8, 8));
        }
        return r;
    }

    public byte[] Marshal()
    {
        var b = new byte[IsV2 ? BtrfsConstants.RootItemSizeV2 : BtrfsConstants.RootItemSizeV1];
        Span<byte> s = b;
        Inode.WriteTo(s[0x000..0x0a0]);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0a0..0x0a8], Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0a8..0x0b0], RootDirId);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0b0..0x0b8], Bytenr);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0b8..0x0c0], ByteLimit);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0c0..0x0c8], BytesUsed);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0c8..0x0d0], LastSnapshot);
        BinaryPrimitives.WriteUInt64LittleEndian(s[0x0d0..0x0d8], Flags);
        BinaryPrimitives.WriteUInt32LittleEndian(s[0x0d8..0x0dc], Refs);
        DropProgress.WriteTo(s[0x0dc..0x0ed]);
        s[0x0ed] = DropLevel;
        s[0x0ee] = Level;
        if (IsV2)
        {
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x0ef..0x0f7], GenerationV2);
            Uuid.AsSpan(0, 16).CopyTo(s[0x0f7..0x107]);
            ParentUuid.AsSpan(0, 16).CopyTo(s[0x107..0x117]);
            ReceivedUuid.AsSpan(0, 16).CopyTo(s[0x117..0x127]);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x127..0x12f], CTransId);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x12f..0x137], OTransId);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x137..0x13f], STransId);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x13f..0x147], RTransId);
            CTime.WriteTo(s[0x147..0x153]);
            OTime.WriteTo(s[0x153..0x15f]);
            STime.WriteTo(s[0x15f..0x16b]);
            RTime.WriteTo(s[0x16b..0x177]);
            for (int i = 0; i < 8; i++)
                BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(0x177 + i * 8, 8), Reserved[i]);
        }
        return b;
    }
}

public sealed class DirItem
{
    public DiskKey Location { get; set; }
    public ulong TransId { get; set; }
    public ushort DataLen { get; set; }
    public ushort NameLen { get; set; }
    public byte Type { get; set; }
    public string Name { get; set; } = string.Empty;
    public byte[] Data { get; set; } = [];

    public static List<DirItem> ParseAll(ReadOnlySpan<byte> b)
    {
        var list = new List<DirItem>();
        int pos = 0;
        while (pos < b.Length)
        {
            if (pos + BtrfsConstants.DirItemHdrSize > b.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated dir item at {pos}/{b.Length}");
            var di = new DirItem
            {
                Location = DiskKey.Parse(b.Slice(pos, 17)),
                TransId = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos + 17, 8)),
                DataLen = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 25, 2)),
                NameLen = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 27, 2)),
                Type = b[pos + 29],
            };
            pos += BtrfsConstants.DirItemHdrSize;
            int end = pos + di.NameLen + di.DataLen;
            if (end > b.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: dir item name/data exceeds item size ({end} > {b.Length})");
            di.Name = Encoding.UTF8.GetString(b.Slice(pos, di.NameLen));
            if (di.DataLen > 0)
                di.Data = b.Slice(pos + di.NameLen, di.DataLen).ToArray();
            pos = end;
            list.Add(di);
        }
        return list;
    }

    /// <summary>
    /// Zero-allocation lookup of a directory entry by exact UTF-8 byte sequence directly over the leaf item span.
    /// Avoids allocating List&lt;DirItem&gt;, DirItem objects, and UTF-8 string decodes for non-matching hash collisions.
    /// </summary>
    [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
    public static bool TryFindLocationByUtf8Name(ReadOnlySpan<byte> b, ReadOnlySpan<byte> utf8Name, out DiskKey location, out byte type)
    {
        int pos = 0;
        int len = b.Length;
        while (pos < len)
        {
            if (pos + BtrfsConstants.DirItemHdrSize > len)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated dir item at {pos}/{len}");
            ushort dataLen = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 25, 2));
            ushort nameLen = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 27, 2));
            int nameStart = pos + BtrfsConstants.DirItemHdrSize;
            int end = nameStart + nameLen + dataLen;
            if (end > len)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: dir item name/data exceeds item size ({end} > {len})");
            if (nameLen == utf8Name.Length && b.Slice(nameStart, nameLen).SequenceEqual(utf8Name))
            {
                location = DiskKey.Parse(b.Slice(pos, 17));
                type = b[pos + 29];
                return true;
            }
            pos = end;
        }
        location = default;
        type = 0;
        return false;
    }

    public static byte[] MarshalAll(IReadOnlyList<DirItem> items)
    {
        int total = 0;
        var nameBytes = new byte[items.Count][];
        for (int i = 0; i < items.Count; i++)
        {
            nameBytes[i] = Encoding.UTF8.GetBytes(items[i].Name);
            total += BtrfsConstants.DirItemHdrSize + nameBytes[i].Length + items[i].Data.Length;
        }
        var outBuf = new byte[total];
        Span<byte> s = outBuf;
        int pos = 0;
        for (int i = 0; i < items.Count; i++)
        {
            var di = items[i];
            var nb = nameBytes[i];
            di.Location.WriteTo(s.Slice(pos, 17));
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos + 17, 8), di.TransId);
            BinaryPrimitives.WriteUInt16LittleEndian(s.Slice(pos + 25, 2), (ushort)di.Data.Length);
            BinaryPrimitives.WriteUInt16LittleEndian(s.Slice(pos + 27, 2), (ushort)nb.Length);
            s[pos + 29] = di.Type;
            pos += BtrfsConstants.DirItemHdrSize;
            nb.CopyTo(s.Slice(pos, nb.Length));
            pos += nb.Length;
            di.Data.CopyTo(s.Slice(pos, di.Data.Length));
            pos += di.Data.Length;
        }
        return outBuf;
    }
}

public readonly record struct InodeRef(ulong Index, string Name)
{
    public static List<InodeRef> ParseAll(ReadOnlySpan<byte> b)
    {
        var refs = new List<InodeRef>();
        int pos = 0;
        while (pos < b.Length)
        {
            if (pos + BtrfsConstants.InodeRefHdrSize > b.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated inode_ref at {pos}/{b.Length}");
            ulong idx = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos, 8));
            int nameLen = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 8, 2));
            pos += BtrfsConstants.InodeRefHdrSize;
            if (pos + nameLen > b.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: inode_ref name exceeds item size");
            refs.Add(new InodeRef(idx, Encoding.UTF8.GetString(b.Slice(pos, nameLen))));
            pos += nameLen;
        }
        return refs;
    }

    public static byte[] MarshalAll(IReadOnlyList<InodeRef> refs)
    {
        int total = 0;
        var names = new byte[refs.Count][];
        for (int i = 0; i < refs.Count; i++)
        {
            names[i] = Encoding.UTF8.GetBytes(refs[i].Name);
            total += BtrfsConstants.InodeRefHdrSize + names[i].Length;
        }
        var outBuf = new byte[total];
        Span<byte> s = outBuf;
        int pos = 0;
        for (int i = 0; i < refs.Count; i++)
        {
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos, 8), refs[i].Index);
            BinaryPrimitives.WriteUInt16LittleEndian(s.Slice(pos + 8, 2), (ushort)names[i].Length);
            pos += BtrfsConstants.InodeRefHdrSize;
            names[i].CopyTo(s.Slice(pos, names[i].Length));
            pos += names[i].Length;
        }
        return outBuf;
    }
}

public readonly record struct InodeExtRef(ulong ParentObjectId, ulong Index, string Name)
{
    public static List<InodeExtRef> ParseAll(ReadOnlySpan<byte> b)
    {
        var refs = new List<InodeExtRef>();
        int pos = 0;
        while (pos < b.Length)
        {
            if (pos + BtrfsConstants.InodeExtRefHdrSize > b.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated inode_extref at {pos}/{b.Length}");
            ulong parent = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos, 8));
            ulong idx = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos + 8, 8));
            int nameLen = BinaryPrimitives.ReadUInt16LittleEndian(b.Slice(pos + 16, 2));
            pos += BtrfsConstants.InodeExtRefHdrSize;
            if (pos + nameLen > b.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: inode_extref name exceeds item size");
            refs.Add(new InodeExtRef(parent, idx, Encoding.UTF8.GetString(b.Slice(pos, nameLen))));
            pos += nameLen;
        }
        return refs;
    }

    public static byte[] MarshalAll(IReadOnlyList<InodeExtRef> refs)
    {
        int total = 0;
        var names = new byte[refs.Count][];
        for (int i = 0; i < refs.Count; i++)
        {
            names[i] = Encoding.UTF8.GetBytes(refs[i].Name);
            total += BtrfsConstants.InodeExtRefHdrSize + names[i].Length;
        }
        var outBuf = new byte[total];
        Span<byte> s = outBuf;
        int pos = 0;
        for (int i = 0; i < refs.Count; i++)
        {
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos, 8), refs[i].ParentObjectId);
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos + 8, 8), refs[i].Index);
            BinaryPrimitives.WriteUInt16LittleEndian(s.Slice(pos + 16, 2), (ushort)names[i].Length);
            pos += BtrfsConstants.InodeExtRefHdrSize;
            names[i].CopyTo(s.Slice(pos, names[i].Length));
            pos += names[i].Length;
        }
        return outBuf;
    }
}

public sealed class FileExtent
{
    public ulong FileOffset { get; set; }
    public ulong Generation { get; set; }
    public ulong RamBytes { get; set; }
    public byte Compression { get; set; }
    public byte Encryption { get; set; }
    public ushort OtherEncoding { get; set; }
    public byte Type { get; set; }

    public byte[] InlineData { get; set; } = [];

    public ulong DiskBytenr { get; set; }
    public ulong DiskNumBytes { get; set; }
    public ulong Offset { get; set; }
    public ulong NumBytes { get; set; }

    public FileExtent Clone() => new()
    {
        FileOffset = FileOffset,
        Generation = Generation,
        RamBytes = RamBytes,
        Compression = Compression,
        Encryption = Encryption,
        OtherEncoding = OtherEncoding,
        Type = Type,
        InlineData = InlineData.Length > 0 ? (byte[])InlineData.Clone() : [],
        DiskBytenr = DiskBytenr,
        DiskNumBytes = DiskNumBytes,
        Offset = Offset,
        NumBytes = NumBytes,
    };

    public static FileExtent Parse(ulong fileOffset, ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.FileExtentInlineOffset)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: file extent item too short ({b.Length})");
        var fe = new FileExtent
        {
            FileOffset = fileOffset,
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[0x00..0x08]),
            RamBytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x08..0x10]),
            Compression = b[0x10],
            Encryption = b[0x11],
            OtherEncoding = BinaryPrimitives.ReadUInt16LittleEndian(b[0x12..0x14]),
            Type = b[0x14],
        };
        switch (fe.Type)
        {
            case BtrfsConstants.FileExtentInline:
                fe.InlineData = b[BtrfsConstants.FileExtentInlineOffset..].ToArray();
                fe.NumBytes = fe.RamBytes;
                break;
            case BtrfsConstants.FileExtentReg:
            case BtrfsConstants.FileExtentPrealloc:
                if (b.Length < BtrfsConstants.FileExtentRegSize)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: regular file extent too short ({b.Length})");
                fe.DiskBytenr = BinaryPrimitives.ReadUInt64LittleEndian(b[0x15..0x1d]);
                fe.DiskNumBytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x1d..0x25]);
                fe.Offset = BinaryPrimitives.ReadUInt64LittleEndian(b[0x25..0x2d]);
                fe.NumBytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x2d..0x35]);
                break;
            default:
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: unknown file extent type {fe.Type}");
        }
        return fe;
    }

    public byte[] Marshal()
    {
        if (Type == BtrfsConstants.FileExtentInline)
        {
            var b = new byte[BtrfsConstants.FileExtentInlineOffset + InlineData.Length];
            Span<byte> s = b;
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x00..0x08], Generation);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x08..0x10], RamBytes);
            s[0x10] = Compression;
            s[0x11] = Encryption;
            BinaryPrimitives.WriteUInt16LittleEndian(s[0x12..0x14], OtherEncoding);
            s[0x14] = Type;
            InlineData.CopyTo(s[BtrfsConstants.FileExtentInlineOffset..]);
            return b;
        }
        else
        {
            var b = new byte[BtrfsConstants.FileExtentRegSize];
            Span<byte> s = b;
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x00..0x08], Generation);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x08..0x10], RamBytes);
            s[0x10] = Compression;
            s[0x11] = Encryption;
            BinaryPrimitives.WriteUInt16LittleEndian(s[0x12..0x14], OtherEncoding);
            s[0x14] = Type;
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x15..0x1d], DiskBytenr);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x1d..0x25], DiskNumBytes);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x25..0x2d], Offset);
            BinaryPrimitives.WriteUInt64LittleEndian(s[0x2d..0x35], NumBytes);
            return b;
        }
    }
}

public sealed class BlockGroupItem
{
    public ulong Start { get; set; }
    public ulong Length { get; set; }
    public ulong Used { get; set; }
    public ulong ChunkObjectId { get; set; }
    public ulong Flags { get; set; }

    public static BlockGroupItem Parse(DiskKey key, ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.BlockGroupItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: block group item too short ({b.Length})");
        return new BlockGroupItem
        {
            Start = key.ObjectId,
            Length = key.Offset,
            Used = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            ChunkObjectId = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
        };
    }

    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.BlockGroupItemSize];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(0, 8), Used);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(8, 8), ChunkObjectId);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(16, 8), Flags);
        return b;
    }
}

public readonly record struct RootRef(ulong DirId, ulong Sequence, string Name)
{
    public static RootRef Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < 18)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: root_ref too short ({b.Length})");
        int nameLen = BinaryPrimitives.ReadUInt16LittleEndian(b[16..18]);
        if (18 + nameLen > b.Length)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: root_ref name exceeds item size");
        return new RootRef(
            BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            Encoding.UTF8.GetString(b.Slice(18, nameLen)));
    }

    public byte[] Marshal()
    {
        byte[] nameBytes = Encoding.UTF8.GetBytes(Name);
        var buf = new byte[18 + nameBytes.Length];
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(0, 8), DirId);
        BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(8, 8), Sequence);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(16, 2), (ushort)nameBytes.Length);
        nameBytes.CopyTo(buf.AsSpan(18));
        return buf;
    }
}

public sealed class ExtentInlineRef
{
    public byte Type { get; set; }
    public ulong Offset { get; set; }
    public ulong DataRoot { get; set; }
    public ulong DataObjectId { get; set; }
    public ulong DataOffset { get; set; }
    public uint DataCount { get; set; }
    public uint SharedCount { get; set; }

    public ulong SortOffset => Type == BtrfsConstants.ExtentDataRefKey
        ? Checksums.ExtentDataRefHash(DataRoot, DataObjectId, DataOffset)
        : Offset;

    public static ExtentInlineRef ParseKeyedDataRef(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.ExtentDataRefSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: keyed extent_data_ref too short ({b.Length})");
        return new ExtentInlineRef
        {
            Type = BtrfsConstants.ExtentDataRefKey,
            DataRoot = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            DataObjectId = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            DataOffset = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
            DataCount = BinaryPrimitives.ReadUInt32LittleEndian(b[24..28]),
        };
    }

    public byte[] MarshalKeyedDataRef()
    {
        var b = new byte[BtrfsConstants.ExtentDataRefSize];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(0, 8), DataRoot);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(8, 8), DataObjectId);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(16, 8), DataOffset);
        BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(24, 4), DataCount);
        return b;
    }
}

public sealed class ExtentItem
{
    public ulong Bytenr { get; set; }
    public ulong Length { get; set; }
    public bool IsSkinny { get; set; }
    public ulong Refs { get; set; }
    public ulong Generation { get; set; }
    public ulong Flags { get; set; }
    public bool HasTreeBlockInfo { get; set; }
    public DiskKey FirstKey { get; set; }
    public byte TreeLevel { get; set; }
    public List<ExtentInlineRef> InlineRefs { get; set; } = [];

    public static ExtentItem Parse(DiskKey key, ReadOnlySpan<byte> b, ulong nodeSize)
    {
        if (b.Length < BtrfsConstants.ExtentItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: extent item too short ({b.Length})");

        var ei = new ExtentItem
        {
            Bytenr = key.ObjectId,
            IsSkinny = key.Type == BtrfsConstants.MetadataItemKey,
            Refs = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
        };
        int pos = BtrfsConstants.ExtentItemSize;
        if (ei.IsSkinny)
        {
            ei.Length = nodeSize;
            ei.TreeLevel = (byte)key.Offset;
        }
        else
        {
            ei.Length = key.Offset;
            if ((ei.Flags & BtrfsConstants.ExtentFlagTreeBlock) != 0)
            {
                if (pos + BtrfsConstants.TreeBlockInfoSize > b.Length)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: non-skinny tree extent item missing tree_block_info");
                ei.HasTreeBlockInfo = true;
                ei.FirstKey = DiskKey.Parse(b.Slice(pos, 17));
                ei.TreeLevel = b[pos + 17];
                pos += BtrfsConstants.TreeBlockInfoSize;
            }
        }

        while (pos < b.Length)
        {
            byte refType = b[pos++];
            var r = new ExtentInlineRef { Type = refType };
            switch (refType)
            {
                case BtrfsConstants.ExtentOwnerRefKey:
                case BtrfsConstants.TreeBlockRefKey:
                case BtrfsConstants.SharedBlockRefKey:
                    if (pos + 8 > b.Length)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: truncated owner/tree/shared block inline ref");
                    r.Offset = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos, 8));
                    pos += 8;
                    break;
                case BtrfsConstants.ExtentDataRefKey:
                    if (pos + BtrfsConstants.ExtentDataRefSize > b.Length)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: truncated extent data inline ref");
                    r.DataRoot = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos, 8));
                    r.DataObjectId = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos + 8, 8));
                    r.DataOffset = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos + 16, 8));
                    r.DataCount = BinaryPrimitives.ReadUInt32LittleEndian(b.Slice(pos + 24, 4));
                    pos += BtrfsConstants.ExtentDataRefSize;
                    break;
                case BtrfsConstants.SharedDataRefKey:
                    if (pos + 12 > b.Length)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs: truncated shared data inline ref");
                    r.Offset = BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(pos, 8));
                    r.SharedCount = BinaryPrimitives.ReadUInt32LittleEndian(b.Slice(pos + 8, 4));
                    pos += 12;
                    break;
                default:
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: unknown extent inline ref type {refType}");
            }
            ei.InlineRefs.Add(r);
        }
        return ei;
    }

    public (DiskKey Key, byte[] Data) Marshal()
    {
        // Linux Btrfs inline extent refs: Type ASCENDING (176 < 178 < 182 < 184), SortOffset DESCENDING within same Type!
        InlineRefs.Sort((a, b) =>
        {
            int c = a.Type.CompareTo(b.Type);
            return c != 0 ? c : b.SortOffset.CompareTo(a.SortOffset);
        });

        int size = BtrfsConstants.ExtentItemSize;
        if (!IsSkinny && HasTreeBlockInfo)
            size += BtrfsConstants.TreeBlockInfoSize;
        foreach (var r in InlineRefs)
        {
            size++;
            size += r.Type switch
            {
                BtrfsConstants.ExtentOwnerRefKey or BtrfsConstants.TreeBlockRefKey or BtrfsConstants.SharedBlockRefKey => 8,
                BtrfsConstants.ExtentDataRefKey => BtrfsConstants.ExtentDataRefSize,
                BtrfsConstants.SharedDataRefKey => 12,
                _ => throw new BtrfsException(BtrfsErrorKind.Internal, $"Unknown inline ref type {r.Type}"),
            };
        }

        var buf = new byte[size];
        Span<byte> s = buf;
        BinaryPrimitives.WriteUInt64LittleEndian(s[0..8], Refs);
        BinaryPrimitives.WriteUInt64LittleEndian(s[8..16], Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(s[16..24], Flags);
        int pos = BtrfsConstants.ExtentItemSize;
        if (!IsSkinny && HasTreeBlockInfo)
        {
            FirstKey.WriteTo(s.Slice(pos, 17));
            s[pos + 17] = TreeLevel;
            pos += BtrfsConstants.TreeBlockInfoSize;
        }
        foreach (var r in InlineRefs)
        {
            s[pos++] = r.Type;
            switch (r.Type)
            {
                case BtrfsConstants.ExtentOwnerRefKey:
                case BtrfsConstants.TreeBlockRefKey:
                case BtrfsConstants.SharedBlockRefKey:
                    BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos, 8), r.Offset);
                    pos += 8;
                    break;
                case BtrfsConstants.ExtentDataRefKey:
                    BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos, 8), r.DataRoot);
                    BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos + 8, 8), r.DataObjectId);
                    BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos + 16, 8), r.DataOffset);
                    BinaryPrimitives.WriteUInt32LittleEndian(s.Slice(pos + 24, 4), r.DataCount);
                    pos += BtrfsConstants.ExtentDataRefSize;
                    break;
                case BtrfsConstants.SharedDataRefKey:
                    BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(pos, 8), r.Offset);
                    BinaryPrimitives.WriteUInt32LittleEndian(s.Slice(pos + 8, 4), r.SharedCount);
                    pos += 12;
                    break;
            }
        }

        DiskKey key = IsSkinny
            ? new DiskKey(Bytenr, BtrfsConstants.MetadataItemKey, TreeLevel)
            : new DiskKey(Bytenr, BtrfsConstants.ExtentItemKey, Length);
        return (key, buf);
    }
}

public readonly record struct FreeSpaceInfo(uint ExtentCount, uint Flags)
{
    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.FreeSpaceInfoSize];
        BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(0, 4), ExtentCount);
        BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(4, 4), Flags);
        return b;
    }
}

public sealed class DevExtent
{
    public ulong ChunkTree { get; set; }
    public ulong ChunkObjectId { get; set; }
    public ulong ChunkOffset { get; set; }
    public ulong Length { get; set; }
    public byte[] ChunkTreeUuid { get; set; } = new byte[16];

    public static DevExtent Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.DevExtentSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: dev_extent too short ({b.Length})");
        var de = new DevExtent
        {
            ChunkTree = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            ChunkObjectId = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            ChunkOffset = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
            Length = BinaryPrimitives.ReadUInt64LittleEndian(b[24..32]),
        };
        b[32..48].CopyTo(de.ChunkTreeUuid);
        return de;
    }

    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.DevExtentSize];
        Span<byte> s = b;
        BinaryPrimitives.WriteUInt64LittleEndian(s[0..8], ChunkTree);
        BinaryPrimitives.WriteUInt64LittleEndian(s[8..16], ChunkObjectId);
        BinaryPrimitives.WriteUInt64LittleEndian(s[16..24], ChunkOffset);
        BinaryPrimitives.WriteUInt64LittleEndian(s[24..32], Length);
        ChunkTreeUuid.AsSpan(0, 16).CopyTo(s[32..48]);
        return b;
    }
}

public readonly record struct RaidStride(ulong DevId, ulong Physical);

public sealed class StripeExtent
{
    public byte Encoding { get; set; }
    public bool IsLegacyEncoded { get; set; }
    public RaidStride[] Strides { get; set; } = [];

    /// <summary>
    /// Parses a RAID_STRIPE_KEY(230) item supporting Linux 6.12+/6.18 UAPI raw <c>strides[]</c> (16 * N bytes at offset 0)
    /// as well as read-only recognition of legacy experimental 6.7-6.11 8-byte-header items (8 + 16 * N bytes).
    /// </summary>
    public static StripeExtent Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length >= 16 && b.Length % 16 == 0)
        {
            int count = b.Length / 16;
            var strides = new RaidStride[count];
            for (int i = 0; i < count; i++)
            {
                int off = i * 16;
                strides[i] = new RaidStride(
                    BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(off, 8)),
                    BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(off + 8, 8)));
            }
            return new StripeExtent { Encoding = 0, IsLegacyEncoded = false, Strides = strides };
        }
        if (b.Length >= 24 && (b.Length - 8) % 16 == 0)
        {
            bool reservedZero = true;
            for (int z = 1; z < 8; z++)
            {
                if (b[z] != 0) { reservedZero = false; break; }
            }
            if (reservedZero)
            {
                byte enc = b[0];
                int count = (b.Length - 8) / 16;
                var strides = new RaidStride[count];
                for (int i = 0; i < count; i++)
                {
                    int off = 8 + i * 16;
                    strides[i] = new RaidStride(
                        BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(off, 8)),
                        BinaryPrimitives.ReadUInt64LittleEndian(b.Slice(off + 8, 8)));
                }
                return new StripeExtent { Encoding = enc, IsLegacyEncoded = true, Strides = strides };
            }
        }
        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid RAID_STRIPE_KEY item size {b.Length}");
    }

    /// <summary>
    /// Serializes according to Linux 6.18 UAPI (<c>struct btrfs_stripe_extent</c>): raw 16-byte <c>btrfs_raid_stride</c>
    /// elements starting at offset 0 (no 8-byte encoding prefix).
    /// </summary>
    public byte[] Marshal()
    {
        var b = new byte[Strides.Length * 16];
        Span<byte> s = b;
        for (int i = 0; i < Strides.Length; i++)
        {
            int off = i * 16;
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(off, 8), Strides[i].DevId);
            BinaryPrimitives.WriteUInt64LittleEndian(s.Slice(off + 8, 8), Strides[i].Physical);
        }
        return b;
    }
}

public sealed class QgroupStatusItem
{
    public ulong Version { get; set; } = BtrfsConstants.QgroupStatusVersion;
    public ulong Generation { get; set; }
    public ulong Flags { get; set; }
    public ulong Rescan { get; set; }
    public ulong EnableGen { get; set; }

    public static QgroupStatusItem Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < 32)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: qgroup_status_item too short ({b.Length})");
        return new QgroupStatusItem
        {
            Version = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
            Rescan = BinaryPrimitives.ReadUInt64LittleEndian(b[24..32]),
            EnableGen = b.Length >= 40 ? BinaryPrimitives.ReadUInt64LittleEndian(b[32..40]) : 0,
        };
    }

    public byte[] Marshal()
    {
        var b = new byte[40];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(0, 8), Version);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(8, 8), Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(16, 8), Flags);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(24, 8), Rescan);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(32, 8), EnableGen);
        return b;
    }
}

public sealed class QgroupInfoItem
{
    public ulong Generation { get; set; }
    public ulong Referenced { get; set; }
    public ulong ReferencedCompressed { get; set; }
    public ulong Exclusive { get; set; }
    public ulong ExclusiveCompressed { get; set; }

    public static QgroupInfoItem Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < 40)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: qgroup_info_item too short ({b.Length})");
        return new QgroupInfoItem
        {
            Generation = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            Referenced = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            ReferencedCompressed = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
            Exclusive = BinaryPrimitives.ReadUInt64LittleEndian(b[24..32]),
            ExclusiveCompressed = BinaryPrimitives.ReadUInt64LittleEndian(b[32..40]),
        };
    }

    public byte[] Marshal()
    {
        var b = new byte[40];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(0, 8), Generation);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(8, 8), Referenced);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(16, 8), ReferencedCompressed);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(24, 8), Exclusive);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(32, 8), ExclusiveCompressed);
        return b;
    }
}

public sealed class QgroupLimitItem
{
    public ulong Flags { get; set; }
    public ulong MaxReferenced { get; set; }
    public ulong MaxExclusive { get; set; }
    public ulong RsvReferenced { get; set; }
    public ulong RsvExclusive { get; set; }

    public static QgroupLimitItem Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < 40)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: qgroup_limit_item too short ({b.Length})");
        return new QgroupLimitItem
        {
            Flags = BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]),
            MaxReferenced = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
            MaxExclusive = BinaryPrimitives.ReadUInt64LittleEndian(b[16..24]),
            RsvReferenced = BinaryPrimitives.ReadUInt64LittleEndian(b[24..32]),
            RsvExclusive = BinaryPrimitives.ReadUInt64LittleEndian(b[32..40]),
        };
    }

    public byte[] Marshal()
    {
        var b = new byte[40];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(0, 8), Flags);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(8, 8), MaxReferenced);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(16, 8), MaxExclusive);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(24, 8), RsvReferenced);
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(32, 8), RsvExclusive);
        return b;
    }
}

public readonly record struct BtrfsVerityDescHeader(ulong Size, byte Encryption)
{
    public static BtrfsVerityDescHeader Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.BtrfsVerityDescItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: verity descriptor header too short ({b.Length})");
        return new BtrfsVerityDescHeader(BinaryPrimitives.ReadUInt64LittleEndian(b[0..8]), b[24]);
    }

    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.BtrfsVerityDescItemSize];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(0, 8), Size);
        b[24] = Encryption;
        return b;
    }
}

public sealed class FsVerityDescriptor
{
    public byte Version { get; set; } = 1;
    public byte HashAlgorithm { get; set; } = BtrfsConstants.FsVerityHashAlgSha256;
    public byte LogBlockSize { get; set; } = 12; // 4096
    public byte SaltSize { get; set; }
    public ulong DataSize { get; set; }
    public byte[] RootHash { get; set; } = new byte[64];
    public byte[] Salt { get; set; } = new byte[32];

    public static FsVerityDescriptor Parse(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.FsVerityDescriptorSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fsverity_descriptor too short ({b.Length})");
        var d = new FsVerityDescriptor
        {
            Version = b[0],
            HashAlgorithm = b[1],
            LogBlockSize = b[2],
            SaltSize = b[3],
            DataSize = BinaryPrimitives.ReadUInt64LittleEndian(b[8..16]),
        };
        b.Slice(16, 64).CopyTo(d.RootHash);
        b.Slice(80, 32).CopyTo(d.Salt);
        return d;
    }

    public byte[] Marshal()
    {
        var b = new byte[BtrfsConstants.FsVerityDescriptorSize];
        b[0] = Version;
        b[1] = HashAlgorithm;
        b[2] = LogBlockSize;
        b[3] = SaltSize;
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(8, 8), DataSize);
        RootHash.AsSpan(0, 64).CopyTo(b.AsSpan(16, 64));
        Salt.AsSpan(0, 32).CopyTo(b.AsSpan(80, 32));
        return b;
    }
}

public static class BtrfsFormatting
{
    public static string FormatUuid(ReadOnlySpan<byte> u)
    {
        if (u.Length < 16) return string.Empty;
        return $"{Convert.ToHexStringLower(u[0..4])}-{Convert.ToHexStringLower(u[4..6])}-{Convert.ToHexStringLower(u[6..8])}-{Convert.ToHexStringLower(u[8..10])}-{Convert.ToHexStringLower(u[10..16])}";
    }

    public static string BlockGroupFlagsString(ulong flags)
    {
        var parts = new List<string>(3);
        if ((flags & BtrfsConstants.BlockGroupData) != 0) parts.Add("DATA");
        if ((flags & BtrfsConstants.BlockGroupMetadata) != 0) parts.Add("METADATA");
        if ((flags & BtrfsConstants.BlockGroupSystem) != 0) parts.Add("SYSTEM");
        ulong profile = flags & BtrfsConstants.BlockGroupProfileMask;
        parts.Add(profile switch
        {
            0 => "SINGLE",
            BtrfsConstants.BlockGroupDup => "DUP",
            BtrfsConstants.BlockGroupRaid0 => "RAID0",
            BtrfsConstants.BlockGroupRaid1 => "RAID1",
            BtrfsConstants.BlockGroupRaid10 => "RAID10",
            BtrfsConstants.BlockGroupRaid5 => "RAID5",
            BtrfsConstants.BlockGroupRaid6 => "RAID6",
            BtrfsConstants.BlockGroupRaid1C3 => "RAID1C3",
            BtrfsConstants.BlockGroupRaid1C4 => "RAID1C4",
            _ => $"PROFILE(0x{profile:x})",
        });
        return string.Join('|', parts);
    }
}
