using System.Buffers;
using System.Buffers.Binary;
using System.Text;

namespace BtrfsWin.Core.Btrfs;

public sealed class SendOptions
{
    public string? ParentSubvolPath { get; init; }
    public int ProtocolVersion { get; init; } = 1;
    public bool CompressedData { get; init; }
}

public sealed class SendReport
{
    public int CommandsWritten { get; set; }
    public long BytesWritten { get; set; }
    public int EncodedWrites { get; set; }
    public int ClonesEmitted { get; set; }
}

public sealed class ReceiveReport
{
    public ulong SubvolId { get; set; }
    public string SubvolPath { get; set; } = string.Empty;
    public int CommandsProcessed { get; set; }
    public int EncodedWritesApplied { get; set; }
    public int ClonesApplied { get; set; }
}

public sealed partial class BtrfsFileSystem
{
    private static ReadOnlySpan<byte> SendStreamMagic => "btrfs-stream\0"u8;

    // Btrfs send stream command IDs (linux fs/btrfs/send.h)
    private const ushort SendCmdSubvol = 1;
    private const ushort SendCmdSnapshot = 2;
    private const ushort SendCmdMkfile = 3;
    private const ushort SendCmdMkdir = 4;
    private const ushort SendCmdMknod = 5;
    private const ushort SendCmdMkfifo = 6;
    private const ushort SendCmdMksock = 7;
    private const ushort SendCmdSymlink = 8;
    private const ushort SendCmdRename = 9;
    private const ushort SendCmdLink = 10;
    private const ushort SendCmdUnlink = 11;
    private const ushort SendCmdRmdir = 12;
    private const ushort SendCmdSetXattr = 13;
    private const ushort SendCmdRemoveXattr = 14;
    private const ushort SendCmdWrite = 15;
    private const ushort SendCmdClone = 16;
    private const ushort SendCmdTruncate = 17;
    private const ushort SendCmdChmod = 18;
    private const ushort SendCmdChown = 19;
    private const ushort SendCmdUtimes = 20;
    private const ushort SendCmdEnd = 21;
    private const ushort SendCmdUpdateExtent = 22;
    private const ushort SendCmdFallocate = 23;
    private const ushort SendCmdFileAttr = 24;
    private const ushort SendCmdEncodedWrite = 25;
    private const ushort SendCmdEnableVerity = 26;

    // Btrfs send stream attribute IDs (linux fs/btrfs/send.h)
    private const ushort SendAttrUuid = 1;
    private const ushort SendAttrCTransId = 2;
    private const ushort SendAttrIno = 3;
    private const ushort SendAttrSize = 4;
    private const ushort SendAttrMode = 5;
    private const ushort SendAttrUid = 6;
    private const ushort SendAttrGid = 7;
    private const ushort SendAttrRDev = 8;
    private const ushort SendAttrCTime = 9;
    private const ushort SendAttrMTime = 10;
    private const ushort SendAttrATime = 11;
    private const ushort SendAttrOTime = 12;
    private const ushort SendAttrXattrName = 13;
    private const ushort SendAttrXattrData = 14;
    private const ushort SendAttrPath = 15;
    private const ushort SendAttrPathTo = 16;
    private const ushort SendAttrPathLink = 17;
    private const ushort SendAttrFileOffset = 18;
    private const ushort SendAttrData = 19;
    private const ushort SendAttrCloneUuid = 20;
    private const ushort SendAttrCloneCTransId = 21;
    private const ushort SendAttrClonePath = 22;
    private const ushort SendAttrCloneOffset = 23;
    private const ushort SendAttrCloneLen = 24;
    private const ushort SendAttrFallocateMode = 25;
    private const ushort SendAttrFileAttr = 26;
    private const ushort SendAttrUnencodedFileLen = 27;
    private const ushort SendAttrUnencodedLen = 28;
    private const ushort SendAttrUnencodedOffset = 29;
    private const ushort SendAttrCompression = 30;
    private const ushort SendAttrEncryption = 31;

    // BTRFS_ENCODED_IO_COMPRESSION_* (linux/btrfs.h - NOTE: differs from FileExtent.Compression!)
    private const uint EncodedCompNone = 0;
    private const uint EncodedCompZlib = 1;
    private const uint EncodedCompZstd = 2;
    private const uint EncodedCompLzo4K = 3;
    private const uint EncodedCompLzo8K = 4;
    private const uint EncodedCompLzo16K = 5;
    private const uint EncodedCompLzo32K = 6;
    private const uint EncodedCompLzo64K = 7;

    private sealed class SendSnapshotEntry
    {
        public required string RelPath { get; init; }
        public required ulong Ino { get; init; }
        public required InodeItem Inode { get; init; }
        public required byte FileType { get; init; }
        public string? SymlinkTarget { get; init; }
        public required Dictionary<string, byte[]> Xattrs { get; init; }
        public required List<FileExtent> Extents { get; init; }
    }

    // --- Btrfs Send (v1 & v2, Full, Incremental -p, Compressed ENCODED_WRITE, CLONE) ---

