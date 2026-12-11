using System.Buffers;
using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using BtrfsWin.Core.BlockDev;

namespace BtrfsWin.Core.Btrfs;

public readonly record struct BtrfsFileInfo(
    ulong SubvolId,
    ulong Ino,
    string Name,
    ulong Size,
    ulong NBytes,
    uint NLink,
    uint Uid,
    uint Gid,
    uint Mode,
    ulong Flags,
    byte FileType,
    DateTime ATime,
    DateTime MTime,
    DateTime CTime,
    DateTime OTime)
{
    public bool IsDir => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeDir;
    public bool IsRegular => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeReg;
    public bool IsSymlink => (Mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeSymlink;
}

public readonly record struct BtrfsDirEntry(
    string Name,
    ulong Ino,
    ulong SubvolId,
    byte FileType,
    bool IsSubvol,
    ulong DirIndex);

public readonly record struct SubvolInfo(
    ulong Id,
    ulong ParentId,
    ulong DirId,
    string Name,
    string Path,
    ulong Generation,
    bool ReadOnly,
    byte[] Uuid,
    byte[] ParentUuid,
    ulong RootBytenr,
    byte RootLevel);

public readonly record struct StatFsInfo(
    ulong TotalBytes,
    ulong UsedBytes,
    ulong FreeBytes,
    uint SectorSize,
    uint NodeSize,
    string Label,
    byte[] Fsid,
    ushort CsumType,
    ulong Generation);

public sealed class VerifyReport
{
    public int TreeBlocksChecked { get; set; }
    public int RootsChecked { get; set; }
    public int FilesChecked { get; set; }
    public int DataSectorsChecked { get; set; }
}

/// <summary>
/// Immutable committed filesystem metadata snapshot published atomically via Volatile.Write.
/// Concurrent readers access FsSnapshot completely lock-free.
/// </summary>
internal sealed record FsSnapshot
{
    public required Superblock Sb { get; init; }
    public required ChunkMap ChunksMap { get; init; }
    public required byte[] ChunkTreeUuid { get; init; }
    public required RootItem ExtentRoot { get; init; }
    public required RootItem DevRoot { get; init; }
    public required RootItem CsumRoot { get; init; }
    public required RootItem FreeSpaceRoot { get; init; }
    public required bool HasFreeSpace { get; init; }
    public required RootItem BlockGroupRoot { get; init; }
    public required bool HasBlockGroup { get; init; }
    public required RootItem UuidRoot { get; init; }
    public required bool HasUuidTree { get; init; }
    public required RootItem QuotaRoot { get; init; }
    public required bool HasQuotaTree { get; init; }
    public required bool HasSimpleQuota { get; init; }
    public required RootItem RaidStripeRoot { get; init; }
    public required bool HasRaidStripeTree { get; init; }
    public required Dictionary<ulong, RootItem> ExtraRoots { get; init; }
    public required Dictionary<ulong, DevItem> DevItems { get; init; }
    public required Dictionary<ulong, RootItem> Subvols { get; init; }
    public required Dictionary<BtrfsFileSystem.SubvolLinkKey, ulong> SubvolLinks { get; init; }
    public required ulong DefaultSubvol { get; init; }
    public StagedNodeMap? StagedNodes { get; init; }
    public CommitDataFence? UnflushedDataFence { get; init; }
}

internal readonly record struct DirStamp(ulong InodeGen, ulong Sequence, ulong Size, long MTimeSec, uint MTimeNsec)
{
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static DirStamp FromInode(InodeItem item) =>
        new(item.Generation, item.Sequence, item.Size, item.MTime.Sec, item.MTime.Nsec);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static DirStamp ParseFromSpan(ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.InodeItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inode item too short ({b.Length})");
        return new DirStamp(
            BinaryPrimitives.ReadUInt64LittleEndian(b[0x00..0x08]),
            BinaryPrimitives.ReadUInt64LittleEndian(b[0x48..0x50]),
            BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]),
            BinaryPrimitives.ReadInt64LittleEndian(b[0x88..0x90]),
            BinaryPrimitives.ReadUInt32LittleEndian(b[0x90..0x94]));
    }
}

internal readonly record struct DirMutationStamp(ulong SubvolId, ulong DirIno, ulong PrevSeq, DirStamp NewStamp);

internal delegate bool CaseInsensitiveDirLookup(
    ulong subvolId,
    ulong dirIno,
    DirStamp dirStamp,
    ReadOnlySpan<char> requestedName,
    BtrfsFileSystem fs,
    FsSnapshot snap,
    out string? matchedName);

internal delegate bool PerDirCaseLookup(
    ulong subvolId,
    ulong dirIno,
    DirStamp dirStamp,
    ReadOnlySpan<char> requestedName,
    BtrfsFileSystem fs,
    FsSnapshot snap,
    out string? matchedName,
    out bool dirIsCaseSensitive);

internal readonly record struct CompressedExtentKey(ulong DiskBytenr, ulong Generation, ulong DiskNumBytes, byte Algo);

[SkipLocalsInit]
public sealed partial class BtrfsFileSystem : IDisposable
{
    internal readonly DeviceSet Devices;
    internal bool ReadOnly { get; private set; }
    public bool IsReadOnly => ReadOnly;
    public bool IsZoned { get; private set; }
    public ulong ZoneSize { get; private set; }
    internal ulong HighWaterLogical { get; set; }
    internal void ClearAllCachesForChunkRemoval()
    {
        NodeCache.Clear();
        _compressedExtentCache.Clear();
    }
    public bool ReadOnlyForced { get; private set; }
    public string ReadOnlyReason { get; private set; } = string.Empty;
    public bool Degraded { get; private set; }
    public bool DegradedRW { get; private set; }
    private ulong[] _missingDevIds = [];
    public IReadOnlyList<ulong> MissingDevIds => _missingDevIds;

    internal bool CurrentSnapshotSafeHasRst()
    {
        var s = Volatile.Read(ref _snapshot);
        return s is not null && s.HasRaidStripeTree;
    }
    public BtrfsOptions Options { get; }
    public BtrfsMetrics Metrics { get; } = new();
    public OnlineMaintenanceManager Maintenance { get; }
    private long _selfHealedBlocks;
    public long SelfHealedBlocks => Volatile.Read(ref _selfHealedBlocks);

    // Lock hierarchy: ALWAYS acquire _commitLock -> _metaLock -> _wbLock (never reverse).
    // - _commitLock: serializes disk commits, flush pipelines, and exclusive RunTx/maintenance ops.
    // - _metaLock: short-held in-memory metadata lock for _stagedTx, _stagedNodeMap, _committedSnap, _persistentAllocator.
    // - _wbLock: buffered dirty writeback map (_dirtyFiles / _flushingFiles).
    // Clean read paths use completely lock-free ThreadLocal 64-byte padded reader generation leases!
    private readonly Lock _commitLock = new();
    private readonly Lock _metaLock = new();
    private readonly Lock _wbLock = new();

    [StructLayout(LayoutKind.Sequential)]
    internal sealed class PaddedReaderSlot
    {
        private long _padA0, _padA1, _padA2, _padA3, _padA4, _padA5, _padA6, _padA7;
        public long ActiveGen = long.MaxValue;
        public int NestDepth;
        private long _padB2, _padB3, _padB4, _padB5, _padB6, _padB7;
    }

    private readonly ThreadLocal<PaddedReaderSlot> _readerSlots;
    private readonly Lock _readerRegLock = new();
    private readonly List<WeakReference<PaddedReaderSlot>> _readerRegistry = [];
    private readonly List<(ulong FreedAtGen, ChunkMap Chunks, ulong Logical, ulong Length)> _pendingDiscards = [];
    private Exception? _stickyWriteError;
    private int _commitIndeterminate;

    public Exception? StickyWriteError => Volatile.Read(ref _stickyWriteError);

