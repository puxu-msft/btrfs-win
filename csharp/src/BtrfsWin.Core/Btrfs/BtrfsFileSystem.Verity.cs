using System.Buffers;
using System.Runtime.CompilerServices;

namespace BtrfsWin.Core.Btrfs;

public sealed partial class BtrfsFileSystem
{
    public const int VerityBlockSize = 4096;
    private const int VerityDigestSize = 32;
    private const int VerityHashesPerBlock = VerityBlockSize / VerityDigestSize; // 128

    /// <summary>
    /// Enables Linux-compatible fs-verity (SHA-256, 4 KiB block size) on a regular file:
    /// builds the Merkle tree using SIMD batch SHA-256, persists VERITY_DESC_ITEM(36) and VERITY_MERKLE_ITEM(37),
    /// sets INODE_RO_VERITY (ro_flags bit 0) and COMPAT_RO_VERITY, locks the file read-only, and returns "sha256:&lt;hex&gt;".
    /// </summary>
    public string EnableVerity(string path) => EnableVerityInSubvol(DefaultSubvolId, path);

    public string EnableVerityInSubvol(ulong startSubvol, string path)
    {
        if (ReadOnly)
            throw new BtrfsException(BtrfsErrorKind.ReadOnlyFs, "btrfs: cannot enable fs-verity on read-only filesystem");
        ThrowIfStickyWriteError();

        // Hold _commitLock for the entire flush + bounded Merkle tree build + atomic inode freeze
        // so concurrent writes/truncates/replaces cannot race with the hashed bytes (verity-enable-race).
        lock (_commitLock)
        {
            ThrowIfStickyWriteError();
            CommitStagedAndDirtyAlreadyLocked(syncToDisk: true);

            var snap = _committedSnap;
            var resolved = ResolvePathSnap(snap, startSubvol, path);
            if (resolved.IsEmptySubvolStub || !resolved.Item.IsRegular)
                throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: fs-verity requires a regular file: {path}");
            if ((resolved.Item.Flags & BtrfsConstants.InodeRoVerity) != 0)
                throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: fs-verity is already enabled on {path}");

            // Guard against unbounded sparse files exhausting RAM during Merkle tree construction.
            const ulong maxVerityDataSize = 16UL * 1024 * 1024 * 1024; // 16 GiB logical cap (Merkle tree <= 128 MiB)
            ulong dataSize = resolved.Item.Size;
            if (dataSize > maxVerityDataSize)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: fs-verity file size {dataSize} exceeds bounded limit ({maxVerityDataSize} bytes)");

            // Also ensure no dirty writeback data was queued concurrently before freezing.
            var inoKey = new InodeKey(resolved.SubvolId, resolved.Ino);
            lock (_wbLock)
            {
                if (_dirtyFiles.ContainsKey(inoKey) || (_flushingFiles?.ContainsKey(inoKey) ?? false))
                    throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: concurrent buffered write detected while enabling fs-verity on {path}");
            }

            var (rootHash, merkleBytes) = BuildFsVerityMerkleTreeStreaming(snap, resolved.SubvolId, resolved.Ino, dataSize, resolved.Item.Flags);

            var desc = new FsVerityDescriptor
            {
                Version = 1,
                HashAlgorithm = BtrfsConstants.FsVerityHashAlgSha256,
                LogBlockSize = 12,
                SaltSize = 0,
                DataSize = dataSize,
            };
            rootHash.CopyTo(desc.RootHash, 0);
            byte[] descRaw = desc.Marshal();
            byte[] descHdrRaw = new BtrfsVerityDescHeader((ulong)descRaw.Length, 0).Marshal();

            ulong snapSubvol = resolved.SubvolId;
            ulong snapIno = resolved.Ino;
            ulong snapSeq = resolved.Item.Sequence;
            ulong snapTrans = resolved.Item.TransId;

            RunTxAlreadyLocked(tx =>
            {
                var r = ResolvePathTx(tx, startSubvol, path);
                if (r.IsEmptySubvolStub || !r.Item.IsRegular)
                    throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: fs-verity requires a regular file: {path}");
                if ((r.Item.Flags & BtrfsConstants.InodeRoVerity) != 0)
                    throw new BtrfsException(BtrfsErrorKind.AlreadyExists, $"btrfs: fs-verity is already enabled on {path}");
                if (r.SubvolId != snapSubvol || r.Ino != snapIno || r.Item.Size != dataSize ||
                    r.Item.Sequence != snapSeq || r.Item.TransId != snapTrans)
                {
                    throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: file changed concurrently while enabling fs-verity: {path}");
                }

                // Double-check no buffered write arrived while building Merkle tree.
                lock (_wbLock)
                {
                    if (_dirtyFiles.ContainsKey(inoKey) || (_flushingFiles?.ContainsKey(inoKey) ?? false))
                        throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: concurrent buffered write arrived while enabling fs-verity on {path}");
                }

                var fsTree = tx.Tree(r.SubvolId);
                // Store Btrfs verity descriptor header at offset 0 and 256B fsverity_descriptor at offset 1.
                fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.VerityDescItemKey, 0), descHdrRaw);
                fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.VerityDescItemKey, 1), descRaw);