    public SendReport Send(string subvolPath, Stream output, SendOptions? options = null)
    {
        var opts = options ?? new SendOptions();
        int proto = opts.CompressedData ? Math.Max(2, opts.ProtocolVersion) : opts.ProtocolVersion;
        if (proto is not (1 or 2))
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs send: unsupported protocol version {proto} (expected 1 or 2)");

        if (!ReadOnly)
            Flush();

        var snap = CurrentSnapshot();
        var (srcId, srcRi, srcName) = ResolveSubvolRootForSend(snap, subvolPath);
        if ((srcRi.Flags & BtrfsConstants.RootSubvolReadOnly) == 0)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs send: subvolume '{subvolPath}' must be read-only");

        ulong parentId = 0;
        RootItem? parentRi = null;
        if (!string.IsNullOrWhiteSpace(opts.ParentSubvolPath))
        {
            var (pid, pri, _) = ResolveSubvolRootForSend(snap, opts.ParentSubvolPath);
            if ((pri.Flags & BtrfsConstants.RootSubvolReadOnly) == 0)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs send: parent subvolume '{opts.ParentSubvolPath}' must be read-only");
            parentId = pid;
            parentRi = pri;
        }

        var writer = new SendStreamWriter(output, proto);
        writer.WriteHeader();

        var report = new SendReport();
        var srcTree = CollectSubvolSnapshot(snap, srcId, srcRi);
        Dictionary<string, SendSnapshotEntry>? parentTree = parentRi is not null
            ? CollectSubvolSnapshot(snap, parentId, parentRi)
            : null;

        ulong srcCTransId = srcRi.IsV2 && srcRi.CTransId != 0 ? srcRi.CTransId : srcRi.Generation;
        byte[] srcUuid = srcRi.IsV2 ? srcRi.Uuid : new byte[16];

        if (parentRi is null)
        {
            writer.BeginCmd(SendCmdSubvol);
            writer.AddString(SendAttrPath, srcName);
            writer.AddBytes(SendAttrUuid, srcUuid);
            writer.AddU64(SendAttrCTransId, srcCTransId);
            writer.EndCmd(report);
        }
        else
        {
            ulong pCTransId = parentRi.IsV2 && parentRi.CTransId != 0 ? parentRi.CTransId : parentRi.Generation;
            byte[] pUuid = parentRi.IsV2 ? parentRi.Uuid : new byte[16];
            writer.BeginCmd(SendCmdSnapshot);
            writer.AddString(SendAttrPath, srcName);
            writer.AddBytes(SendAttrUuid, srcUuid);
            writer.AddU64(SendAttrCTransId, srcCTransId);
            writer.AddBytes(SendAttrCloneUuid, pUuid);
            writer.AddU64(SendAttrCloneCTransId, pCTransId);
            writer.EndCmd(report);
        }

        // Track emitted physical extents for intra-subvol / parent-subvol CLONE optimization.
        var cloneSources = new Dictionary<(ulong DiskBytenr, ulong DiskNumBytes), (byte[] CloneUuid, ulong CloneCTransId, string RelPath, ulong FileOff, ulong ExtOff, ulong NumBytes)>();
        if (parentTree is not null && parentRi is not null)
        {
            byte[] pUuid = parentRi.IsV2 ? parentRi.Uuid : new byte[16];
            ulong pCTransId = parentRi.IsV2 && parentRi.CTransId != 0 ? parentRi.CTransId : parentRi.Generation;
            foreach (var pe in parentTree.Values)
            {
                if (!pe.Inode.IsRegular) continue;
                foreach (var fe in pe.Extents)
                {
                    if (fe.Type == BtrfsConstants.FileExtentReg && fe.DiskBytenr != 0)
                        cloneSources.TryAdd((fe.DiskBytenr, fe.DiskNumBytes), (pUuid, pCTransId, pe.RelPath, fe.FileOffset, fe.Offset, fe.NumBytes));
                }
            }
        }

        // Incremental deletions first: remove files/symlinks, then directories bottom-up.
        if (parentTree is not null)
        {
            var removedNonDirs = parentTree.Values
                .Where(e => e.RelPath.Length > 0 && !e.Inode.IsDir &&
                            (!srcTree.TryGetValue(e.RelPath, out var se) || se.FileType != e.FileType))
                .OrderBy(e => e.RelPath, StringComparer.Ordinal)
                .ToList();
            foreach (var rem in removedNonDirs)
            {
                writer.BeginCmd(SendCmdUnlink);
                writer.AddString(SendAttrPath, rem.RelPath);
                writer.EndCmd(report);
            }

            var removedDirs = parentTree.Values
                .Where(e => e.RelPath.Length > 0 && e.Inode.IsDir &&
                            (!srcTree.TryGetValue(e.RelPath, out var se) || !se.Inode.IsDir))
                .OrderByDescending(e => e.RelPath.Count(c => c == '/'))
                .ThenByDescending(e => e.RelPath, StringComparer.Ordinal)
                .ToList();
            foreach (var rem in removedDirs)
            {
                writer.BeginCmd(SendCmdRmdir);
                writer.AddString(SendAttrPath, rem.RelPath);
                writer.EndCmd(report);
            }
        }

        // Root directory metadata.
        var srcRootEntry = srcTree[string.Empty];
        var parentRootEntry = parentTree?.GetValueOrDefault(string.Empty);
        if (parentRootEntry is null)
        {
            EmitChownChmod(writer, string.Empty, srcRootEntry.Inode, report);
            EmitXattrDiff(writer, string.Empty, null, srcRootEntry.Xattrs, report);
        }
        else
        {
            EmitXattrDiff(writer, string.Empty, parentRootEntry.Xattrs, srcRootEntry.Xattrs, report);
            if (parentRootEntry.Inode.Uid != srcRootEntry.Inode.Uid || parentRootEntry.Inode.Gid != srcRootEntry.Inode.Gid)
                EmitChown(writer, string.Empty, srcRootEntry.Inode, report);
            if ((parentRootEntry.Inode.Mode & 0x0FFF) != (srcRootEntry.Inode.Mode & 0x0FFF))
                EmitChmod(writer, string.Empty, srcRootEntry.Inode, report);
        }

        // Directories top-down.
        var dirs = srcTree.Values
            .Where(e => e.RelPath.Length > 0 && e.Inode.IsDir)
            .OrderBy(e => e.RelPath.Count(c => c == '/'))
            .ThenBy(e => e.RelPath, StringComparer.Ordinal)
            .ToList();
        foreach (var d in dirs)
        {
            SendSnapshotEntry? prev = parentTree is not null && parentTree.TryGetValue(d.RelPath, out var pd) && pd.Inode.IsDir ? pd : null;
            if (prev is null)
            {
                writer.BeginCmd(SendCmdMkdir);
                writer.AddString(SendAttrPath, d.RelPath);
                writer.AddU64(SendAttrIno, d.Ino);
                writer.EndCmd(report);
                EmitChownChmod(writer, d.RelPath, d.Inode, report);
                EmitXattrDiff(writer, d.RelPath, null, d.Xattrs, report);
            }
            else
            {
                EmitXattrDiff(writer, d.RelPath, prev.Xattrs, d.Xattrs, report);
                if (prev.Inode.Uid != d.Inode.Uid || prev.Inode.Gid != d.Inode.Gid)
                    EmitChown(writer, d.RelPath, d.Inode, report);
                if ((prev.Inode.Mode & 0x0FFF) != (d.Inode.Mode & 0x0FFF))
                    EmitChmod(writer, d.RelPath, d.Inode, report);
            }
        }

        // Non-directory entries (regular files, hard links, symlinks).
        var emittedInoPrimaryPath = new Dictionary<ulong, string>();
        if (parentTree is not null)
        {
            foreach (var pe in parentTree.Values)
            {
                if (!pe.Inode.IsDir && srcTree.TryGetValue(pe.RelPath, out var se) && se.Ino == pe.Ino && se.FileType == pe.FileType)
                    emittedInoPrimaryPath.TryAdd(se.Ino, se.RelPath);
            }
        }

        var files = srcTree.Values
            .Where(e => e.RelPath.Length > 0 && !e.Inode.IsDir)
            .OrderBy(e => e.RelPath, StringComparer.Ordinal)
            .ToList();

        foreach (var f in files)
        {
            SendSnapshotEntry? prev = parentTree is not null && parentTree.TryGetValue(f.RelPath, out var pf) && pf.FileType == f.FileType ? pf : null;

            if (f.Inode.IsSymlink)
            {
                if (prev is null || prev.SymlinkTarget != f.SymlinkTarget)
                {
                    if (prev is not null)
                    {
                        writer.BeginCmd(SendCmdUnlink);
                        writer.AddString(SendAttrPath, f.RelPath);
                        writer.EndCmd(report);
                    }
                    writer.BeginCmd(SendCmdSymlink);
                    writer.AddString(SendAttrPath, f.RelPath);
                    writer.AddU64(SendAttrIno, f.Ino);
                    writer.AddString(SendAttrPathLink, f.SymlinkTarget ?? string.Empty);
                    writer.EndCmd(report);
                    EmitChown(writer, f.RelPath, f.Inode, report);
                }
                EmitXattrDiff(writer, f.RelPath, prev?.Xattrs, f.Xattrs, report);
                EmitUtimes(writer, f.RelPath, f.Inode, report);
                continue;
            }

            // Hard link to an already-emitted inode in this subvolume!
            if (prev is null && emittedInoPrimaryPath.TryGetValue(f.Ino, out string? existingTarget))
            {
                writer.BeginCmd(SendCmdLink);
                writer.AddString(SendAttrPath, f.RelPath);
                writer.AddString(SendAttrPathLink, existingTarget);
                writer.EndCmd(report);
                continue;
            }

            bool needContent = prev is null || !AreFileContentsIdentical(prev, f);
            if (prev is null)
            {
                writer.BeginCmd(SendCmdMkfile);
                writer.AddString(SendAttrPath, f.RelPath);
                writer.AddU64(SendAttrIno, f.Ino);
                writer.EndCmd(report);
            }

            if (needContent)
            {
                EmitFileData(snap, writer, srcId, srcUuid, srcCTransId, f, proto, opts.CompressedData, cloneSources, report);
                writer.BeginCmd(SendCmdTruncate);
                writer.AddString(SendAttrPath, f.RelPath);
                writer.AddU64(SendAttrSize, f.Inode.Size);
                writer.EndCmd(report);
            }

            emittedInoPrimaryPath.TryAdd(f.Ino, f.RelPath);

            EmitXattrDiff(writer, f.RelPath, prev?.Xattrs, f.Xattrs, report);
            if (prev is null || prev.Inode.Uid != f.Inode.Uid || prev.Inode.Gid != f.Inode.Gid)
                EmitChown(writer, f.RelPath, f.Inode, report);
            if (prev is null || (prev.Inode.Mode & 0x0FFF) != (f.Inode.Mode & 0x0FFF))
                EmitChmod(writer, f.RelPath, f.Inode, report);
            EmitUtimes(writer, f.RelPath, f.Inode, report);
        }

        // Finalize directory timestamps bottom-up (including root directory "").
        for (int i = dirs.Count - 1; i >= 0; i--)
            EmitUtimes(writer, dirs[i].RelPath, dirs[i].Inode, report);
        EmitUtimes(writer, string.Empty, srcRootEntry.Inode, report);

        writer.BeginCmd(SendCmdEnd);
        writer.EndCmd(report);
        output.Flush();
        report.BytesWritten = writer.TotalBytesWritten;
        return report;
    }