    internal readonly struct SnapshotLease : IDisposable
    {
        private readonly PaddedReaderSlot? _slot;
        public readonly FsSnapshot Snapshot;

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        internal SnapshotLease(PaddedReaderSlot? slot, FsSnapshot snapshot)
        {
            _slot = slot;
            Snapshot = snapshot;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void Dispose()
        {
            var slot = _slot;
            if (slot is not null && --slot.NestDepth == 0)
                Volatile.Write(ref slot.ActiveGen, long.MaxValue);
        }
    }

    private PaddedReaderSlot CreateAndRegisterReaderSlot()
    {
        var slot = new PaddedReaderSlot();
        lock (_readerRegLock)
        {
            // Opportunistically compact dead thread slots when registry grows.
            if (_readerRegistry.Count >= 64)
            {
                for (int i = _readerRegistry.Count - 1; i >= 0; i--)
                {
                    if (!_readerRegistry[i].TryGetTarget(out _))
                    {
                        int last = _readerRegistry.Count - 1;
                        _readerRegistry[i] = _readerRegistry[last];
                        _readerRegistry.RemoveAt(last);
                    }
                }
            }
            _readerRegistry.Add(new WeakReference<PaddedReaderSlot>(slot));
        }
        return slot;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal SnapshotLease AcquireSnapshotLease()
    {
        if (ReadOnly)
            return new SnapshotLease(null, Volatile.Read(ref _snapshot));

        var slot = _readerSlots.Value!;
        if (slot.NestDepth > 0)
        {
            slot.NestDepth++;
            return new SnapshotLease(slot, Volatile.Read(ref _snapshot));
        }

        // Dekker/epoch protocol: publish ActiveGen BEFORE re-reading _snapshot with full fence so any
        // concurrent commit calling MinActiveReaderGeneration() after publishing nextSnap is guaranteed
        // to observe our ActiveGen if we observed an older snapshot.
        while (true)
        {
            var snap = Volatile.Read(ref _snapshot);
            long gen = unchecked((long)snap.Sb.Generation);
            Volatile.Write(ref slot.ActiveGen, gen);
            Interlocked.MemoryBarrier();
            var verify = Volatile.Read(ref _snapshot);
            if (ReferenceEquals(verify, snap) || unchecked((long)verify.Sb.Generation) == gen)
            {
                slot.NestDepth = 1;
                return new SnapshotLease(slot, verify);
            }
        }
    }

    internal ulong MinActiveReaderGeneration()
    {
        Interlocked.MemoryBarrier();
        ulong min = ulong.MaxValue;
        lock (_readerRegLock)
        {
            for (int i = _readerRegistry.Count - 1; i >= 0; i--)
            {
                if (!_readerRegistry[i].TryGetTarget(out var slot))
                {
                    int last = _readerRegistry.Count - 1;
                    _readerRegistry[i] = _readerRegistry[last];
                    _readerRegistry.RemoveAt(last);
                    continue;
                }
                long g = Volatile.Read(ref slot.ActiveGen);
                if (g != long.MaxValue)
                {
                    ulong ug = unchecked((ulong)g);
                    if (ug < min) min = ug;
                }
            }
        }
        return min;
    }

    internal void EnqueueDeferredDiscards(ulong freedAtGen, ChunkMap chunks, List<(ulong Logical, ulong Length)> ranges)
    {
        foreach (var (logOff, logLen) in ranges)
            _pendingDiscards.Add((freedAtGen, chunks, logOff, logLen));
    }

    internal void FlushEligibleDiscardsLocked(ulong minActiveReaderGen)
    {
        if (_pendingDiscards.Count == 0)
            return;
        ulong syncedGen = Volatile.Read(ref _syncedSbGen);
        FsSnapshot liveSnap = Volatile.Read(ref _snapshot);
        SpaceAllocator? alloc = null;

        for (int i = _pendingDiscards.Count - 1; i >= 0; i--)
        {
            var item = _pendingDiscards[i];
            // Never discard an extent until its freeing superblock generation is durably synced on disk
            // AND no active reader holds an older snapshot lease!
            if (item.FreedAtGen <= syncedGen && item.FreedAtGen < minActiveReaderGen)
            {
                // Best-effort post-commit discard cleanup must NEVER turn an already-durable publish into a failure
                // or drop entries that could not be clipped safely (e.g. transient allocator rebuild read error).
                List<ByteInterval> safeRanges;
                try
                {
                    alloc ??= GetOrCreateAllocatorLocked(_committedSnap);
                    safeRanges = alloc.ClipRangeToFreeExcludingPinned(item.Logical, item.Length);
                }
                catch
                {
                    // Retain this and any remaining entries for a future flush once metadata reads recover.
                    return;
                }

                _pendingDiscards.RemoveAt(i);
                for (int r = 0; r < safeRanges.Count; r++)
                {
                    var iv = safeRanges[r];
                    ulong sliceLen = iv.End - iv.Start;
                    if (sliceLen == 0)
                        continue;
                    if (!IsChunkMappingStillIdentical(item.Chunks, liveSnap.ChunksMap, iv.Start, sliceLen))
                        continue;
                    TryDiscardLogicalRangeSafe(liveSnap.ChunksMap, iv.Start, sliceLen);
                }
            }
        }
    }

    private static bool IsChunkMappingStillIdentical(ChunkMap origChunks, ChunkMap liveChunks, ulong logical, ulong length)
    {
        try
        {
            var origChunk = origChunks.FindChunk(logical, length);
            var liveChunk = liveChunks.FindChunk(logical, length);
            if (origChunk.Logical != liveChunk.Logical ||
                origChunk.Length != liveChunk.Length ||
                origChunk.Type != liveChunk.Type ||
                origChunk.StripeLen != liveChunk.StripeLen ||
                origChunk.NumStripes != liveChunk.NumStripes ||
                origChunk.SubStripes != liveChunk.SubStripes ||
                origChunk.Stripes.Length != liveChunk.Stripes.Length)
            {
                return false;
            }
            for (int i = 0; i < origChunk.Stripes.Length; i++)
            {
                if (origChunk.Stripes[i].DevId != liveChunk.Stripes[i].DevId ||
                    origChunk.Stripes[i].Offset != liveChunk.Stripes[i].Offset)
                {
                    return false;
                }
            }
            return true;
        }
        catch
        {
            return false;
        }
    }

    internal void AdvanceSyncedSuperblockGenLocked(ulong syncedGen, ulong minActiveReaderGen = ulong.MaxValue)
    {
        if (syncedGen > _syncedSbGen)
            Volatile.Write(ref _syncedSbGen, syncedGen);
        PrunePreservedPinsLocked(Volatile.Read(ref _syncedSbGen), minActiveReaderGen);
    }

    internal void PrunePreservedPinsLocked(ulong syncedGen, ulong minActiveReaderGen)
    {
        if (_preservedPinnedExtents.Count == 0)
            return;
        _preservedPinnedExtents.RemoveWhere(pe => pe.FreedAtGen <= syncedGen && pe.FreedAtGen < minActiveReaderGen);
    }

    internal void ResetAllocatorPreservingPinsLocked()
    {
        if (_persistentAllocator is null)
            return;
        ulong committedGen = _committedSnap.Sb.Generation;
        var pins = _persistentAllocator.CollectPinnedUpToGen(committedGen);
        for (int i = 0; i < pins.Count; i++)
            _preservedPinnedExtents.Add(pins[i]);
        _persistentAllocator = null;
    }

    private void RecordStickyWriteError(Exception ex)
    {
        if (Interlocked.CompareExchange(ref _stickyWriteError, ex, null) is null)
        {
            Options.EventLog?.LogStickyWriteError(ex);
            try
            {
                Console.Error.WriteLine($"[{DateTime.Now:yyyy-MM-dd HH:mm:ss}] btrfs: fatal writeback error recorded: {ex}");
            }
            catch
            {
            }
        }
    }

    private void ThrowIfStickyWriteError()
    {
        var err = Volatile.Read(ref _stickyWriteError);
        if (err is not null)
        {
            if (err is BtrfsException be)
                throw new BtrfsException(be.Kind, $"btrfs: filesystem writeback previously failed: {be.Message}", be);
            throw new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: filesystem writeback previously failed: {err.Message}", err);
        }
    }

    private sealed class InFlightNodeState(ulong generation, StagedNodeMap nodes)
    {
        public readonly ulong Generation = generation;
        public readonly StagedNodeMap Nodes = nodes;
    }

    private FsSnapshot _snapshot = null!;
    private FsSnapshot _committedSnap = null!;
    private FsSnapshot _baseForNextTx = null!;
    private SpaceAllocator? _persistentAllocator;
    private ulong _syncedSbGen;
    private readonly HashSet<PinnedExtent> _preservedPinnedExtents = [];
    private BtrfsTransaction? _stagedTx;
    private StagedNodeMap? _stagedNodeMap;
    private InFlightNodeState? _inFlightNodes;
    private InFlightDataState? _inFlightData;
    private int _stagedOps;
    private int _hasStagedTx;

    // Test-only hook invoked right before Phase-3 deferred data writes hit disk (outside _metaLock).
    internal Action? OnBeforePhase3DataWriteForTest { get; set; }

    internal ulong CommittedSuperblockGeneration => Volatile.Read(ref _committedSnap).Sb.Generation;
    internal ulong SyncedSuperblockGeneration => Volatile.Read(ref _syncedSbGen);
    internal bool NeedsDiskSync => Volatile.Read(ref _needsDiskSync) != 0;
    internal int PendingDiscardCount { get { lock (_metaLock) return _pendingDiscards.Count; } }
    internal ulong TotalPinnedBytes
    {
        get
        {
            lock (_metaLock)
            {
                if (_persistentAllocator is not null)
                    return _persistentAllocator.TotalPinnedBytes();
                ulong sum = 0;
                foreach (var pe in _preservedPinnedExtents)
                    sum += pe.Interval.End - pe.Interval.Start;
                return sum;
            }
        }
    }
    internal ulong TotalPinnedBytesForTest => TotalPinnedBytes;

    internal readonly ShardedLruCache<ulong, TreeNode> NodeCache;
    private readonly ShardedLruCache<CompressedExtentKey, byte[]> _compressedExtentCache;

    // Writeback state protected by _wbLock (except fast-path _hasDirtyData atomic flag).
    private readonly Dictionary<InodeKey, DirtyFileState> _dirtyFiles = [];
    private Dictionary<InodeKey, DirtyFileState>? _flushingFiles;
    private long _totalDirtyBytes;
    private long _flushingBytes;
    private long _totalDirtyAllocatedBytes;
    private long _flushingAllocatedBytes;
    private int _hasDirtyData;
    private int _needsDiskSync;
    private int _bgFlushRunning;
    private int _bgFlushRequested;
    private int _disposed;
    private readonly Timer? _bgFlushTimer;

    public long CurrentDirtyBytes => Volatile.Read(ref _totalDirtyBytes);
    public long CurrentFlushingBytes => Volatile.Read(ref _flushingBytes);

    internal bool EffectiveAsyncWriteback =>
        !ReadOnly && !Options.SyncMode &&
        (Options.AsyncWriteback ?? (Options.BackgroundFlushInterval > TimeSpan.Zero && Options.BackgroundFlushInterval != Timeout.InfiniteTimeSpan));

    public long EffectiveBackpressureBytes
    {
        get
        {
            long bp = Options.DirtyBackpressureBytes;
            if (bp <= 0)
                bp = Math.Max(Options.DirtyFlushThresholdBytes * 3, 192L * 1024 * 1024);
            return Math.Max(bp, Options.DirtyFlushThresholdBytes);
        }
    }

    internal readonly record struct SubvolLinkKey(ulong ParentSubvol, ulong DirId, string Name);

    internal readonly record struct ResolvedInode(
        ulong SubvolId,
        ulong Ino,
        string Name,
        InodeItem Item,
        bool IsEmptySubvolStub);

    private BtrfsFileSystem(DeviceSet devices, BtrfsOptions options, bool forceReadOnly = false, string? readOnlyReason = null, bool defaultReadOnly = false)
    {
        Devices = devices;
        ReadOnlyForced = forceReadOnly;
        ReadOnlyReason = readOnlyReason ?? string.Empty;
        ReadOnly = devices.ReadOnly || forceReadOnly || defaultReadOnly;
        Options = options;
        Maintenance = new OnlineMaintenanceManager(this);
        _readerSlots = new ThreadLocal<PaddedReaderSlot>(CreateAndRegisterReaderSlot, trackAllValues: false);
        NodeCache = new ShardedLruCache<ulong, TreeNode>(
            maxTotalCost: Math.Max(64, options.NodeCacheCapacity),
            maxEntriesPerShard: Math.Max(16, (options.NodeCacheCapacity + 63) / 64));
        _compressedExtentCache = new ShardedLruCache<CompressedExtentKey, byte[]>(
            maxTotalCost: Math.Max(1024 * 1024, options.CompressedExtentCacheBytes),
            maxEntriesPerShard: 64);

        if (!ReadOnly && !options.SyncMode &&
            options.BackgroundFlushInterval > TimeSpan.Zero &&
            options.BackgroundFlushInterval != Timeout.InfiniteTimeSpan)
        {
            _bgFlushTimer = new Timer(OnBackgroundFlushTimer, null, options.BackgroundFlushInterval, options.BackgroundFlushInterval);
        }
    }

    private void ForceReadOnly(string reason)
    {
        bool wasForced = ReadOnlyForced;
        ReadOnlyForced = true;
        ReadOnly = true;
        ReadOnlyReason = string.IsNullOrEmpty(ReadOnlyReason) ? reason : $"{ReadOnlyReason}; {reason}";
        try { _bgFlushTimer?.Change(Timeout.Infinite, Timeout.Infinite); } catch { }
        if (!wasForced)
            Options.EventLog?.LogForcedReadOnly(reason);
    }

    public static BtrfsFileSystem Open(IBlockDevice dev, BtrfsOptions? options = null)
    {
        bool allowDeg = options is not null && (options.Degraded || options.DegradedRW);
        return Open(DeviceSet.FromSingle(dev, allowDegraded: allowDeg), options);
    }

    public static BtrfsFileSystem Open(DeviceSet devices, BtrfsOptions? options = null)
    {
        var opts = options ?? BtrfsOptions.Default;
        var sb = devices.AuthoritativeSuperblock.Clone();

        bool allowDegraded = opts.Degraded || opts.DegradedRW;
        if ((ulong)devices.Count < sb.NumDevices && !allowDegraded)
            throw new BtrfsException(
                BtrfsErrorKind.CorruptData,
                $"btrfs: incomplete multi-device volume {BtrfsFormatting.FormatUuid(sb.Fsid)}: found {devices.Count} of {sb.NumDevices} devices (pass -degraded for read-only degraded rescue)");

        ulong unknownIncompat = sb.IncompatFlags & ~BtrfsConstants.SupportedIncompatFlags;
        if (unknownIncompat != 0)
            throw new BtrfsException(
                BtrfsErrorKind.Unsupported,
                $"btrfs: unsupported incompat_flags 0x{unknownIncompat:x}");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0 &&
            (sb.IncompatFlags & BtrfsConstants.IncompatRaid56) != 0)
            throw new BtrfsException(
                BtrfsErrorKind.Unsupported,
                $"btrfs: RAID5/6 cannot be combined with RAID_STRIPE_TREE (incompat_flags=0x{sb.IncompatFlags:x})");

        bool incompatZoned = (sb.IncompatFlags & BtrfsConstants.IncompatZoned) != 0;
        int zonedDevCount = 0;
        ulong zoneSize = 0;
        foreach (var member in devices.Members)
        {
            var zd = ZonedFormatting.AsZoned(member.Device);
            if (zd is null)
            {
                if (incompatZoned)
                    throw new BtrfsException(
                        BtrfsErrorKind.Unsupported,
                        $"btrfs zoned: volume has INCOMPAT_ZONED but devid={member.DevId} is not an IZonedBlockDevice (attach <path>.zoned.json sidecar or open via virtual HM-SMR / Windows SCSI ZBC device)");
                continue;
            }
            var zinfo = zd.ZonedInfo;
            if (zinfo.Model == ZonedModel.HostManaged && !incompatZoned)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: host-managed device devid={member.DevId} requires INCOMPAT_ZONED");
            if (incompatZoned)
            {
                BtrfsZoned.ValidateZoneSize(zinfo.ZoneSize);
                if (zoneSize == 0) zoneSize = zinfo.ZoneSize;
                else if (zinfo.ZoneSize != zoneSize)
                    throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: unequal zone sizes ({zinfo.ZoneSize} vs {zoneSize})");
                zonedDevCount++;
            }
        }
        if (incompatZoned)
        {
            if (zonedDevCount != devices.Count)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs zoned: cannot mix zoned and regular devices");
            if ((sb.IncompatFlags & BtrfsConstants.IncompatMixedGroups) != 0)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs zoned: mixed-bg is not supported in zoned mode");
            if ((sb.IncompatFlags & BtrfsConstants.IncompatRaid56) != 0)
                throw new BtrfsException(BtrfsErrorKind.Unsupported, "btrfs zoned: RAID5/6 is not supported in zoned mode");
        }

        ulong unknownCompatRo = sb.CompatRoFlags & ~BtrfsConstants.SupportedCompatRoFlags;
        bool hasDirtyLog = sb.LogRoot != 0;
        bool forceRo = unknownCompatRo != 0 || hasDirtyLog;
        string? roReason = unknownCompatRo != 0 ? $"unknown compat_ro_flags 0x{unknownCompatRo:x}" : null;

        // Safety default: degraded mode defaults to read-only unless DegradedRW is explicitly requested.
        bool degradedDefaultRo = allowDegraded && !opts.DegradedRW;
        var fs = new BtrfsFileSystem(devices, opts, forceRo, roReason, defaultReadOnly: degradedDefaultRo)
        {
            IsZoned = incompatZoned,
            ZoneSize = zoneSize,
        };
        try
        {
            fs.Degraded = allowDegraded;
            fs.DegradedRW = allowDegraded && opts.DegradedRW && !fs.ReadOnly;

            Volatile.Write(ref fs.Metrics.VhdxOpenTicks, devices.OpenDurationTicks);
            var chunks = new ChunkMap();
            chunks.LoadSysChunkArray(sb.SysChunkArray.AsSpan(0, (int)sb.SysChunkArraySize));
            ValidateAllChunksDegraded(chunks, devices, allowDegraded, out _);

            // Bootstrap temporary snapshot to read CHUNK_TREE and ROOT_TREE.
            var bootSnap = new FsSnapshot
            {
                Sb = sb,
                ChunksMap = chunks,
                ChunkTreeUuid = new byte[16],
                ExtentRoot = new RootItem(),
                DevRoot = new RootItem(),
                CsumRoot = new RootItem(),
                FreeSpaceRoot = new RootItem(),
                HasFreeSpace = false,
                BlockGroupRoot = new RootItem(),
                HasBlockGroup = false,
                UuidRoot = new RootItem(),
                HasUuidTree = false,
                QuotaRoot = new RootItem(),
                HasQuotaTree = false,
                HasSimpleQuota = false,
                RaidStripeRoot = new RootItem(),
                HasRaidStripeTree = false,
                ExtraRoots = [],
                DevItems = [],
                Subvols = [],
                SubvolLinks = [],
                DefaultSubvol = BtrfsConstants.FsTreeObjectId,
            };

            long chunkT0 = Stopwatch.GetTimestamp();
            var chunkRootNode = fs.ReadNodeSnap(bootSnap, sb.ChunkRoot);
            byte[] chunkTreeUuid = (byte[])chunkRootNode.Header.ChunkTreeUuid.Clone();
            var devItems = new Dictionary<ulong, DevItem>();
            // Single-pass CHUNK_TREE scan for both DEV_ITEMs (objid=1) and CHUNK_ITEMs (objid=256).
            fs.ScanRangeSnap(
                bootSnap,
                sb.ChunkRoot,
                new DiskKey(BtrfsConstants.DevItemsObjectId, BtrfsConstants.DevItemKey, 0),
                new DiskKey(BtrfsConstants.FirstChunkTreeObjectId, BtrfsConstants.ChunkItemKey, ulong.MaxValue),
                item =>
                {
                    if (item.Key.ObjectId == BtrfsConstants.DevItemsObjectId && item.Key.Type == BtrfsConstants.DevItemKey)
                    {
                        var di = DevItem.Parse(item.Span);
                        devItems[di.DevId] = di;
                    }
                    else if (item.Key.ObjectId == BtrfsConstants.FirstChunkTreeObjectId && item.Key.Type == BtrfsConstants.ChunkItemKey)
                    {
                        chunks.Add(ChunkItem.Parse(item.Key.Offset, item.Span, out _));
                    }
                    return true;
                });
            // Ensure every member device has a DevItem entry even on minimal synthetic images.
            foreach (var m in devices.Members)
            {
                if (!devItems.ContainsKey(m.DevId))
                    devItems[m.DevId] = m.InitialSuperblock.DevItem.Clone();
            }
            Volatile.Write(ref fs.Metrics.ChunkTreeLoadTicks, Stopwatch.GetTimestamp() - chunkT0);

            // Identify all missing member dev_ids and strictly validate RAID profile tolerance across all chunks.
            var missingSet = new HashSet<ulong>();
            foreach (ulong id in devItems.Keys)
            {
                if (!devices.HasDevice(id))
                    missingSet.Add(id);
            }
            ValidateAllChunksDegraded(chunks, devices, allowDegraded, out var chunkMissing);
            if ((sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0)
            {
                foreach (var ch in chunks.Chunks)
                {
                    if (Raid56.IsRaid56Profile(ch.Type))
                        throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs: RAID5/6 chunk 0x{ch.Logical:x} cannot be combined with RAID_STRIPE_TREE");
                }
            }
            foreach (ulong id in chunkMissing)
                missingSet.Add(id);

            if (missingSet.Count > 0)
            {
                var sortedMissing = missingSet.ToArray();
                Array.Sort(sortedMissing);
                if (!allowDegraded)
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"btrfs: missing member device(s) dev_id=[{string.Join(",", sortedMissing)}] (pass -degraded for read-only degraded rescue)");
                fs._missingDevIds = sortedMissing;
                fs.Degraded = true;
            }
            if (fs.DegradedRW)
                devices.AllowDegradedWrite = true;
            if (fs.Degraded)
                opts.EventLog?.LogDegradedMount(fs.ReadOnly, fs.DegradedRW, sb.NumDevices, devices.Count, fs._missingDevIds);

            long rootT0 = Stopwatch.GetTimestamp();
            var fullSnap = fs.BuildInitialSnapshot(sb, chunks, chunkTreeUuid, devItems);
            Volatile.Write(ref fs.Metrics.RootTreeLoadTicks, Stopwatch.GetTimestamp() - rootT0);
            fs._committedSnap = fullSnap;
            fs._baseForNextTx = fullSnap;
            fs._syncedSbGen = fullSnap.Sb.Generation;
            Volatile.Write(ref fs._snapshot, fullSnap);

            if (fs.IsZoned)
            {
                foreach (var c in fullSnap.ChunksMap.Chunks)
                {
                    if (!BtrfsZoned.ProfileSupported(c.Type, fullSnap.HasRaidStripeTree))
                        throw new BtrfsException(BtrfsErrorKind.Unsupported,
                            $"btrfs zoned: chunk 0x{c.Logical:x} uses unsupported profile {BtrfsFormatting.BlockGroupFlagsString(c.Type)}");
                    if (c.Length % fs.ZoneSize != 0)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData,
                            $"btrfs zoned: chunk 0x{c.Logical:x} length 0x{c.Length:x} not aligned to zone_size 0x{fs.ZoneSize:x}");
                    foreach (var s in c.Stripes)
                    {
                        if (s.Offset % fs.ZoneSize != 0)
                            throw new BtrfsException(BtrfsErrorKind.CorruptData,
                                $"btrfs zoned: chunk 0x{c.Logical:x} stripe devid={s.DevId} offset 0x{s.Offset:x} not aligned to zone_size 0x{fs.ZoneSize:x}");
                    }
                }
                BtrfsZoned.RefreshActiveZones(fs);
            }

            if (forceRo && !string.IsNullOrEmpty(roReason))
                opts.EventLog?.LogForcedReadOnly(roReason);

            if (fullSnap.Sb.LogRoot != 0)
            {
                // LOG-REPLAY-TRUNCATED safety: never silently clear or partially replay a Linux fsync tree log
                // on open. Preserve sb.LogRoot intact on disk and degrade cleanly to ReadOnlyForced = true.
                if (!fs.TryValidateDirtyLogTree(fullSnap, out string? logErr))
                    fs.ForceReadOnly($"corrupt/unreplayable log_root at 0x{fullSnap.Sb.LogRoot:x}: {logErr}");
                else
                    fs.ForceReadOnly($"dirty Linux log_root at 0x{fullSnap.Sb.LogRoot:x} (preserved intact; mount read-only until Linux replays)");
            }

            // Crash-recovery reopen barrier:
            // 1. Flush all writable member devices so any deferred post_sb_sync data/tree/superblock writes in the
            //    OS page cache become durable BEFORE treating the selected superblock as durable.
            // 2. If a prior torn power loss flushed only a subset of superblock mirrors (e.g., mirror 0 or mirror 1
            //    only), heal any lagging/corrupt superblock mirrors to fullSnap.Sb.Generation and sync them durably!
            if (!fs.ReadOnly)
            {
                devices.SyncAll();
                if (!fs.IsZoned && HealStaleSuperblockMirrorsOnWritableOpen(devices, fullSnap))
                    devices.SyncAll();
            }

            return fs;
        }
        catch
        {
            fs.Dispose();
            throw;
        }
    }

    private static void ValidateAllChunksDegraded(ChunkMap chunks, DeviceSet devices, bool allowDegraded, out List<ulong> missingIds)
    {
        var missingSet = new HashSet<ulong>();
        foreach (var c in chunks.Chunks)
        {
            bool ok = ChunkMap.ValidateChunkDegraded(c, devices.HasDevice, out var cMiss, out string? err);
            foreach (ulong id in cMiss)
                missingSet.Add(id);
            if (!ok)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: degraded redundancy check failed: {err}");
            if (!allowDegraded && cMiss.Count > 0)
                throw new BtrfsException(
                    BtrfsErrorKind.CorruptData,
                    $"btrfs: chunk 0x{c.Logical:x} ({BtrfsFormatting.BlockGroupFlagsString(c.Type)}) references missing member dev_id=[{string.Join(",", cMiss)}] (pass -degraded)");
        }
        missingIds = missingSet.Order().ToList();
    }

    public IReadOnlyList<DevItem> AllDevices()
    {
        using var lease = AcquireSnapshotLease();
        return lease.Snapshot.DevItems.Values.OrderBy(d => d.DevId).Select(d => d.Clone()).ToArray();
    }

