using System.Buffers.Binary;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;

namespace BtrfsWin.Core.WinFsp;

public sealed class WinFspOpenHandleState
{
    public long Id { get; set; }
    public string Path { get; set; } = string.Empty;
    public string Name { get; set; } = string.Empty;
    public ulong SubvolId { get; set; }
    public ulong Ino { get; set; }
    public bool IsDir { get; set; }
    public bool IsSymlink { get; set; }
    public bool IsEmptySubvolStub { get; set; }
    public string? StreamName { get; set; }
    public string? StreamXattrKey { get; set; }
    public bool IsOrphaned { get; set; }
    public int RefCount { get; set; }
    public uint GrantedAccess { get; set; }
}

public sealed class WinFspLiveUpgradeMountConfig
{
    public string DeviceSpec { get; set; } = string.Empty;
    public string? ScanDir { get; set; }
    public int Part { get; set; }
    public string MountPoint { get; set; } = string.Empty;
    public string VolumeName { get; set; } = string.Empty;
    public string UncPrefix { get; set; } = string.Empty;
    public string Subvol { get; set; } = string.Empty;
    public bool ReadOnly { get; set; }
    public bool Degraded { get; set; }
    public bool DegradedRw { get; set; }
    public bool SyncMode { get; set; }
    public bool Discard { get; set; }
    public bool VhdxLog { get; set; }
    public bool HideDotFiles { get; set; }
    public bool CaseSensitive { get; set; }
    public bool EnableStreams { get; set; } = true;
    public string AdsLayout { get; set; } = string.Empty;
    public bool EnableAcl { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public uint? DefaultUid { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public uint? DefaultGid { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public string UidMapPath { get; set; } = string.Empty;
    public bool DebugLog { get; set; }
    public byte Compression { get; set; }
    public string ControlPipe { get; set; } = string.Empty;
    public string ReadyFile { get; set; } = string.Empty;
    public string StopFile { get; set; } = string.Empty;
    public string MetricsFile { get; set; } = string.Empty;
    public int MetricsIntervalSec { get; set; } = 5;
    public int FlushIntervalMs { get; set; }
    public int DirtyMb { get; set; }
    public string Profile { get; set; } = string.Empty;
    public int BackpressureMb { get; set; }
    public int NodeCacheNodes { get; set; }
    public int CompCacheMb { get; set; }
    public int StagedMaxOps { get; set; }
    public int StagedMaxDirtyNodes { get; set; }
    public int StagedMaxDelayedRefs { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public uint? FileInfoTimeoutMs { get; set; }
    public int DirCaseCacheMaxDirs { get; set; }
    public int DirCaseCacheMaxEntries { get; set; }
    public string EventLog { get; set; } = string.Empty;
    public string PostSbSync { get; set; } = string.Empty;

    public BtrfsTuningProfile EffectiveProfile => BtrfsOptions.ParseTuningProfile(Profile);
    public PostSbSyncMode EffectivePostSbSync => BtrfsOptions.ParsePostSbSyncMode(PostSbSync);
    public AdsLayout EffectiveAdsLayout => AdsLayoutHelpers.ParseLayoutOrDefault(AdsLayout);

    public BtrfsOptions BuildBtrfsOptions(BtrfsEventLog? eventLog = null) =>
        BtrfsOptions.Resolve(
            profile: EffectiveProfile,
            readOnly: ReadOnly,
            syncMode: SyncMode,
            compression: Compression,
            discard: Discard,
            dirtyMb: DirtyMb,
            backpressureMb: BackpressureMb,
            flushIntervalMs: FlushIntervalMs,
            nodeCacheNodes: NodeCacheNodes,
            compCacheMb: CompCacheMb,
            stagedMaxOps: StagedMaxOps,
            stagedMaxDirtyNodes: StagedMaxDirtyNodes,
            stagedMaxDelayedRefs: StagedMaxDelayedRefs,
            eventLog: eventLog,
            postSbSync: EffectivePostSbSync,
            degraded: Degraded,
            degradedRw: DegradedRw);

    public (uint? FileInfoTimeoutMs, int DirCaseCacheMaxDirs, int DirCaseCacheMaxEntries) ResolveWinFspTuning()
    {
        var preset = BtrfsOptions.GetTuningPreset(EffectiveProfile);
        uint? fileInfoTimeout = FileInfoTimeoutMs ?? preset.FileInfoTimeoutMs;
        int maxDirs = DirCaseCacheMaxDirs > 0 ? DirCaseCacheMaxDirs : preset.DirCaseCacheMaxDirs;
        int maxEntries = DirCaseCacheMaxEntries > 0 ? DirCaseCacheMaxEntries : preset.DirCaseCacheMaxEntries;
        return (fileInfoTimeout, maxDirs, maxEntries);
    }

    public WinFspLiveUpgradeMountConfig ApplyOverrides(WinFspLiveUpgradeHandoffRequest req, string effectiveMountPoint) => new()
    {
        DeviceSpec = DeviceSpec,
        ScanDir = ScanDir,
        Part = Part,
        MountPoint = effectiveMountPoint,
        VolumeName = !string.IsNullOrEmpty(req.OverrideVolumeName) ? req.OverrideVolumeName : VolumeName,
        UncPrefix = UncPrefix,
        Subvol = Subvol,
        ReadOnly = ReadOnly,
        Degraded = Degraded,
        DegradedRw = DegradedRw,
        SyncMode = SyncMode,
        Discard = Discard,
        VhdxLog = VhdxLog,
        HideDotFiles = HideDotFiles,
        CaseSensitive = CaseSensitive,
        EnableStreams = EnableStreams,
        AdsLayout = AdsLayout,
        EnableAcl = EnableAcl,
        DefaultUid = req.OverrideDefaultUid ?? DefaultUid,
        DefaultGid = req.OverrideDefaultGid ?? DefaultGid,
        UidMapPath = req.OverrideUidMapPath is not null ? req.OverrideUidMapPath : UidMapPath,
        DebugLog = DebugLog,
        Compression = req.OverrideCompression ?? Compression,
        ControlPipe = ControlPipe,
        ReadyFile = ReadyFile,
        StopFile = StopFile,
        MetricsFile = req.OverrideMetricsFile is not null ? req.OverrideMetricsFile : MetricsFile,
        MetricsIntervalSec = req.OverrideMetricsIntervalSec ?? MetricsIntervalSec,
        FlushIntervalMs = req.OverrideFlushIntervalMs ?? FlushIntervalMs,
        DirtyMb = req.OverrideDirtyMb ?? DirtyMb,
        Profile = req.OverrideProfile is not null ? req.OverrideProfile : Profile,
        BackpressureMb = req.OverrideBackpressureMb ?? BackpressureMb,
        NodeCacheNodes = req.OverrideNodeCacheNodes ?? NodeCacheNodes,
        CompCacheMb = req.OverrideCompCacheMb ?? CompCacheMb,
        StagedMaxOps = req.OverrideStagedMaxOps ?? StagedMaxOps,
        StagedMaxDirtyNodes = req.OverrideStagedMaxDirtyNodes ?? StagedMaxDirtyNodes,
        StagedMaxDelayedRefs = req.OverrideStagedMaxDelayedRefs ?? StagedMaxDelayedRefs,
        FileInfoTimeoutMs = req.OverrideFileInfoTimeoutMs ?? FileInfoTimeoutMs,
        DirCaseCacheMaxDirs = req.OverrideDirCaseCacheMaxDirs ?? DirCaseCacheMaxDirs,
        DirCaseCacheMaxEntries = req.OverrideDirCaseCacheMaxEntries ?? DirCaseCacheMaxEntries,
        EventLog = req.OverrideEventLog is not null ? req.OverrideEventLog : EventLog,
        PostSbSync = req.OverridePostSbSync is not null
            ? BtrfsOptions.PostSbSyncModeName(BtrfsOptions.ParsePostSbSyncModeStrict(req.OverridePostSbSync))
            : PostSbSync,
    };
}

public sealed class WinFspLiveUpgradeHandoffPayload
{
    public int ProtocolVersion { get; set; } = 1;
    public int OldPid { get; set; }
    public long VolumeHandle { get; set; }
    public long MountHandle { get; set; }
    public string VolumeName { get; set; } = string.Empty;
    public string MountPoint { get; set; } = string.Empty;
    public string VolumeLabel { get; set; } = string.Empty;
    public long NextHandleId { get; set; }
    public List<WinFspOpenHandleState> Handles { get; set; } = [];
    public WinFspLiveUpgradeMountConfig Config { get; set; } = new();
    public bool SimulateTakeoverFailure { get; set; }
    public bool RequestDetailedTiming { get; set; }
}

public sealed class WinFspStandbyTakeoverTimings
{
    public double StandbyRecvMs { get; set; }
    public double StandbyDecodeMs { get; set; }
    public double StandbyVhdxOpenMs { get; set; }
    public double StandbyFsOpenMs { get; set; }
    public double StandbyImportHandlesMs { get; set; }
    public double StandbyStartThreadsMs { get; set; }
    public long PayloadBytes { get; set; }
    public int HandlesTransferred { get; set; }
}

public sealed class WinFspLiveUpgradeStatusResponse
{
    public int Pid { get; set; }
    public string MountPoint { get; set; } = string.Empty;
    public string ControlPipe { get; set; } = string.Empty;
    public bool LiveUpgradeActive { get; set; }
    public string FallbackReason { get; set; } = string.Empty;
    public int OpenHandles { get; set; }
    public uint WinFspServiceVersion { get; set; }
    public string DeviceSpec { get; set; } = string.Empty;
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? PostSbSync { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? AdsLayout { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public WinFspStandbyTakeoverTimings? LastTakeover { get; set; }
}

public sealed class WinFspLiveUpgradeHandoffRequest
{
    public string TakeoverPipe { get; set; } = string.Empty;
    public uint TargetPid { get; set; }
    public bool SimulateFailure { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? OverrideVolumeName { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public byte? OverrideCompression { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? OverrideMetricsFile { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideMetricsIntervalSec { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideFlushIntervalMs { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideDirtyMb { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? OverrideProfile { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideBackpressureMb { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideNodeCacheNodes { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideCompCacheMb { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideStagedMaxOps { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideStagedMaxDirtyNodes { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideStagedMaxDelayedRefs { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public uint? OverrideFileInfoTimeoutMs { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideDirCaseCacheMaxDirs { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? OverrideDirCaseCacheMaxEntries { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? OverrideEventLog { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? OverridePostSbSync { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public uint? OverrideDefaultUid { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public uint? OverrideDefaultGid { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? OverrideUidMapPath { get; set; }
}

public sealed class WinFspLiveUpgradeHandoffResponse
{
    public bool Succeeded { get; set; }
    public bool RolledBack { get; set; }
    public int OldPid { get; set; }
    public int NewPid { get; set; }
    public int HandlesTransferred { get; set; }
    public long PayloadBytes { get; set; }
    public bool HasDetailedTimings { get; set; }
    public double DrainMs { get; set; }
    public double FlushCloseMs { get; set; }
    public double ExportHandlesMs { get; set; }
    public double SerializeMs { get; set; }
    public double PipeSendMs { get; set; }
    public double StandbyRecvMs { get; set; }
    public double StandbyDecodeMs { get; set; }
    public double StandbyVhdxOpenMs { get; set; }
    public double StandbyFsOpenMs { get; set; }
    public double StandbyImportHandlesMs { get; set; }
    public double StandbyStartThreadsMs { get; set; }
    public double TakeoverMs { get; set; }
    public double DetachMs { get; set; }
    public double TotalMs { get; set; }
    public string Error { get; set; } = string.Empty;
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = false)]
[JsonSerializable(typeof(WinFspOpenHandleState))]
[JsonSerializable(typeof(WinFspLiveUpgradeMountConfig))]
[JsonSerializable(typeof(WinFspLiveUpgradeHandoffPayload))]
[JsonSerializable(typeof(WinFspStandbyTakeoverTimings))]
[JsonSerializable(typeof(WinFspLiveUpgradeStatusResponse))]
[JsonSerializable(typeof(WinFspLiveUpgradeHandoffRequest))]
[JsonSerializable(typeof(WinFspLiveUpgradeHandoffResponse))]
internal sealed partial class WinFspLiveUpgradeJsonContext : JsonSerializerContext;

public static class WinFspLiveUpgrade
{
    public const int CurrentProtocolVersion = 1;
    public const int MaxControlFrameBytes = 512 * 1024 * 1024;
    private const int PipeChunkBytes = 1024 * 1024;

    /// <summary>
    /// Resolves the exact effective post_sb_sync mode string ("always" or "on-flush") to send in OVERRIDES,
    /// taking explicit CLI override first, then inherited source STATUS policy, else global default ("always").
    /// </summary>
    public static string ResolveEffectivePostSbSync(string? sourcePostSbSync, string? overridePostSbSync)
    {
        if (overridePostSbSync is not null)
            return BtrfsOptions.PostSbSyncModeName(BtrfsOptions.ParsePostSbSyncModeStrict(overridePostSbSync));
        if (!string.IsNullOrWhiteSpace(sourcePostSbSync))
            return BtrfsOptions.PostSbSyncModeName(BtrfsOptions.ParsePostSbSyncModeStrict(sourcePostSbSync));
        return BtrfsOptions.PostSbSyncModeName(PostSbSyncMode.Always);
    }

    /// <summary>
    /// Strictly validates the cross-language OVERRIDES acknowledgment from the standby process.
    /// Standby MUST reply <c>OK\tpost_sb_sync=&lt;always|on-flush&gt;</c> matching <paramref name="expectedPostSbSync"/> exactly;
    /// bare <c>OK</c>, valueless <c>OK\tPOST_SB_SYNC</c>, or a mismatched policy value is rejected before draining the active mount.
    /// </summary>
    public static void ValidatePostSbSyncHandshake(
        string expectedPostSbSync,
        string? overridesReply,
        string targetExe)
    {
        if (overridesReply is not null && overridesReply.StartsWith("ERR\t", StringComparison.Ordinal))
            throw new IOException($"upgrade: standby rejected overrides: {overridesReply[4..]}");

        string normalizedExpected = BtrfsOptions.PostSbSyncModeName(BtrfsOptions.ParsePostSbSyncModeStrict(expectedPostSbSync));
        string expectedFrame = $"OK\tpost_sb_sync={normalizedExpected}";

        if (!string.Equals(overridesReply, expectedFrame, StringComparison.Ordinal))
        {
            throw new NotSupportedException(
                $"upgrade: target binary '{targetExe}' did not acknowledge exact frame '{expectedFrame}' (reply='{overridesReply ?? "eof"}'); aborting before handoff");
        }
    }
    private static readonly byte[] TakeoverPrefixUtf8 = "TAKEOVER\t"u8.ToArray();

    /// <summary>
    /// Computes a deterministic local NamedPipe name for a mount point so `upgrade -mount X:` can discover it
    /// without requiring the user to remember a custom pipe name.
    /// </summary>
    public static string DefaultControlPipeName(string mountPoint)
    {
        string mp = (mountPoint ?? string.Empty).Trim().TrimEnd('\\', '/');
        if (mp.Length == 2 && char.IsAsciiLetter(mp[0]) && mp[1] == ':')
            return $"btrfs-win-ctrl-{char.ToUpperInvariant(mp[0])}";
        if (string.IsNullOrEmpty(mp))
            return $"btrfs-win-ctrl-{Environment.ProcessId}";
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(mp.ToUpperInvariant()));
        return $"btrfs-win-ctrl-{Convert.ToHexString(hash.AsSpan(0, 8)).ToLowerInvariant()}";
    }

    public static string SerializePayload(WinFspLiveUpgradeHandoffPayload payload) =>
        JsonSerializer.Serialize(payload, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffPayload);

    public static byte[] SerializePayloadUtf8(WinFspLiveUpgradeHandoffPayload payload) =>
        JsonSerializer.SerializeToUtf8Bytes(payload, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffPayload);

    public static WinFspLiveUpgradeHandoffPayload DeserializePayload(string json) =>
        JsonSerializer.Deserialize(json, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffPayload)
        ?? throw new InvalidDataException("winfsp: empty live-upgrade handoff payload");

    public static WinFspLiveUpgradeHandoffPayload DeserializePayloadUtf8(ReadOnlySpan<byte> utf8Json) =>
        JsonSerializer.Deserialize(utf8Json, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffPayload)
        ?? throw new InvalidDataException("winfsp: empty live-upgrade handoff payload");

    public static string SerializeStatus(WinFspLiveUpgradeStatusResponse status) =>
        JsonSerializer.Serialize(status, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeStatusResponse);

    public static WinFspLiveUpgradeStatusResponse DeserializeStatus(string json) =>
        JsonSerializer.Deserialize(json, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeStatusResponse)
        ?? throw new InvalidDataException("winfsp: empty live-upgrade status response");

    public static string SerializeHandoffRequest(WinFspLiveUpgradeHandoffRequest req) =>
        JsonSerializer.Serialize(req, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffRequest);

    public static WinFspLiveUpgradeHandoffRequest DeserializeHandoffRequest(string json) =>
        JsonSerializer.Deserialize(json, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffRequest)
        ?? throw new InvalidDataException("winfsp: empty live-upgrade handoff request");

    public static string SerializeHandoffResponse(WinFspLiveUpgradeHandoffResponse resp) =>
        JsonSerializer.Serialize(resp, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffResponse);

    public static WinFspLiveUpgradeHandoffResponse DeserializeHandoffResponse(string json) =>
        JsonSerializer.Deserialize(json, WinFspLiveUpgradeJsonContext.Default.WinFspLiveUpgradeHandoffResponse)
        ?? throw new InvalidDataException("winfsp: empty live-upgrade handoff response");

    public static string SerializeStandbyTimings(WinFspStandbyTakeoverTimings timings) =>
        JsonSerializer.Serialize(timings, WinFspLiveUpgradeJsonContext.Default.WinFspStandbyTakeoverTimings);

    public static WinFspStandbyTakeoverTimings DeserializeStandbyTimings(string json) =>
        JsonSerializer.Deserialize(json, WinFspLiveUpgradeJsonContext.Default.WinFspStandbyTakeoverTimings)
        ?? throw new InvalidDataException("winfsp: empty live-upgrade standby timings");

    public static NamedPipeServerStream CreateControlPipeServer(string pipeName) =>
        new(pipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 262144, 262144);

    public static NamedPipeClientStream ConnectControlPipeClient(string pipeName, int timeoutMs = 10000)
    {
        var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        try
        {
            pipe.Connect(timeoutMs);
            return pipe;
        }
        catch
        {
            pipe.Dispose();
            throw;
        }
    }

    private static void WriteSpanChunked(Stream stream, ReadOnlySpan<byte> data)
    {
        int offset = 0;
        while (offset < data.Length)
        {
            int chunk = Math.Min(PipeChunkBytes, data.Length - offset);
            stream.Write(data.Slice(offset, chunk));
            offset += chunk;
        }
    }

    public static void WriteFrameBytes(Stream stream, ReadOnlySpan<byte> prefix, ReadOnlySpan<byte> body)
    {
        long totalLong = (long)prefix.Length + body.Length;
        if (totalLong < 0 || totalLong > MaxControlFrameBytes)
            throw new IOException($"winfsp: control pipe frame length {totalLong} exceeds max {MaxControlFrameBytes}");

        int totalLen = (int)totalLong;
        Span<byte> lenBuf = stackalloc byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(lenBuf, totalLen);
        stream.Write(lenBuf);
        if (!prefix.IsEmpty)
            WriteSpanChunked(stream, prefix);
        if (!body.IsEmpty)
            WriteSpanChunked(stream, body);
    }

    public static void WriteTakeoverPayloadFrame(Stream stream, WinFspLiveUpgradeHandoffPayload payload)
    {
        byte[] jsonUtf8 = SerializePayloadUtf8(payload);
        WriteFrameBytes(stream, TakeoverPrefixUtf8, jsonUtf8);
    }

    public static void WriteTakeoverRawFrame(Stream stream, ReadOnlySpan<byte> payloadUtf8) =>
        WriteFrameBytes(stream, TakeoverPrefixUtf8, payloadUtf8);

    public static void WriteFrame(Stream stream, string message)
    {
        byte[] payload = Encoding.UTF8.GetBytes(message);
        WriteFrameBytes(stream, ReadOnlySpan<byte>.Empty, payload);
    }

    public static byte[]? ReadFrameBytes(Stream stream)
    {
        Span<byte> lenBuf = stackalloc byte[4];
        int got = 0;
        while (got < 4)
        {
            int n = stream.Read(lenBuf[got..]);
            if (n == 0)
                return null;
            got += n;
        }
        int len = BinaryPrimitives.ReadInt32LittleEndian(lenBuf);
        if (len < 0 || len > MaxControlFrameBytes)
            throw new IOException($"winfsp: invalid control pipe frame length {len} (max={MaxControlFrameBytes})");
        if (len == 0)
            return [];

        byte[] payload = new byte[len];
        int offset = 0;
        while (offset < len)
        {
            int toRead = Math.Min(PipeChunkBytes, len - offset);
            int n = stream.Read(payload, offset, toRead);
            if (n == 0)
                throw new EndOfStreamException($"winfsp: unexpected EOF reading control pipe frame ({offset}/{len} bytes)");
            offset += n;
        }
        return payload;
    }

    public static string? ReadFrame(Stream stream)
    {
        byte[]? payload = ReadFrameBytes(stream);
        return payload is null ? null : Encoding.UTF8.GetString(payload);
    }

    public static void CloseDuplicatedTakeoverHandles(long volumeHandle, long mountHandle)
    {
        if (volumeHandle != 0 && volumeHandle != -1)
            WinFspApi.CloseHandle((nint)volumeHandle);
        nint rawMount = (nint)mountHandle & ~(nint)1;
        if (rawMount != 0 && rawMount != new nint(-1))
            WinFspApi.CloseHandle(rawMount);
    }

    public static uint SpawnDetachedStandby(string exePath, string arguments) =>
        WinFspApi.SpawnDetachedProcess(exePath, arguments);
}

public sealed unsafe partial class WinFspHost
{
    private const int TransactReqSizeMax = 16 * 1024 - 64;
    private const int TransactRspSizeMax = 16 * 1024;
    private const int TransactRspHeaderSize = 128; // sizeof(FSP_FSCTL_TRANSACT_RSP) on x64
    private const int TransactKindCount = 22;
    private const uint StatusPending = 0x00000103u;
    internal const uint TransactReadKind = 5u;
    internal const uint TransactWriteKind = 6u;
    internal const uint TransactFlushBuffersKind = 11u;
    internal const int FlushUserContextOffset = 0x10;
    internal const int FlushUserContext2Offset = 0x18;
    internal const int FlushMinReqBytes = 0x20;

    /// <summary>
    /// Decides whether the custom OVERLAPPED dispatcher can safely skip WinFsp's <c>OpEnter</c>/<c>OpLeave</c>
    /// (<c>OpGuardLock</c>) for an incoming transact request.
    /// File-level <c>FlushBuffers</c> (<c>UserContext != 0 || UserContext2 != 0</c>), <c>Read</c>, and <c>Write</c>
    /// bypass <c>OpGuardLock</c> because the kernel FileNode reference keeps the handle alive and our engine
    /// enforces its own fine-grained locks (<c>_commitLock -> _metaLock -> _wbLock</c>, <c>_nodeLock</c>, <c>XattrLock</c>).
    /// Volume-level <c>FlushBuffers</c> (<c>UserContext == 0 &amp;&amp; UserContext2 == 0</c>) MUST keep <c>OpEnter</c>/<c>OpLeave</c>!
    /// </summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static bool ShouldBypassOpGuardLock(uint kind, byte* reqBuf, uint reqBytes)
    {
        if (kind is TransactReadKind or TransactWriteKind)
            return true;
        if (kind == TransactFlushBuffersKind && reqBuf != null && reqBytes >= FlushMinReqBytes)
        {
            ulong userCtx = Unsafe.ReadUnaligned<ulong>(reqBuf + FlushUserContextOffset);
            ulong userCtx2 = Unsafe.ReadUnaligned<ulong>(reqBuf + FlushUserContext2Offset);
            return userCtx != 0 || userCtx2 != 0;
        }
        return false;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static uint DispatchTransactOperation(
        nint fsPtr,
        uint kind,
        byte* reqBuf,
        uint reqBytes,
        byte* rspBuf,
        delegate* unmanaged[Stdcall]<nint, void*, void*, uint> opEnter,
        delegate* unmanaged[Stdcall]<nint, void*, void*, uint> opLeave,
        delegate* unmanaged[Stdcall]<nint, void*, void*, uint> opFn)
    {
        if (ShouldBypassOpGuardLock(kind, reqBuf, reqBytes))
            return opFn(fsPtr, reqBuf, rspBuf);

        uint enterSt = opEnter(fsPtr, reqBuf, rspBuf);
        if ((int)enterSt < 0)
            return enterSt;
        uint opSt = opFn(fsPtr, reqBuf, rspBuf);
        opLeave(fsPtr, reqBuf, rspBuf);
        return opSt;
    }

    private bool _useCustomDispatcher;
    private bool _ownsCustomFsStruct;
    private char* _customMountPointBuf;
    private Thread[]? _customThreads;
    private nint[]? _customThreadHandles;
    private volatile bool _customDraining;
    private volatile bool _handedOff;

    public bool LiveUpgradeActive => _useCustomDispatcher;
    public string LiveUpgradeFallbackReason { get; private set; } = string.Empty;
    public bool WasHandedOff => _handedOff;
    public int OpenHandleCount => _handles.Count;
    public uint WinFspServiceVersion => _api?.ServiceVersion ?? 0u;
    public string CurrentVolumeLabel => Volatile.Read(ref _volLabel);

    public string KernelVolumeName
    {
        get
        {
            if (_fsPtr == 0) return string.Empty;
            var fs = (FspFileSystem*)_fsPtr;
            return new string((char*)fs->VolumeName);
        }
    }

    internal nint KernelVolumeHandle => _fsPtr != 0 ? ((FspFileSystem*)_fsPtr)->VolumeHandle : 0;
    internal nint KernelMountHandle => _fsPtr != 0 ? ((FspFileSystem*)_fsPtr)->MountHandle : 0;

    internal static int DefaultDispatcherThreadCount() =>
        Math.Clamp(Environment.ProcessorCount, 4, 16);

    private void StartLiveUpgradeDispatcher(int threadCount = 0)
    {
        _useCustomDispatcher = true;
        if (threadCount <= 0)
            threadCount = DefaultDispatcherThreadCount();
        StartCustomOverlappedThreads(threadCount);
    }

    private void StartCustomOverlappedThreads(int threadCount)
    {
        if (threadCount < 2) threadCount = 2;
        _customDraining = false;
        _customThreads = new Thread[threadCount];
        _customThreadHandles = new nint[threadCount];
        using var readyLatch = new CountdownEvent(threadCount);
        for (int i = 0; i < threadCount; i++)
        {
            int idx = i;
            var t = new Thread(() => CustomOverlappedDispatcherLoop(idx, readyLatch))
            {
                IsBackground = true,
                Name = $"BtrfsWin-WinFsp-{idx}",
            };
            _customThreads[i] = t;
            t.Start();
        }
        readyLatch.Wait();
    }

    private void CustomOverlappedDispatcherLoop(int threadIdx, CountdownEvent readyLatch)
    {
        // Capture real OS thread handle so DrainForLiveHandoff can wake idle threads via CancelSynchronousIo.
        nint realThreadHandle = 0;
        nint selfProc = WinFspApi.GetCurrentProcess();
        WinFspApi.DuplicateHandle(selfProc, WinFspApi.GetCurrentThread(), selfProc, &realThreadHandle, 0, false, WinFspApi.DuplicateSameAccess);
        _customThreadHandles![threadIdx] = realThreadHandle;
        readyLatch.Signal();

        nint fsPtr = _fsPtr;
        if (fsPtr == 0 || _api is null)
            return;

        var fs = (FspFileSystem*)fsPtr;
        nint volHandle = fs->VolumeHandle;
        // Use fast-path FSP_IOCTL_TRANSACT (0xC6572150) on WinFsp 1.11+/2.x for full FastIo throughput.
        uint ioctlCode = _api.TransactControlCode;

        byte* reqBuf = (byte*)NativeMemory.AllocZeroed(TransactReqSizeMax);
        byte* rspBuf = (byte*)NativeMemory.AllocZeroed(TransactRspSizeMax);
        nint ioEvent = WinFspApi.CreateEventW(null, bManualReset: true, bInitialState: false, null);

        var opEnter = (delegate* unmanaged[Stdcall]<nint, void*, void*, uint>)fs->EnterOperation;
        var opLeave = (delegate* unmanaged[Stdcall]<nint, void*, void*, uint>)fs->LeaveOperation;
        bool unexpectedExit = false;

        try
        {
            var rspHdr = (FspTransactRspHeader*)rspBuf;
            var reqHdr = (FspTransactReqHeader*)reqBuf;
            bool hasPendingRsp = false;

            while (true)
            {
                if (_customDraining)
                {
                    if (hasPendingRsp)
                    {
                        SendResponseOnly(volHandle, ioctlCode, rspBuf, rspHdr->Size, ioEvent);
                        hasPendingRsp = false;
                    }
                    break;
                }

                if (!TransactOnce(
                        volHandle,
                        ioctlCode,
                        hasPendingRsp ? rspBuf : null,
                        hasPendingRsp ? rspHdr->Size : 0u,
                        reqBuf,
                        TransactReqSizeMax,
                        ioEvent,
                        out uint reqBytes,
                        out bool cancelledByDrain))
                {
                    if (!cancelledByDrain && !_customDraining)
                        unexpectedExit = true;
                    break;
                }

                hasPendingRsp = false;
                new Span<byte>(rspBuf, TransactRspHeaderSize).Clear();

                if (reqBytes == 0)
                    continue;

                uint kind = reqHdr->Kind;
                rspHdr->Size = TransactRspHeaderSize;
                rspHdr->Kind = kind;
                rspHdr->Hint = reqHdr->Hint;

                if (kind < TransactKindCount && fs->Operations[kind] != 0)
                {
                    var opFn = (delegate* unmanaged[Stdcall]<nint, void*, void*, uint>)fs->Operations[kind];
                    rspHdr->IoStatusStatus = DispatchTransactOperation(fsPtr, kind, reqBuf, reqBytes, rspBuf, opEnter, opLeave, opFn);
                }
                else
                {
                    rspHdr->IoStatusStatus = WinFspAbi.StatusInvalidDeviceRequest;
                }

                uint alignedSize = (uint)((rspHdr->Size + 7) & ~7);
                if (alignedSize > TransactRspSizeMax)
                {
                    new Span<byte>(rspBuf, TransactRspHeaderSize).Clear();
                    rspHdr->Size = TransactRspHeaderSize;
                    rspHdr->Kind = kind;
                    rspHdr->Hint = reqHdr->Hint;
                    rspHdr->IoStatusStatus = WinFspAbi.StatusInvalidDeviceRequest;
                    hasPendingRsp = true;
                }
                else if (rspHdr->IoStatusStatus == StatusPending)
                {
                    new Span<byte>(rspBuf, TransactRspHeaderSize).Clear();
                    hasPendingRsp = false;
                }
                else
                {
                    if (alignedSize > rspHdr->Size)
                        new Span<byte>(rspBuf + rspHdr->Size, (int)(alignedSize - rspHdr->Size)).Clear();
                    rspHdr->Size = (ushort)alignedSize;
                    hasPendingRsp = true;
                }
            }
        }
        finally
        {
            if (ioEvent != 0) WinFspApi.CloseHandle(ioEvent);
            NativeMemory.Free(rspBuf);
            NativeMemory.Free(reqBuf);

            if (unexpectedExit && !_customDraining && !_handedOff)
            {
                Volatile.Write(ref _dispatcherStoppedExternally, 1);
                _stoppedEvent.Set();
            }
        }
    }

    private bool TransactOnce(
        nint volHandle,
        uint ioctlCode,
        void* rspBuf,
        uint rspSize,
        void* reqBuf,
        uint reqCap,
        nint ioEvent,
        out uint reqBytes,
        out bool cancelledByDrain)
    {
        reqBytes = 0;
        cancelledByDrain = false;
        WinFspApi.ResetEvent(ioEvent);

        WinFspNativeOverlapped ov = default;
        ov.EventHandle = ioEvent;
        uint transferred = 0;

        bool ok = WinFspApi.DeviceIoControl(
            volHandle,
            ioctlCode,
            rspBuf,
            rspSize,
            reqBuf,
            reqCap,
            &transferred,
            &ov);

        if (ok)
        {
            reqBytes = transferred;
            return true;
        }

        uint err = (uint)Marshal.GetLastPInvokeError();
        if (err == WinFspApi.ErrorIoPending)
        {
            if (WinFspApi.GetOverlappedResult(volHandle, &ov, &transferred, bWait: true))
            {
                reqBytes = transferred;
                return true;
            }
            err = (uint)Marshal.GetLastPInvokeError();
        }

        cancelledByDrain = _customDraining && err == WinFspApi.ErrorOperationAborted;
        return false;
    }

    private static void SendResponseOnly(nint volHandle, uint ioctlCode, void* rspBuf, uint rspSize, nint ioEvent)
    {
        WinFspApi.ResetEvent(ioEvent);
        WinFspNativeOverlapped ov = default;
        ov.EventHandle = ioEvent;
        uint transferred = 0;
        if (!WinFspApi.DeviceIoControl(volHandle, ioctlCode, rspBuf, rspSize, null, 0, &transferred, &ov))
        {
            uint err = (uint)Marshal.GetLastPInvokeError();
            if (err == WinFspApi.ErrorIoPending)
                WinFspApi.GetOverlappedResult(volHandle, &ov, &transferred, bWait: true);
        }
    }

    private static long _drainProbeSeq;

    private void FireDrainWakeupProbes(int count)
    {
        if (count <= 0)
            return;
        string volName = KernelVolumeName;
        string basePrefix = !string.IsNullOrEmpty(volName)
            ? @"\\?\GLOBALROOT" + volName
            : (MountPoint.Length >= 2 && MountPoint[1] == ':' ? @"\\?\" + MountPoint[..2] : MountPoint);
        if (string.IsNullOrEmpty(basePrefix))
            return;

        for (int i = 0; i < count; i++)
        {
            long seq = Interlocked.Increment(ref _drainProbeSeq);
            string probePath = $@"{basePrefix}\__btrfs_win_drain_{seq}";
            _ = ThreadPool.UnsafeQueueUserWorkItem(static pathObj =>
            {
                string p = (string)pathObj!;
                fixed (char* ptr = p)
                    _ = WinFspApi.GetFileAttributesW(ptr);
            }, probePath);
        }
    }

    private void DrainAndJoinCustomThreads(bool forUnmount)
    {
        if (_customThreads is null)
            return;

        _customDraining = true;
        var threads = _customThreads;
        var handles = _customThreadHandles;
        nint volHandle = _fsPtr != 0 ? ((FspFileSystem*)_fsPtr)->VolumeHandle : 0;

        if (forUnmount && _api is not null && volHandle != 0)
        {
            // Standard WinFsp unmount sequence: STOP0 wakes all sleeping threads immediately without cancelling in-flight IRPs.
            _api.FsctlStop0(volHandle);
        }
        else
        {
            // Live handoff drain WITHOUT STOP0/STOP: wake idle threads blocked inside FspVolumeFastTransact
            // by posting lightweight non-cached lookup probes to FspIoq; each thread completes its probe via
            // SendResponseOnly(lpOutBuffer=null) and exits cleanly while real client IRPs queue safely in FspIoq.
            var sw = Stopwatch.StartNew();
            while (true)
            {
                int alive = 0;
                for (int i = 0; i < threads.Length; i++)
                {
                    if (threads[i].IsAlive)
                        alive++;
                }
                if (alive == 0)
                    break;

                FireDrainWakeupProbes(alive);
                Thread.Sleep(sw.ElapsedMilliseconds < 50 ? 2 : 10);
            }
        }

        foreach (var t in threads)
            t.Join();

        if (handles is not null)
        {
            foreach (nint h in handles)
            {
                if (h != 0) WinFspApi.CloseHandle(h);
            }
        }
        _customThreads = null;
        _customThreadHandles = null;
    }

    private void StopCustomDispatcherForUnmount(nint fsPtr)
    {
        DrainAndJoinCustomThreads(forUnmount: true);
        var fs = (FspFileSystem*)fsPtr;
        if (_api is not null && fs->VolumeHandle != 0)
        {
            _api.FsctlStop(fs->VolumeHandle);
        }
    }

    private void CleanupOwnedCustomFsStruct(nint fsPtr)
    {
        var fs = (FspFileSystem*)fsPtr;
        if (_api is not null && _api.MountRemove != null && fs->MountPoint != 0)
        {
            var desc = new FspMountDesc
            {
                VolumeHandle = fs->VolumeHandle,
                VolumeName = (char*)fs->VolumeName,
                MountPoint = (char*)fs->MountPoint,
                MountHandle = fs->MountHandle,
            };
            _api.MountRemove(&desc);
        }
        if (fs->VolumeHandle != 0 && fs->VolumeHandle != new nint(-1))
            WinFspApi.CloseHandle(fs->VolumeHandle);

        ActiveHosts.TryRemove(fsPtr, out _);
        NativeMemory.Free(fs);
        if (_customMountPointBuf != null)
        {
            NativeMemory.Free(_customMountPointBuf);
            _customMountPointBuf = null;
        }
    }

    /// <summary>
    /// Exports a point-in-time snapshot of all open WinFsp file handles (all 12 required fields)
    /// for cross-process handoff or unit-test verification.
    /// </summary>
    public (List<WinFspOpenHandleState> Handles, long NextHandleId) ExportOpenHandles()
    {
        lock (_nodeLock)
        {
            var list = new List<WinFspOpenHandleState>(_handles.Count);
            foreach (var oh in _handles.Values)
            {
                list.Add(new WinFspOpenHandleState
                {
                    Id = (long)oh.Id,
                    Path = oh.Path,
                    Name = oh.Name,
                    SubvolId = oh.SubvolId,
                    Ino = oh.Ino,
                    IsDir = oh.IsDir,
                    IsSymlink = oh.IsSymlink,
                    IsEmptySubvolStub = oh.IsEmptySubvolStub,
                    StreamName = oh.StreamName,
                    StreamXattrKey = oh.StreamXattrKey,
                    IsOrphaned = oh.IsOrphaned,
                    RefCount = oh.RefCount,
                    GrantedAccess = oh.GrantedAccess,
                });
            }
            return (list, Volatile.Read(ref _nextHandle));
        }
    }

    public static void PrewarmLiveUpgrade()
    {
        if (!OperatingSystem.IsWindows())
            return;
        _ = WinFspApi.Load();
        _ = WinFspApi.BuildDefaultSecurityDescriptor();
        _ = GetOrCreateInterface();
        // Pre-warm System.Text.Json source-gen metadata/JIT outside the handoff freeze window (~55ms saved).
        _ = WinFspLiveUpgrade.DeserializePayloadUtf8("{}"u8);
        _ = WinFspLiveUpgrade.SerializeStandbyTimings(new WinFspStandbyTakeoverTimings());
    }

    internal void ImportOpenHandles(IReadOnlyList<WinFspOpenHandleState> records, long nextHandleId)
    {
        lock (_nodeLock)
        {
            _handles.Clear();
            _nodesByIno.Clear();
            _nodesByIno.EnsureCapacity(records.Count);
            long maxId = nextHandleId;
            foreach (var r in records)
            {
                var oh = new OpenHandle(
                    (nint)r.Id,
                    r.Path,
                    r.Name,
                    r.SubvolId,
                    r.Ino,
                    r.IsDir,
                    r.IsSymlink,
                    r.IsEmptySubvolStub,
                    r.StreamName,
                    r.StreamXattrKey,
                    r.GrantedAccess)
                {
                    IsOrphaned = r.IsOrphaned,
                    RefCount = Math.Max(1, r.RefCount),
                };
                _handles[oh.Id] = oh;
                if (!oh.IsEmptySubvolStub && !oh.IsOrphaned)
                {
                    string sKey = oh.StreamXattrKey ?? string.Empty;
                    _nodesByIno[(oh.SubvolId, oh.Ino, sKey)] = oh;
                }
                if (r.Id > maxId)
                    maxId = r.Id;
            }
            Volatile.Write(ref _nextHandle, maxId);
            Metrics.SetOpenHandleCount(_handles.Count);
        }
    }

    /// <summary>
    /// Duplicates the kernel VolumeHandle and drive-symlink MountHandle (preserving low service-context bit)
    /// into <paramref name="targetPid"/> for live cross-process handoff.
    /// </summary>
    public (long DuplicatedVolumeHandle, long DuplicatedMountHandle) DuplicateKernelHandlesToProcess(uint targetPid)
    {
        if (!_useCustomDispatcher || _fsPtr == 0)
            throw new InvalidOperationException("winfsp: live upgrade is not active on this mount");

        nint hTarget = WinFspApi.OpenProcess(WinFspApi.ProcessDupHandle, false, targetPid);
        if (hTarget == 0)
            throw new IOException($"winfsp: OpenProcess(pid={targetPid}) failed (win32={Marshal.GetLastPInvokeError()})");

        try
        {
            var fs = (FspFileSystem*)_fsPtr;
            nint self = WinFspApi.GetCurrentProcess();
            nint dupVol = 0;
            if (!WinFspApi.DuplicateHandle(self, fs->VolumeHandle, hTarget, &dupVol, 0, false, WinFspApi.DuplicateSameAccess))
                throw new IOException($"winfsp: DuplicateHandle(VolumeHandle) failed (win32={Marshal.GetLastPInvokeError()})");

            nint dupMount = 0;
            nint rawMount = fs->MountHandle & ~(nint)1;
            nint mountTag = fs->MountHandle & (nint)1;
            if (rawMount != 0 && rawMount != new nint(-1))
            {
                nint dupRaw = 0;
                if (!WinFspApi.DuplicateHandle(self, rawMount, hTarget, &dupRaw, 0, false, WinFspApi.DuplicateSameAccess))
                    throw new IOException($"winfsp: DuplicateHandle(MountHandle) failed (win32={Marshal.GetLastPInvokeError()})");
                dupMount = dupRaw | mountTag;
            }
            return ((long)dupVol, (long)dupMount);
        }
        finally
        {
            WinFspApi.CloseHandle(hTarget);
        }
    }

    /// <summary>
    /// Drains all custom OVERLAPPED transact threads WITHOUT calling FspFsctlStop0/Stop so the kernel IOQ remains
    /// live and queues incoming client IRPs while the backend VHDX is flushed and handed off.
    /// </summary>
    public void DrainForLiveHandoff()
    {
        if (!_useCustomDispatcher || _customThreads is null)
            throw new InvalidOperationException("winfsp: DrainForLiveHandoff requires active live-upgrade dispatcher");

        DrainAndJoinCustomThreads(forUnmount: false);
    }

    /// <summary>
    /// Rolls back a failed handoff attempt: attaches the reopened <paramref name="reopenedFs"/> and resumes the
    /// custom OVERLAPPED transact threads on the still-live VolumeHandle.
    /// </summary>
    public void ResumeAfterHandoffRollback(BtrfsFileSystem reopenedFs)
    {
        if (!_useCustomDispatcher)
            throw new InvalidOperationException("winfsp: ResumeAfterHandoffRollback requires active live-upgrade dispatcher");

        _fs = reopenedFs;
        _caseCache.Clear();
        // Invalidate per-handle cached directory/xattr snapshots so resumed reads see fresh engine state.
        foreach (var oh in _handles.Values)
        {
            if (oh.DirLockOrNull is { } dirLock)
            {
                lock (dirLock)
                {
                    oh.DirSnapshot = null;
                    oh.LastDirIndex = 0;
                    oh.LastDirMarker = null;
                }
            }
            InvalidateXattrSummary(oh);
        }

        StartCustomOverlappedThreads(DefaultDispatcherThreadCount());
    }

    /// <summary>
    /// Finalizes a confirmed handoff: closes ONLY this process's local copies of VolumeHandle and MountHandle
    /// (refcount drops 2 -> 1 so the kernel volume and drive letter stay alive in the new process!) without
    /// calling FspFsctlStop0 / FspFsctlStop / FspMountRemove.
    /// </summary>
    public void CompleteHandoffAndDetach()
    {
        if (Interlocked.Exchange(ref _stopped, 1) != 0)
            return;
        _handedOff = true;
        _caseCache.Clear();

        if (_fsPtr != 0)
        {
            var fs = (FspFileSystem*)_fsPtr;
            nint vh = fs->VolumeHandle;
            nint mh = fs->MountHandle;
            fs->VolumeHandle = 0;
            fs->MountHandle = 0;
            ActiveHosts.TryRemove(_fsPtr, out _);

            if (vh != 0 && vh != new nint(-1))
                WinFspApi.CloseHandle(vh);

            nint rawMh = mh & ~(nint)1;
            if (rawMh != 0 && rawMh != new nint(-1))
                WinFspApi.CloseHandle(rawMh);

            if (_ownsCustomFsStruct)
            {
                NativeMemory.Free(fs);
                if (_customMountPointBuf != null)
                {
                    NativeMemory.Free(_customMountPointBuf);
                    _customMountPointBuf = null;
                }
            }
            _fsPtr = 0;
        }

        _stoppedEvent.Set();
    }

    /// <summary>
    /// Standby takeover entry point: attaches to an ALREADY-MOUNTED WinFsp kernel volume using duplicated
    /// VolumeHandle + MountHandle and serialized OpenHandle table, reusing winfsp-x64.dll's FspFileSystemOp*
    /// marshallers and immediately starting the OVERLAPPED transact loop to serve queued client IRPs.
    /// </summary>
    public static WinFspHost AttachForLiveTakeover(
        BtrfsFileSystem fs,
        DeviceSet devices,
        WinFspLiveUpgradeHandoffPayload payload) =>
        AttachForLiveTakeover(fs, devices, payload, out _, out _);

    public static WinFspHost AttachForLiveTakeover(
        BtrfsFileSystem fs,
        DeviceSet devices,
        WinFspLiveUpgradeHandoffPayload payload,
        out double importHandlesMs,
        out double startThreadsMs)
    {
        importHandlesMs = 0;
        startThreadsMs = 0;

        if (payload.ProtocolVersion != WinFspLiveUpgrade.CurrentProtocolVersion)
            throw new InvalidDataException($"winfsp: unsupported live-upgrade protocol version {payload.ProtocolVersion}");

        var api = WinFspApi.Load();
        if (!api.LiveUpgradeSupported)
            throw new NotSupportedException($"winfsp: live-upgrade takeover not supported on this WinFsp runtime: {api.LiveUpgradeFallbackReason}");

        byte[] sdBytes = WinFspApi.BuildDefaultSecurityDescriptor();
        var cfg = payload.Config;
        var (_, mountRootPrefix, subvolRo) = fs.ResolveSubvolumeMountPrefix(cfg.Subvol);
        string uncPrefix = string.IsNullOrWhiteSpace(cfg.UncPrefix) ? string.Empty : WinFspAbi.NormalizeUncPrefix(cfg.UncPrefix);
        bool readOnly = cfg.ReadOnly || devices.ReadOnly || fs.ReadOnly || fs.ReadOnlyForced || subvolRo;
        bool syncMode = cfg.SyncMode || fs.Options.SyncMode;
        string volLabel = !string.IsNullOrEmpty(payload.VolumeLabel)
            ? payload.VolumeLabel
            : (!string.IsNullOrEmpty(cfg.VolumeName) ? cfg.VolumeName : (!string.IsNullOrEmpty(fs.Superblock.LabelString) ? fs.Superblock.LabelString : "Btrfs"));
        var (resolvedFileInfoTimeout, maxDirs, maxEntries) = cfg.ResolveWinFspTuning();
        var uidMap = WinFspUidMap.Load(cfg.UidMapPath, cfg.DefaultUid, cfg.DefaultGid);

        var effectiveOpts = new WinFspMountOptions
        {
            MountPoint = payload.MountPoint,
            VolumeName = volLabel,
            UncPrefix = uncPrefix,
            Subvol = cfg.Subvol,
            ReadOnly = readOnly,
            SyncMode = syncMode,
            HideDotFiles = cfg.HideDotFiles,
            CaseSensitive = cfg.CaseSensitive,
            EnableStreams = cfg.EnableStreams,
            AdsLayout = cfg.EffectiveAdsLayout,
            EnableAcl = cfg.EnableAcl,
            DefaultUid = cfg.DefaultUid,
            DefaultGid = cfg.DefaultGid,
            UidMapPath = cfg.UidMapPath,
            UidMap = uidMap,
            DebugLog = cfg.DebugLog,
            FileInfoTimeoutMs = resolvedFileInfoTimeout ?? (syncMode ? 1000u : WinFspAbi.FileInfoTimeoutInfinite),
            DirCaseCacheMaxDirs = maxDirs,
            DirCaseCacheMaxEntries = maxEntries,
            EnableLiveUpgrade = true,
        };

        var fsStruct = (FspFileSystem*)NativeMemory.AllocZeroed((nuint)sizeof(FspFileSystem));
        char* mpBuf = null;
        try
        {
            fsStruct->VolumeHandle = (nint)payload.VolumeHandle;
            WinFspAbi.CopyUtf16Fixed(fsStruct->VolumeName, 255, payload.VolumeName);
            for (int i = 0; i < TransactKindCount; i++)
                fsStruct->Operations[i] = api.Operations[i];
            fsStruct->Interface = (nint)GetOrCreateInterface();
            fsStruct->OpGuardStrategy = WinFspAbi.OpGuardStrategyFine;
            fsStruct->OpGuardLock = 0; // SRWLOCK_INIT == 0
            fsStruct->EnterOperation = api.OpEnter;
            fsStruct->LeaveOperation = api.OpLeave;
            fsStruct->DebugLog = cfg.DebugLog ? 0xFFFFFFFFu : 0u;
            fsStruct->BitFlags = 1; // UmNoReparsePointsDirCheck = 1

            if (!string.IsNullOrEmpty(payload.MountPoint))
            {
                mpBuf = (char*)NativeMemory.AllocZeroed((nuint)((payload.MountPoint.Length + 1) * sizeof(char)));
                payload.MountPoint.AsSpan().CopyTo(new Span<char>(mpBuf, payload.MountPoint.Length));
                fsStruct->MountPoint = (nint)mpBuf;
            }
            fsStruct->MountHandle = (nint)payload.MountHandle;

            nint fsPtr = (nint)fsStruct;
            var host = new WinFspHost(
                api,
                fs,
                effectiveOpts,
                fs.Superblock.SectorSize,
                mountRootPrefix,
                volLabel,
                sdBytes,
                fsPtr,
                initialHandleCapacity: payload.Handles.Count)
            {
                _useCustomDispatcher = true,
                _ownsCustomFsStruct = true,
                _customMountPointBuf = mpBuf,
            };

            long impT0 = Stopwatch.GetTimestamp();
            host.ImportOpenHandles(payload.Handles, payload.NextHandleId);
            importHandlesMs = BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - impT0);

            ActiveHosts[fsPtr] = host;

            long thrT0 = Stopwatch.GetTimestamp();
            host.StartCustomOverlappedThreads(DefaultDispatcherThreadCount());
            startThreadsMs = BtrfsMetrics.ToMilliseconds(Stopwatch.GetTimestamp() - thrT0);
            return host;
        }
        catch
        {
            ActiveHosts.TryRemove((nint)fsStruct, out _);
            NativeMemory.Free(fsStruct);
            if (mpBuf != null)
                NativeMemory.Free(mpBuf);
            throw;
        }
    }
}