    private void EmitFileData(
        FsSnapshot snap,
        SendStreamWriter writer,
        ulong srcSubvolId,
        byte[] srcUuid,
        ulong srcCTransId,
        SendSnapshotEntry entry,
        int proto,
        bool allowCompressed,
        Dictionary<(ulong, ulong), (byte[] CloneUuid, ulong CloneCTransId, string RelPath, ulong FileOff, ulong ExtOff, ulong NumBytes)> cloneSources,
        SendReport report)
    {
        ulong sectorSize = snap.Sb.SectorSize;
        ulong fileSize = entry.Inode.Size;
        if (fileSize == 0)
            return;

        bool verifyCsum = (entry.Inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;

        foreach (var fe in entry.Extents)
        {
            if (fe.FileOffset >= fileSize)
                break;

            if (fe.Type == BtrfsConstants.FileExtentInline)
            {
                byte[] plain = fe.Compression != BtrfsConstants.CompressNone
                    ? Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)sectorSize)
                    : fe.InlineData;
                int valid = (int)Math.Min((ulong)plain.Length, fileSize - fe.FileOffset);
                if (valid > 0)
                    EmitPlainWriteChunks(writer, entry.RelPath, fe.FileOffset, plain.AsSpan(0, valid), report);
                continue;
            }

            if (fe.Type != BtrfsConstants.FileExtentReg || fe.DiskBytenr == 0)
                continue; // Hole or prealloc (zeros; trailing TRUNCATE sets exact size)

            ulong validInFile = Math.Min(fe.NumBytes, fileSize - fe.FileOffset);

            // 1. Try zero-copy CLONE from an already-emitted or parent-subvolume extent!
            if (cloneSources.TryGetValue((fe.DiskBytenr, fe.DiskNumBytes), out var cs) &&
                cs.ExtOff <= fe.Offset &&
                (fe.Offset - cs.ExtOff) + fe.NumBytes <= cs.NumBytes &&
                fe.FileOffset % sectorSize == 0 &&
                (cs.FileOff + (fe.Offset - cs.ExtOff)) % sectorSize == 0)
            {
                ulong cloneSrcOff = cs.FileOff + (fe.Offset - cs.ExtOff);
                // Linux btrfs receive CLONE requires aligned length (or exact EOF)
                ulong cloneLen = (fe.FileOffset + validInFile == fileSize) ? validInFile : fe.NumBytes;
                writer.BeginCmd(SendCmdClone);
                writer.AddU64(SendAttrFileOffset, fe.FileOffset);
                writer.AddU64(SendAttrCloneLen, cloneLen);
                writer.AddString(SendAttrPath, entry.RelPath);
                writer.AddBytes(SendAttrCloneUuid, cs.CloneUuid);
                writer.AddU64(SendAttrCloneCTransId, cs.CloneCTransId);
                writer.AddString(SendAttrClonePath, cs.RelPath);
                writer.AddU64(SendAttrCloneOffset, cloneSrcOff);
                writer.EndCmd(report);
                report.ClonesEmitted++;
                continue;
            }

            // 2. Try v2 ENCODED_WRITE for compressed extents!
            if (proto >= 2 && allowCompressed && fe.Compression != BtrfsConstants.CompressNone)
            {
                uint encComp = MapBtrfsCompToEncoded(fe.Compression, (int)sectorSize);
                if (encComp != EncodedCompNone)
                {
                    int diskLen = checked((int)fe.DiskNumBytes);
                    byte[] rawDisk = ArrayPool<byte>.Shared.Rent(diskLen);
                    try
                    {
                        Span<byte> rawSpan = rawDisk.AsSpan(0, diskLen);
                        ReadExtentVerifiedSnap(snap, fe.DiskBytenr, rawSpan, verifyCsum);

                        writer.BeginCmd(SendCmdEncodedWrite);
                        writer.AddString(SendAttrPath, entry.RelPath);
                        writer.AddU64(SendAttrFileOffset, fe.FileOffset);
                        writer.AddU64(SendAttrUnencodedFileLen, validInFile);
                        writer.AddU64(SendAttrUnencodedLen, fe.RamBytes);
                        writer.AddU64(SendAttrUnencodedOffset, fe.Offset);
                        writer.AddU32(SendAttrCompression, encComp);
                        writer.AddU32(SendAttrEncryption, 0);
                        writer.AddData(rawSpan); // MUST be last attribute for v2!
                        writer.EndCmd(report);
                        report.EncodedWrites++;

                        cloneSources.TryAdd((fe.DiskBytenr, fe.DiskNumBytes), (srcUuid, srcCTransId, entry.RelPath, fe.FileOffset, fe.Offset, fe.NumBytes));
                        continue;
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(rawDisk);
                    }
                }
            }

            // 3. Regular uncompressed WRITE in <= 48 KiB chunks (safe for v1 u16 attribute length).
            int lenInt = checked((int)validInFile);
            byte[] plainBuf = ArrayPool<byte>.Shared.Rent(lenInt);
            try
            {
                Span<byte> plainSpan = plainBuf.AsSpan(0, lenInt);
                ReadInodeDataFastSnap(snap, srcSubvolId, entry.Ino, entry.Inode.Size, entry.Inode.Flags, plainSpan, fe.FileOffset, out _);
                EmitPlainWriteChunks(writer, entry.RelPath, fe.FileOffset, plainSpan, report);
                cloneSources.TryAdd((fe.DiskBytenr, fe.DiskNumBytes), (srcUuid, srcCTransId, entry.RelPath, fe.FileOffset, fe.Offset, fe.NumBytes));
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(plainBuf);
            }
        }
    }

    private static void EmitPlainWriteChunks(SendStreamWriter writer, string relPath, ulong startOff, ReadOnlySpan<byte> data, SendReport report)
    {
        const int maxChunk = 48 * 1024;
        for (int pos = 0; pos < data.Length; pos += maxChunk)
        {
            int n = Math.Min(maxChunk, data.Length - pos);
            ReadOnlySpan<byte> slice = data.Slice(pos, n);
            if (CpuCapabilities.IsAllZero(slice))
                continue;
            writer.BeginCmd(SendCmdWrite);
            writer.AddString(SendAttrPath, relPath);
            writer.AddU64(SendAttrFileOffset, startOff + (ulong)pos);
            writer.AddData(slice);
            writer.EndCmd(report);
        }
    }

    // --- Btrfs Receive (v1 & v2, Full, Incremental, ENCODED_WRITE direct compressed write, CLONE, received_uuid) ---

    private static string ValidateReceiveSingleName(string rawName)
    {
        if (string.IsNullOrEmpty(rawName) || rawName.Contains('\0') ||
            rawName.Contains('/') || rawName.Contains('\\') ||
            rawName == "." || rawName == "..")
        {
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs receive: invalid subvolume name '{rawName}'");
        }
        return rawName;
    }

    private static string ValidateReceiveRelPath(string rawRel, bool allowRoot)
    {
        if (rawRel is null || rawRel.Contains('\0'))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs receive: null byte in stream path");
        if (rawRel.Length == 0)
        {
            if (allowRoot) return "/";
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs receive: empty stream path");
        }
        if (rawRel.StartsWith('/') || rawRel.EndsWith('/'))
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs receive: stream path must be strictly relative: '{rawRel}'");

        string[] parts = rawRel.Split('/');
        foreach (string seg in parts)
        {
            if (seg.Length == 0 || seg == "." || seg == "..")
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs receive: invalid path component '{seg}' in '{rawRel}'");
        }
        return "/" + rawRel;
    }

    private void EnsurePathStaysInSubvol(ulong recvSubvolId, string relPath)
    {
        if (relPath == "/")
            return;
        string[] parts = relPath.TrimStart('/').Split('/');
        // Verify every ancestor directory resolves inside recvSubvolId and is not a symlink/nested subvolume.
        string cur = string.Empty;
        for (int i = 0; i < parts.Length - 1; i++)
        {
            cur = cur + "/" + parts[i];
            var st = StatInSubvol(recvSubvolId, cur);
            if (st.SubvolId != recvSubvolId || !st.IsDir)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs receive: path '{relPath}' escapes receive subvolume {recvSubvolId}");
        }
    }

    private ulong? FindSubvolIdByUuid(byte[] targetUuid)
    {
        foreach (var sv in ListSubvolumes())
        {
            if (sv.Uuid.AsSpan().SequenceEqual(targetUuid))
                return sv.Id;
        }
        var snap = CurrentSnapshot();
        foreach (var (id, ri) in snap.Subvols)
        {
            if (ri.IsV2 && ri.ReceivedUuid.AsSpan().SequenceEqual(targetUuid))
                return id;
        }
        return null;
    }

    public ReceiveReport Receive(string targetDirPath, Stream input)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs receive: filesystem is read-only");
        Flush();

        Span<byte> hdr = stackalloc byte[17];
        ReadExact(input, hdr);
        if (!hdr[..13].SequenceEqual(SendStreamMagic))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: invalid stream magic (expected btrfs-stream\\0)");
        uint version = BinaryPrimitives.ReadUInt32LittleEndian(hdr[13..17]);
        if (version is not (1u or 2u))
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs receive: unsupported stream version {version}");

        var targetParts = SplitPath(targetDirPath);
        string normTarget = targetParts.Length == 0 ? "/" : "/" + string.Join('/', targetParts);

        var report = new ReceiveReport();
        ulong recvSubvolId = 0;
        string finalSubvolPath = string.Empty;
        string stagingSubvolPath = string.Empty;
        byte[] recvStreamUuid = new byte[16];
        ulong recvStreamCTransId = 0;
        bool published = false;

        string RequireConfinedPath(string rawRel, bool allowRoot = false)
        {
            if (recvSubvolId == 0)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: received filesystem command before SUBVOL/SNAPSHOT header");
            string rel = ValidateReceiveRelPath(rawRel, allowRoot);
            EnsurePathStaysInSubvol(recvSubvolId, rel);
            return rel;
        }

        try
        {
            Span<byte> cmdHdr = stackalloc byte[10];
            bool sawEnd = false;

            while (true)
            {
                int got = ReadUpToExact(input, cmdHdr);
                if (got == 0)
                    break;
                if (got < 10)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: truncated command header");

                uint cmdLen = BinaryPrimitives.ReadUInt32LittleEndian(cmdHdr[0..4]);
                ushort cmdType = BinaryPrimitives.ReadUInt16LittleEndian(cmdHdr[4..6]);
                uint wantCrc = BinaryPrimitives.ReadUInt32LittleEndian(cmdHdr[6..10]);
                if (cmdLen > 16u * 1024 * 1024)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs receive: command frame length {cmdLen} exceeds 16 MiB safety limit");

                byte[] frame = ArrayPool<byte>.Shared.Rent(10 + checked((int)cmdLen));
                try
                {
                    cmdHdr.CopyTo(frame.AsSpan(0, 10));
                    BinaryPrimitives.WriteUInt32LittleEndian(frame.AsSpan(6, 4), 0u);
                    if (cmdLen > 0)
                        ReadExact(input, frame.AsSpan(10, (int)cmdLen));

                    uint gotCrc = Checksums.Crc32cUpdateRaw(0u, frame.AsSpan(0, 10 + (int)cmdLen));
                    if (gotCrc != wantCrc)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs receive: command {cmdType} CRC32C mismatch (got 0x{gotCrc:x8} want 0x{wantCrc:x8})");

                    var attrs = ParseStreamAttrs(frame.AsSpan(10, (int)cmdLen), version, cmdType);
                    report.CommandsProcessed++;

                    if (cmdType == SendCmdEnd)
                    {
                        sawEnd = true;
                        break;
                    }

                    switch (cmdType)
                    {
                        case SendCmdSubvol:
                        {
                            if (recvSubvolId != 0)
                                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: duplicate SUBVOL/SNAPSHOT header in stream");
                            string name = ValidateReceiveSingleName(attrs.GetString(SendAttrPath));
                            recvStreamUuid = attrs.GetBytes(SendAttrUuid);
                            if (recvStreamUuid.Length != 16)
                                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: invalid SUBVOL UUID length");
                            recvStreamCTransId = attrs.GetU64(SendAttrCTransId);

                            finalSubvolPath = (normTarget == "/" ? "" : normTarget) + "/" + name;
                            // Fail fast if final target already exists before creating staging subvolume.
                            try { _ = Stat(finalSubvolPath); throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs receive: destination already exists: {finalSubvolPath}"); }
                            catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NotFound) { }

                            stagingSubvolPath = (normTarget == "/" ? "" : normTarget) + "/.btrfs-recv-tmp-" + Guid.NewGuid().ToString("N")[..12];
                            var sv = CreateSubvolume(stagingSubvolPath);
                            recvSubvolId = sv.Id;
                            break;
                        }
                        case SendCmdSnapshot:
                        {
                            if (recvSubvolId != 0)
                                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: duplicate SUBVOL/SNAPSHOT header in stream");
                            string name = ValidateReceiveSingleName(attrs.GetString(SendAttrPath));
                            recvStreamUuid = attrs.GetBytes(SendAttrUuid);
                            if (recvStreamUuid.Length != 16)
                                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: invalid SNAPSHOT UUID length");
                            recvStreamCTransId = attrs.GetU64(SendAttrCTransId);
                            byte[] parentUuid = attrs.GetBytes(SendAttrCloneUuid);
                            string parentSvPath = FindSubvolPathByUuid(parentUuid)
                                ?? throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs receive: parent subvolume UUID {BtrfsFormatting.FormatUuid(parentUuid)} not found");

                            finalSubvolPath = (normTarget == "/" ? "" : normTarget) + "/" + name;
                            try { _ = Stat(finalSubvolPath); throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs receive: destination already exists: {finalSubvolPath}"); }
                            catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.NotFound) { }

                            stagingSubvolPath = (normTarget == "/" ? "" : normTarget) + "/.btrfs-recv-tmp-" + Guid.NewGuid().ToString("N")[..12];
                            var sv = CreateSnapshot(parentSvPath, stagingSubvolPath, readOnly: false);
                            recvSubvolId = sv.Id;
                            break;
                        }
                        case SendCmdMkfile:
                        {
                            CreateFileInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath)), 0x1A4);
                            break;
                        }
                        case SendCmdMkdir:
                        {
                            MkdirInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath)), 0x1ED);
                            break;
                        }
                        case SendCmdSymlink:
                        {
                            // Symlink target (SendAttrPathLink) is arbitrary POSIX text; link path (SendAttrPath) MUST stay confined!
                            SymlinkInSubvol(recvSubvolId, attrs.GetString(SendAttrPathLink), RequireConfinedPath(attrs.GetString(SendAttrPath)));
                            break;
                        }
                        case SendCmdRename:
                        {
                            RenameInSubvol(
                                recvSubvolId,
                                RequireConfinedPath(attrs.GetString(SendAttrPath)),
                                RequireConfinedPath(attrs.GetString(SendAttrPathTo)));
                            break;
                        }
                        case SendCmdLink:
                        {
                            LinkInSubvol(
                                recvSubvolId,
                                RequireConfinedPath(attrs.GetString(SendAttrPathLink)),
                                RequireConfinedPath(attrs.GetString(SendAttrPath)));
                            break;
                        }
                        case SendCmdUnlink:
                        case SendCmdRmdir:
                        {
                            RemoveInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath)));
                            break;
                        }
                        case SendCmdSetXattr:
                        {
                            SetXattrInSubvol(
                                recvSubvolId,
                                RequireConfinedPath(attrs.GetString(SendAttrPath), allowRoot: true),
                                attrs.GetString(SendAttrXattrName),
                                attrs.GetBytes(SendAttrXattrData));
                            break;
                        }
                        case SendCmdRemoveXattr:
                        {
                            RemoveXattrInSubvol(
                                recvSubvolId,
                                RequireConfinedPath(attrs.GetString(SendAttrPath), allowRoot: true),
                                attrs.GetString(SendAttrXattrName));
                            break;
                        }
                        case SendCmdWrite:
                        {
                            string p = RequireConfinedPath(attrs.GetString(SendAttrPath));
                            ulong off = attrs.GetU64(SendAttrFileOffset);
                            byte[] data = attrs.GetBytes(SendAttrData);
                            if (data.Length > 0)
                                WriteAtInSubvol(recvSubvolId, p, data, checked((long)off));
                            break;
                        }
                        case SendCmdEncodedWrite:
                        {
                            string p = RequireConfinedPath(attrs.GetString(SendAttrPath));
                            ulong fileOff = attrs.GetU64(SendAttrFileOffset);
                            ulong unencFileLen = attrs.GetU64(SendAttrUnencodedFileLen);
                            ulong unencLen = attrs.GetU64(SendAttrUnencodedLen);
                            ulong unencOff = attrs.GetU64(SendAttrUnencodedOffset);
                            uint comp = attrs.GetU32(SendAttrCompression);
                            uint enc = attrs.Has(SendAttrEncryption) ? attrs.GetU32(SendAttrEncryption) : 0u;
                            byte[] encData = attrs.GetBytes(SendAttrData);
                            ApplyEncodedWriteInSubvol(recvSubvolId, p, fileOff, unencFileLen, unencLen, unencOff, comp, enc, encData);
                            report.EncodedWritesApplied++;
                            break;
                        }
                        case SendCmdClone:
                        {
                            string dstRel = RequireConfinedPath(attrs.GetString(SendAttrPath));
                            ulong dstOff = attrs.GetU64(SendAttrFileOffset);
                            ulong cloneLen = attrs.GetU64(SendAttrCloneLen);
                            ulong srcOff = attrs.GetU64(SendAttrCloneOffset);
                            string srcRel = ValidateReceiveRelPath(attrs.GetString(SendAttrClonePath), allowRoot: false);
                            byte[] cloneUuid = attrs.GetBytes(SendAttrCloneUuid);

                            ulong srcSubvolId = cloneUuid.AsSpan().SequenceEqual(recvStreamUuid)
                                ? recvSubvolId
                                : (FindSubvolIdByUuid(cloneUuid)
                                    ?? throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs receive: clone source UUID {BtrfsFormatting.FormatUuid(cloneUuid)} not found"));
                            EnsurePathStaysInSubvol(srcSubvolId, srcRel);
                            CloneRangeAcrossSubvols(srcSubvolId, srcRel, recvSubvolId, dstRel, srcOff, dstOff, cloneLen);
                            report.ClonesApplied++;
                            break;
                        }
                        case SendCmdTruncate:
                        {
                            TruncateInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath)), attrs.GetU64(SendAttrSize));
                            break;
                        }
                        case SendCmdChmod:
                        {
                            ChmodInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath), allowRoot: true), (uint)(attrs.GetU64(SendAttrMode) & 0x0FFF));
                            break;
                        }
                        case SendCmdChown:
                        {
                            SetOwnerInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath), allowRoot: true), (uint)attrs.GetU64(SendAttrUid), (uint)attrs.GetU64(SendAttrGid));
                            break;
                        }
                        case SendCmdUtimes:
                        {
                            DateTime? at = attrs.Has(SendAttrATime) ? Timespec.Parse(attrs.GetBytes(SendAttrATime)).ToDateTimeUtc() : null;
                            DateTime? mt = attrs.Has(SendAttrMTime) ? Timespec.Parse(attrs.GetBytes(SendAttrMTime)).ToDateTimeUtc() : null;
                            DateTime? ct = attrs.Has(SendAttrCTime) ? Timespec.Parse(attrs.GetBytes(SendAttrCTime)).ToDateTimeUtc() : null;
                            SetTimesInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath), allowRoot: true), at, mt, ct);
                            break;
                        }
                        case SendCmdFallocate:
                        {
                            string p = RequireConfinedPath(attrs.GetString(SendAttrPath));
                            ulong off = attrs.GetU64(SendAttrFileOffset);
                            ulong len = attrs.GetU64(SendAttrSize);
                            var fi = StatInSubvol(recvSubvolId, p);
                            if (len > ulong.MaxValue - off)
                                throw new BtrfsException(BtrfsErrorKind.InvalidPath, "btrfs receive: fallocate range overflow");
                            if (off + len > fi.Size)
                                TruncateInSubvol(recvSubvolId, p, off + len);
                            break;
                        }
                        case SendCmdEnableVerity:
                        {
                            EnableVerityInSubvol(recvSubvolId, RequireConfinedPath(attrs.GetString(SendAttrPath)));
                            break;
                        }
                        case SendCmdUpdateExtent:
                        case SendCmdFileAttr:
                            if (recvSubvolId == 0)
                                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: hint command before SUBVOL/SNAPSHOT header");
                            break;
                        default:
                            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs receive: unsupported stream command {cmdType}");
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(frame);
                }
            }

            if (!sawEnd)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: stream ended without END command");
            if (recvSubvolId == 0)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: stream contained no SUBVOL/SNAPSHOT command");

            Flush();

            // Publish staging subvolume atomically to its final name, set received_uuid / stransid / rtransid, and lock RO in ONE tx!
            RunTx(tx =>
            {
                var (oldParent, oldName) = ResolveParentTx(tx, DefaultSubvolId, stagingSubvolPath);
                var (newParent, newName) = ResolveParentTx(tx, DefaultSubvolId, finalSubvolPath);
                var oldParentTree = tx.Tree(oldParent.SubvolId);
                var newParentTree = tx.Tree(newParent.SubvolId);
                if (TryLookupInDirTx(newParentTree, newParent.Ino, newName, out _))
                    throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs receive: destination already exists: {finalSubvolPath}");

                var rootTree = tx.Tree(BtrfsConstants.RootTreeObjectId);
                var now = Timespec.FromDateTime(DateTime.UtcNow);

                // Detach staging directory entry & old ROOT_REF/ROOT_BACKREF.
                ulong oldDirIdx = 0;
                bool hasOldDirIdx = false;
                var oldRrKey = new DiskKey(oldParent.SubvolId, BtrfsConstants.RootRefKey, recvSubvolId);
                if (rootTree.TryGet(oldRrKey, out var oldRrItem))
                {
                    oldDirIdx = RootRef.Parse(oldRrItem.Span).Sequence;
                    hasOldDirIdx = true;
                }
                DetachSubvolDirEntryTx(tx, oldParentTree, oldParent.Ino, oldName, oldDirIdx, hasOldDirIdx, now);
                rootTree.Delete(oldRrKey);
                rootTree.Delete(new DiskKey(recvSubvolId, BtrfsConstants.RootBackrefKey, oldParent.SubvolId));
                tx.RecordSubvolLinkRemoved(new SubvolLinkKey(oldParent.SubvolId, oldParent.Ino, oldName));

                // Attach final directory entry & new ROOT_REF/ROOT_BACKREF.
                ulong newDirIdx = AttachSubvolDirEntryTx(tx, newParentTree, newParent.Ino, newName, recvSubvolId, now);
                byte[] newRrRaw = new RootRef(newParent.Ino, newDirIdx, newName).Marshal();
                rootTree.Put(new DiskKey(newParent.SubvolId, BtrfsConstants.RootRefKey, recvSubvolId), newRrRaw);
                rootTree.Put(new DiskKey(recvSubvolId, BtrfsConstants.RootBackrefKey, newParent.SubvolId), newRrRaw);
                tx.RecordSubvolLinkAdded(new SubvolLinkKey(newParent.SubvolId, newParent.Ino, newName), recvSubvolId);

                DiskKey rk = FindRootItemKeyTx(rootTree, recvSubvolId, out var ri);
                ri.Flags |= BtrfsConstants.RootSubvolReadOnly;
                if (ri.IsV2)
                {
                    recvStreamUuid.AsSpan(0, 16).CopyTo(ri.ReceivedUuid);
                    ri.STransId = recvStreamCTransId;
                    ri.RTransId = tx.Gen;
                    ri.RTime = now;
                    ri.CTransId = tx.Gen;
                    ri.CTime = now;
                }
                rootTree.Put(rk, ri.Marshal());
                tx.RecordSubvolAddedOrUpdated(recvSubvolId, ri);

                if (tx.BaseSnap.HasUuidTree)
                    AddReceivedUuidTreeEntryTx(tx, recvStreamUuid, recvSubvolId);
            }, forceSync: true);
            published = true;

            report.SubvolId = recvSubvolId;
            report.SubvolPath = finalSubvolPath;
            return report;
        }
        finally
        {
            // RECV-FAILED-PUBLISH: reclaim incomplete staging subvolume on ANY failure so no half-received subvol remains!
            if (!published && !string.IsNullOrEmpty(stagingSubvolPath))
            {
                try
                {
                    DeleteSubvolume(stagingSubvolPath);
                }
                catch
                {
                }
            }
        }
    }

    private void ApplyEncodedWriteInSubvol(
        ulong targetSubvolId,
        string path,
        ulong fileOff,
        ulong unencFileLen,
        ulong unencLen,
        ulong unencOff,
        uint encodedComp,
        uint encryption,
        byte[] encData)
    {
        if (encryption != 0)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs receive: encrypted ENCODED_WRITE ({encryption}) is unsupported");

        byte btrfsAlgo = MapEncodedCompToBtrfs(encodedComp);
        ulong sectorSize = CurrentSnapshot().Sb.SectorSize;
        int srcLzoSectorSize = encodedComp switch
        {
            EncodedCompLzo4K => 4096,
            EncodedCompLzo8K => 8192,
            EncodedCompLzo16K => 16384,
            EncodedCompLzo32K => 32768,
            EncodedCompLzo64K => 65536,
            _ => (int)sectorSize,
        };
        bool lzoSectorMatch = btrfsAlgo != BtrfsConstants.CompressLzo || srcLzoSectorSize == (int)sectorSize;

        // Fast direct-compressed path: store raw compressed payload directly on disk without decompress+recompress!
        ulong diskAligned = SpaceAllocator.AlignUp((ulong)encData.Length, sectorSize);
        if (btrfsAlgo != BtrfsConstants.CompressNone &&
            lzoSectorMatch &&
            fileOff % sectorSize == 0 &&
            unencOff == 0 &&
            unencLen > 0 &&
            unencLen % sectorSize == 0 &&
            diskAligned < unencLen &&
            encData.Length > 0)
        {
            Flush();
            RunTx(tx =>
            {
                var r = ResolvePathTx(tx, targetSubvolId, path);
                if (r.SubvolId != targetSubvolId)
                    throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs receive: encoded write target escapes subvolume {targetSubvolId}");
                var fsTree = tx.Tree(r.SubvolId);
                var inode = GetInodeTx(fsTree, r.Ino);
                if (inode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs receive: target is directory: {path}");

                var exts = ListInodeExtentsTx(fsTree, r.Ino);
                if (exts.Count == 1 && exts[0].Type == BtrfsConstants.FileExtentInline)
                {
                    PromoteInlineToRegularTx(tx, r.SubvolId, fsTree, r.Ino, inode);
                    exts = ListInodeExtentsTx(fsTree, r.Ino);
                }

                ulong numBytes = SpaceAllocator.AlignUp(unencFileLen, sectorSize);
                if (numBytes > unencLen) numBytes = unencLen;
                TrimOverlappingExtentsTx(tx, r.SubvolId, fsTree, r.Ino, exts, fileOff, fileOff + numBytes);

                bool withCsum = (inode.Flags & BtrfsConstants.InodeNoDataSum) == 0;
                ulong addr = tx.AllocDataExtent(encData, r.SubvolId, r.Ino, fileOff, withCsum);

                if (btrfsAlgo == BtrfsConstants.CompressZstd)
                    tx.ExtraIncompatFlags |= BtrfsConstants.IncompatCompressZstd;
                else if (btrfsAlgo == BtrfsConstants.CompressLzo)
                    tx.ExtraIncompatFlags |= BtrfsConstants.IncompatCompressLzo;

                var fe = new FileExtent
                {
                    FileOffset = fileOff,
                    Generation = tx.Gen,
                    RamBytes = unencLen,
                    Compression = btrfsAlgo,
                    Type = BtrfsConstants.FileExtentReg,
                    DiskBytenr = addr,
                    DiskNumBytes = diskAligned,
                    Offset = 0,
                    NumBytes = numBytes,
                };
                fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.ExtentDataKey, fileOff), fe.Marshal());

                var now = Timespec.FromDateTime(DateTime.UtcNow);
                ulong newSize = Math.Max(inode.Size, fileOff + unencFileLen);
                inode.Size = newSize;
                EnsureExplicitHolesIfNeededTx(tx, fsTree, r.Ino, inode.Size);
                inode.NBytes = ComputeInodeNBytesTx(fsTree, r.Ino);
                inode.TransId = tx.Gen;
                inode.Sequence++;
                inode.MTime = now;
                inode.CTime = now;
                fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
            }, forceSync: Options.SyncMode);
            return;
        }

        // General fallback: decompress and write exact slice [unencOff .. unencOff + unencFileLen).
        byte[] plain = btrfsAlgo != BtrfsConstants.CompressNone
            ? Compression.DecompressExtent(btrfsAlgo, encData, checked((int)unencLen), srcLzoSectorSize)
            : encData;
        int take = checked((int)Math.Min(unencFileLen, (ulong)Math.Max(0, plain.Length - (int)unencOff)));
        if (take > 0)
            WriteAtInSubvol(targetSubvolId, path, plain.AsSpan((int)unencOff, take), checked((long)fileOff));
    }

    private void SetOwnerInSubvol(ulong subvolId, string path, uint uid, uint gid)
    {
        RunMetadataTx(tx =>
        {
            var r = ResolvePathTx(tx, subvolId, path);
            if (r.IsEmptySubvolStub) return;
            var fsTree = tx.Tree(r.SubvolId);
            var inode = GetInodeTx(fsTree, r.Ino);
            inode.Uid = uid;
            inode.Gid = gid;
            inode.TransId = tx.Gen;
            inode.Sequence++;
            fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());
        });
    }

    private string? FindSubvolPathByUuid(ReadOnlySpan<byte> uuid)
    {
        if (uuid.Length < 16 || uuid.SequenceEqual(stackalloc byte[16]))
            return null;
        var snap = CurrentSnapshot();
        var subvols = ListSubvolumes();
        // 1. Prefer matching ReceivedUuid (Linux btrfs receive parent lookup rule).
        foreach (var sv in subvols)
        {
            if (snap.Subvols.TryGetValue(sv.Id, out var ri) && ri.IsV2 && ri.ReceivedUuid.AsSpan().SequenceEqual(uuid))
                return "/" + sv.Path.TrimStart('/');
        }
        // 2. Fallback to matching subvolume's own Uuid.
        foreach (var sv in subvols)
        {
            if (sv.Uuid.AsSpan().SequenceEqual(uuid))
                return "/" + sv.Path.TrimStart('/');
        }
        if (snap.Subvols.TryGetValue(BtrfsConstants.FsTreeObjectId, out var rootRi) &&
            rootRi.IsV2 &&
            (rootRi.ReceivedUuid.AsSpan().SequenceEqual(uuid) || rootRi.Uuid.AsSpan().SequenceEqual(uuid)))
        {
            return "/";
        }
        return null;
    }

    private static void AddReceivedUuidTreeEntryTx(BtrfsTransaction tx, ReadOnlySpan<byte> uuid, ulong subvolId)
    {
        if (uuid.Length < 16 || uuid.SequenceEqual(stackalloc byte[16]))
            return;
        var uuidTree = tx.Tree(BtrfsConstants.UuidTreeObjectId);
        ulong lo = BinaryPrimitives.ReadUInt64LittleEndian(uuid[0..8]);
        ulong hi = BinaryPrimitives.ReadUInt64LittleEndian(uuid[8..16]);
        var key = new DiskKey(lo, BtrfsConstants.UuidKeyReceivedSubvol, hi);
        var ids = new List<ulong>(1);
        if (uuidTree.TryGet(key, out var existing))
        {
            var span = existing.Span;
            for (int i = 0; i + 8 <= span.Length; i += 8)
                ids.Add(BinaryPrimitives.ReadUInt64LittleEndian(span.Slice(i, 8)));
        }
        if (!ids.Contains(subvolId))
            ids.Add(subvolId);
        var buf = new byte[ids.Count * 8];
        for (int i = 0; i < ids.Count; i++)
            BinaryPrimitives.WriteUInt64LittleEndian(buf.AsSpan(i * 8, 8), ids[i]);
        uuidTree.Put(key, buf);
        tx.UuidTreeDirty = true;
    }

    private (ulong Id, RootItem Ri, string Name) ResolveSubvolRootForSend(FsSnapshot snap, string subvolPath)
    {
        var r = ResolvePathSnap(snap, BtrfsConstants.FsTreeObjectId, subvolPath);
        if (r.IsEmptySubvolStub || !snap.Subvols.TryGetValue(r.SubvolId, out var ri) || r.Ino != ri.RootDirId)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs send: not a subvolume root: {subvolPath}");
        string trimmed = subvolPath.Trim('/');
        string name = trimmed.Length == 0 ? "root" : trimmed[(trimmed.LastIndexOf('/') + 1)..];
        return (r.SubvolId, ri, name);
    }

    private Dictionary<string, SendSnapshotEntry> CollectSubvolSnapshot(FsSnapshot snap, ulong subvolId, RootItem ri)
    {
        var inodes = new Dictionary<ulong, InodeItem>();
        var xattrs = new Dictionary<ulong, Dictionary<string, byte[]>>();
        var extents = new Dictionary<ulong, List<FileExtent>>();
        var dirChildren = new Dictionary<ulong, List<DirItem>>();

        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(0, 0, 0),
            new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                ulong obj = item.Key.ObjectId;
                switch (item.Key.Type)
                {
                    case BtrfsConstants.InodeItemKey:
                        inodes[obj] = InodeItem.Parse(item.Span);
                        break;
                    case BtrfsConstants.XattrItemKey:
                        if (!xattrs.TryGetValue(obj, out var xm))
                        {
                            xm = new Dictionary<string, byte[]>(StringComparer.Ordinal);
                            xattrs[obj] = xm;
                        }
                        foreach (var di in DirItem.ParseAll(item.Span))
                            xm[di.Name] = di.Data;
                        break;
                    case BtrfsConstants.ExtentDataKey:
                        if (!extents.TryGetValue(obj, out var el))
                        {
                            el = [];
                            extents[obj] = el;
                        }
                        el.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                        break;
                    case BtrfsConstants.DirIndexKey:
                        if (!dirChildren.TryGetValue(obj, out var dl))
                        {
                            dl = [];
                            dirChildren[obj] = dl;
                        }
                        dl.AddRange(DirItem.ParseAll(item.Span));
                        break;
                }
                return true;
            });

        var result = new Dictionary<string, SendSnapshotEntry>(StringComparer.Ordinal);
        void Walk(ulong dirIno, string prefix)
        {
            if (!inodes.TryGetValue(dirIno, out var dirInode))
                return;
            result[prefix] = new SendSnapshotEntry
            {
                RelPath = prefix,
                Ino = dirIno,
                Inode = dirInode,
                FileType = BtrfsConstants.FtDir,
                Xattrs = xattrs.GetValueOrDefault(dirIno) ?? [],
                Extents = [],
            };

            if (!dirChildren.TryGetValue(dirIno, out var children))
                return;
            foreach (var ch in children)
            {
                if (ch.Location.Type == BtrfsConstants.RootItemKey || ch.Location.ObjectId == BtrfsConstants.EmptySubvolDirObjectId)
                    continue;
                string childRel = prefix.Length == 0 ? ch.Name : $"{prefix}/{ch.Name}";
                ulong childIno = ch.Location.ObjectId;
                if (!inodes.TryGetValue(childIno, out var childInode))
                    continue;

                if (childInode.IsDir)
                {
                    Walk(childIno, childRel);
                }
                else
                {
                    string? symTarget = null;
                    if (childInode.IsSymlink && childInode.Size > 0)
                    {
                        var sb = new byte[checked((int)childInode.Size)];
                        int n = ReadInodeDataFastSnap(snap, subvolId, childIno, childInode.Size, childInode.Flags, sb, 0, out _);
                        symTarget = Encoding.UTF8.GetString(sb, 0, n);
                    }
                    result[childRel] = new SendSnapshotEntry
                    {
                        RelPath = childRel,
                        Ino = childIno,
                        Inode = childInode,
                        FileType = ch.Type,
                        SymlinkTarget = symTarget,
                        Xattrs = xattrs.GetValueOrDefault(childIno) ?? [],
                        Extents = extents.GetValueOrDefault(childIno) ?? [],
                    };
                }
            }
        }

        Walk(ri.RootDirId, string.Empty);
        return result;
    }

    private static bool AreFileContentsIdentical(SendSnapshotEntry a, SendSnapshotEntry b)
    {
        if (a.Inode.Size != b.Inode.Size) return false;
        if (a.Ino == b.Ino && a.Inode.Generation == b.Inode.Generation && a.Inode.TransId == b.Inode.TransId)
            return true;
        if (a.Extents.Count != b.Extents.Count) return false;
        for (int i = 0; i < a.Extents.Count; i++)
        {
            var ea = a.Extents[i];
            var eb = b.Extents[i];
            if (ea.FileOffset != eb.FileOffset || ea.Type != eb.Type || ea.Compression != eb.Compression ||
                ea.RamBytes != eb.RamBytes || ea.NumBytes != eb.NumBytes)
                return false;
            if (ea.Type == BtrfsConstants.FileExtentInline)
            {
                if (!ea.InlineData.AsSpan().SequenceEqual(eb.InlineData))
                    return false;
            }
            else if (ea.DiskBytenr != eb.DiskBytenr || ea.DiskNumBytes != eb.DiskNumBytes || ea.Offset != eb.Offset)
            {
                return false;
            }
        }
        return true;
    }

    private static void EmitXattrDiff(SendStreamWriter writer, string relPath, Dictionary<string, byte[]>? prev, Dictionary<string, byte[]> cur, SendReport report)
    {
        if (prev is not null)
        {
            foreach (string oldKey in prev.Keys.Order(StringComparer.Ordinal))
            {
                if (!cur.ContainsKey(oldKey))
                {
                    writer.BeginCmd(SendCmdRemoveXattr);
                    writer.AddString(SendAttrPath, relPath);
                    writer.AddString(SendAttrXattrName, oldKey);
                    writer.EndCmd(report);
                }
            }
        }
        foreach (string key in cur.Keys.Order(StringComparer.Ordinal))
        {
            byte[] val = cur[key];
            if (prev is not null && prev.TryGetValue(key, out var oldVal) && oldVal.AsSpan().SequenceEqual(val))
                continue;
            writer.BeginCmd(SendCmdSetXattr);
            writer.AddString(SendAttrPath, relPath);
            writer.AddString(SendAttrXattrName, key);
            writer.AddBytes(SendAttrXattrData, val);
            writer.EndCmd(report);
        }
    }

    private static void EmitChownChmod(SendStreamWriter writer, string relPath, InodeItem inode, SendReport report)
    {
        EmitChown(writer, relPath, inode, report);
        EmitChmod(writer, relPath, inode, report);
    }

    private static void EmitChown(SendStreamWriter writer, string relPath, InodeItem inode, SendReport report)
    {
        writer.BeginCmd(SendCmdChown);
        writer.AddString(SendAttrPath, relPath);
        writer.AddU64(SendAttrUid, inode.Uid);
        writer.AddU64(SendAttrGid, inode.Gid);
        writer.EndCmd(report);
    }

    private static void EmitChmod(SendStreamWriter writer, string relPath, InodeItem inode, SendReport report)
    {
        writer.BeginCmd(SendCmdChmod);
        writer.AddString(SendAttrPath, relPath);
        writer.AddU64(SendAttrMode, inode.Mode & 0x0FFF);
        writer.EndCmd(report);
    }

    private static void EmitUtimes(SendStreamWriter writer, string relPath, InodeItem inode, SendReport report)
    {
        writer.BeginCmd(SendCmdUtimes);
        writer.AddString(SendAttrPath, relPath);
        writer.AddTimespec(SendAttrATime, inode.ATime);
        writer.AddTimespec(SendAttrMTime, inode.MTime);
        writer.AddTimespec(SendAttrCTime, inode.CTime);
        writer.EndCmd(report);
    }

    private static uint MapBtrfsCompToEncoded(byte btrfsComp, int sectorSize) => btrfsComp switch
    {
        BtrfsConstants.CompressZlib => EncodedCompZlib,
        BtrfsConstants.CompressZstd => EncodedCompZstd,
        BtrfsConstants.CompressLzo when sectorSize == 4096 => EncodedCompLzo4K,
        BtrfsConstants.CompressLzo when sectorSize == 8192 => EncodedCompLzo8K,
        BtrfsConstants.CompressLzo when sectorSize == 16384 => EncodedCompLzo16K,
        BtrfsConstants.CompressLzo when sectorSize == 32768 => EncodedCompLzo32K,
        BtrfsConstants.CompressLzo when sectorSize == 65536 => EncodedCompLzo64K,
        _ => EncodedCompNone,
    };

    private static byte MapEncodedCompToBtrfs(uint encComp) => encComp switch
    {
        EncodedCompNone => BtrfsConstants.CompressNone,
        EncodedCompZlib => BtrfsConstants.CompressZlib,
        EncodedCompZstd => BtrfsConstants.CompressZstd,
        EncodedCompLzo4K or EncodedCompLzo8K or EncodedCompLzo16K or EncodedCompLzo32K or EncodedCompLzo64K => BtrfsConstants.CompressLzo,
        _ => throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs receive: unsupported encoded compression {encComp}"),
    };

    private static void ReadExact(Stream s, Span<byte> dst)
    {
        int total = 0;
        while (total < dst.Length)
        {
            int n = s.Read(dst[total..]);
            if (n == 0)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs receive: unexpected EOF ({total}/{dst.Length} bytes)");
            total += n;
        }
    }

    private static int ReadUpToExact(Stream s, Span<byte> dst)
    {
        int total = 0;
        while (total < dst.Length)
        {
            int n = s.Read(dst[total..]);
            if (n == 0)
                break;
            total += n;
        }
        return total;
    }

    private sealed class StreamAttrBag
    {
        private readonly Dictionary<ushort, byte[]> _map = [];
        public void Set(ushort type, byte[] data) => _map[type] = data;
        public bool Has(ushort type) => _map.ContainsKey(type);
        public byte[] GetBytes(ushort type) => _map.TryGetValue(type, out var b) ? b : throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs receive: missing attr {type}");
        public string GetString(ushort type) => Encoding.UTF8.GetString(GetBytes(type));
        public ulong GetU64(ushort type) => BinaryPrimitives.ReadUInt64LittleEndian(GetBytes(type));
        public uint GetU32(ushort type) => BinaryPrimitives.ReadUInt32LittleEndian(GetBytes(type));
    }

    private static StreamAttrBag ParseStreamAttrs(ReadOnlySpan<byte> payload, uint version, ushort cmdType)
    {
        var bag = new StreamAttrBag();
        int pos = 0;
        while (pos < payload.Length)
        {
            if (pos + 2 > payload.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, "btrfs receive: truncated attr type");
            ushort aType = BinaryPrimitives.ReadUInt16LittleEndian(payload.Slice(pos, 2));
            pos += 2;

            // In btrfs-stream v2, A_DATA (19) on WRITE / ENCODED_WRITE omits the u16 length and runs to end of command!
            if (version >= 2 && aType == SendAttrData && (cmdType == SendCmdWrite || cmdType == SendCmdEncodedWrite))
            {
                bag.Set(aType, payload[pos..].ToArray());
                break;
            }

            if (pos + 2 > payload.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs receive: truncated attr {aType} length");
            ushort aLen = BinaryPrimitives.ReadUInt16LittleEndian(payload.Slice(pos, 2));
            pos += 2;
            if (pos + aLen > payload.Length)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs receive: attr {aType} length {aLen} exceeds payload");
            bag.Set(aType, payload.Slice(pos, aLen).ToArray());
            pos += aLen;
        }
        return bag;
    }

    private sealed class SendStreamWriter(Stream output, int version)
    {
        private readonly MemoryStream _cmdBuf = new(4096);
        private ushort _curCmd;
        public long TotalBytesWritten { get; private set; }

        public void WriteHeader()
        {
            Span<byte> hdr = stackalloc byte[17];
            SendStreamMagic.CopyTo(hdr[..13]);
            BinaryPrimitives.WriteUInt32LittleEndian(hdr[13..17], (uint)version);
            output.Write(hdr);
            TotalBytesWritten += 17;
        }

        public void BeginCmd(ushort cmdType)
        {
            _curCmd = cmdType;
            _cmdBuf.SetLength(0);
            // Reserve 10-byte command header
            Span<byte> zero = stackalloc byte[10];
            zero.Clear();
            _cmdBuf.Write(zero);
        }

        public void AddBytes(ushort attrType, ReadOnlySpan<byte> value)
        {
            if (value.Length > ushort.MaxValue)
                throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs send: attr {attrType} exceeds 65535 bytes");
            Span<byte> tlv = stackalloc byte[4];
            BinaryPrimitives.WriteUInt16LittleEndian(tlv[0..2], attrType);
            BinaryPrimitives.WriteUInt16LittleEndian(tlv[2..4], (ushort)value.Length);
            _cmdBuf.Write(tlv);
            _cmdBuf.Write(value);
        }

        public void AddData(ReadOnlySpan<byte> data)
        {
            if (version >= 2)
            {
                // Protocol v2: A_DATA omits u16 length and runs until end of command (supports > 64 KiB).
                Span<byte> t = stackalloc byte[2];
                BinaryPrimitives.WriteUInt16LittleEndian(t, SendAttrData);
                _cmdBuf.Write(t);
                _cmdBuf.Write(data);
            }
            else
            {
                AddBytes(SendAttrData, data);
            }
        }

        public void AddString(ushort attrType, string value) =>
            AddBytes(attrType, Encoding.UTF8.GetBytes(value));

        public void AddU64(ushort attrType, ulong value)
        {
            Span<byte> b = stackalloc byte[8];
            BinaryPrimitives.WriteUInt64LittleEndian(b, value);
            AddBytes(attrType, b);
        }

        public void AddU32(ushort attrType, uint value)
        {
            Span<byte> b = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32LittleEndian(b, value);
            AddBytes(attrType, b);
        }

        public void AddTimespec(ushort attrType, Timespec ts)
        {
            Span<byte> b = stackalloc byte[12];
            ts.WriteTo(b);
            AddBytes(attrType, b);
        }

        public void EndCmd(SendReport report)
        {
            int totalLen = (int)_cmdBuf.Length;
            uint payloadLen = (uint)(totalLen - 10);
            byte[] raw = _cmdBuf.GetBuffer();
            BinaryPrimitives.WriteUInt32LittleEndian(raw.AsSpan(0, 4), payloadLen);
            BinaryPrimitives.WriteUInt16LittleEndian(raw.AsSpan(4, 2), _curCmd);
            BinaryPrimitives.WriteUInt32LittleEndian(raw.AsSpan(6, 4), 0u);
            uint crc = Checksums.Crc32cUpdateRaw(0u, raw.AsSpan(0, totalLen));
            BinaryPrimitives.WriteUInt32LittleEndian(raw.AsSpan(6, 4), crc);

            output.Write(raw, 0, totalLen);
            TotalBytesWritten += totalLen;
            report.CommandsWritten++;
        }
    }
}