    internal void WriteSuperblockMirrors(Superblock sb, IReadOnlyDictionary<ulong, DevItem> devItems, ulong priorityFirstDevId = 0)
    {
        void WriteOne(MemberDevice member)
        {
            var devSb = sb.Clone();
            long devLimit = member.Device.Size;
            if (devItems.TryGetValue(member.DevId, out var di))
            {
                devSb.DevItem = di.Clone();
                if (di.TotalBytes > 0 && (long)di.TotalBytes < devLimit)
                    devLimit = (long)di.TotalBytes;
            }
            if (IsZoned)
            {
                var zd = ZonedFormatting.AsZoned(member.Device)
                    ?? throw new BtrfsException(BtrfsErrorKind.Unsupported, $"btrfs zoned: devid={member.DevId} is not a zoned device");
                BtrfsZoned.WriteSuperblock(member.Device, zd, devSb, Metrics, Options.EventLog);
                return;
            }
            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize > devLimit)
                    continue;
                byte[] rawSb = devSb.Marshal((ulong)sbOff);
                int written = member.Device.WriteAt(rawSb, sbOff);
                if (written != rawSb.Length)
                    throw new IOException($"btrfs: short superblock write on devid={member.DevId} at 0x{sbOff:x} (wrote {written}/{rawSb.Length} bytes)");
            }
        }

        // When adding a new device, write and sync the new device's superblocks FIRST so a torn crash
        // never leaves existing members declaring NumDevices=N+1 while the new member has no superblock.
        if (priorityFirstDevId != 0 && Devices.TryGetMember(priorityFirstDevId, out var prioMember) && prioMember is not null)
        {
            WriteOne(prioMember);
            prioMember.Device.Sync();
        }

        foreach (var member in Devices.Members)
        {
            if (priorityFirstDevId != 0 && member.DevId == priorityFirstDevId)
                continue;
            WriteOne(member);
        }
        if (IsZoned)
            BtrfsZoned.RefreshActiveZones(this);
    }

    private static bool HealStaleSuperblockMirrorsOnWritableOpen(DeviceSet devices, FsSnapshot snap)
    {
        bool healedAny = false;
        var buf = new byte[BtrfsConstants.SuperblockSize];
        foreach (var member in devices.Members)
        {
            var devSb = snap.Sb.Clone();
            long devLimit = member.Device.Size;
            if (snap.DevItems.TryGetValue(member.DevId, out var di))
            {
                devSb.DevItem = di.Clone();
                if (di.TotalBytes > 0 && (long)di.TotalBytes < devLimit)
                    devLimit = (long)di.TotalBytes;
            }

            foreach (long sbOff in BtrfsConstants.SuperblockOffsets)
            {
                if (sbOff + BtrfsConstants.SuperblockSize > devLimit)
                    continue;
                bool needsHeal = false;
                try
                {
                    member.Device.ReadAt(buf, sbOff);
                    var existing = Superblock.Parse(buf, (ulong)sbOff);
                    if (existing.Generation != snap.Sb.Generation ||
                        !existing.Label.AsSpan().SequenceEqual(snap.Sb.Label))
                    {
                        needsHeal = true;
                    }
                }
                catch
                {
                    needsHeal = true;
                }

                if (needsHeal)
                {
                    byte[] rawSb = devSb.Marshal((ulong)sbOff);
                    int written = member.Device.WriteAt(rawSb, sbOff);
                    if (written != rawSb.Length)
                        throw new IOException($"btrfs: short superblock heal write on devid={member.DevId} at 0x{sbOff:x} (wrote {written}/{rawSb.Length} bytes)");
                    healedAny = true;
                }
            }
        }
        return healedAny;
    }

    private FsSnapshot BuildInitialSnapshot(Superblock sb, ChunkMap chunks, byte[] chunkTreeUuid, Dictionary<ulong, DevItem> devItems)
    {
        var tempSnap = new FsSnapshot
        {
            Sb = sb,
            ChunksMap = chunks,
            ChunkTreeUuid = chunkTreeUuid,
            ExtentRoot = new RootItem(),
            DevRoot = new RootItem(),
            CsumRoot = new RootItem(),
            FreeSpaceRoot = new RootItem(),
            HasFreeSpace = false,
            BlockGroupRoot = new RootItem(),
            HasBlockGroup = false,
            UuidRoot = new RootItem(),
            HasUuidTree = false,
            QuotaRoot = new RootItem(),
            HasQuotaTree = false,
            HasSimpleQuota = false,
            RaidStripeRoot = new RootItem(),
            HasRaidStripeTree = false,
            ExtraRoots = [],
            DevItems = devItems,
            Subvols = [],
            SubvolLinks = [],
            DefaultSubvol = BtrfsConstants.FsTreeObjectId,
        };

        RootItem extentRoot = new(), devRoot = new(), csumRoot = new(), freeSpaceRoot = new(), blockGroupRoot = new(), uuidRoot = new(), quotaRoot = new(), raidStripeRoot = new();
        bool hasFreeSpace = false, hasBlockGroup = false, hasUuidTree = false, hasQuotaTree = false, hasRaidStripeTree = false;
        var extraRoots = new Dictionary<ulong, RootItem>();
        var subvols = new Dictionary<ulong, RootItem>();
        var subvolLinks = new Dictionary<SubvolLinkKey, ulong>();

        ScanRangeSnap(
            tempSnap,
            sb.Root,
            new DiskKey(0, 0, 0),
            new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue),
            item =>
            {
                if (item.Key.Type == BtrfsConstants.RootBackrefKey)
                {
                    var rr = RootRef.Parse(item.Span);
                    subvolLinks[new SubvolLinkKey(item.Key.Offset, rr.DirId, rr.Name)] = item.Key.ObjectId;
                    return true;
                }
                if (item.Key.Type != BtrfsConstants.RootItemKey)
                    return true;

                var ri = RootItem.Parse(item.Span);
                switch (item.Key.ObjectId)
                {
                    case BtrfsConstants.ExtentTreeObjectId: extentRoot = ri; break;
                    case BtrfsConstants.DevTreeObjectId: devRoot = ri; break;
                    case BtrfsConstants.CsumTreeObjectId: csumRoot = ri; break;
                    case BtrfsConstants.QuotaTreeObjectId: quotaRoot = ri; hasQuotaTree = true; break;
                    case BtrfsConstants.UuidTreeObjectId: uuidRoot = ri; hasUuidTree = true; break;
                    case BtrfsConstants.FreeSpaceTreeObjectId: freeSpaceRoot = ri; hasFreeSpace = true; break;
                    case BtrfsConstants.BlockGroupTreeObjectId: blockGroupRoot = ri; hasBlockGroup = true; break;
                    case BtrfsConstants.RaidStripeTreeObjectId: raidStripeRoot = ri; hasRaidStripeTree = true; break;
                    default:
                        if (item.Key.ObjectId == BtrfsConstants.FsTreeObjectId ||
                            (item.Key.ObjectId >= BtrfsConstants.FirstFreeObjectId && item.Key.ObjectId <= BtrfsConstants.LastFreeObjectId))
                        {
                            subvols[item.Key.ObjectId] = ri;
                        }
                        else if (ri.Bytenr != 0)
                        {
                            extraRoots[item.Key.ObjectId] = ri;
                        }
                        break;
                }
                return true;
            });

        ulong defaultSubvol = BtrfsConstants.FsTreeObjectId;
        ulong defHash = Checksums.NameHash("default"u8);
        if (SearchSnap(tempSnap, sb.Root, new DiskKey(sb.RootDirObjectId, BtrfsConstants.DirItemKey, defHash), out var defItem))
        {
            foreach (var di in DirItem.ParseAll(defItem.Span))
            {
                if (di.Name == "default" && di.Location.Type == BtrfsConstants.RootItemKey)
                {
                    defaultSubvol = di.Location.ObjectId;
                    break;
                }
            }
        }
        if (!subvols.ContainsKey(defaultSubvol))
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: default subvolume {defaultSubvol} not found in root tree");

        bool hasSimpleQuota = hasQuotaTree && (sb.IncompatFlags & BtrfsConstants.IncompatSimpleQuota) != 0;

        return new FsSnapshot
        {
            Sb = sb,
            ChunksMap = chunks,
            ChunkTreeUuid = chunkTreeUuid,
            ExtentRoot = extentRoot,
            DevRoot = devRoot,
            CsumRoot = csumRoot,
            FreeSpaceRoot = freeSpaceRoot,
            HasFreeSpace = hasFreeSpace,
            BlockGroupRoot = blockGroupRoot,
            HasBlockGroup = hasBlockGroup,
            UuidRoot = uuidRoot,
            HasUuidTree = hasUuidTree,
            QuotaRoot = quotaRoot,
            HasQuotaTree = hasQuotaTree,
            HasSimpleQuota = hasSimpleQuota,
            RaidStripeRoot = raidStripeRoot,
            HasRaidStripeTree = hasRaidStripeTree,
            ExtraRoots = extraRoots,
            DevItems = devItems,
            Subvols = subvols,
            SubvolLinks = subvolLinks,
            DefaultSubvol = defaultSubvol,
        };
    }

    internal static Superblock ReadBestSuperblock(IBlockDevice dev)
    {
        var zd = ZonedFormatting.AsZoned(dev);
        if (zd is not null)
        {
            try
            {
                return BtrfsZoned.ReadBestSuperblock(dev, zd);
            }
            catch
            {
                if (zd.ZonedInfo.Model == ZonedModel.HostManaged)
                    throw;
            }
        }
        Superblock? best = null;
        Exception? lastErr = null;
        var buf = new byte[BtrfsConstants.SuperblockSize];
        foreach (long off in BtrfsConstants.SuperblockOffsets)
        {
            if (off + BtrfsConstants.SuperblockSize > dev.Size)
                continue;
            try
            {
                dev.ReadAt(buf, off);
                var sb = Superblock.Parse(buf, (ulong)off);
                if (best is null || sb.Generation > best.Generation)
                    best = sb;
            }
            catch (Exception ex)
            {
                lastErr = ex;
            }
        }
        if (best is null)
            throw lastErr is not null
                ? new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: no valid superblock found: {lastErr.Message}", lastErr)
                : new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: device too small ({dev.Size} bytes) for superblock");
        return best;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal FsSnapshot CurrentSnapshot() => Volatile.Read(ref _snapshot);

    public Superblock Superblock => CurrentSnapshot().Sb.Clone();
    public ChunkItem[] Chunks => CurrentSnapshot().ChunksMap.Chunks;
    public ulong DefaultSubvolId => CurrentSnapshot().DefaultSubvol;
    public bool HasDirtyLogTree => CurrentSnapshot().Sb.LogRoot != 0;

    private void OnBackgroundFlushTimer(object? state)
    {
        if (Volatile.Read(ref _disposed) != 0)
            return;
        if (Volatile.Read(ref _stickyWriteError) is not null)
            return;
        if (Volatile.Read(ref _hasDirtyData) == 0 && Volatile.Read(ref _hasStagedTx) == 0)
            return;
        TriggerBackgroundFlush(WritebackTrigger.Timer);
    }

    internal void TriggerBackgroundFlush(WritebackTrigger trigger)
    {
        if (Volatile.Read(ref _disposed) != 0 || ReadOnly || Volatile.Read(ref _stickyWriteError) is not null)
            return;
        Volatile.Write(ref _bgFlushRequested, 1);
        if (Interlocked.CompareExchange(ref _bgFlushRunning, 1, 0) != 0)
            return;
        Metrics.RecordTrigger(trigger);
        ThreadPool.UnsafeQueueUserWorkItem(static obj => ((BtrfsFileSystem)obj!).RunBackgroundFlushLoop(), this, preferLocal: false);
    }

    private void RunBackgroundFlushLoop()
    {
        try
        {
            while (Volatile.Read(ref _disposed) == 0 && !ReadOnly && Volatile.Read(ref _stickyWriteError) is null)
            {
                Volatile.Write(ref _bgFlushRequested, 0);
                bool hasWork = Volatile.Read(ref _hasDirtyData) != 0 ||
                               Volatile.Read(ref _hasStagedTx) != 0;
                if (!hasWork)
                    break;

                FlushInternal(WritebackTrigger.Threshold, recordTrigger: false);

                if (Volatile.Read(ref _bgFlushRequested) == 0 &&
                    Volatile.Read(ref _totalDirtyBytes) < Options.DirtyFlushThresholdBytes &&
                    Volatile.Read(ref _totalDirtyAllocatedBytes) < Options.DirtyFlushThresholdBytes)
                    break;
                Metrics.RecordTrigger(WritebackTrigger.Threshold);
            }
        }
        catch (Exception ex)
        {
            // WB-ASYNC-LOSS: preserve sticky error so subsequent Flush()/writes/unmount fail loudly.
            RecordStickyWriteError(ex);
        }
        finally
        {
            Volatile.Write(ref _bgFlushRunning, 0);
            if (Volatile.Read(ref _bgFlushRequested) != 0 &&
                Volatile.Read(ref _disposed) == 0 &&
                !ReadOnly &&
                Volatile.Read(ref _stickyWriteError) is null &&
                (Volatile.Read(ref _hasDirtyData) != 0 || Volatile.Read(ref _hasStagedTx) != 0) &&
                Interlocked.CompareExchange(ref _bgFlushRunning, 1, 0) == 0)
            {
                ThreadPool.UnsafeQueueUserWorkItem(static obj => ((BtrfsFileSystem)obj!).RunBackgroundFlushLoop(), this, preferLocal: false);
            }
        }
    }

    public void Dispose()
    {
        // Stop and join any active online maintenance worker (async or sync discard) cleanly
        // before marking FS disposed so in-flight COW commits finish durably before unmount flush.
        Maintenance.Shutdown();

        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;

        if (_bgFlushTimer is not null)
        {
            using var done = new ManualResetEvent(false);
            if (_bgFlushTimer.Dispose(done))
                done.WaitOne(TimeSpan.FromSeconds(5));
        }

        if (!ReadOnly)
        {
            try { FlushInternal(WritebackTrigger.Unmount); }
            catch (Exception ex) { RecordStickyWriteError(ex); }
        }

        lock (_wbLock)
        {
            foreach (var df in _dirtyFiles.Values)
                df.Dispose();
            _dirtyFiles.Clear();
            Volatile.Write(ref _totalDirtyBytes, 0);
            Volatile.Write(ref _flushingBytes, 0);
            Volatile.Write(ref _totalDirtyAllocatedBytes, 0);
            Volatile.Write(ref _flushingAllocatedBytes, 0);
            Volatile.Write(ref _hasDirtyData, 0);
        }
        NodeCache.Clear();
        _compressedExtentCache.Clear();
        Volatile.Write(ref _inFlightNodes, null);
        _readerSlots.Dispose();
        lock (_readerRegLock)
            _readerRegistry.Clear();
    }

    // --- Snapshot-Leased B-tree Read Operations (Generation-Verified) ---

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal TreeNode ReadNodeSnap(FsSnapshot snap, ulong logical, ulong expectedGen = 0)
    {
        if (snap.StagedNodes is { } staged && staged.TryGetValue(logical, out var stagedNode))
        {
            if (expectedGen != 0 && stagedNode.Header.Generation != expectedGen)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: staged node 0x{logical:x} generation mismatch (got {stagedNode.Header.Generation}, want {expectedGen})");
            return stagedNode;
        }
        if (Volatile.Read(ref _inFlightNodes) is { } inFlight &&
            snap.Sb.Generation >= inFlight.Generation &&
            inFlight.Nodes.TryGetValue(logical, out var inFlightNode))
        {
            if (expectedGen == 0 || inFlightNode.Header.Generation == expectedGen)
                return inFlightNode;
        }
        if (NodeCache.TryGet(logical, out var cached) &&
            (expectedGen == 0 || cached.Header.Generation == expectedGen))
        {
            return cached;
        }
        return ReadNodeMissSnap(snap, logical, expectedGen);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private TreeNode ReadNodeMissSnap(FsSnapshot snap, ulong logical, ulong expectedGen = 0)
    {
        var buf = new byte[snap.Sb.NodeSize];
        ReadOnlySpan<byte> metaUuid = snap.Sb.EffectiveMetadataUuid;
        var chunk = snap.ChunksMap.FindChunk(logical, (ulong)buf.Length);

        if (Raid56.IsRaid56Profile(chunk.Type))
        {
            byte[] metaUuidArr = metaUuid.ToArray();
            ushort csumType = snap.Sb.CsumType;
            TreeNode? parsed = null;
            bool allowHeal = !ReadOnly && Volatile.Read(ref _commitIndeterminate) == 0 && !_metaLock.IsHeldByCurrentThread;
            // Read with parity reconstruction (deferring self-heal write under TryEnter(_commitLock) to preserve lock order).
            bool neededRebuild = false;
            long prevRebuilds = Volatile.Read(ref Metrics.Raid56ReadRebuilds);
            Raid56.ReadBlock(
                Devices, chunk, logical, buf,
                cand =>
                {
                    try
                    {
                        var n = TreeNode.ParseOwned(cand.ToArray(), csumType, metaUuidArr, logical);
                        if (expectedGen != 0 && n.Header.Generation != expectedGen)
                            return false;
                        parsed = n;
                        return true;
                    }
                    catch { return false; }
                },
                heal: false,
                metrics: Metrics);
            neededRebuild = Volatile.Read(ref Metrics.Raid56ReadRebuilds) > prevRebuilds;
            if (neededRebuild && allowHeal && _commitLock.TryEnter())
            {
                try
                {
                    if (!ReadOnly && (_committedSnap is null || ReferenceEquals(snap, _committedSnap)))
                    {
                        var slices = Raid56.SplitSlices(chunk, logical, (ulong)buf.Length);
                        if (slices.Count == 1 && Devices.TryGetDevice(slices[0].Target.DevId, out var badDev) && badDev is not null && !badDev.ReadOnly)
                        {
                            try
                            {
                                badDev.WriteAt(buf, slices[0].Target.PhysOffset);
                                badDev.Sync();
                                Interlocked.Increment(ref _selfHealedBlocks);
                            }
                            catch { }
                        }
                    }
                }
                finally { _commitLock.Exit(); }
            }
            if (parsed is null)
                parsed = TreeNode.ParseOwned(buf, csumType, metaUuidArr, logical);
            NodeCache.Put(logical, parsed, 1);
            return parsed;
        }

        Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
        int count = ChunkMap.MapStripeSegment(chunk, logical, (ulong)buf.Length, reps, out ulong segLen);

        if (segLen == (ulong)buf.Length)
        {
            Exception? lastErr = null;
            int failedMask = 0;
            for (int i = 0; i < count; i++)
            {
                try
                {
                    Devices.GetDevice(reps[i].DevId).ReadAt(buf, reps[i].PhysOffset);
                    var parsed = TreeNode.ParseOwned(buf, snap.Sb.CsumType, metaUuid, logical);
                    if (expectedGen != 0 && parsed.Header.Generation != expectedGen)
                        throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{logical:x} generation mismatch (got {parsed.Header.Generation}, want {expectedGen})");

                    // Read-time self-healing: non-blocking TryEnter(_commitLock) + never invert _metaLock -> _commitLock
                    // lock order (prevents AB-BA deadlock when RunMetadataTx reads a degraded DUP/RAID1 tree block during Stage 3).
                    if (!ReadOnly && failedMask != 0 && Volatile.Read(ref _commitIndeterminate) == 0 && !_metaLock.IsHeldByCurrentThread)
                    {
                        if (_commitLock.TryEnter())
                        {
                            try
                            {
                                if (!ReadOnly && (_committedSnap is null || ReferenceEquals(snap, _committedSnap)))
                                {
                                    for (int b = 0; b < i; b++)
                                    {
                                        if ((failedMask & (1 << b)) == 0) continue;
                                        try
                                        {
                                            var badDev = Devices.GetDevice(reps[b].DevId);
                                            if (BtrfsZoned.IsPhysicalOffsetSequential(badDev, (ulong)reps[b].PhysOffset))
                                                continue;
                                            badDev.WriteAt(buf, reps[b].PhysOffset);
                                            badDev.Sync();
                                            Interlocked.Increment(ref _selfHealedBlocks);
                                        }
                                        catch { }
                                    }
                                }
                            }
                            finally
                            {
                                _commitLock.Exit();
                            }
                        }
                    }

                    NodeCache.Put(logical, parsed, 1);
                    return parsed;
                }
                catch (Exception ex)
                {
                    failedMask |= 1 << i;
                    lastErr = ex;
                }
            }
            throw lastErr ?? new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: failed to read tree block 0x{logical:x}");
        }

        // Fallback when nodeSize crosses stripe boundary (rare custom stripe_len < node_size).
        snap.ChunksMap.ReadLogical(Devices, logical, buf);
        var fallbackParsed = TreeNode.ParseOwned(buf, snap.Sb.CsumType, metaUuid, logical);
        if (expectedGen != 0 && fallbackParsed.Header.Generation != expectedGen)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: tree block 0x{logical:x} generation mismatch (got {fallbackParsed.Header.Generation}, want {expectedGen})");
        NodeCache.Put(logical, fallbackParsed, 1);
        return fallbackParsed;
    }

    internal bool SearchSnap(FsSnapshot snap, ulong rootBytenr, DiskKey target, out LeafItem result)
    {
        ulong cur = rootBytenr;
        ulong expectedGen = 0;
        while (true)
        {
            var node = ReadNodeSnap(snap, cur, expectedGen);
            if (node.Header.Level == 0)
            {
                var items = CollectionsMarshal.AsSpan(node.Items);
                int idx = LowerBoundItems(items, target);
                if (idx < items.Length && items[idx].Key == target)
                {
                    result = items[idx];
                    return true;
                }
                result = default;
                return false;
            }
            var ptrs = CollectionsMarshal.AsSpan(node.KeyPtrs);
            if (ptrs.Length == 0)
            {
                result = default;
                return false;
            }
            int childIdx = UpperBoundKeyPtrs(ptrs, target) - 1;
            if (childIdx < 0)
            {
                result = default;
                return false;
            }
            cur = ptrs[childIdx].BlockPtr;
            expectedGen = ptrs[childIdx].Generation;
        }
    }

    internal bool SearchLowerSnap(FsSnapshot snap, ulong rootBytenr, DiskKey target, out LeafItem result)
    {
        return SearchLowerNodeSnap(snap, rootBytenr, 0, target, out result);
    }

    private bool SearchLowerNodeSnap(FsSnapshot snap, ulong bytenr, ulong expectedGen, DiskKey target, out LeafItem result)
    {
        var node = ReadNodeSnap(snap, bytenr, expectedGen);
        if (node.Header.Level == 0)
        {
            var items = CollectionsMarshal.AsSpan(node.Items);
            int idx = UpperBoundItems(items, target) - 1;
            if (idx < 0)
            {
                result = default;
                return false;
            }
            result = items[idx];
            return true;
        }
        var ptrs = CollectionsMarshal.AsSpan(node.KeyPtrs);
        if (ptrs.Length == 0)
        {
            result = default;
            return false;
        }
        int childIdx = UpperBoundKeyPtrs(ptrs, target) - 1;
        if (childIdx < 0)
        {
            result = default;
            return false;
        }
        for (int i = childIdx; i >= 0; i--)
        {
            if (SearchLowerNodeSnap(snap, ptrs[i].BlockPtr, ptrs[i].Generation, target, out result))
                return true;
        }
        result = default;
        return false;
    }

    internal void ScanRangeSnap(FsSnapshot snap, ulong rootBytenr, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor)
    {
        long ignored = 0;
        ScanRangeNodeSnap(snap, rootBytenr, 0, minKey, maxKey, visitor, ref ignored);
    }

    internal void ScanRangeSnapCounted(FsSnapshot snap, ulong rootBytenr, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor, out long nodesVisited)
    {
        nodesVisited = 0;
        ScanRangeNodeSnap(snap, rootBytenr, 0, minKey, maxKey, visitor, ref nodesVisited);
    }

    private bool ScanRangeNodeSnap(FsSnapshot snap, ulong bytenr, ulong expectedGen, DiskKey minKey, DiskKey maxKey, Func<LeafItem, bool> visitor, ref long nodesVisited)
    {
        var node = ReadNodeSnap(snap, bytenr, expectedGen);
        nodesVisited++;
        if (node.Header.Level == 0)
        {
            var items = node.Items;
            int start = LowerBoundItems(CollectionsMarshal.AsSpan(items), minKey);
            for (int i = start; i < items.Count; i++)
            {
                var item = items[i];
                if (item.Key.CompareTo(maxKey) > 0)
                    return false;
                if (!visitor(item))
                    return false;
            }
            return true;
        }
        var ptrs = node.KeyPtrs;
        if (ptrs.Count == 0)
            return true;

        int startChild = UpperBoundKeyPtrs(CollectionsMarshal.AsSpan(ptrs), minKey) - 1;
        if (startChild < 0) startChild = 0;

        for (int i = startChild; i < ptrs.Count; i++)
        {
            if (ptrs[i].Key.CompareTo(maxKey) > 0)
                return false;
            if (!ScanRangeNodeSnap(snap, ptrs[i].BlockPtr, ptrs[i].Generation, minKey, maxKey, visitor, ref nodesVisited))
                return false;
        }
        return true;
    }

    internal void WalkTreeBlocksSnap(FsSnapshot snap, ulong bytenr, HashSet<ulong> visited, Action<TreeNode>? visitor, ulong expectedGen = 0)
    {
        if (!visited.Add(bytenr))
            return;
        var node = ReadNodeSnap(snap, bytenr, expectedGen);
        visitor?.Invoke(node);
        if (node.Header.Level > 0)
        {
            foreach (var kp in node.KeyPtrs)
                WalkTreeBlocksSnap(snap, kp.BlockPtr, visited, visitor, kp.Generation);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static int LowerBoundItems(ReadOnlySpan<LeafItem> items, DiskKey target)
    {
        int lo = 0, hi = items.Length;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (items[mid].Key.CompareTo(target) < 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static int UpperBoundItems(ReadOnlySpan<LeafItem> items, DiskKey target)
    {
        int lo = 0, hi = items.Length;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (items[mid].Key.CompareTo(target) <= 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static int UpperBoundKeyPtrs(ReadOnlySpan<KeyPtr> ptrs, DiskKey target)
    {
        int lo = 0, hi = ptrs.Length;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (ptrs[mid].Key.CompareTo(target) <= 0) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    // --- Path & Metadata Queries ---

    internal static string[] SplitPath(string p)
    {
        string norm = p.Replace('\\', '/');
        var stack = new List<string>();
        foreach (string rawSeg in norm.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (rawSeg == ".") continue;
            if (rawSeg == "..")
            {
                if (stack.Count > 0) stack.RemoveAt(stack.Count - 1);
                continue;
            }
            stack.Add(rawSeg);
        }
        return stack.ToArray();
    }

    private bool LookupInDirLocationSnap(
        FsSnapshot snap,
        ulong subvolId,
        ulong dirIno,
        ReadOnlySpan<char> name,
        out DiskKey location,
        out byte type)
    {
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");

        int maxBytes = Encoding.UTF8.GetMaxByteCount(name.Length);
        Span<byte> nameBuf = maxBytes <= 512 ? stackalloc byte[512] : new byte[maxBytes];
        int written = Encoding.UTF8.GetBytes(name, nameBuf);
        ReadOnlySpan<byte> utf8 = nameBuf[..written];
        ulong hash = Checksums.NameHash(utf8);

        var key = new DiskKey(dirIno, BtrfsConstants.DirItemKey, hash);
        if (!SearchSnap(snap, ri.Bytenr, key, out var item))
        {
            location = default;
            type = 0;
            return false;
        }
        return DirItem.TryFindLocationByUtf8Name(item.Span, utf8, out location, out type);
    }

    private bool LookupInDirSnap(FsSnapshot snap, ulong subvolId, ulong dirIno, string name, out DirItem result)
    {
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");

        int maxBytes = Encoding.UTF8.GetMaxByteCount(name.Length);
        Span<byte> nameBuf = maxBytes <= 512 ? stackalloc byte[512] : new byte[maxBytes];
        int written = Encoding.UTF8.GetBytes(name, nameBuf);
        ulong hash = Checksums.NameHash(nameBuf[..written]);

        var key = new DiskKey(dirIno, BtrfsConstants.DirItemKey, hash);
        if (!SearchSnap(snap, ri.Bytenr, key, out var item))
        {
            result = default!;
            return false;
        }
        foreach (var di in DirItem.ParseAll(item.Span))
        {
            if (di.Name == name)
            {
                result = di;
                return true;
            }
        }
        result = default!;
        return false;
    }

    private InodeItem GetInodeSnap(FsSnapshot snap, ulong subvolId, ulong ino)
    {
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
            return new InodeItem { Mode = BtrfsConstants.ModeDir | 0x16D, NLink = 2 };

        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
        var key = new DiskKey(ino, BtrfsConstants.InodeItemKey, 0);
        if (!SearchSnap(snap, ri.Bytenr, key, out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} in subvol {subvolId} not found");
        return InodeItem.Parse(item.Span);
    }

    private ResolvedInode ResolvePathSnap(FsSnapshot snap, ulong startSubvol, string p)
    {
        var parts = SplitPath(p);
        ulong curSubvol = startSubvol;
        if (!snap.Subvols.TryGetValue(curSubvol, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {curSubvol} not found");

        ulong curIno = ri.RootDirId;
        string curName = "/";
        bool curStub = false;

        foreach (string comp in parts)
        {
            if (curStub)
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {p}");
            var inode = GetInodeSnap(snap, curSubvol, curIno);
            if (!inode.IsDir)
                throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {comp}");
            if (!LookupInDirSnap(snap, curSubvol, curIno, comp, out var di))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: not found: {p}");

            if (di.Location.Type == BtrfsConstants.RootItemKey)
            {
                if (snap.SubvolLinks.TryGetValue(new SubvolLinkKey(curSubvol, curIno, comp), out ulong linkId) &&
                    linkId == di.Location.ObjectId)
                {
                    if (!snap.Subvols.TryGetValue(di.Location.ObjectId, out var childSv))
                        throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {di.Location.ObjectId} not found");
                    curSubvol = di.Location.ObjectId;
                    curIno = childSv.RootDirId;
                    curStub = false;
                }
                else
                {
                    curIno = BtrfsConstants.EmptySubvolDirObjectId;
                    curStub = true;
                }
            }
            else if (di.Location.ObjectId == BtrfsConstants.EmptySubvolDirObjectId)
            {
                curIno = BtrfsConstants.EmptySubvolDirObjectId;
                curStub = true;
            }
            else
            {
                curIno = di.Location.ObjectId;
                curStub = false;
            }
            curName = comp;
        }

        var finalInode = GetInodeSnap(snap, curSubvol, curIno);
        return new ResolvedInode(curSubvol, curIno, curName, finalInode, curStub);
    }

    private static byte ModeToFileType(uint mode) => (mode & BtrfsConstants.ModeTypeMask) switch
    {
        BtrfsConstants.ModeReg => BtrfsConstants.FtRegFile,
        BtrfsConstants.ModeDir => BtrfsConstants.FtDir,
        BtrfsConstants.ModeSymlink => BtrfsConstants.FtSymlink,
        BtrfsConstants.ModeFifo => BtrfsConstants.FtFifo,
        BtrfsConstants.ModeChrDev => BtrfsConstants.FtChrDev,
        BtrfsConstants.ModeBlkDev => BtrfsConstants.FtBlkDev,
        BtrfsConstants.ModeSock => BtrfsConstants.FtSock,
        _ => BtrfsConstants.FtUnknown,
    };

    private static BtrfsFileInfo FileInfoFromInode(ulong subvolId, ulong ino, string name, InodeItem item) => new(
        subvolId,
        ino,
        name,
        item.Size,
        item.NBytes,
        item.NLink,
        item.Uid,
        item.Gid,
        item.Mode,
        item.Flags,
        ModeToFileType(item.Mode),
        item.ATime.ToDateTimeUtc(),
        item.MTime.ToDateTimeUtc(),
        item.CTime.ToDateTimeUtc(),
        item.OTime.ToDateTimeUtc());

    private BtrfsFileInfo ApplyDirtyMetadataOverlay(BtrfsFileInfo fi)
    {
        if (Volatile.Read(ref _hasDirtyData) == 0)
            return fi;

        var key = new InodeKey(fi.SubvolId, fi.Ino);
        lock (_wbLock)
        {
            _dirtyFiles.TryGetValue(key, out var dirty);
            DirtyFileState? flushing = null;
            _flushingFiles?.TryGetValue(key, out flushing);
            var primary = dirty ?? flushing;
            if (primary is null)
                return fi;

            return fi with
            {
                Size = primary.LogicalSize,
                ATime = dirty?.PendingATime ?? flushing?.PendingATime ?? fi.ATime,
                MTime = dirty?.PendingMTime ?? flushing?.PendingMTime ?? fi.MTime,
                CTime = dirty?.PendingCTime ?? flushing?.PendingCTime ?? fi.CTime,
            };
        }
    }

    public BtrfsFileInfo Stat(string path) => StatInSubvol(DefaultSubvolId, path);

    public BtrfsFileInfo StatInSubvol(ulong subvolId, string path)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var r = ResolvePathSnap(snap, subvolId, path);
        return ApplyDirtyMetadataOverlay(FileInfoFromInode(r.SubvolId, r.Ino, r.Name, r.Item));
    }

    /// <summary>
    /// Exception-free Stat for hot path lookups (avoids throwing BtrfsException(NotFound/NotDir) on missing entries).
    /// </summary>
    public bool TryStat(string path, out BtrfsFileInfo fi) =>
        TryStatInSubvol(DefaultSubvolId, path, out fi, out _);

    public bool TryStat(string path, out BtrfsFileInfo fi, out BtrfsErrorKind errorKind) =>
        TryStatInSubvol(DefaultSubvolId, path, out fi, out errorKind);

    public bool TryStatInSubvol(ulong subvolId, string path, out BtrfsFileInfo fi, out BtrfsErrorKind errorKind)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        if (!TryResolvePathSnap(snap, subvolId, path, out var curSubvol, out var curIno, out var curName, out var curStub, out var finalSpan, out errorKind))
        {
            fi = default;
            return false;
        }
        BtrfsFileInfo rawFi = curStub
            ? new BtrfsFileInfo(curSubvol, BtrfsConstants.EmptySubvolDirObjectId, curName, 0, 0, 2, 0, 0,
                BtrfsConstants.ModeDir | 0x16D, 0, BtrfsConstants.FtDir, default, default, default, default)
            : ParseFileInfoDirect(curSubvol, curIno, curName, finalSpan);
        fi = ApplyDirtyMetadataOverlay(rawFi);
        return true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private bool TryGetInodeSpanSnap(FsSnapshot snap, ulong subvolId, ulong ino, out ReadOnlySpan<byte> span)
    {
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
        {
            span = default;
            return false;
        }
        if (!SearchSnap(snap, ri.Bytenr, new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out var item))
        {
            span = default;
            return false;
        }
        span = item.Span;
        return true;
    }

    private bool TryResolvePathSnap(
        FsSnapshot snap,
        ulong startSubvol,
        string p,
        out ulong curSubvol,
        out ulong curIno,
        out string curName,
        out bool curStub,
        out ReadOnlySpan<byte> finalInodeSpan,
        out BtrfsErrorKind errorKind)
    {
        var parts = SplitPath(p);
        curSubvol = startSubvol;
        curName = "/";
        curStub = false;
        finalInodeSpan = default;

        if (!snap.Subvols.TryGetValue(curSubvol, out var ri))
        {
            curIno = 0;
            errorKind = BtrfsErrorKind.NotFound;
            return false;
        }
        curIno = ri.RootDirId;

        foreach (string comp in parts)
        {
            if (curStub)
            {
                errorKind = BtrfsErrorKind.NotFound;
                return false;
            }
            if (!TryGetInodeSpanSnap(snap, curSubvol, curIno, out var dirSpan))
            {
                errorKind = BtrfsErrorKind.NotFound;
                return false;
            }
            if (dirSpan.Length < BtrfsConstants.InodeItemSize)
                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inode item too short ({dirSpan.Length})");
            uint mode = BinaryPrimitives.ReadUInt32LittleEndian(dirSpan[0x34..0x38]);
            if ((mode & BtrfsConstants.ModeTypeMask) != BtrfsConstants.ModeDir)
            {
                errorKind = BtrfsErrorKind.NotDir;
                return false;
            }
            if (!LookupInDirSnap(snap, curSubvol, curIno, comp, out var di))
            {
                errorKind = BtrfsErrorKind.NotFound;
                return false;
            }
            if (!AdvanceDirItemSnap(snap, curSubvol, curIno, comp, di, out curSubvol, out curIno, out curStub))
            {
                errorKind = BtrfsErrorKind.NotFound;
                return false;
            }
            curName = comp;
        }

        if (!curStub)
        {
            if (!TryGetInodeSpanSnap(snap, curSubvol, curIno, out finalInodeSpan))
            {
                errorKind = BtrfsErrorKind.NotFound;
                return false;
            }
        }
        errorKind = default;
        return true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static bool AdvanceDirItemSnap(
        FsSnapshot snap,
        ulong parentSubvol,
        ulong parentIno,
        string entryName,
        DirItem di,
        out ulong nextSubvol,
        out ulong nextIno,
        out bool nextStub)
    {
        nextSubvol = parentSubvol;
        if (di.Location.Type == BtrfsConstants.RootItemKey)
        {
            if (snap.SubvolLinks.TryGetValue(new SubvolLinkKey(parentSubvol, parentIno, entryName), out ulong linkId) &&
                linkId == di.Location.ObjectId)
            {
                if (!snap.Subvols.TryGetValue(di.Location.ObjectId, out var childSv))
                {
                    nextIno = 0;
                    nextStub = false;
                    return false;
                }
                nextSubvol = di.Location.ObjectId;
                nextIno = childSv.RootDirId;
                nextStub = false;
                return true;
            }
            nextIno = BtrfsConstants.EmptySubvolDirObjectId;
            nextStub = true;
            return true;
        }
        if (di.Location.ObjectId == BtrfsConstants.EmptySubvolDirObjectId)
        {
            nextIno = BtrfsConstants.EmptySubvolDirObjectId;
            nextStub = true;
            return true;
        }
        nextIno = di.Location.ObjectId;
        nextStub = false;
        return true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static bool AdvanceDirLocationSnap(
        FsSnapshot snap,
        ulong parentSubvol,
        ulong parentIno,
        ReadOnlySpan<char> entryName,
        DiskKey location,
        out ulong nextSubvol,
        out ulong nextIno,
        out bool nextStub)
    {
        nextSubvol = parentSubvol;
        if (location.Type == BtrfsConstants.RootItemKey)
        {
            string entryStr = entryName.ToString();
            if (snap.SubvolLinks.TryGetValue(new SubvolLinkKey(parentSubvol, parentIno, entryStr), out ulong linkId) &&
                linkId == location.ObjectId)
            {
                if (!snap.Subvols.TryGetValue(location.ObjectId, out var childSv))
                {
                    nextIno = 0;
                    nextStub = false;
                    return false;
                }
                nextSubvol = location.ObjectId;
                nextIno = childSv.RootDirId;
                nextStub = false;
                return true;
            }
            nextIno = BtrfsConstants.EmptySubvolDirObjectId;
            nextStub = true;
            return true;
        }
        if (location.ObjectId == BtrfsConstants.EmptySubvolDirObjectId)
        {
            nextIno = BtrfsConstants.EmptySubvolDirObjectId;
            nextStub = true;
            return true;
        }
        nextIno = location.ObjectId;
        nextStub = false;
        return true;
    }

    internal List<string> ReadDirNamesByInoSnap(FsSnapshot snap, ulong subvolId, ulong dirIno)
    {
        var names = new List<string>();
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return names;

        var minKey = new DiskKey(dirIno, BtrfsConstants.DirIndexKey, 0);
        var maxKey = new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue);
        ScanRangeSnap(snap, ri.Bytenr, minKey, maxKey, item =>
        {
            foreach (var di in DirItem.ParseAll(item.Span))
                names.Add(di.Name);
            return true;
        });
        return names;
    }

    /// <summary>
    /// Single-pass, exception-free, allocation-minimized path resolution with zero-closure case-insensitive
    /// directory cache lookup (uses ReadOnlySpan&lt;char&gt; path segmentation and zero-alloc DirItem matching).
    /// </summary>
    internal bool TryResolvePathCaseInsensitive(
        ulong startSubvol,
        string mountRootPrefix,
        string fullBtrfsPath,
        bool caseSensitive,
        CaseInsensitiveDirLookup? caseLookup,
        out string resolvedPath,
        out BtrfsFileInfo fileInfo,
        out BtrfsErrorKind errorKind,
        out bool missingIntermediate)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;

        if (fullBtrfsPath == mountRootPrefix)
        {
            if (!TryResolvePathSnap(snap, startSubvol, fullBtrfsPath, out ulong rSv, out ulong rIno, out string rName, out bool rStub, out var rSpan, out errorKind))
            {
                resolvedPath = fullBtrfsPath;
                fileInfo = default;
                missingIntermediate = false;
                return false;
            }
            BtrfsFileInfo rawRoot = rStub
                ? new BtrfsFileInfo(rSv, BtrfsConstants.EmptySubvolDirObjectId, rName, 0, 0, 2, 0, 0,
                    BtrfsConstants.ModeDir | 0x16D, 0, BtrfsConstants.FtDir, default, default, default, default)
                : ParseFileInfoDirect(rSv, rIno, rName, rSpan);
            resolvedPath = fullBtrfsPath;
            fileInfo = ApplyDirtyMetadataOverlay(rawRoot);
            missingIntermediate = false;
            return true;
        }

        ulong curSubvol;
        ulong curIno;
        string curName;
        bool curStub;
        if (mountRootPrefix == "/")
        {
            curSubvol = startSubvol;
            if (!snap.Subvols.TryGetValue(curSubvol, out var rootRi))
            {
                resolvedPath = fullBtrfsPath;
                fileInfo = default;
                errorKind = BtrfsErrorKind.NotFound;
                missingIntermediate = true;
                return false;
            }
            curIno = rootRi.RootDirId;
            curName = "/";
            curStub = false;
        }
        else
        {
            if (!TryResolvePathSnap(snap, startSubvol, mountRootPrefix, out curSubvol, out curIno, out curName, out curStub, out _, out errorKind))
            {
                resolvedPath = fullBtrfsPath;
                fileInfo = default;
                missingIntermediate = true;
                return false;
            }
        }

        ReadOnlySpan<char> fullSpan = fullBtrfsPath.AsSpan();
        ReadOnlySpan<char> relSpan;
        if (mountRootPrefix == "/")
        {
            relSpan = fullSpan.TrimStart('/');
        }
        else if (fullSpan.Length > mountRootPrefix.Length &&
                 fullSpan.StartsWith(mountRootPrefix.AsSpan(), StringComparison.Ordinal) &&
                 fullSpan[mountRootPrefix.Length] == '/')
        {
            relSpan = fullSpan[(mountRootPrefix.Length + 1)..];
        }
        else
        {
            relSpan = ReadOnlySpan<char>.Empty;
        }

        // Stack-allocated path rewrite buffer used ONLY when a segment differs in casing from fullBtrfsPath.
        Span<char> rewriteStack = stackalloc char[512];
        char[]? rewriteHeap = null;
        int rewriteLen = 0;
        bool anyRewritten = false;

        static void AppendRewrite(Span<char> stackBuf, ref char[]? heapBuf, ref int len, ReadOnlySpan<char> text)
        {
            int needed = len + text.Length;
            if (heapBuf is null)
            {
                if (needed <= stackBuf.Length)
                {
                    text.CopyTo(stackBuf.Slice(len));
                    len = needed;
                    return;
                }
                heapBuf = ArrayPool<char>.Shared.Rent(Math.Max(needed, 1024));
                stackBuf[..len].CopyTo(heapBuf);
            }
            else if (needed > heapBuf.Length)
            {
                char[] bigger = ArrayPool<char>.Shared.Rent(Math.Max(needed, heapBuf.Length * 2));
                heapBuf.AsSpan(0, len).CopyTo(bigger);
                ArrayPool<char>.Shared.Return(heapBuf);
                heapBuf = bigger;
            }
            text.CopyTo(heapBuf.AsSpan(len));
            len = needed;
        }

        try
        {
            int pos = 0;
            int relLen = relSpan.Length;
            while (pos < relLen)
            {
                while (pos < relLen && relSpan[pos] == '/')
                    pos++;
                if (pos >= relLen)
                    break;

                int segStart = pos;
                while (pos < relLen && relSpan[pos] != '/')
                    pos++;
                ReadOnlySpan<char> partSpan = relSpan.Slice(segStart, pos - segStart);

                int look = pos;
                while (look < relLen && relSpan[look] == '/')
                    look++;
                bool isLast = look >= relLen;

                if (curStub)
                {
                    resolvedPath = fullBtrfsPath;
                    fileInfo = default;
                    errorKind = BtrfsErrorKind.NotFound;
                    missingIntermediate = !isLast;
                    return false;
                }

                if (!TryGetInodeSpanSnap(snap, curSubvol, curIno, out var dirSpan))
                {
                    resolvedPath = fullBtrfsPath;
                    fileInfo = default;
                    errorKind = BtrfsErrorKind.NotFound;
                    missingIntermediate = !isLast;
                    return false;
                }
                if (dirSpan.Length < BtrfsConstants.InodeItemSize)
                    throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inode item too short ({dirSpan.Length})");
                uint curMode = BinaryPrimitives.ReadUInt32LittleEndian(dirSpan[0x34..0x38]);
                if ((curMode & BtrfsConstants.ModeTypeMask) != BtrfsConstants.ModeDir)
                {
                    resolvedPath = fullBtrfsPath;
                    fileInfo = default;
                    errorKind = BtrfsErrorKind.NotDir;
                    missingIntermediate = !isLast;
                    return false;
                }

                string? matchedName = null;
                ReadOnlySpan<char> effectiveSpan = partSpan;
                if (!LookupInDirLocationSnap(snap, curSubvol, curIno, partSpan, out var loc, out _))
                {
                    if (caseSensitive)
                    {
                        resolvedPath = fullBtrfsPath;
                        fileInfo = default;
                        errorKind = BtrfsErrorKind.NotFound;
                        missingIntermediate = !isLast;
                        return false;
                    }

                    if (caseLookup is not null)
                    {
                        DirStamp stamp = DirStamp.ParseFromSpan(dirSpan);
                        caseLookup(curSubvol, curIno, stamp, partSpan, this, snap, out matchedName);
                    }
                    else
                    {
                        if (!IsDirCaseSensitiveSnap(snap, curSubvol, curIno))
                        {
                            foreach (string cand in ReadDirNamesByInoSnap(snap, curSubvol, curIno))
                            {
                                if (CpuCapabilities.EqualsDirectoryNameIgnoreCase(cand, partSpan))
                                {
                                    matchedName = cand;
                                    break;
                                }
                            }
                        }
                    }

                    if (matchedName is null || !LookupInDirLocationSnap(snap, curSubvol, curIno, matchedName.AsSpan(), out loc, out _))
                    {
                        resolvedPath = fullBtrfsPath;
                        fileInfo = default;
                        errorKind = BtrfsErrorKind.NotFound;
                        missingIntermediate = !isLast;
                        return false;
                    }

                    effectiveSpan = matchedName.AsSpan();
                    if (!effectiveSpan.SequenceEqual(partSpan))
                    {
                        if (!anyRewritten)
                        {
                            anyRewritten = true;
                            if (mountRootPrefix != "/")
                                AppendRewrite(rewriteStack, ref rewriteHeap, ref rewriteLen, mountRootPrefix.AsSpan());
                            // Replay exact prefix segments before segStart.
                            int prevPos = 0;
                            while (prevPos < segStart)
                            {
                                while (prevPos < segStart && relSpan[prevPos] == '/') prevPos++;
                                if (prevPos >= segStart) break;
                                int ps = prevPos;
                                while (prevPos < segStart && relSpan[prevPos] != '/') prevPos++;
                                AppendRewrite(rewriteStack, ref rewriteHeap, ref rewriteLen, "/".AsSpan());
                                AppendRewrite(rewriteStack, ref rewriteHeap, ref rewriteLen, relSpan.Slice(ps, prevPos - ps));
                            }
                        }
                    }
                }

                if (anyRewritten)
                {
                    AppendRewrite(rewriteStack, ref rewriteHeap, ref rewriteLen, "/".AsSpan());
                    AppendRewrite(rewriteStack, ref rewriteHeap, ref rewriteLen, effectiveSpan);
                }

                if (!AdvanceDirLocationSnap(snap, curSubvol, curIno, effectiveSpan, loc, out curSubvol, out curIno, out curStub))
                {
                    resolvedPath = fullBtrfsPath;
                    fileInfo = default;
                    errorKind = BtrfsErrorKind.NotFound;
                    missingIntermediate = !isLast;
                    return false;
                }

                if (isLast)
                    curName = matchedName ?? partSpan.ToString();
            }

            if (!anyRewritten)
            {
                resolvedPath = fullBtrfsPath;
            }
            else
            {
                resolvedPath = rewriteHeap is not null
                    ? new string(rewriteHeap, 0, rewriteLen)
                    : new string(rewriteStack[..rewriteLen]);
            }
        }
        finally
        {
            if (rewriteHeap is not null)
                ArrayPool<char>.Shared.Return(rewriteHeap);
        }

        BtrfsFileInfo rawFi;
        if (curStub)
        {
            rawFi = new BtrfsFileInfo(curSubvol, BtrfsConstants.EmptySubvolDirObjectId, curName, 0, 0, 2, 0, 0,
                BtrfsConstants.ModeDir | 0x16D, 0, BtrfsConstants.FtDir, default, default, default, default);
        }
        else
        {
            if (!TryGetInodeSpanSnap(snap, curSubvol, curIno, out var finalSpan))
            {
                fileInfo = default;
                errorKind = BtrfsErrorKind.NotFound;
                missingIntermediate = false;
                return false;
            }
            rawFi = ParseFileInfoDirect(curSubvol, curIno, curName, finalSpan);
        }

        fileInfo = ApplyDirtyMetadataOverlay(rawFi);
        errorKind = default;
        missingIntermediate = false;
        return true;
    }

    /// <summary>
    /// Fast child lookup inside a directory inode with optional case-insensitive directory cache callback
    /// (used by WinFsp <c>GetDirInfoByName</c>).
    /// </summary>
    internal bool LookupChildByInoWithCaseCache(
        ulong subvolId,
        ulong dirIno,
        string childName,
        bool caseSensitive,
        CaseInsensitiveDirLookup? caseLookup,
        out string matchedName,
        out BtrfsFileInfo fi,
        bool isEmptySubvolStub = false)
    {
        matchedName = string.Empty;
        fi = default;
        if (isEmptySubvolStub || dirIno == BtrfsConstants.EmptySubvolDirObjectId || string.IsNullOrEmpty(childName))
            return false;

        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        if (LookupInDirLocationSnap(snap, subvolId, dirIno, childName.AsSpan(), out var exactLoc, out _))
        {
            matchedName = childName;
            fi = ResolveDirLocationToFileInfoSnap(snap, subvolId, dirIno, childName, exactLoc);
            return true;
        }
        if (caseSensitive)
            return false;

        if (caseLookup is not null && TryGetInodeSpanSnap(snap, subvolId, dirIno, out var dirSpan))
        {
            DirStamp stamp = DirStamp.ParseFromSpan(dirSpan);
            caseLookup(subvolId, dirIno, stamp, childName.AsSpan(), this, snap, out string? cachedMatch);
            if (cachedMatch is null)
                return false;
            if (LookupInDirLocationSnap(snap, subvolId, dirIno, cachedMatch.AsSpan(), out var ciLoc, out _))
            {
                matchedName = cachedMatch;
                fi = ResolveDirLocationToFileInfoSnap(snap, subvolId, dirIno, cachedMatch, ciLoc);
                return true;
            }
            return false;
        }

        if (IsDirCaseSensitiveSnap(snap, subvolId, dirIno))
            return false;

        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return false;

        DirItem? matchedDi = null;
        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(dirIno, BtrfsConstants.DirIndexKey, 0),
            new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
            item =>
            {
                foreach (var di in DirItem.ParseAll(item.Span))
                {
                    if (CpuCapabilities.EqualsDirectoryNameIgnoreCase(di.Name, childName))
                    {
                        matchedDi = di;
                        return false;
                    }
                }
                return true;
            });

        if (matchedDi is null)
            return false;

        matchedName = matchedDi.Name;
        fi = ResolveDirItemToFileInfoSnap(snap, subvolId, dirIno, matchedDi);
        return true;
    }

    private BtrfsFileInfo ResolveDirLocationToFileInfoSnap(FsSnapshot snap, ulong parentSubvol, ulong parentDirIno, string entryName, DiskKey loc)
    {
        ulong childSubvol = parentSubvol;
        ulong childIno;
        if (loc.Type == BtrfsConstants.RootItemKey)
        {
            if (snap.SubvolLinks.TryGetValue(new SubvolLinkKey(parentSubvol, parentDirIno, entryName), out ulong linkId) &&
                linkId == loc.ObjectId &&
                snap.Subvols.TryGetValue(loc.ObjectId, out var childSv))
            {
                childSubvol = loc.ObjectId;
                childIno = childSv.RootDirId;
            }
            else
            {
                childIno = BtrfsConstants.EmptySubvolDirObjectId;
            }
        }
        else
        {
            childIno = loc.ObjectId;
        }
        if (childIno == BtrfsConstants.EmptySubvolDirObjectId)
        {
            return ApplyDirtyMetadataOverlay(new BtrfsFileInfo(childSubvol, childIno, entryName, 0, 0, 2, 0, 0,
                BtrfsConstants.ModeDir | 0x16D, 0, BtrfsConstants.FtDir, default, default, default, default));
        }
        if (!TryGetInodeSpanSnap(snap, childSubvol, childIno, out var span))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {childIno} in subvol {childSubvol} not found");
        return ApplyDirtyMetadataOverlay(ParseFileInfoDirect(childSubvol, childIno, entryName, span));
    }

    /// <summary>
    /// Fast zero-allocation inode-direct Stat parsing directly from leaf span without allocating InodeItem/ulong[].
    /// </summary>
    public BtrfsFileInfo StatByIno(ulong subvolId, ulong ino, string name, bool isEmptySubvolStub = false)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        BtrfsFileInfo fi;
        if (isEmptySubvolStub || ino == BtrfsConstants.EmptySubvolDirObjectId)
        {
            fi = new BtrfsFileInfo(subvolId, BtrfsConstants.EmptySubvolDirObjectId, name, 0, 0, 2, 0, 0,
                BtrfsConstants.ModeDir | 0x16D, 0, BtrfsConstants.FtDir, default, default, default, default);
        }
        else
        {
            if (!snap.Subvols.TryGetValue(subvolId, out var ri))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
            if (!SearchSnap(snap, ri.Bytenr, new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out var item))
                throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} in subvol {subvolId} not found");
            fi = ParseFileInfoDirect(subvolId, ino, name, item.Span);
        }
        return ApplyDirtyMetadataOverlay(fi);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static BtrfsFileInfo ParseFileInfoDirect(ulong subvolId, ulong ino, string name, ReadOnlySpan<byte> b)
    {
        if (b.Length < BtrfsConstants.InodeItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inode item too short ({b.Length})");
        ulong size = BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]);
        ulong nbytes = BinaryPrimitives.ReadUInt64LittleEndian(b[0x18..0x20]);
        uint nlink = BinaryPrimitives.ReadUInt32LittleEndian(b[0x28..0x2c]);
        uint uid = BinaryPrimitives.ReadUInt32LittleEndian(b[0x2c..0x30]);
        uint gid = BinaryPrimitives.ReadUInt32LittleEndian(b[0x30..0x34]);
        uint mode = BinaryPrimitives.ReadUInt32LittleEndian(b[0x34..0x38]);
        ulong flags = BinaryPrimitives.ReadUInt64LittleEndian(b[0x40..0x48]);
        DateTime atime = Timespec.Parse(b[0x70..0x7c]).ToDateTimeUtc();
        DateTime ctime = Timespec.Parse(b[0x7c..0x88]).ToDateTimeUtc();
        DateTime mtime = Timespec.Parse(b[0x88..0x94]).ToDateTimeUtc();
        DateTime otime = Timespec.Parse(b[0x94..0xa0]).ToDateTimeUtc();
        return new BtrfsFileInfo(subvolId, ino, name, size, nbytes, nlink, uid, gid, mode, flags,
            ModeToFileType(mode), atime, mtime, ctime, otime);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private void ReadInodeHeaderFields(FsSnapshot snap, ulong subvolId, ulong ino, out ulong size, out uint mode, out ulong flags)
    {
        if (ino == BtrfsConstants.EmptySubvolDirObjectId)
        {
            size = 0;
            mode = BtrfsConstants.ModeDir | 0x16D;
            flags = 0;
            return;
        }
        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: subvolume {subvolId} not found");
        if (!SearchSnap(snap, ri.Bytenr, new DiskKey(ino, BtrfsConstants.InodeItemKey, 0), out var item))
            throw new BtrfsException(BtrfsErrorKind.NotFound, $"btrfs: inode {ino} in subvol {subvolId} not found");
        ReadOnlySpan<byte> b = item.Span;
        if (b.Length < BtrfsConstants.InodeItemSize)
            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inode item too short ({b.Length})");
        size = BinaryPrimitives.ReadUInt64LittleEndian(b[0x10..0x18]);
        mode = BinaryPrimitives.ReadUInt32LittleEndian(b[0x34..0x38]);
        flags = BinaryPrimitives.ReadUInt64LittleEndian(b[0x40..0x48]);
    }

    public List<BtrfsDirEntry> ReadDir(string path) => ReadDirInSubvol(DefaultSubvolId, path);

    public List<BtrfsDirEntry> ReadDirInSubvol(ulong subvolId, string path)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var r = ResolvePathSnap(snap, subvolId, path);
        if (!r.Item.IsDir)
            throw new BtrfsException(BtrfsErrorKind.NotDir, $"btrfs: not a directory: {path}");
        if (r.IsEmptySubvolStub)
            return [];
        return ReadDirByInoSnap(snap, r.SubvolId, r.Ino);
    }

    public List<BtrfsDirEntry> ReadDirByIno(ulong subvolId, ulong dirIno, bool isEmptySubvolStub = false)
    {
        if (isEmptySubvolStub)
            return [];
        using var lease = AcquireSnapshotLease();
        return ReadDirByInoSnap(lease.Snapshot, subvolId, dirIno);
    }

    /// <summary>
    /// Reads a directory by inode and stats every child directly by (SubvolId, Ino) in one snapshot,
    /// eliminating per-entry path re-resolution for WinFsp ReadDirectory.
    /// </summary>
    public List<(string Name, BtrfsFileInfo Fi)> ReadDirWithStatByIno(ulong subvolId, ulong dirIno, bool isEmptySubvolStub = false)
    {
        if (isEmptySubvolStub)
            return [];

        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var entries = ReadDirByInoSnap(snap, subvolId, dirIno);
        entries.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));

        var result = new List<(string Name, BtrfsFileInfo Fi)>(entries.Count);
        bool hasDirty = Volatile.Read(ref _hasDirtyData) != 0;
        foreach (var e in entries)
        {
            try
            {
                bool stub = e.Ino == BtrfsConstants.EmptySubvolDirObjectId;
                BtrfsFileInfo fi;
                if (stub)
                {
                    fi = new BtrfsFileInfo(e.SubvolId, BtrfsConstants.EmptySubvolDirObjectId, e.Name, 0, 0, 2, 0, 0,
                        BtrfsConstants.ModeDir | 0x16D, 0, BtrfsConstants.FtDir, default, default, default, default);
                }
                else
                {
                    var ri = snap.Subvols[e.SubvolId];
                    if (!SearchSnap(snap, ri.Bytenr, new DiskKey(e.Ino, BtrfsConstants.InodeItemKey, 0), out var item))
                        continue;
                    fi = ParseFileInfoDirect(e.SubvolId, e.Ino, e.Name, item.Span);
                }
                if (hasDirty)
                    fi = ApplyDirtyMetadataOverlay(fi);
                result.Add((e.Name, fi));
            }
            catch
            {
                // Skip dangling entry if any.
            }
        }
        return result;
    }

    private List<BtrfsDirEntry> ReadDirByInoSnap(FsSnapshot snap, ulong subvolId, ulong dirIno)
    {
        var ri = snap.Subvols[subvolId];
        var minKey = new DiskKey(dirIno, BtrfsConstants.DirIndexKey, 0);
        var maxKey = new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue);
        var entries = new List<BtrfsDirEntry>();

        ScanRangeSnap(snap, ri.Bytenr, minKey, maxKey, item =>
        {
            foreach (var di in DirItem.ParseAll(item.Span))
            {
                bool isSubvol = false;
                ulong entrySubvol = subvolId;
                ulong entryIno;
                if (di.Location.Type == BtrfsConstants.RootItemKey)
                {
                    if (snap.SubvolLinks.TryGetValue(new SubvolLinkKey(subvolId, dirIno, di.Name), out ulong linkId) &&
                        linkId == di.Location.ObjectId)
                    {
                        isSubvol = true;
                        entrySubvol = di.Location.ObjectId;
                        entryIno = snap.Subvols.TryGetValue(di.Location.ObjectId, out var child) ? child.RootDirId : 0;
                    }
                    else
                    {
                        entryIno = BtrfsConstants.EmptySubvolDirObjectId;
                    }
                }
                else
                {
                    entryIno = di.Location.ObjectId;
                }
                entries.Add(new BtrfsDirEntry(di.Name, entryIno, entrySubvol, di.Type, isSubvol, item.Key.Offset));
            }
            return true;
        });
        return entries;
    }

    public string ReadLink(string path) => ReadLinkInSubvol(DefaultSubvolId, path);

    public string ReadLinkInSubvol(ulong subvolId, string path)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var r = ResolvePathSnap(snap, subvolId, path);
        if (!r.Item.IsSymlink)
            throw new BtrfsException(BtrfsErrorKind.NotSymlink, $"btrfs: not a symlink: {path}");
        if (r.Item.Size == 0)
            return string.Empty;
        var buf = new byte[checked((int)r.Item.Size)];
        int n = ReadInodeDataSnap(snap, r.SubvolId, r.Ino, r.Item, buf, 0, out _);
        return Encoding.UTF8.GetString(buf, 0, n);
    }

    internal string ReadLinkByIno(ulong subvolId, ulong ino)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var inode = GetInodeSnap(snap, subvolId, ino);
        if (!inode.IsSymlink)
            throw new BtrfsException(BtrfsErrorKind.NotSymlink, $"btrfs: inode {ino} is not a symlink");
        if (inode.Size == 0)
            return string.Empty;
        var buf = new byte[checked((int)inode.Size)];
        int n = ReadInodeDataSnap(snap, subvolId, ino, inode, buf, 0, out _);
        return Encoding.UTF8.GetString(buf, 0, n);
    }

    /// <summary>
    /// Fast O(1) direct child lookup inside a directory inode (used by WinFsp <c>GetDirInfoByName</c>).
    /// Falls back to case-insensitive scan only when <paramref name="caseSensitive"/> is false and exact lookup misses.
    /// </summary>
    internal bool LookupChildByIno(
        ulong subvolId,
        ulong dirIno,
        string childName,
        bool caseSensitive,
        out string matchedName,
        out BtrfsFileInfo fi,
        bool isEmptySubvolStub = false)
    {
        matchedName = string.Empty;
        fi = default;
        if (isEmptySubvolStub || dirIno == BtrfsConstants.EmptySubvolDirObjectId || string.IsNullOrEmpty(childName))
            return false;

        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        if (LookupInDirSnap(snap, subvolId, dirIno, childName, out var exactDi))
        {
            matchedName = exactDi.Name;
            fi = ResolveDirItemToFileInfoSnap(snap, subvolId, dirIno, exactDi);
            return true;
        }
        if (caseSensitive)
            return false;

        if (!snap.Subvols.TryGetValue(subvolId, out var ri))
            return false;

        DirItem? matchedDi = null;
        ScanRangeSnap(
            snap,
            ri.Bytenr,
            new DiskKey(dirIno, BtrfsConstants.DirIndexKey, 0),
            new DiskKey(dirIno, BtrfsConstants.DirIndexKey, ulong.MaxValue),
            item =>
            {
                foreach (var di in DirItem.ParseAll(item.Span))
                {
                    if (CpuCapabilities.EqualsDirectoryNameIgnoreCase(di.Name, childName))
                    {
                        matchedDi = di;
                        return false;
                    }
                }
                return true;
            });

        if (matchedDi is null)
            return false;

        matchedName = matchedDi.Name;
        fi = ResolveDirItemToFileInfoSnap(snap, subvolId, dirIno, matchedDi);
        return true;
    }

    private BtrfsFileInfo ResolveDirItemToFileInfoSnap(FsSnapshot snap, ulong parentSubvol, ulong parentDirIno, DirItem di)
    {
        ulong childSubvol = parentSubvol;
        ulong childIno;
        if (di.Location.Type == BtrfsConstants.RootItemKey)
        {
            if (snap.SubvolLinks.TryGetValue(new SubvolLinkKey(parentSubvol, parentDirIno, di.Name), out ulong linkId) &&
                linkId == di.Location.ObjectId &&
                snap.Subvols.TryGetValue(di.Location.ObjectId, out var childSv))
            {
                childSubvol = di.Location.ObjectId;
                childIno = childSv.RootDirId;
            }
            else
            {
                childIno = BtrfsConstants.EmptySubvolDirObjectId;
            }
        }
        else
        {
            childIno = di.Location.ObjectId;
        }
        var inode = GetInodeSnap(snap, childSubvol, childIno);
        return ApplyDirtyMetadataOverlay(FileInfoFromInode(childSubvol, childIno, di.Name, inode));
    }

    public byte[] ReadFile(string path) => ReadFileInSubvol(DefaultSubvolId, path);

    public byte[] ReadFileInSubvol(ulong subvolId, string path)
    {
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var r = ResolvePathSnap(snap, subvolId, path);
        if (r.Item.IsDir)
            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
        var fi = ApplyDirtyMetadataOverlay(FileInfoFromInode(r.SubvolId, r.Ino, r.Name, r.Item));
        if (fi.Size == 0)
            return [];
        var buf = new byte[checked((int)fi.Size)];
        int n = ReadAtByInoInternal(snap, r.SubvolId, r.Ino, r.Item, buf, 0, out _);
        return n == buf.Length ? buf : buf.AsSpan(0, n).ToArray();
    }

    public int ReadAt(string path, Span<byte> dst, long offset, out bool eof) =>
        ReadAtInSubvol(DefaultSubvolId, path, dst, offset, out eof);

    public int ReadAtInSubvol(ulong subvolId, string path, Span<byte> dst, long offset, out bool eof)
    {
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset), $"btrfs: negative read offset {offset}");
        using var lease = AcquireSnapshotLease();
        var snap = lease.Snapshot;
        var r = ResolvePathSnap(snap, subvolId, path);
        if (r.Item.IsDir)
            throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: is a directory: {path}");
        return ReadAtByInoInternal(snap, r.SubvolId, r.Ino, r.Item, dst, (ulong)offset, out eof);
    }

    /// <summary>
    /// Fast inode-direct read: holds a lightweight generation lease on RW volumes so concurrently freed blocks
    /// cannot be reclaimed while this read is in flight.
    /// </summary>
    public int ReadAtByIno(ulong subvolId, ulong ino, Span<byte> dst, long offset, out bool eof)
    {
        if (offset < 0)
            throw new ArgumentOutOfRangeException(nameof(offset), $"btrfs: negative read offset {offset}");
        if (dst.Length == 0)
        {
            eof = false;
            return 0;
        }

        // Fast path when no writeback buffers are active.
        if (Volatile.Read(ref _hasDirtyData) == 0)
        {
            using var lease = AcquireSnapshotLease();
            var snap = lease.Snapshot;
            ReadInodeHeaderFields(snap, subvolId, ino, out ulong size, out uint mode, out ulong flags);
            if ((mode & BtrfsConstants.ModeTypeMask) == BtrfsConstants.ModeDir)
                throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
            return ReadInodeDataFastSnap(snap, subvolId, ino, size, flags, dst, (ulong)offset, out eof);
        }

        return ReadAtByInoWithDirtyOverlay(subvolId, ino, dst, (ulong)offset, out eof);
    }

    private int ReadAtByInoInternal(FsSnapshot initialSnap, ulong subvolId, ulong ino, InodeItem initialInode, Span<byte> dst, ulong off, out bool eof)
    {
        if (dst.Length == 0)
        {
            eof = false;
            return 0;
        }
        if (Volatile.Read(ref _hasDirtyData) == 0)
            return ReadInodeDataFastSnap(initialSnap, subvolId, ino, initialInode.Size, initialInode.Flags, dst, off, out eof);
        return ReadAtByInoWithDirtyOverlay(subvolId, ino, dst, off, out eof);
    }

    private readonly struct RentedOverlaySlice
    {
        public readonly ulong Offset;
        public readonly byte[] Buffer;
        public readonly int Length;

        public RentedOverlaySlice(ulong offset, byte[] buffer, int length)
        {
            Offset = offset;
            Buffer = buffer;
            Length = length;
        }
    }

    private int ReadAtByInoWithDirtyOverlay(ulong subvolId, ulong ino, Span<byte> dst, ulong off, out bool eof)
    {
        var key = new InodeKey(subvolId, ino);
        SnapshotLease lease = default;
        FsSnapshot snap;
        ulong effectiveSize = 0;
        ulong? truncatedTo = null;
        bool isDirty = false;
        bool fullyServedFromRam = false;
        int ramReadLen = 0;
        bool ramEof = false;
        List<RentedOverlaySlice>? overlays = null;

        try
        {
        lock (_wbLock)
        {
            // Snapshot lease MUST be acquired inside _wbLock so we never miss a concurrent Flush transition
            // and the underlying snapshot's blocks stay pinned until this read finishes!
            lease = AcquireSnapshotLease();
            snap = lease.Snapshot;
            DirtyFileState? flushing = null;
            _flushingFiles?.TryGetValue(key, out flushing);
            _dirtyFiles.TryGetValue(key, out var dirty);

            if (flushing is not null || dirty is not null)
            {
                isDirty = true;
                var latest = dirty ?? flushing!;
                effectiveSize = latest.LogicalSize;
                if (flushing?.TruncatedTo is ulong ft && dirty?.TruncatedTo is ulong dt)
                    truncatedTo = Math.Min(ft, dt);
                else
                    truncatedTo = dirty?.TruncatedTo ?? flushing?.TruncatedTo;

                if (off >= effectiveSize)
                {
                    eof = true;
                    return 0;
                }

                ulong toRead = (ulong)dst.Length;
                if (off + toRead > effectiveSize)
                {
                    toRead = effectiveSize - off;
                    ramEof = true;
                }
                ulong endOff = off + toRead;
                ramReadLen = (int)toRead;

                // Ultra-fast RAM hit: if the entire [off, endOff) falls inside a single dirty segment,
                // copy directly into caller's WinFsp Span<byte> with ZERO B-tree or disk I/O!
                if (TryCopyIfSingleSegmentCovers(latest, off, dst[..ramReadLen]))
                {
                    fullyServedFromRam = true;
                }
                else
                {
                    // Collect intersecting slices from flushing (older, clamped by newer TruncatedTo) then dirty (newer)
                    // so we can release _wbLock before disk I/O.
                    if (flushing is not null)
                    {
                        ulong flushingEnd = dirty?.TruncatedTo is ulong dtLimit ? Math.Min(endOff, dtLimit) : endOff;
                        if (flushingEnd > off)
                            CollectOverlaySlices(flushing, off, flushingEnd, ref overlays);
                    }
                    if (dirty is not null)
                        CollectOverlaySlices(dirty, off, endOff, ref overlays);
                }
            }
        }

        if (fullyServedFromRam)
        {
            eof = ramEof;
            return ramReadLen;
        }

        try
        {
            if (!isDirty)
            {
                var inode = GetInodeSnap(snap, subvolId, ino);
                if (inode.IsDir)
                    throw new BtrfsException(BtrfsErrorKind.IsDir, $"btrfs: inode {ino} is a directory");
                return ReadInodeDataSnap(snap, subvolId, ino, inode, dst, off, out eof);
            }

            eof = ramEof;
            Span<byte> outSpan = dst[..ramReadLen];
            outSpan.Clear();

            var committedInode = GetInodeSnap(snap, subvolId, ino);
            ulong committedLimit = truncatedTo.HasValue
                ? Math.Min(committedInode.Size, truncatedTo.Value)
                : committedInode.Size;

            if (off < committedLimit)
            {
                int committedToRead = (int)Math.Min((ulong)ramReadLen, committedLimit - off);
                ReadInodeDataSnap(snap, subvolId, ino, committedInode, outSpan[..committedToRead], off, out _);
            }

            if (overlays is not null)
            {
                foreach (var ov in overlays)
                    ov.Buffer.AsSpan(0, ov.Length).CopyTo(outSpan.Slice((int)(ov.Offset - off), ov.Length));
            }
            return ramReadLen;
        }
        finally
        {
            if (overlays is not null)
            {
                foreach (var ov in overlays)
                    ArrayPool<byte>.Shared.Return(ov.Buffer);
            }
        }
        }
        finally
        {
            lease.Dispose();
        }
    }

    private static bool TryCopyIfSingleSegmentCovers(DirtyFileState state, ulong off, Span<byte> dst)
    {
        if (state.Segments.Count == 0)
            return false;
        ulong endOff = off + (ulong)dst.Length;
        int lo = 0, hi = state.Segments.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (state.Segments[mid].End <= off) lo = mid + 1;
            else hi = mid;
        }
        if (lo < state.Segments.Count)
        {
            var seg = state.Segments[lo];
            if (seg.Offset <= off && seg.End >= endOff)
            {
                seg.Buffer.AsSpan((int)(off - seg.Offset), dst.Length).CopyTo(dst);
                return true;
            }
        }
        return false;
    }

    private static void CollectOverlaySlices(DirtyFileState state, ulong off, ulong endOff, ref List<RentedOverlaySlice>? slices)
    {
        if (state.Segments.Count == 0)
            return;
        int lo = 0, hi = state.Segments.Count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (state.Segments[mid].End <= off) lo = mid + 1;
            else hi = mid;
        }
        for (int i = lo; i < state.Segments.Count; i++)
        {
            var seg = state.Segments[i];
            if (seg.Offset >= endOff) break;
            ulong ovStart = Math.Max(seg.Offset, off);
            ulong ovEnd = Math.Min(seg.End, endOff);
            int len = (int)(ovEnd - ovStart);
            byte[] buf = ArrayPool<byte>.Shared.Rent(len);
            seg.Buffer.AsSpan((int)(ovStart - seg.Offset), len).CopyTo(buf);
            (slices ??= []).Add(new RentedOverlaySlice(ovStart, buf, len));
        }
    }

    private int ReadInodeDataSnap(FsSnapshot snap, ulong subvolId, ulong ino, InodeItem inode, Span<byte> dst, ulong off, out bool eof) =>
        ReadInodeDataFastSnap(snap, subvolId, ino, inode.Size, inode.Flags, dst, off, out eof);

    /// <summary>
    /// Zero-allocation single-extent fast path + general multi-extent reader.
    /// </summary>
    private int ReadInodeDataFastSnap(FsSnapshot snap, ulong subvolId, ulong ino, ulong inodeSize, ulong inodeFlags, Span<byte> dst, ulong off, out bool eof)
    {
        // Zero-cost fast check: 99.99% of non-verity files incur zero extra work or allocations.
        if ((inodeFlags & BtrfsConstants.InodeRoVerity) != 0)
            return ReadVerityVerifiedSnap(snap, subvolId, ino, inodeSize, inodeFlags, dst, off, out eof);

        eof = false;
        if (dst.Length == 0)
            return 0;
        if (off >= inodeSize)
        {
            eof = true;
            return 0;
        }
        ulong toRead = (ulong)dst.Length;
        if (off + toRead > inodeSize)
        {
            toRead = inodeSize - off;
            eof = true;
        }
        Span<byte> output = dst[..(int)toRead];

        var ri = snap.Subvols[subvolId];
        ulong endOff = off + toRead;
        bool verifyDataCsum = (inodeFlags & BtrfsConstants.InodeNoDataSum) == 0;
        ulong sectorSize = snap.Sb.SectorSize;

        // Zero-allocation single-extent fast path (covers >99% of 4K random & 64K sequential reads!).
        if (SearchLowerSnap(snap, ri.Bytenr, new DiskKey(ino, BtrfsConstants.ExtentDataKey, off), out var prev) &&
            prev.Key.ObjectId == ino && prev.Key.Type == BtrfsConstants.ExtentDataKey)
        {
            ReadOnlySpan<byte> extSpan = prev.Span;
            if (extSpan.Length >= BtrfsConstants.FileExtentInlineOffset)
            {
                byte extType = extSpan[0x14];
                ulong extStart = prev.Key.Offset;
                ulong extNumBytes = extType == BtrfsConstants.FileExtentInline
                    ? BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x08..0x10])
                    : (extSpan.Length >= BtrfsConstants.FileExtentRegSize ? BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x2d..0x35]) : 0);

                if (extStart <= off && extStart + extNumBytes >= endOff)
                {
                    ulong inExtOff = off - extStart;
                    byte comp = extSpan[0x10];
                    if (extType == BtrfsConstants.FileExtentPrealloc)
                    {
                        output.Clear();
                        return (int)toRead;
                    }
                    if (extType == BtrfsConstants.FileExtentInline)
                    {
                        output.Clear();
                        ReadOnlySpan<byte> inlineSpan = extSpan[BtrfsConstants.FileExtentInlineOffset..];
                        if (comp != BtrfsConstants.CompressNone)
                        {
                            ulong ramBytes = BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x08..0x10]);
                            byte[] plain = Compression.DecompressExtent(comp, inlineSpan, checked((int)ramBytes), (int)sectorSize);
                            if ((int)inExtOff < plain.Length)
                            {
                                int n = Math.Min(output.Length, plain.Length - (int)inExtOff);
                                plain.AsSpan((int)inExtOff, n).CopyTo(output);
                            }
                        }
                        else if ((int)inExtOff < inlineSpan.Length)
                        {
                            int n = Math.Min(output.Length, inlineSpan.Length - (int)inExtOff);
                            inlineSpan.Slice((int)inExtOff, n).CopyTo(output);
                        }
                        return (int)toRead;
                    }
                    if (extType == BtrfsConstants.FileExtentReg && extSpan.Length >= BtrfsConstants.FileExtentRegSize)
                    {
                        ulong diskBytenr = BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x15..0x1d]);
                        if (diskBytenr == 0)
                        {
                            output.Clear();
                            return (int)toRead;
                        }
                        ulong extOffset = BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x25..0x2d]);
                        if (comp == BtrfsConstants.CompressNone)
                        {
                            ulong logicalStart = diskBytenr + extOffset + inExtOff;
                            ulong logicalEnd = logicalStart + toRead;
                            ulong alignedStart = (logicalStart / sectorSize) * sectorSize;
                            ulong alignedEnd = ((logicalEnd + sectorSize - 1) / sectorSize) * sectorSize;
                            if (logicalStart == alignedStart && logicalEnd == alignedEnd)
                            {
                                ReadExtentVerifiedSnap(snap, alignedStart, output, verifyDataCsum);
                            }
                            else
                            {
                                int alignedLen = checked((int)(alignedEnd - alignedStart));
                                byte[] rented = ArrayPool<byte>.Shared.Rent(alignedLen);
                                try
                                {
                                    Span<byte> buf = rented.AsSpan(0, alignedLen);
                                    ReadExtentVerifiedSnap(snap, alignedStart, buf, verifyDataCsum);
                                    buf.Slice((int)(logicalStart - alignedStart), (int)toRead).CopyTo(output);
                                }
                                finally
                                {
                                    ArrayPool<byte>.Shared.Return(rented);
                                }
                            }
                            return (int)toRead;
                        }
                        else
                        {
                            output.Clear();
                            ulong gen = BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x00..0x08]);
                            ulong ramBytes = BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x08..0x10]);
                            ulong diskNumBytes = BinaryPrimitives.ReadUInt64LittleEndian(extSpan[0x1d..0x25]);
                            byte[] plain = ReadCompressedExtentCachedSnap(snap, diskBytenr, gen, diskNumBytes, ramBytes, comp, verifyDataCsum);
                            ulong sliceStart = extOffset + inExtOff;
                            ulong sliceEnd = Math.Min(sliceStart + toRead, (ulong)plain.Length);
                            if (sliceStart < sliceEnd)
                                plain.AsSpan((int)sliceStart, (int)(sliceEnd - sliceStart)).CopyTo(output);
                            return (int)toRead;
                        }
                    }
                }
            }
        }

        // General multi-extent / sparse hole fallback path (outlined so hot path has zero closure allocations).
        return ReadInodeDataMultiExtentSnap(snap, ri, ino, prev, output, off, endOff, toRead, sectorSize, verifyDataCsum);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private int ReadInodeDataMultiExtentSnap(
        FsSnapshot snap,
        RootItem ri,
        ulong ino,
        LeafItem prev,
        Span<byte> output,
        ulong off,
        ulong endOff,
        ulong toRead,
        ulong sectorSize,
        bool verifyDataCsum)
    {
        output.Clear();
        var extents = new List<FileExtent>(4);
        if (prev.Key.ObjectId == ino && prev.Key.Type == BtrfsConstants.ExtentDataKey)
        {
            var fe = FileExtent.Parse(prev.Key.Offset, prev.Span);
            if (fe.FileOffset + fe.NumBytes > off)
                extents.Add(fe);
        }

        ulong scanStart = extents.Count == 0 ? off : off + 1;
        if (endOff > scanStart)
        {
            var minKey = new DiskKey(ino, BtrfsConstants.ExtentDataKey, scanStart);
            var maxKey = new DiskKey(ino, BtrfsConstants.ExtentDataKey, endOff - 1);
            ScanRangeSnap(snap, ri.Bytenr, minKey, maxKey, item =>
            {
                extents.Add(FileExtent.Parse(item.Key.Offset, item.Span));
                return true;
            });
        }

        foreach (var fe in extents)
        {
            ulong extStart = fe.FileOffset;
            ulong extEnd = fe.FileOffset + fe.NumBytes;
            if (extEnd <= off || extStart >= endOff)
                continue;
            ulong ovStart = Math.Max(extStart, off);
            ulong ovEnd = Math.Min(extEnd, endOff);
            Span<byte> dstSlice = output.Slice((int)(ovStart - off), (int)(ovEnd - ovStart));
            ulong inExtOff = ovStart - extStart;
            ulong inExtLen = ovEnd - ovStart;

            switch (fe.Type)
            {
                case BtrfsConstants.FileExtentPrealloc:
                    break;
                case BtrfsConstants.FileExtentInline:
                {
                    byte[] plain = fe.Compression != BtrfsConstants.CompressNone
                        ? Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)sectorSize)
                        : fe.InlineData;
                    if ((int)inExtOff < plain.Length)
                    {
                        int copyLen = Math.Min(dstSlice.Length, plain.Length - (int)inExtOff);
                        plain.AsSpan((int)inExtOff, copyLen).CopyTo(dstSlice);
                    }
                    break;
                }
                case BtrfsConstants.FileExtentReg:
                {
                    if (fe.DiskBytenr == 0)
                        break;
                    if (fe.Compression != BtrfsConstants.CompressNone)
                    {
                        byte[] plain = ReadCompressedExtentCachedSnap(snap, fe.DiskBytenr, fe.Generation, fe.DiskNumBytes, fe.RamBytes, fe.Compression, verifyDataCsum);
                        ulong sliceStart = fe.Offset + inExtOff;
                        ulong sliceEnd = Math.Min(sliceStart + inExtLen, (ulong)plain.Length);
                        if (sliceStart < sliceEnd)
                            plain.AsSpan((int)sliceStart, (int)(sliceEnd - sliceStart)).CopyTo(dstSlice);
                    }
                    else
                    {
                        ulong logicalStart = fe.DiskBytenr + fe.Offset + inExtOff;
                        ulong logicalEnd = logicalStart + inExtLen;
                        ulong alignedStart = (logicalStart / sectorSize) * sectorSize;
                        ulong alignedEnd = ((logicalEnd + sectorSize - 1) / sectorSize) * sectorSize;
                        if (logicalStart == alignedStart && logicalEnd == alignedEnd)
                        {
                            ReadExtentVerifiedSnap(snap, alignedStart, dstSlice, verifyDataCsum);
                        }
                        else
                        {
                            int alignedLen = checked((int)(alignedEnd - alignedStart));
                            byte[] rented = ArrayPool<byte>.Shared.Rent(alignedLen);
                            try
                            {
                                Span<byte> buf = rented.AsSpan(0, alignedLen);
                                ReadExtentVerifiedSnap(snap, alignedStart, buf, verifyDataCsum);
                                buf.Slice((int)(logicalStart - alignedStart), (int)inExtLen).CopyTo(dstSlice);
                            }
                            finally
                            {
                                ArrayPool<byte>.Shared.Return(rented);
                            }
                        }
                    }
                    break;
                }
            }
        }
        return (int)toRead;
    }

    private byte[] ReadCompressedExtentCachedSnap(FsSnapshot snap, FileExtent fe, bool verifyDataCsum) =>
        ReadCompressedExtentCachedSnap(snap, fe.DiskBytenr, fe.Generation, fe.DiskNumBytes, fe.RamBytes, fe.Compression, verifyDataCsum);

    private byte[] ReadCompressedExtentCachedSnap(FsSnapshot snap, ulong diskBytenr, ulong generation, ulong diskNumBytes, ulong ramBytes, byte compression, bool verifyDataCsum)
    {
        var cacheKey = new CompressedExtentKey(diskBytenr, generation, diskNumBytes, compression);
        if (_compressedExtentCache.TryGet(cacheKey, out byte[]? cached))
            return cached;

        int compLen = checked((int)diskNumBytes);
        byte[] compRented = ArrayPool<byte>.Shared.Rent(compLen);
        try
        {
            Span<byte> compSpan = compRented.AsSpan(0, compLen);
            ReadExtentVerifiedSnap(snap, diskBytenr, compSpan, verifyDataCsum);
            byte[] plain = Compression.DecompressExtent(compression, compSpan, checked((int)ramBytes), (int)snap.Sb.SectorSize);
            _compressedExtentCache.Put(cacheKey, plain, plain.Length);
            return plain;
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(compRented);
        }
    }

    /// <summary>
    /// Resolves a data segment via RAID_STRIPE_TREE when enabled and present, otherwise via ChunkMap.
    /// </summary>
    internal int ResolveDataSegmentSnap(
        FsSnapshot snap,
        ChunkItem chunk,
        ulong logical,
        ulong remaining,
        Span<PhysicalLocation> replicas,
        out ulong segLen)
    {
        if (snap.HasRaidStripeTree &&
            (chunk.Type & BtrfsConstants.BlockGroupData) != 0 &&
            (chunk.Type & BtrfsConstants.BlockGroupMetadata) == 0 &&
            (chunk.Type & BtrfsConstants.BlockGroupProfileMask) != 0 &&
            TryResolveRaidStripeSegmentSnap(snap, logical, remaining, replicas, out segLen))
        {
            return replicas.Length > 0 ? CountValidStrides(replicas) : 0;
        }
        return ChunkMap.MapStripeSegment(chunk, logical, remaining, replicas, out segLen);

        static int CountValidStrides(Span<PhysicalLocation> r)
        {
            int n = 0;
            for (int i = 0; i < r.Length; i++)
            {
                if (r[i].DevId != 0) n++;
                else break;
            }
            return n;
        }
    }

    internal bool TryResolveRaidStripeSegmentSnap(
        FsSnapshot snap,
        ulong logical,
        ulong remaining,
        Span<PhysicalLocation> replicas,
        out ulong segLen)
    {
        segLen = 0;
        if (!snap.HasRaidStripeTree || snap.RaidStripeRoot.Bytenr == 0)
            return false;

        if (!SearchLowerSnap(snap, snap.RaidStripeRoot.Bytenr, new DiskKey(logical, BtrfsConstants.RaidStripeKey, ulong.MaxValue), out var prev) ||
            prev.Key.Type != BtrfsConstants.RaidStripeKey)
        {
            return false;
        }

        ulong itemStart = prev.Key.ObjectId;
        ulong itemLen = prev.Key.Offset;
        if (logical < itemStart || logical >= itemStart + itemLen)
            return false;

        var se = StripeExtent.Parse(prev.Span);
        if (se.Strides.Length == 0 || se.Strides.Length > replicas.Length)
            return false;

        ulong inOff = logical - itemStart;
        segLen = Math.Min(remaining, itemStart + itemLen - logical);
        replicas.Clear();
        for (int i = 0; i < se.Strides.Length; i++)
            replicas[i] = new PhysicalLocation(se.Strides[i].DevId, checked((long)(se.Strides[i].Physical + inOff)));
        return true;
    }

    internal void ReadExtentVerifiedSnap(FsSnapshot snap, ulong logical, Span<byte> buf, bool verifyCsum)
    {
        if (buf.Length == 0)
            return;

        // Lock-free Phase-3 coherence check: when a decoupled commit has published NextSnap while its
        // newly allocated COW data extents are still streaming to disk outside _metaLock, serve any
        // matching in-flight logical range directly from the pinned Phase-3 memory buffers.
        if (Volatile.Read(ref _inFlightData) is { } inFlight && inFlight.TryAcquire())
        {
            bool partialOverlap = false;
            try
            {
                if (inFlight.TryReadFull(logical, buf))
                    return;
                partialOverlap = inFlight.Intersects(logical, (ulong)buf.Length);
                if (partialOverlap)
                {
                    ReadExtentWithPartialInFlightOverlay(snap, logical, buf, verifyCsum, inFlight);
                    return;
                }
            }
            finally
            {
                inFlight.Release();
            }
        }

        // If this snapshot (or an ancestor snapshot it was derived from via `with`) had deferred Phase-3 data
        // writes that FAILED before reaching disk, fail explicitly instead of reading unwritten disk bytes!
        snap.UnflushedDataFence?.ThrowIfFailed();

        ReadExtentVerifiedFromDiskSnap(snap, logical, buf, verifyCsum);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private void ReadExtentWithPartialInFlightOverlay(
        FsSnapshot snap,
        ulong logical,
        Span<byte> buf,
        bool verifyCsum,
        InFlightDataState inFlight)
    {
        // Defensive fallback for synthetic reads spanning committed + in-flight COW extents.
        ulong reqEnd = logical + (ulong)buf.Length;
        ulong cursor = logical;
        var entries = inFlight.Entries;
        for (int i = 0; i < entries.Length && cursor < reqEnd; i++)
        {
            ref readonly var e = ref entries[i];
            ulong eEnd = e.Logical + (ulong)e.Length;
            if (eEnd <= cursor) continue;
            if (e.Logical >= reqEnd) break;
            if (e.Logical > cursor)
            {
                ulong gapLen = e.Logical - cursor;
                ReadExtentVerifiedFromDiskSnap(snap, cursor, buf.Slice((int)(cursor - logical), (int)gapLen), verifyCsum);
                cursor = e.Logical;
            }
            ulong takeEnd = Math.Min(eEnd, reqEnd);
            int copyLen = (int)(takeEnd - cursor);
            e.Buffer.AsSpan(e.Offset + (int)(cursor - e.Logical), copyLen).CopyTo(buf.Slice((int)(cursor - logical), copyLen));
            cursor = takeEnd;
        }
        if (cursor < reqEnd)
            ReadExtentVerifiedFromDiskSnap(snap, cursor, buf.Slice((int)(cursor - logical), (int)(reqEnd - cursor)), verifyCsum);
    }

    private void ReadExtentVerifiedFromDiskSnap(FsSnapshot snap, ulong logical, Span<byte> buf, bool verifyCsum)
    {
        ulong sectorSize = snap.Sb.SectorSize;
        var chunk = snap.ChunksMap.FindChunk(logical, (ulong)buf.Length);

        if (Raid56.IsRaid56Profile(chunk.Type))
        {
            if (!verifyCsum || snap.CsumRoot.Bytenr == 0)
            {
                long ioT0 = Stopwatch.GetTimestamp();
                try { Raid56.ReadBlock(Devices, chunk, logical, buf, null, heal: false, metrics: Metrics); }
                finally { Interlocked.Add(ref Metrics.ReadVhdxIoTicks, Stopwatch.GetTimestamp() - ioT0); }
                return;
            }
            int r56CsumSz = Checksums.CsumSize(snap.Sb.CsumType);
            int r56NumSectors = checked((int)(((ulong)buf.Length + sectorSize - 1) / sectorSize));
            int r56CsumBytes = r56NumSectors * r56CsumSz;
            byte[]? r56Rented = r56CsumBytes > 512 ? ArrayPool<byte>.Shared.Rent(r56CsumBytes) : null;
            try
            {
                Span<byte> expCsums = r56Rented is not null ? r56Rented.AsSpan(0, r56CsumBytes) : stackalloc byte[r56CsumBytes];
                long csumT0 = Stopwatch.GetTimestamp();
                try { LookupDataCsumsSnap(snap, logical, r56NumSectors, r56CsumSz, expCsums); }
                finally { Interlocked.Add(ref Metrics.ReadCsumLookupTicks, Stopwatch.GetTimestamp() - csumT0); }

                ushort r56CsumType = snap.Sb.CsumType;
                int r56SectorSizeInt = (int)sectorSize;
                bool canHeal = !ReadOnly && Volatile.Read(ref _commitIndeterminate) == 0 && !_metaLock.IsHeldByCurrentThread;
                bool healLockHeld = false;
                if (canHeal && _commitLock.TryEnter())
                {
                    if (!ReadOnly && (_committedSnap is null || ReferenceEquals(snap, _committedSnap)))
                        healLockHeld = true;
                    else
                        _commitLock.Exit();
                }
                try
                {
                    long ioT0 = Stopwatch.GetTimestamp();
                    try
                    {
                        Raid56.ReadDataVerified(
                            Devices, chunk, logical, buf, r56CsumType, expCsums, r56CsumSz, r56SectorSizeInt,
                            heal: healLockHeld,
                            metrics: Metrics,
                            extraLogicalVerify: (ulong otherLogical, ReadOnlySpan<byte> cand, out bool checkedSlot) =>
                            {
                                Span<byte> otherExp = stackalloc byte[32];
                                if (!TryLookupDataCsumsSnap(snap, otherLogical, 1, r56CsumSz, otherExp[..r56CsumSz]))
                                {
                                    checkedSlot = false;
                                    return false;
                                }
                                checkedSlot = true;
                                try { Checksums.VerifySectorCsum(r56CsumType, cand, otherExp[..r56CsumSz], otherLogical); return true; }
                                catch { return false; }
                            },
                            onHealedDev: _ => Interlocked.Increment(ref _selfHealedBlocks));
                    }
                    finally { Interlocked.Add(ref Metrics.ReadVhdxIoTicks, Stopwatch.GetTimestamp() - ioT0); }
                }
                finally
                {
                    if (healLockHeld) _commitLock.Exit();
                }
            }
            finally
            {
                if (r56Rented is not null) ArrayPool<byte>.Shared.Return(r56Rented);
            }
            return;
        }

        if (!verifyCsum || snap.CsumRoot.Bytenr == 0)
        {
            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            ulong pos = 0;
            ulong total = (ulong)buf.Length;
            while (pos < total)
            {
                int count = ResolveDataSegmentSnap(snap, chunk, logical + pos, total - pos, reps, out ulong segLen);
                Span<byte> segBuf = buf.Slice((int)pos, (int)segLen);
                Exception? lastErr = null;
                bool ok = false;
                for (int r = 0; r < count; r++)
                {
                    long ioT0 = Stopwatch.GetTimestamp();
                    try
                    {
                        Devices.GetDevice(reps[r].DevId).ReadAt(segBuf, reps[r].PhysOffset);
                        ok = true;
                        break;
                    }
                    catch (Exception ex) { lastErr = ex; }
                    finally
                    {
                        Interlocked.Add(ref Metrics.ReadVhdxIoTicks, Stopwatch.GetTimestamp() - ioT0);
                    }
                }
                if (!ok)
                    throw lastErr ?? new BtrfsException(BtrfsErrorKind.Internal, $"btrfs: failed to read logical 0x{logical + pos:x}");
                pos += segLen;
            }
            return;
        }

        int csumSz = Checksums.CsumSize(snap.Sb.CsumType);
        int numSectors = checked((int)(((ulong)buf.Length + sectorSize - 1) / sectorSize));
        int totalCsumBytes = numSectors * csumSz;

        byte[]? csumRented = totalCsumBytes > 512 ? ArrayPool<byte>.Shared.Rent(totalCsumBytes) : null;
        try
        {
            Span<byte> expectedCsums = csumRented is not null ? csumRented.AsSpan(0, totalCsumBytes) : stackalloc byte[totalCsumBytes];
            long csumT0 = Stopwatch.GetTimestamp();
            try
            {
                LookupDataCsumsSnap(snap, logical, numSectors, csumSz, expectedCsums);
            }
            finally
            {
                Interlocked.Add(ref Metrics.ReadCsumLookupTicks, Stopwatch.GetTimestamp() - csumT0);
            }
            ushort csumType = snap.Sb.CsumType;
            int sectorSizeInt = (int)sectorSize;

            Span<PhysicalLocation> reps = stackalloc PhysicalLocation[4];
            ulong pos = 0;
            ulong total = (ulong)buf.Length;
            while (pos < total)
            {
                int count = ResolveDataSegmentSnap(snap, chunk, logical + pos, total - pos, reps, out ulong segLen);
                Span<byte> segBuf = buf.Slice((int)pos, (int)segLen);
                int startSec = (int)(pos / sectorSize);
                int segSectors = checked((int)((segLen + sectorSize - 1) / sectorSize));
                ReadOnlySpan<byte> segExpected = expectedCsums.Slice(startSec * csumSz, segSectors * csumSz);

                // Fast path: read entire segment from replica 0 and verify sectors (multi-core for large crypto extents).
                bool readOk = true;
                Exception? firstErr = null;
                long ioT0 = Stopwatch.GetTimestamp();
                try
                {
                    Devices.GetDevice(reps[0].DevId).ReadAt(segBuf, reps[0].PhysOffset);
                }
                catch (Exception ex)
                {
                    readOk = false;
                    firstErr = ex;
                }
                finally
                {
                    Interlocked.Add(ref Metrics.ReadVhdxIoTicks, Stopwatch.GetTimestamp() - ioT0);
                }

                if (readOk)
                {
                    int firstBad;
                    long verT0 = Stopwatch.GetTimestamp();
                    try
                    {
                        firstBad = Checksums.VerifySectorsFirstBad(csumType, segBuf, segExpected, sectorSizeInt, csumSz);
                        if (firstBad >= 0 && count <= 1)
                        {
                            int badOff = firstBad * sectorSizeInt;
                            int badLen = Math.Min(sectorSizeInt, segBuf.Length - badOff);
                            Checksums.VerifySectorCsum(
                                csumType,
                                segBuf.Slice(badOff, badLen),
                                segExpected.Slice(firstBad * csumSz, csumSz),
                                logical + pos + (ulong)badOff);
                        }
                    }
                    finally
                    {
                        Interlocked.Add(ref Metrics.ReadVerifyTicks, Stopwatch.GetTimestamp() - verT0);
                    }
                    if (firstBad >= 0)
                        readOk = false;
                }

                if (!readOk)
                {
                    if (count <= 1)
                        throw firstErr!;
                    ReadSegmentWithFailoverAndHealSnap(
                        snap,
                        logical + pos,
                        segBuf,
                        reps[..count],
                        segExpected,
                        sectorSizeInt,
                        csumSz,
                        csumType);
                }

                pos += segLen;
            }
        }
        finally
        {
            if (csumRented is not null)
                ArrayPool<byte>.Shared.Return(csumRented);
        }
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private void ReadSegmentWithFailoverAndHealSnap(
        FsSnapshot snap,
        ulong segLogical,
        Span<byte> segBuf,
        ReadOnlySpan<PhysicalLocation> reps,
        ReadOnlySpan<byte> segCsums,
        int sectorSize,
        int csumSz,
        ushort csumType)
    {
        for (int off = 0; off < segBuf.Length; off += sectorSize)
        {
            int secLen = Math.Min(sectorSize, segBuf.Length - off);
            Span<byte> secDst = segBuf.Slice(off, secLen);
            ReadOnlySpan<byte> exp = segCsums.Slice((off / sectorSize) * csumSz, csumSz);

            int badMask = 0;
            Exception? lastErr = null;
            bool ok = false;
            for (int r = 0; r < reps.Length; r++)
            {
                try
                {
                    long ioT0 = Stopwatch.GetTimestamp();
                    try
                    {
                        Devices.GetDevice(reps[r].DevId).ReadAt(secDst, reps[r].PhysOffset + off);
                    }
                    finally
                    {
                        Interlocked.Add(ref Metrics.ReadVhdxIoTicks, Stopwatch.GetTimestamp() - ioT0);
                    }
                    long verT0 = Stopwatch.GetTimestamp();
                    try
                    {
                        Checksums.VerifySectorCsum(csumType, secDst, exp, segLogical + (ulong)off);
                    }
                    finally
                    {
                        Interlocked.Add(ref Metrics.ReadVerifyTicks, Stopwatch.GetTimestamp() - verT0);
                    }
                    ok = true;

                    // Read-time self-healing: non-blocking TryEnter(_commitLock) + never invert _metaLock -> _commitLock.
                    if (!ReadOnly && badMask != 0 && Volatile.Read(ref _commitIndeterminate) == 0 && !_metaLock.IsHeldByCurrentThread)
                    {
                        if (_commitLock.TryEnter())
                        {
                            try
                            {
                                if (!ReadOnly && ReferenceEquals(snap, _committedSnap))
                                {
                                    for (int b = 0; b < r; b++)
                                    {
                                        if ((badMask & (1 << b)) == 0) continue;
                                        try
                                        {
                                            var badDev = Devices.GetDevice(reps[b].DevId);
                                            if (BtrfsZoned.IsPhysicalOffsetSequential(badDev, (ulong)(reps[b].PhysOffset + off)))
                                                continue;
                                            badDev.WriteAt(secDst, reps[b].PhysOffset + off);
                                            badDev.Sync();
                                            Interlocked.Increment(ref _selfHealedBlocks);
                                        }
                                        catch { }
                                    }
                                }
                            }
                            finally
                            {
                                _commitLock.Exit();
                            }
                        }
                    }
                    break;
                }
                catch (Exception ex)
                {
                    badMask |= 1 << r;
                    lastErr = ex;
                }
            }
            if (!ok)
                throw lastErr ?? new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: unrecoverable data corruption at 0x{segLogical + (ulong)off:x}");
        }
    }

    internal bool TryLookupDataCsumsSnap(FsSnapshot snap, ulong logical, int numSectors, int csumSz, Span<byte> output)
    {
        if (snap.CsumRoot.Bytenr == 0)
            return false;
        try
        {
            LookupDataCsumsSnap(snap, logical, numSectors, csumSz, output);
            return true;
        }
        catch (BtrfsException ex) when (ex.Kind == BtrfsErrorKind.CorruptData)
        {
            return false;
        }
    }

    private void LookupDataCsumsSnap(FsSnapshot snap, ulong logical, int numSectors, int csumSz, Span<byte> output)
    {
        ulong sectorSize = snap.Sb.SectorSize;
        ulong endAddr = logical + (ulong)numSectors * sectorSize;

        // Zero-allocation single-item fast path (99% of reads: one EXTENT_CSUM item covers up to 4 MiB!).
        if (SearchLowerSnap(snap, snap.CsumRoot.Bytenr, new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, logical), out var prev) &&
            prev.Key.ObjectId == BtrfsConstants.ExtentCsumObjectId &&
            prev.Key.Type == BtrfsConstants.ExtentCsumKey)
        {
            ReadOnlySpan<byte> data = prev.Span;
            ulong itemStart = prev.Key.Offset;
            ulong itemSectors = (ulong)(data.Length / csumSz);
            ulong itemEnd = itemStart + itemSectors * sectorSize;
            if (itemStart <= logical && itemEnd >= endAddr)
            {
                int firstSrc = (int)((logical - itemStart) / sectorSize);
                data.Slice(firstSrc * csumSz, numSectors * csumSz).CopyTo(output);
                return;
            }
        }

        LookupDataCsumsMultiItemSnap(snap, prev, logical, endAddr, numSectors, csumSz, sectorSize, output);
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private void LookupDataCsumsMultiItemSnap(FsSnapshot snap, LeafItem prev, ulong logical, ulong endAddr, int numSectors, int csumSz, ulong sectorSize, Span<byte> output)
    {
        bool[]? rentedFilled = numSectors > 256 ? ArrayPool<bool>.Shared.Rent(numSectors) : null;
        try
        {
            Span<bool> filled = rentedFilled is not null ? rentedFilled.AsSpan(0, numSectors) : stackalloc bool[numSectors];
            filled.Clear();

            static void FillFromItem(LeafItem item, ulong logical, ulong endAddr, ulong sectorSize, int csumSz, Span<byte> dst, Span<bool> fl)
            {
                if (item.Key.ObjectId != BtrfsConstants.ExtentCsumObjectId || item.Key.Type != BtrfsConstants.ExtentCsumKey)
                    return;
                ReadOnlySpan<byte> data = item.Span;
                ulong itemStart = item.Key.Offset;
                ulong itemSectors = (ulong)(data.Length / csumSz);
                ulong itemEnd = itemStart + itemSectors * sectorSize;
                if (itemEnd <= logical || itemStart >= endAddr)
                    return;
                ulong ovStart = Math.Max(itemStart, logical);
                ulong ovEnd = Math.Min(itemEnd, endAddr);
                int firstSrc = (int)((ovStart - itemStart) / sectorSize);
                int firstDst = (int)((ovStart - logical) / sectorSize);
                int count = (int)((ovEnd - ovStart) / sectorSize);
                data.Slice(firstSrc * csumSz, count * csumSz).CopyTo(dst.Slice(firstDst * csumSz, count * csumSz));
                fl.Slice(firstDst, count).Fill(true);
            }

            FillFromItem(prev, logical, endAddr, sectorSize, csumSz, output, filled);

            if (endAddr > logical + 1)
            {
                var extraItems = new List<LeafItem>(4);
                var minKey = new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, logical + 1);
                var maxKey = new DiskKey(BtrfsConstants.ExtentCsumObjectId, BtrfsConstants.ExtentCsumKey, endAddr - 1);
                ScanRangeSnap(snap, snap.CsumRoot.Bytenr, minKey, maxKey, item =>
                {
                    extraItems.Add(item);
                    return true;
                });
                foreach (var it in extraItems)
                    FillFromItem(it, logical, endAddr, sectorSize, csumSz, output, filled);
            }

            for (int i = 0; i < numSectors; i++)
            {
                if (!filled[i])
                    throw new BtrfsException(
                        BtrfsErrorKind.CorruptData,
                        $"btrfs: missing data checksum in CSUM_TREE for logical 0x{logical + (ulong)i * sectorSize:x}");
            }
        }
        finally
        {
            if (rentedFilled is not null)
                ArrayPool<bool>.Shared.Return(rentedFilled);
        }
    }

    public List<BlockGroupItem> BlockGroups() => LoadBlockGroupsFromSnapshot(CurrentSnapshot());

    internal List<BlockGroupItem> LoadBlockGroupsFromSnapshot(FsSnapshot snap)
    {
        ulong treeRoot = ((snap.Sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0 && snap.HasBlockGroup)
            ? snap.BlockGroupRoot.Bytenr
            : snap.ExtentRoot.Bytenr;
        var minKey = new DiskKey(0, 0, 0);
        var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
        var bgs = new List<BlockGroupItem>();

        ScanRangeSnap(snap, treeRoot, minKey, maxKey, item =>
        {
            if (item.Key.Type == BtrfsConstants.BlockGroupItemKey)
                bgs.Add(BlockGroupItem.Parse(item.Key, item.Span));
            return true;
        });
        return bgs;
    }

    public StatFsInfo StatFS()
    {
        var snap = CurrentSnapshot();
        ulong total = snap.Sb.TotalBytes;
        ulong used = snap.Sb.BytesUsed;
        ulong free = total > used ? total - used : 0;
        return new StatFsInfo(
            total, used, free, snap.Sb.SectorSize, snap.Sb.NodeSize,
            snap.Sb.LabelString, (byte[])snap.Sb.Fsid.Clone(), snap.Sb.CsumType, snap.Sb.Generation);
    }

    public List<SubvolInfo> ListSubvolumes()
    {
        var snap = CurrentSnapshot();
        var backrefs = new Dictionary<ulong, (ulong ParentId, ulong DirId, string Name)>();
        var minKey = new DiskKey(BtrfsConstants.FirstFreeObjectId, 0, 0);
        var maxKey = new DiskKey(BtrfsConstants.LastFreeObjectId, byte.MaxValue, ulong.MaxValue);
        ScanRangeSnap(snap, snap.Sb.Root, minKey, maxKey, item =>
        {
            if (item.Key.Type == BtrfsConstants.RootBackrefKey)
            {
                var rr = RootRef.Parse(item.Span);
                backrefs[item.Key.ObjectId] = (item.Key.Offset, rr.DirId, rr.Name);
            }
            return true;
        });

        string ResolvePathRec(ulong id, int depth)
        {
            if (id == BtrfsConstants.FsTreeObjectId || depth > 64 || !backrefs.TryGetValue(id, out var br))
                return string.Empty;
            string parentSvPath = ResolvePathRec(br.ParentId, depth + 1);
            string dirPath = ResolveDirPathInSubvolSnap(snap, br.ParentId, br.DirId);
            var segs = new List<string>(3);
            if (!string.IsNullOrEmpty(parentSvPath)) segs.Add(parentSvPath);
            if (!string.IsNullOrEmpty(dirPath)) segs.Add(dirPath);
            segs.Add(br.Name);
            return string.Join('/', segs);
        }

        var ids = snap.Subvols.Keys.Where(id => id != BtrfsConstants.FsTreeObjectId).Order().ToList();
        var result = new List<SubvolInfo>(ids.Count);
        foreach (ulong id in ids)
        {
            var ri = snap.Subvols[id];
            backrefs.TryGetValue(id, out var br);
            result.Add(new SubvolInfo(
                id,
                br.ParentId,
                br.DirId,
                br.Name ?? string.Empty,
                ResolvePathRec(id, 0),
                ri.Generation,
                (ri.Flags & BtrfsConstants.RootSubvolReadOnly) != 0,
                (byte[])ri.Uuid.Clone(),
                (byte[])ri.ParentUuid.Clone(),
                ri.Bytenr,
                ri.Level));
        }
        return result;
    }

    private string ResolveDirPathInSubvolSnap(FsSnapshot snap, ulong subvolId, ulong dirIno)
    {
        if (!snap.Subvols.TryGetValue(subvolId, out var ri) || dirIno == ri.RootDirId)
            return string.Empty;

        var segs = new List<string>();
        ulong cur = dirIno;
        for (int depth = 0; depth < 64 && cur != ri.RootDirId; depth++)
        {
            ulong parent = 0;
            string name = string.Empty;
            var minKey = new DiskKey(cur, BtrfsConstants.InodeRefKey, 0);
            var maxKey = new DiskKey(cur, BtrfsConstants.InodeRefKey, ulong.MaxValue);
            ScanRangeSnap(snap, ri.Bytenr, minKey, maxKey, item =>
            {
                var refs = InodeRef.ParseAll(item.Span);
                if (refs.Count > 0)
                {
                    parent = item.Key.Offset;
                    name = refs[0].Name;
                    return false;
                }
                return true;
            });
            if (string.IsNullOrEmpty(name) || parent == cur)
                break;
            segs.Add(name);
            cur = parent;
        }
        segs.Reverse();
        return string.Join('/', segs);
    }

    public VerifyReport Verify()
    {
        if (!ReadOnly)
            Flush();

        if (!ReadOnly && (Volatile.Read(ref _hasDirtyData) != 0 || Volatile.Read(ref _hasStagedTx) != 0))
            Flush();
        var snap = CurrentSnapshot();
        var report = new VerifyReport();
        var visited = new HashSet<ulong>();

        void CheckRoot(ulong bytenr)
        {
            if (bytenr == 0) return;
            report.RootsChecked++;
            WalkTreeBlocksSnap(snap, bytenr, visited, _ => report.TreeBlocksChecked++);
        }

        CheckRoot(snap.Sb.Root);
        CheckRoot(snap.Sb.ChunkRoot);
        CheckRoot(snap.ExtentRoot.Bytenr);
        CheckRoot(snap.DevRoot.Bytenr);
        CheckRoot(snap.CsumRoot.Bytenr);
        if (snap.HasFreeSpace) CheckRoot(snap.FreeSpaceRoot.Bytenr);
        if (snap.HasBlockGroup) CheckRoot(snap.BlockGroupRoot.Bytenr);
        if (snap.HasUuidTree) CheckRoot(snap.UuidRoot.Bytenr);
        if (snap.HasQuotaTree) CheckRoot(snap.QuotaRoot.Bytenr);
        if (snap.HasRaidStripeTree) CheckRoot(snap.RaidStripeRoot.Bytenr);
        foreach (var (_, extraRi) in snap.ExtraRoots)
            CheckRoot(extraRi.Bytenr);

        ulong sectorSize = snap.Sb.SectorSize;
        foreach (var (_, ri) in snap.Subvols)
        {
            CheckRoot(ri.Bytenr);
            var inodeFlags = new Dictionary<ulong, ulong>();
            var minKey = new DiskKey(0, 0, 0);
            var maxKey = new DiskKey(ulong.MaxValue, byte.MaxValue, ulong.MaxValue);
            ScanRangeSnap(snap, ri.Bytenr, minKey, maxKey, item =>
            {
                if (item.Key.Type == BtrfsConstants.InodeItemKey)
                {
                    var inode = InodeItem.Parse(item.Span);
                    inodeFlags[item.Key.ObjectId] = inode.Flags;
                    if (inode.IsRegular)
                        report.FilesChecked++;
                }
                else if (item.Key.Type == BtrfsConstants.ExtentDataKey)
                {
                    var fe = FileExtent.Parse(item.Key.Offset, item.Span);
                    if (fe.Type == BtrfsConstants.FileExtentInline)
                    {
                        if (fe.FileOffset != 0 || fe.RamBytes == 0 || fe.RamBytes > sectorSize)
                            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: invalid inline extent (ino={item.Key.ObjectId}, offset={fe.FileOffset}, ram_bytes={fe.RamBytes}, sectorsize={sectorSize})");
                        if (fe.Compression != BtrfsConstants.CompressNone)
                        {
                            byte[] dec = Compression.DecompressExtent(fe.Compression, fe.InlineData, checked((int)fe.RamBytes), (int)sectorSize);
                            if ((ulong)dec.Length != fe.RamBytes)
                                throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: compressed inline extent (ino={item.Key.ObjectId}) decoded {dec.Length} != ram_bytes {fe.RamBytes}");
                        }
                        else if ((ulong)fe.InlineData.Length != fe.RamBytes)
                        {
                            throw new BtrfsException(BtrfsErrorKind.CorruptData, $"btrfs: inline extent (ino={item.Key.ObjectId}) len={fe.InlineData.Length} != ram_bytes={fe.RamBytes}");
                        }
                        return true;
                    }
                    if (fe.Type != BtrfsConstants.FileExtentReg || fe.DiskBytenr == 0)
                        return true;
                    bool verifyCsum = !inodeFlags.TryGetValue(item.Key.ObjectId, out ulong fl) ||
                                      (fl & BtrfsConstants.InodeNoDataSum) == 0;
                    if (fe.Compression != BtrfsConstants.CompressNone)
                    {
                        int len = checked((int)fe.DiskNumBytes);
                        byte[] buf = ArrayPool<byte>.Shared.Rent(len);
                        try
                        {
                            Span<byte> s = buf.AsSpan(0, len);
                            ReadExtentVerifiedSnap(snap, fe.DiskBytenr, s, verifyCsum);
                            _ = Compression.DecompressExtent(fe.Compression, s, checked((int)fe.RamBytes), (int)sectorSize);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(buf);
                        }
                        report.DataSectorsChecked += checked((int)((fe.DiskNumBytes + sectorSize - 1) / sectorSize));
                    }
                    else
                    {
                        ulong logical = fe.DiskBytenr + fe.Offset;
                        int len = checked((int)fe.NumBytes);
                        byte[] buf = ArrayPool<byte>.Shared.Rent(len);
                        try
                        {
                            ReadExtentVerifiedSnap(snap, logical, buf.AsSpan(0, len), verifyCsum);
                        }
                        finally
                        {
                            ArrayPool<byte>.Shared.Return(buf);
                        }
                        report.DataSectorsChecked += checked((int)((fe.NumBytes + sectorSize - 1) / sectorSize));
                    }
                }
                return true;
            });
        }
        return report;
    }
}