                // Store Merkle tree chunks (<= 2048 bytes each so even 4 KiB mixed-bg nodes fit comfortably).
                int chunkMax = Math.Min(2048, (int)tx.BaseSnap.Sb.NodeSize - BtrfsConstants.HeaderSize - BtrfsConstants.ItemSize - 256);
                for (int off = 0; off < merkleBytes.Length; off += chunkMax)
                {
                    int n = Math.Min(chunkMax, merkleBytes.Length - off);
                    fsTree.Put(
                        new DiskKey(r.Ino, BtrfsConstants.VerityMerkleItemKey, (ulong)off),
                        merkleBytes.AsSpan(off, n).ToArray());
                }

                // Lock inode read-only (set INODE_RO_VERITY in ro_flags high 32 bits + clear POSIX write bits).
                var inode = GetInodeTx(fsTree, r.Ino);
                inode.Flags |= BtrfsConstants.InodeRoVerity;
                inode.Mode &= ~0x92u;
                inode.TransId = tx.Gen;
                inode.Sequence++;
                inode.CTime = Timespec.FromDateTime(DateTime.UtcNow);
                fsTree.Put(new DiskKey(r.Ino, BtrfsConstants.InodeItemKey, 0), inode.Marshal());

                tx.ExtraCompatRoFlags |= BtrfsConstants.CompatRoVerity;
            }, syncToDisk: true);

            return FormatFsVerityDigest(descRaw);
        }
    }

    /// <summary>
    /// Verifies the complete fs-verity descriptor, Merkle tree, and every 4 KiB data page of <paramref name="path"/>
    /// using bounded streaming I/O, returning the standard Linux fs-verity file digest ("sha256:&lt;64-hex&gt;").
    /// Throws BtrfsException(CorruptData) on any single-byte tampering in data or Merkle tree.
    /// </summary>
    public string MeasureVerity(string path) => MeasureVerityInSubvol(DefaultSubvolId, path);

    public string MeasureVerityInSubvol(ulong startSubvol, string path)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var r = ResolvePathSnap(snap, startSubvol, path);
        if (r.IsEmptySubvolStub || !r.Item.IsRegular)
            throw new BtrfsException(BtrfsErrorKind.InvalidPath, $"btrfs: not a regular file: {path}");
        if ((r.Item.Flags & BtrfsConstants.InodeRoVerity) == 0)
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: fs-verity is not enabled on {path}");

        var (desc, descRaw, merkle) = LoadVerityMetadataSnap(snap, r.SubvolId, r.Ino);
        if (desc.Version != 1 || desc.HashAlgorithm != BtrfsConstants.FsVerityHashAlgSha256 || desc.LogBlockSize != 12)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported fs-verity params (ver={desc.Version} alg={desc.HashAlgorithm} log_bs={desc.LogBlockSize})");
        if (desc.DataSize != r.Item.Size)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity data_size mismatch ({desc.DataSize} != {r.Item.Size})");

        var (computedRoot, computedMerkle) = BuildFsVerityMerkleTreeStreaming(
            snap, r.SubvolId, r.Ino, desc.DataSize, r.Item.Flags & ~BtrfsConstants.InodeRoVerity);
        if (!computedRoot.AsSpan().SequenceEqual(desc.RootHash.AsSpan(0, VerityDigestSize)))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity root hash mismatch on {path}");
        if (!computedMerkle.AsSpan().SequenceEqual(merkle))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity Merkle tree tampered on {path}");

        return FormatFsVerityDigest(descRaw);
    }

    /// <summary>
    /// Builds the fs-verity SHA-256 Merkle tree using a bounded 256 KiB streaming read window (never allocates the full file in RAM).
    /// </summary>
    private (byte[] RootHash, byte[] MerkleTree) BuildFsVerityMerkleTreeStreaming(
        FsSnapshot snap,
        ulong subvolId,
        ulong ino,
        ulong dataSize,
        ulong inodeFlags)
    {
        if (dataSize == 0)
            return (new byte[VerityDigestSize], []);

        ulong dataBlocksU64 = (dataSize + VerityBlockSize - 1) / VerityBlockSize;
        int dataBlocks = checked((int)dataBlocksU64);

        const int batchBlocks = 64; // 256 KiB bounded streaming buffer
        byte[] chunkBuf = ArrayPool<byte>.Shared.Rent(batchBlocks * VerityBlockSize);
        try
        {
            if (dataBlocks == 1)
            {
                Span<byte> page = chunkBuf.AsSpan(0, VerityBlockSize);
                page.Clear();
                ReadInodeDataFastSnap(snap, subvolId, ino, dataSize, inodeFlags, page[..(int)dataSize], 0, out _);
                var root = new byte[VerityDigestSize];
                Checksums.Sha256(page, root);
                return (root, []);
            }

            int l0Blocks = (dataBlocks + VerityHashesPerBlock - 1) / VerityHashesPerBlock;
            var level0 = new byte[checked(l0Blocks * VerityBlockSize)];

            int blk = 0;
            while (blk < dataBlocks)
            {
                int takeBlocks = Math.Min(batchBlocks, dataBlocks - blk);
                ulong off = (ulong)blk * VerityBlockSize;
                int bytesToRead = (int)Math.Min((ulong)takeBlocks * VerityBlockSize, dataSize - off);
                int paddedBytes = takeBlocks * VerityBlockSize;

                Span<byte> span = chunkBuf.AsSpan(0, paddedBytes);
                if (bytesToRead < paddedBytes)
                    span[bytesToRead..].Clear();

                ReadInodeDataFastSnap(snap, subvolId, ino, dataSize, inodeFlags, span[..bytesToRead], off, out _);
                Checksums.Sha256Batch4K(span, takeBlocks, level0.AsSpan(blk * VerityDigestSize, takeBlocks * VerityDigestSize));
                blk += takeBlocks;
            }

            var levels = new List<byte[]> { level0 };
            byte[] cur = level0;
            int curBlocks = l0Blocks;
            while (curBlocks > 1)
            {
                int nextBlocks = (curBlocks + VerityHashesPerBlock - 1) / VerityHashesPerBlock;
                var next = new byte[checked(nextBlocks * VerityBlockSize)];
                Checksums.Sha256Batch4K(cur, curBlocks, next);
                levels.Add(next);
                cur = next;
                curBlocks = nextBlocks;
            }

            var rootHash = new byte[VerityDigestSize];
            Checksums.Sha256(cur.AsSpan(0, VerityBlockSize), rootHash);

            int totalMerkleBytes = 0;
            foreach (var lv in levels)
                totalMerkleBytes = checked(totalMerkleBytes + lv.Length);
            var merkleTree = new byte[totalMerkleBytes];
            int pos = 0;
            for (int i = levels.Count - 1; i >= 0; i--)
            {
                Buffer.BlockCopy(levels[i], 0, merkleTree, pos, levels[i].Length);
                pos += levels[i].Length;
            }
            return (rootHash, merkleTree);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(chunkBuf);
        }
    }

    public static string FormatFsVerityDigest(ReadOnlySpan<byte> descriptor256)
    {
        Span<byte> digest = stackalloc byte[32];
        Checksums.Sha256(descriptor256, digest);
        return "sha256:" + Convert.ToHexStringLower(digest);
    }

    /// <summary>
    /// Computes standard Linux fs-verity SHA-256 (4 KiB block size, zero salt) root hash and top-down Merkle tree bytes.
    /// Leverages multi-buffer SIMD SHA-256 (AVX-512F 16-lane / AVX2 8-lane) for high-throughput tree construction.
    /// </summary>
    public static (byte[] RootHash, byte[] MerkleTree) BuildFsVerityMerkleTree(ReadOnlySpan<byte> fileData)
    {
        if (fileData.Length == 0)
            return (new byte[VerityDigestSize], []);

        int dataBlocks = (fileData.Length + VerityBlockSize - 1) / VerityBlockSize;
        if (dataBlocks == 1)
        {
            byte[] page = ArrayPool<byte>.Shared.Rent(VerityBlockSize);
            try
            {
                Span<byte> pSpan = page.AsSpan(0, VerityBlockSize);
                pSpan.Clear();
                fileData.CopyTo(pSpan);
                var root = new byte[VerityDigestSize];
                Checksums.Sha256(pSpan, root);
                return (root, []);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(page);
            }
        }

        // Build levels bottom-up: levels[0] = leaf hash blocks, levels[^1] = single 4 KiB top root block.
        var levels = new List<byte[]>();

        // Level 0: hash every 4 KiB data block (zero-padded tail block).
        int l0Blocks = (dataBlocks + VerityHashesPerBlock - 1) / VerityHashesPerBlock;
        var level0 = new byte[l0Blocks * VerityBlockSize];
        HashPadded4KBlocks(fileData, dataBlocks, level0);
        levels.Add(level0);

        byte[] cur = level0;
        int curBlocks = l0Blocks;
        while (curBlocks > 1)
        {
            int nextBlocks = (curBlocks + VerityHashesPerBlock - 1) / VerityHashesPerBlock;
            var next = new byte[nextBlocks * VerityBlockSize];
            Checksums.Sha256Batch4K(cur, curBlocks, next);
            levels.Add(next);
            cur = next;
            curBlocks = nextBlocks;
        }

        // Root hash = SHA-256 of the single top-level 4 KiB Merkle block.
        var rootHash = new byte[VerityDigestSize];
        Checksums.Sha256(cur.AsSpan(0, VerityBlockSize), rootHash);

        // Concatenate levels TOP-DOWN (highest level at offset 0, level 0 at end) matching Linux fs/verity/open.c.
        int totalMerkleBytes = 0;
        foreach (var lv in levels)
            totalMerkleBytes += lv.Length;
        var merkleTree = new byte[totalMerkleBytes];
        int pos = 0;
        for (int i = levels.Count - 1; i >= 0; i--)
        {
            Buffer.BlockCopy(levels[i], 0, merkleTree, pos, levels[i].Length);
            pos += levels[i].Length;
        }
        return (rootHash, merkleTree);
    }

    private static void HashPadded4KBlocks(ReadOnlySpan<byte> data, int numBlocks, Span<byte> dest32xN)
    {
        int fullBlocks = data.Length / VerityBlockSize;
        if (fullBlocks > 0)
            Checksums.Sha256Batch4K(data[..(fullBlocks * VerityBlockSize)], fullBlocks, dest32xN);

        if (fullBlocks < numBlocks)
        {
            byte[] tail = ArrayPool<byte>.Shared.Rent(VerityBlockSize);
            try
            {
                Span<byte> tSpan = tail.AsSpan(0, VerityBlockSize);
                tSpan.Clear();
                data[(fullBlocks * VerityBlockSize)..].CopyTo(tSpan);
                Checksums.Sha256(tSpan, dest32xN.Slice(fullBlocks * VerityDigestSize, VerityDigestSize));
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(tail);
            }
        }
    }

    private (FsVerityDescriptor Desc, byte[] DescRaw, byte[] MerkleTree) LoadVerityMetadataSnap(FsSnapshot snap, ulong subvolId, ulong ino)
    {
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");

        if (!SearchSnap(snap, ri.Bytenr, new DiskKey(ino, BtrfsConstants.VerityDescItemKey, 0), out var hdrItem))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing VERITY_DESC_ITEM(0) on inode {ino}");
        var hdr = BtrfsVerityDescHeader.Parse(hdrItem.Span);
        if (hdr.Size < BtrfsConstants.FsVerityDescriptorSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid verity descriptor size {hdr.Size}");

        if (!SearchSnap(snap, ri.Bytenr, new DiskKey(ino, BtrfsConstants.VerityDescItemKey, 1), out var descItem))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: missing VERITY_DESC_ITEM(1) on inode {ino}");
        byte[] descRaw = descItem.Span.ToArray();
        var desc = FsVerityDescriptor.Parse(descRaw);

        var chunks = new List<(ulong Off, byte[] Data)>();
        ulong maxEnd = 0;
        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(ino, BtrfsConstants.VerityMerkleItemKey, 0),
            new DiskKey(ino, BtrfsConstants.VerityMerkleItemKey, ulong.MaxValue),
            item =>
            {
                byte[] b = item.Span.ToArray();
                chunks.Add((item.Key.Offset, b));
                ulong end = item.Key.Offset + (ulong)b.Length;
                if (end > maxEnd) maxEnd = end;
                return true;
            });

        var merkle = maxEnd > 0 ? new byte[checked((int)maxEnd)] : [];
        foreach (var (off, b) in chunks)
            Buffer.BlockCopy(b, 0, merkle, checked((int)off), b.Length);

        return (desc, descRaw, merkle);
    }

    /// <summary>
    /// Per-page fs-verity Merkle verification invoked on the cold branch when INODE_RO_VERITY is set on a read inode.
    /// Verifies every 4 KiB page overlapping [off, off + toRead) all the way up to descriptor.RootHash!
    /// </summary>
    [MethodImpl(MethodImplOptions.NoInlining)]
    internal int ReadVerityVerifiedSnap(
        FsSnapshot snap,
        ulong subvolId,
        ulong ino,
        ulong size,
        ulong flags,
        Span<byte> output,
        ulong off,
        out bool eof)
    {
        if (off >= size)
        {
            eof = true;
            return 0;
        }
        ulong toRead = Math.Min((ulong)output.Length, size - off);
        eof = (off + toRead) >= size;

        var (desc, _, merkle) = LoadVerityMetadataSnap(snap, subvolId, ino);
        if (desc.Version != 1 || desc.HashAlgorithm != BtrfsConstants.FsVerityHashAlgSha256 || desc.LogBlockSize != 12)
            throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: unsupported fs-verity parameters on inode {ino}");
        if (desc.DataSize != size)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity size mismatch ({desc.DataSize} != {size})");

        ulong firstPage = off / VerityBlockSize;
        ulong lastPage = (off + toRead - 1) / VerityBlockSize;
        int totalPages = checked((int)((size + VerityBlockSize - 1) / VerityBlockSize));

        // Precompute top-down level layout offsets (matching Linux fs/verity/open.c).
        var levelBlockCounts = new List<int>(4);
        if (totalPages > 1)
        {
            int cur = totalPages;
            while (cur > 1)
            {
                cur = (cur + VerityHashesPerBlock - 1) / VerityHashesPerBlock;
                levelBlockCounts.Add(cur);
            }
        }
        var levelOffsets = new int[levelBlockCounts.Count];
        int cursor = 0;
        for (int lv = levelBlockCounts.Count - 1; lv >= 0; lv--)
        {
            levelOffsets[lv] = cursor;
            cursor += levelBlockCounts[lv] * VerityBlockSize;
        }
        if (merkle.Length < cursor)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: truncated fs-verity Merkle tree ({merkle.Length} < {cursor})");

        ulong cleanFlags = flags & ~BtrfsConstants.InodeRoVerity;
        byte[] pageBuf = ArrayPool<byte>.Shared.Rent(VerityBlockSize);
        Span<byte> hash = stackalloc byte[VerityDigestSize];
        try
        {
            Span<byte> pageSpan = pageBuf.AsSpan(0, VerityBlockSize);
            for (ulong p = firstPage; p <= lastPage; p++)
            {
                ulong pageOff = p * VerityBlockSize;
                int validLen = checked((int)Math.Min(VerityBlockSize, size - pageOff));
                pageSpan.Clear();
                ReadInodeDataFastSnap(snap, subvolId, ino, size, cleanFlags, pageSpan[..validLen], pageOff, out _);

                // Verify page hash up the Merkle tree path to RootHash!
                Checksums.Sha256(pageSpan, hash);
                if (levelBlockCounts.Count == 0)
                {
                    if (!hash.SequenceEqual(desc.RootHash.AsSpan(0, VerityDigestSize)))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity verification failed on page {p} of inode {ino}");
                }
                else
                {
                    ulong idxInLevel = p;
                    for (int lv = 0; lv < levelBlockCounts.Count; lv++)
                    {
                        int blkIdx = checked((int)(idxInLevel / VerityHashesPerBlock));
                        int hashIdx = checked((int)(idxInLevel % VerityHashesPerBlock));
                        int blkByteOff = levelOffsets[lv] + blkIdx * VerityBlockSize;
                        ReadOnlySpan<byte> expectedHash = merkle.AsSpan(blkByteOff + hashIdx * VerityDigestSize, VerityDigestSize);
                        if (!hash.SequenceEqual(expectedHash))
                            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity Merkle hash mismatch at level {lv} block {blkIdx} of inode {ino}");

                        // Hash this Merkle block for the next level up (or root hash).
                        Checksums.Sha256(merkle.AsSpan(blkByteOff, VerityBlockSize), hash);
                        idxInLevel = (ulong)blkIdx;
                    }
                    if (!hash.SequenceEqual(desc.RootHash.AsSpan(0, VerityDigestSize)))
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: fs-verity root hash mismatch on inode {ino}");
                }

                // Copy requested slice of verified page into caller output.
                ulong ovStart = Math.Max(pageOff, off);
                ulong ovEnd = Math.Min(pageOff + (ulong)validLen, off + toRead);
                int srcOff = (int)(ovStart - pageOff);
                int dstOff = (int)(ovStart - off);
                int copyLen = (int)(ovEnd - ovStart);
                pageSpan.Slice(srcOff, copyLen).CopyTo(output.Slice(dstOff, copyLen));
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(pageBuf);
        }

        return (int)toRead;
    }
}
