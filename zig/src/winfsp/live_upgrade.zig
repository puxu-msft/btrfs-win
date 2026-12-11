const std = @import("std");
const builtin = @import("builtin");
const btrfs = @import("../btrfs/btrfs.zig");
const metrics = btrfs.metrics;

pub const current_protocol_version: i32 = 1;
pub const max_control_frame_bytes: usize = 512 * 1024 * 1024;
pub const pipe_chunk_bytes: usize = 1024 * 1024;
pub const takeover_prefix = "TAKEOVER\t";

pub const OpenHandleState = struct {
    id: u64 = 0,
    fcbId: u64 = 0,
    path: []const u8 = "",
    name: []const u8 = "",
    subvolId: u64 = 0,
    ino: u64 = 0,
    isDir: bool = false,
    isSymlink: bool = false,
    isDirSymlink: bool = false,
    isEmptySubvolStub: bool = false,
    streamName: ?[]const u8 = null,
    streamXattrKey: ?[]const u8 = null,
    grantedAccess: u32 = 0,
    deletePending: bool = false,
    isOrphaned: bool = false,
    refCount: u32 = 1,
};

pub const LiveUpgradeMountConfig = struct {
    deviceSpec: []const u8 = "",
    scanDir: ?[]const u8 = null,
    part: u32 = 0,
    mountPoint: []const u8 = "",
    volumeName: []const u8 = "",
    uncPrefix: []const u8 = "",
    subvol: []const u8 = "",
    readOnly: bool = false,
    degraded: bool = false,
    degradedRw: bool = false,
    syncMode: bool = false,
    discard: bool = false,
    vhdxLog: bool = false,
    hideDotFiles: bool = false,
    caseSensitive: bool = false,
    enableStreams: bool = true,
    adsLayout: []const u8 = "default",
    enableAcl: bool = false,
    defaultUid: ?u32 = null,
    defaultGid: ?u32 = null,
    uidMapPath: []const u8 = "",
    debugLog: bool = false,
    compression: u8 = 0,
    controlPipe: []const u8 = "",
    readyFile: []const u8 = "",
    stopFile: []const u8 = "",
    metricsFile: []const u8 = "",
    metricsIntervalSec: u32 = 5,
    flushIntervalMs: i64 = 0,
    dirtyMb: u32 = 0,
    profile: []const u8 = "",
    postSbSync: ?[]const u8 = "always",
    backpressureMb: u32 = 0,
    nodeCacheNodes: usize = 0,
    compCacheMb: u32 = 0,
    stagedMaxOps: usize = 0,
    stagedMaxDirtyNodes: usize = 0,
    stagedMaxDelayedRefs: usize = 0,
    fileInfoTimeoutMs: ?u32 = null,
    dirCaseCacheMaxDirs: usize = 0,
    dirCaseCacheMaxEntries: usize = 0,
    eventLog: []const u8 = "",

    pub fn scanDirStr(self: *const LiveUpgradeMountConfig) []const u8 {
        return self.scanDir orelse "";
    }

    pub fn effectiveProfile(self: *const LiveUpgradeMountConfig) metrics.TuningProfile {
        return metrics.TuningProfile.parse(self.profile) catch .default;
    }

    pub fn effectivePostSbSync(self: *const LiveUpgradeMountConfig) metrics.PostSbSyncMode {
        const raw = self.postSbSync orelse return .always;
        if (raw.len == 0) return .always;
        return metrics.PostSbSyncMode.parse(raw) catch .always;
    }

    pub fn effectiveAdsLayout(self: *const LiveUpgradeMountConfig) btrfs.AdsLayout {
        return btrfs.AdsLayout.parseOrDefault(self.adsLayout);
    }

    pub fn resolveTuning(self: *const LiveUpgradeMountConfig) metrics.ResolvedTuning {
        return metrics.resolveTuning(.{
            .profile = self.effectiveProfile(),
            .dirty_mb = self.dirtyMb,
            .backpressure_mb = self.backpressureMb,
            .flush_interval_ms = self.flushIntervalMs,
            .node_cache_nodes = self.nodeCacheNodes,
            .comp_cache_mb = self.compCacheMb,
            .staged_max_ops = self.stagedMaxOps,
            .staged_max_dirty_nodes = self.stagedMaxDirtyNodes,
            .staged_max_delayed_refs = self.stagedMaxDelayedRefs,
            .file_info_timeout_ms = self.fileInfoTimeoutMs,
            .case_cache_dirs = self.dirCaseCacheMaxDirs,
            .case_cache_entries = self.dirCaseCacheMaxEntries,
        });
    }

    pub fn buildOpenOptions(self: *const LiveUpgradeMountConfig, event_log: ?*metrics.BtrfsEventLog, vhdx_open_ns: u64) btrfs.OpenOptions {
        const t = self.resolveTuning();
        const eff_degraded = self.degraded or self.degradedRw;
        const eff_ro = self.readOnly or (eff_degraded and !self.degradedRw);
        const wb_on = !eff_ro and !self.syncMode;
        return .{
            .read_only = eff_ro,
            .degraded = eff_degraded,
            .degraded_rw = !eff_ro and self.degradedRw,
            .writeback = wb_on,
            .async_writeback = wb_on and t.flush_interval_ms > 0,
            .compress = self.compression,
            .discard = !eff_ro and self.discard,
            .profile = t.profile,
            .post_sb_sync = self.effectivePostSbSync(),
            .ads_layout = self.effectiveAdsLayout(),
            .dirty_threshold_bytes = t.dirty_threshold_bytes,
            .dirty_backpressure_bytes = t.dirty_backpressure_bytes,
            .flush_interval_ms = t.flush_interval_ms,
            .node_cache_entries = t.node_cache_entries,
            .comp_cache_bytes = t.comp_cache_bytes,
            .staged_max_ops = t.staged_max_ops,
            .staged_max_dirty_nodes = t.staged_max_dirty_nodes,
            .staged_max_delayed_refs = t.staged_max_delayed_refs,
            .event_log = event_log,
            .vhdx_open_ns = vhdx_open_ns,
        };
    }

    pub fn applyOverrides(self: LiveUpgradeMountConfig, req: LiveUpgradeHandoffRequest, effective_mount_point: []const u8) LiveUpgradeMountConfig {
        var out = self;
        out.mountPoint = effective_mount_point;
        if (req.overrideVolumeName) |v| {
            if (v.len > 0) out.volumeName = v;
        }
        if (req.overrideCompression) |v| out.compression = v;
        if (req.overrideMetricsFile) |v| out.metricsFile = v;
        if (req.overrideMetricsIntervalSec) |v| out.metricsIntervalSec = v;
        if (req.overrideFlushIntervalMs) |v| out.flushIntervalMs = v;
        if (req.overrideDirtyMb) |v| out.dirtyMb = v;
        if (req.overrideProfile) |v| out.profile = v;
        if (req.effectiveOverridePostSbSync()) |v| {
            if (v.len > 0) out.postSbSync = v;
        }
        if (req.overrideBackpressureMb) |v| out.backpressureMb = v;
        if (req.overrideNodeCacheNodes) |v| out.nodeCacheNodes = v;
        if (req.overrideCompCacheMb) |v| out.compCacheMb = v;
        if (req.overrideStagedMaxOps) |v| out.stagedMaxOps = v;
        if (req.overrideStagedMaxDirtyNodes) |v| out.stagedMaxDirtyNodes = v;
        if (req.overrideStagedMaxDelayedRefs) |v| out.stagedMaxDelayedRefs = v;
        if (req.overrideFileInfoTimeoutMs) |v| out.fileInfoTimeoutMs = v;
        if (req.overrideDirCaseCacheMaxDirs) |v| out.dirCaseCacheMaxDirs = v;
        if (req.overrideDirCaseCacheMaxEntries) |v| out.dirCaseCacheMaxEntries = v;
        if (req.overrideEventLog) |v| out.eventLog = v;
        if (req.overrideDefaultUid) |v| out.defaultUid = v;
        if (req.overrideDefaultGid) |v| out.defaultGid = v;
        if (req.overrideUidMapPath) |v| out.uidMapPath = v;
        return out;
    }
};

pub const StandbyTakeoverTimings = struct {
    standbyRecvMs: f64 = 0,
    standbyDecodeMs: f64 = 0,
    standbyVhdxOpenMs: f64 = 0,
    standbyFsOpenMs: f64 = 0,
    standbyImportHandlesMs: f64 = 0,
    standbyStartThreadsMs: f64 = 0,
    payloadBytes: u64 = 0,
    handlesTransferred: usize = 0,
};

pub const LiveUpgradeHandoffPayload = struct {
    protocolVersion: i32 = current_protocol_version,
    oldPid: u32 = 0,
    volumeHandle: i64 = 0,
    mountHandle: i64 = 0,
    volumeName: []const u8 = "",
    mountPoint: []const u8 = "",
    volumeLabel: []const u8 = "",
    nextHandleId: u64 = 1,
    handles: ?[]const OpenHandleState = &.{},
    config: LiveUpgradeMountConfig = .{},
    simulateTakeoverFailure: bool = false,
    requestDetailedTiming: bool = true,

    pub fn handleSlice(self: *const LiveUpgradeHandoffPayload) []const OpenHandleState {
        return self.handles orelse &.{};
    }
};

pub const LiveUpgradeStatusResponse = struct {
    pid: u32 = 0,
    mountPoint: []const u8 = "",
    controlPipe: []const u8 = "",
    liveUpgradeActive: bool = false,
    fallbackReason: []const u8 = "",
    openHandles: usize = 0,
    winFspServiceVersion: u32 = 0,
    deviceSpec: []const u8 = "",
    postSbSync: ?[]const u8 = "always",
    adsLayout: ?[]const u8 = "default",
    lastTakeover: ?StandbyTakeoverTimings = null,

    pub fn effectivePostSbSyncStr(self: LiveUpgradeStatusResponse) []const u8 {
        if (self.postSbSync) |v| {
            if (v.len > 0) return v;
        }
        return "always";
    }
};

/// Parses a `OVERRIDES` ACK (`OK\tpost_sb_sync=<always|on-flush>`).
pub const OverridesAckInfo = struct {
    accepted: bool = false,
    supports_post_sb_sync: bool = false,
    ack_post_sb_sync: ?metrics.PostSbSyncMode = null,
};

pub fn parseOverridesAckReply(reply: []const u8) OverridesAckInfo {
    if (!std.mem.startsWith(u8, reply, "OK\t")) {
        return .{ .accepted = false };
    }
    const rest = reply[3..];
    var info: OverridesAckInfo = .{ .accepted = false };
    if (std.mem.startsWith(u8, rest, "post_sb_sync=")) {
        const val = rest["post_sb_sync=".len..];
        if (metrics.PostSbSyncMode.parse(val)) |mode| {
            info.accepted = true;
            info.supports_post_sb_sync = true;
            info.ack_post_sb_sync = mode;
        } else |_| {}
    }
    return info;
}

pub const LiveUpgradeHandoffRequest = struct {
    takeoverPipe: []const u8 = "",
    targetPid: u32 = 0,
    simulateFailure: bool = false,
    overrideVolumeName: ?[]const u8 = null,
    overrideCompression: ?u8 = null,
    overrideMetricsFile: ?[]const u8 = null,
    overrideMetricsIntervalSec: ?u32 = null,
    overrideFlushIntervalMs: ?i64 = null,
    overrideDirtyMb: ?u32 = null,
    overrideProfile: ?[]const u8 = null,
    overridePostSbSync: ?[]const u8 = null,
    overrideBackpressureMb: ?u32 = null,
    overrideNodeCacheNodes: ?usize = null,
    overrideCompCacheMb: ?u32 = null,
    overrideStagedMaxOps: ?usize = null,
    overrideStagedMaxDirtyNodes: ?usize = null,
    overrideStagedMaxDelayedRefs: ?usize = null,
    overrideFileInfoTimeoutMs: ?u32 = null,
    overrideDirCaseCacheMaxDirs: ?usize = null,
    overrideDirCaseCacheMaxEntries: ?usize = null,
    overrideEventLog: ?[]const u8 = null,
    overrideDefaultUid: ?u32 = null,
    overrideDefaultGid: ?u32 = null,
    overrideUidMapPath: ?[]const u8 = null,

    pub fn effectiveOverridePostSbSync(self: LiveUpgradeHandoffRequest) ?[]const u8 {
        if (self.overridePostSbSync) |v| {
            if (v.len > 0) return v;
        }
        return null;
    }
};

pub const LiveUpgradeHandoffResponse = struct {
    succeeded: bool = false,
    rolledBack: bool = false,
    oldPid: u32 = 0,
    newPid: u32 = 0,
    handlesTransferred: usize = 0,
    payloadBytes: u64 = 0,
    hasDetailedTimings: bool = false,
    drainMs: f64 = 0,
    flushCloseMs: f64 = 0,
    exportHandlesMs: f64 = 0,
    serializeMs: f64 = 0,
    pipeSendMs: f64 = 0,
    standbyRecvMs: f64 = 0,
    standbyDecodeMs: f64 = 0,
    standbyVhdxOpenMs: f64 = 0,
    standbyFsOpenMs: f64 = 0,
    standbyImportHandlesMs: f64 = 0,
    standbyStartThreadsMs: f64 = 0,
    takeoverMs: f64 = 0,
    detachMs: f64 = 0,
    totalMs: f64 = 0,
    @"error": []const u8 = "",
};

/// Computes deterministic local NamedPipe name matching C# (`btrfs-win-ctrl-<DRIVE>` or SHA-256 hash).
pub fn defaultControlPipeName(allocator: std.mem.Allocator, mount_point: []const u8) ![]u8 {
    var mp = std.mem.trim(u8, mount_point, " \t\r\n");
    mp = std.mem.trimEnd(u8, mp, "\\/");
    if (mp.len == 2 and std.ascii.isAlphabetic(mp[0]) and mp[1] == ':') {
        return std.fmt.allocPrint(allocator, "btrfs-win-ctrl-{c}", .{std.ascii.toUpper(mp[0])});
    }
    if (mp.len == 0) {
        return std.fmt.allocPrint(allocator, "btrfs-win-ctrl-{d}", .{metrics.currentProcessId()});
    }
    const upper = try allocator.alloc(u8, mp.len);
    defer allocator.free(upper);
    for (mp, 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(upper, &digest, .{});
    var hex: [16]u8 = undefined;
    const digits = "0123456789abcdef";
    for (0..8) |i| {
        hex[i * 2] = digits[digest[i] >> 4];
        hex[i * 2 + 1] = digits[digest[i] & 0xF];
    }
    return std.fmt.allocPrint(allocator, "btrfs-win-ctrl-{s}", .{hex[0..16]});
}

/// Serializes any Plan D struct to compact camelCase UTF-8 JSON matching Go & C# wire format.
pub fn serializeJsonAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

/// Deserializes any Plan D struct from UTF-8 JSON (caller owns the returned `std.json.Parsed(T)`).
pub fn parseJsonAlloc(comptime T: type, allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, raw, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

// --- Windows NamedPipe Chunked 4-Byte Length-Prefixed Transport (512 MiB max frame) ---

pub const PipeError = error{
    PipeCreateFailed,
    PipeConnectFailed,
    PipeTimeout,
    Cancelled,
    PipeReadFailed,
    PipeWriteFailed,
    FrameTooLarge,
    UnexpectedEof,
    SpawnFailed,
    UnsupportedPlatform,
    OutOfMemory,
};

pub const PipeHandle = if (builtin.os.tag == .windows) std.os.windows.HANDLE else usize;
pub const CancelEvent = if (builtin.os.tag == .windows) std.os.windows.HANDLE else usize;

pub fn createCancelEvent() PipeError!CancelEvent {
    if (comptime builtin.os.tag != .windows) return 0;
    return WinPipe.CreateEventW(null, 1, 0, null) orelse PipeError.PipeCreateFailed;
}

pub fn signalCancelEvent(ev: CancelEvent) void {
    if (comptime builtin.os.tag != .windows) return;
    _ = WinPipe.SetEvent(ev);
}

pub fn closeCancelEvent(ev: CancelEvent) void {
    if (comptime builtin.os.tag != .windows) return;
    _ = WinPipe.CloseHandle(ev);
}

const WinPipe = if (builtin.os.tag == .windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
    const DWORD = u32;
    const BOOL = i32;

    const PIPE_ACCESS_DUPLEX: DWORD = 0x00000003;
    const PIPE_TYPE_BYTE: DWORD = 0x00000000;
    const PIPE_READMODE_BYTE: DWORD = 0x00000000;
    const PIPE_WAIT: DWORD = 0x00000000;
    const GENERIC_READ: DWORD = 0x80000000;
    const GENERIC_WRITE: DWORD = 0x40000000;
    const OPEN_EXISTING: DWORD = 3;
    const ERROR_PIPE_CONNECTED: DWORD = 535;
    const ERROR_PIPE_BUSY: DWORD = 231;
    const ERROR_FILE_NOT_FOUND: DWORD = 2;
    const DETACHED_PROCESS: DWORD = 0x00000008;
    const CREATE_NEW_PROCESS_GROUP: DWORD = 0x00000200;
    const CREATE_NO_WINDOW: DWORD = 0x08000000;

    const StartupInfoW = extern struct {
        cb: DWORD = @sizeOf(StartupInfoW),
        lp_reserved: ?[*:0]u16 = null,
        lp_desktop: ?[*:0]u16 = null,
        lp_title: ?[*:0]u16 = null,
        dw_x: DWORD = 0,
        dw_y: DWORD = 0,
        dw_x_size: DWORD = 0,
        dw_y_size: DWORD = 0,
        dw_x_count_chars: DWORD = 0,
        dw_y_count_chars: DWORD = 0,
        dw_fill_attribute: DWORD = 0,
        dw_flags: DWORD = 0,
        w_show_window: u16 = 0,
        cb_reserved2: u16 = 0,
        lp_reserved2: ?[*]u8 = null,
        h_std_input: ?HANDLE = null,
        h_std_output: ?HANDLE = null,
        h_std_error: ?HANDLE = null,
    };

    const ProcessInformation = extern struct {
        h_process: ?HANDLE = null,
        h_thread: ?HANDLE = null,
        dw_process_id: DWORD = 0,
        dw_thread_id: DWORD = 0,
    };

    const Overlapped = extern struct {
        internal: usize = 0,
        internal_high: usize = 0,
        offset: DWORD = 0,
        offset_high: DWORD = 0,
        h_event: ?HANDLE = null,
    };

    const FILE_FLAG_OVERLAPPED: DWORD = 0x40000000;
    const ERROR_IO_PENDING: DWORD = 997;
    const ERROR_OPERATION_ABORTED: DWORD = 995;
    const ERROR_BROKEN_PIPE: DWORD = 109;
    const WAIT_OBJECT_0: DWORD = 0;
    const WAIT_TIMEOUT: DWORD = 258;

    extern "kernel32" fn CreateNamedPipeW(
        lpName: [*:0]const u16,
        dwOpenMode: DWORD,
        dwPipeMode: DWORD,
        nMaxInstances: DWORD,
        nOutBufferSize: DWORD,
        nInBufferSize: DWORD,
        nDefaultTimeOut: DWORD,
        lpSecurityAttributes: ?*anyopaque,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn ConnectNamedPipe(hNamedPipe: HANDLE, lpOverlapped: ?*Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn DisconnectNamedPipe(hNamedPipe: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitNamedPipeW(lpNamedPipeName: [*:0]const u16, nTimeOut: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: ?*DWORD, lpOverlapped: ?*Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: ?*DWORD, lpOverlapped: ?*Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateEventW(lpEventAttributes: ?*anyopaque, bManualReset: BOOL, bInitialState: BOOL, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn ResetEvent(hEvent: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForMultipleObjects(nCount: DWORD, lpHandles: [*]const HANDLE, bWaitAll: BOOL, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetOverlappedResult(hFile: HANDLE, lpOverlapped: *Overlapped, lpNumberOfBytesTransferred: *DWORD, bWait: BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn CancelIoEx(hFile: HANDLE, lpOverlapped: ?*Overlapped) callconv(.winapi) BOOL;
    extern "kernel32" fn FlushFileBuffers(hFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
    extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(
        lpApplicationName: ?[*:0]const u16,
        lpCommandLine: [*:0]u16,
        lpProcessAttributes: ?*anyopaque,
        lpThreadAttributes: ?*anyopaque,
        bInheritHandles: BOOL,
        dwCreationFlags: DWORD,
        lpEnvironment: ?*anyopaque,
        lpCurrentDirectory: ?[*:0]const u16,
        lpStartupInfo: *StartupInfoW,
        lpProcessInformation: *ProcessInformation,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn OpenProcess(dwDesiredAccess: DWORD, bInheritHandle: BOOL, dwProcessId: DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetModuleFileNameW(hModule: ?*anyopaque, lpFilename: [*]u16, nSize: DWORD) callconv(.winapi) DWORD;
} else struct {};

pub fn fullPipePathAlloc(allocator: std.mem.Allocator, pipe_name: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, pipe_name, "\\\\.\\pipe\\")) {
        return allocator.dupe(u8, pipe_name);
    }
    return std.fmt.allocPrint(allocator, "\\\\.\\pipe\\{s}", .{pipe_name});
}

pub fn createPipeServer(allocator: std.mem.Allocator, pipe_name: []const u8) PipeError!PipeHandle {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    const full = fullPipePathAlloc(allocator, pipe_name) catch return PipeError.OutOfMemory;
    defer allocator.free(full);
    const wpath = std.unicode.wtf8ToWtf16LeAllocZ(allocator, full) catch return PipeError.OutOfMemory;
    defer allocator.free(wpath);
    const h = WinPipe.CreateNamedPipeW(
        wpath.ptr,
        WinPipe.PIPE_ACCESS_DUPLEX | WinPipe.FILE_FLAG_OVERLAPPED,
        WinPipe.PIPE_TYPE_BYTE | WinPipe.PIPE_READMODE_BYTE | WinPipe.PIPE_WAIT,
        16,
        262144,
        262144,
        5000,
        null,
    );
    if (h == WinPipe.INVALID_HANDLE_VALUE) return PipeError.PipeCreateFailed;
    return h;
}

fn waitOverlappedOp(
    h: PipeHandle,
    ov: *WinPipe.Overlapped,
    io_event: WinPipe.HANDLE,
    cancel_event: ?CancelEvent,
    timeout_ms: u32,
    io_err: PipeError,
) PipeError!u32 {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    var handles: [2]WinPipe.HANDLE = .{ io_event, io_event };
    var count: WinPipe.DWORD = 1;
    if (cancel_event) |ce| {
        handles[1] = ce;
        count = 2;
    }
    const w = WinPipe.WaitForMultipleObjects(count, &handles, 0, timeout_ms);
    if (w == WinPipe.WAIT_OBJECT_0) {
        var transferred: WinPipe.DWORD = 0;
        if (WinPipe.GetOverlappedResult(h, ov, &transferred, 1) == 0) {
            const err = WinPipe.GetLastError();
            if (err == WinPipe.ERROR_OPERATION_ABORTED) return PipeError.Cancelled;
            return io_err;
        }
        return transferred;
    }

    // Timeout or cancel_event signaled: cancel kernel OVERLAPPED I/O and ALWAYS wait for
    // GetOverlappedResult(bWait=TRUE) before returning so caller buffers are never touched after return!
    _ = WinPipe.CancelIoEx(h, ov);
    var dummy: WinPipe.DWORD = 0;
    _ = WinPipe.GetOverlappedResult(h, ov, &dummy, 1);
    if (count == 2 and w == WinPipe.WAIT_OBJECT_0 + 1) return PipeError.Cancelled;
    return PipeError.PipeTimeout;
}

pub fn waitForPipeClientCancelable(h: PipeHandle, cancel_event: ?CancelEvent, timeout_ms: u32) PipeError!void {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    const io_ev = WinPipe.CreateEventW(null, 1, 0, null) orelse return PipeError.PipeConnectFailed;
    defer _ = WinPipe.CloseHandle(io_ev);
    var ov: WinPipe.Overlapped = .{ .h_event = io_ev };
    if (WinPipe.ConnectNamedPipe(h, &ov) != 0) return;
    const err = WinPipe.GetLastError();
    if (err == WinPipe.ERROR_PIPE_CONNECTED) return;
    if (err != WinPipe.ERROR_IO_PENDING) return PipeError.PipeConnectFailed;
    _ = try waitOverlappedOp(h, &ov, io_ev, cancel_event, timeout_ms, PipeError.PipeConnectFailed);
}

pub fn waitForPipeClient(h: PipeHandle) PipeError!void {
    return waitForPipeClientCancelable(h, null, 0xFFFFFFFF);
}

/// Waits briefly (cancellable) for the peer to finish reading & close, then disconnects and closes the server pipe.
pub fn disconnectAndClosePipeCancelable(h: PipeHandle, cancel_event: ?CancelEvent, drain_timeout_ms: u32) void {
    if (comptime builtin.os.tag != .windows) return;
    if (drain_timeout_ms > 0) {
        if (WinPipe.CreateEventW(null, 1, 0, null)) |io_ev| {
            defer _ = WinPipe.CloseHandle(io_ev);
            var probe: [1]u8 = undefined;
            var ov: WinPipe.Overlapped = .{ .h_event = io_ev };
            var n: WinPipe.DWORD = 0;
            if (WinPipe.ReadFile(h, &probe, 1, &n, &ov) == 0 and WinPipe.GetLastError() == WinPipe.ERROR_IO_PENDING) {
                _ = waitOverlappedOp(h, &ov, io_ev, cancel_event, drain_timeout_ms, PipeError.UnexpectedEof) catch {};
            }
        }
    }
    _ = WinPipe.DisconnectNamedPipe(h);
    _ = WinPipe.CloseHandle(h);
}

pub fn disconnectAndClosePipe(h: PipeHandle) void {
    disconnectAndClosePipeCancelable(h, null, 500);
}

pub fn closePipe(h: PipeHandle) void {
    if (comptime builtin.os.tag != .windows) return;
    _ = WinPipe.CloseHandle(h);
}

pub fn connectPipeClient(allocator: std.mem.Allocator, pipe_name: []const u8, timeout_ms: u32) PipeError!PipeHandle {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    const full = fullPipePathAlloc(allocator, pipe_name) catch return PipeError.OutOfMemory;
    defer allocator.free(full);
    const wpath = std.unicode.wtf8ToWtf16LeAllocZ(allocator, full) catch return PipeError.OutOfMemory;
    defer allocator.free(wpath);

    const deadline_ms = btrfs.ondisk.monotonicMillis() + timeout_ms;
    while (true) {
        const h = WinPipe.CreateFileW(
            wpath.ptr,
            WinPipe.GENERIC_READ | WinPipe.GENERIC_WRITE,
            0,
            null,
            WinPipe.OPEN_EXISTING,
            WinPipe.FILE_FLAG_OVERLAPPED,
            null,
        );
        if (h != WinPipe.INVALID_HANDLE_VALUE) return h;

        const err = WinPipe.GetLastError();
        const now_ms = btrfs.ondisk.monotonicMillis();
        if (now_ms >= deadline_ms) return PipeError.PipeTimeout;
        const rem: u32 = @intCast(@min(deadline_ms - now_ms, 50));
        if (err == WinPipe.ERROR_PIPE_BUSY) {
            _ = WinPipe.WaitNamedPipeW(wpath.ptr, rem);
        } else if (err == WinPipe.ERROR_FILE_NOT_FOUND) {
            WinPipe.Sleep(15);
        } else {
            return PipeError.PipeConnectFailed;
        }
    }
}

fn writeExactPipeCancelable(h: PipeHandle, data: []const u8, cancel_event: ?CancelEvent, timeout_ms: u32) PipeError!void {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    const io_ev = WinPipe.CreateEventW(null, 1, 0, null) orelse return PipeError.PipeWriteFailed;
    defer _ = WinPipe.CloseHandle(io_ev);

    const deadline_ms = btrfs.ondisk.monotonicMillis() + timeout_ms;
    var off: usize = 0;
    while (off < data.len) {
        const now_ms = btrfs.ondisk.monotonicMillis();
        if (now_ms >= deadline_ms) return PipeError.PipeTimeout;
        const rem_ms: u32 = @intCast(@min(deadline_ms - now_ms, @as(u64, std.math.maxInt(u32))));

        const chunk: u32 = @intCast(@min(pipe_chunk_bytes, data.len - off));
        _ = WinPipe.ResetEvent(io_ev);
        var ov: WinPipe.Overlapped = .{ .h_event = io_ev };
        var written: u32 = 0;
        if (WinPipe.WriteFile(h, data[off..].ptr, chunk, &written, &ov) == 0) {
            const err = WinPipe.GetLastError();
            if (err != WinPipe.ERROR_IO_PENDING) return PipeError.PipeWriteFailed;
            written = try waitOverlappedOp(h, &ov, io_ev, cancel_event, rem_ms, PipeError.PipeWriteFailed);
        }
        if (written == 0) return PipeError.PipeWriteFailed;
        off += written;
    }
}

pub fn writeFramePartsCancelable(h: PipeHandle, prefix: []const u8, body: []const u8, cancel_event: ?CancelEvent, timeout_ms: u32) PipeError!void {
    const total = prefix.len + body.len;
    if (total > max_control_frame_bytes) return PipeError.FrameTooLarge;
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(total), .little);
    try writeExactPipeCancelable(h, &len_buf, cancel_event, timeout_ms);
    if (prefix.len > 0) try writeExactPipeCancelable(h, prefix, cancel_event, timeout_ms);
    if (body.len > 0) try writeExactPipeCancelable(h, body, cancel_event, timeout_ms);
}

pub fn writeFrameParts(h: PipeHandle, prefix: []const u8, body: []const u8) PipeError!void {
    return writeFramePartsCancelable(h, prefix, body, null, 15000);
}

pub fn writeFrameCancelable(h: PipeHandle, msg: []const u8, cancel_event: ?CancelEvent, timeout_ms: u32) PipeError!void {
    return writeFramePartsCancelable(h, "", msg, cancel_event, timeout_ms);
}

pub fn writeFrame(h: PipeHandle, msg: []const u8) PipeError!void {
    return writeFramePartsCancelable(h, "", msg, null, 15000);
}

fn readChunkCancelable(h: PipeHandle, dst: []u8, io_ev: WinPipe.HANDLE, cancel_event: ?CancelEvent, rem_ms: u32) PipeError!u32 {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    _ = WinPipe.ResetEvent(io_ev);
    var ov: WinPipe.Overlapped = .{ .h_event = io_ev };
    var n: u32 = 0;
    if (WinPipe.ReadFile(h, dst.ptr, @intCast(dst.len), &n, &ov) != 0) {
        return n;
    }
    const err = WinPipe.GetLastError();
    if (err == WinPipe.ERROR_BROKEN_PIPE) return 0;
    if (err != WinPipe.ERROR_IO_PENDING) return PipeError.PipeReadFailed;
    return waitOverlappedOp(h, &ov, io_ev, cancel_event, rem_ms, PipeError.UnexpectedEof) catch |werr| {
        if (werr == PipeError.UnexpectedEof and WinPipe.GetLastError() == WinPipe.ERROR_BROKEN_PIPE) return 0;
        return werr;
    };
}

pub fn readFrameAllocCancelable(allocator: std.mem.Allocator, h: PipeHandle, cancel_event: ?CancelEvent, timeout_ms: u32) PipeError!?[]u8 {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    const io_ev = WinPipe.CreateEventW(null, 1, 0, null) orelse return PipeError.PipeReadFailed;
    defer _ = WinPipe.CloseHandle(io_ev);

    const deadline_ms = btrfs.ondisk.monotonicMillis() + timeout_ms;
    var len_buf: [4]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const now_ms = btrfs.ondisk.monotonicMillis();
        if (now_ms >= deadline_ms) return PipeError.PipeTimeout;
        const rem_ms: u32 = @intCast(@min(deadline_ms - now_ms, @as(u64, std.math.maxInt(u32))));
        const n = readChunkCancelable(h, len_buf[got..4], io_ev, cancel_event, rem_ms) catch |err| {
            if (err == PipeError.UnexpectedEof and got == 0) return null;
            return err;
        };
        if (n == 0) {
            if (got == 0) return null;
            return PipeError.UnexpectedEof;
        }
        got += n;
    }
    const frame_len = std.mem.readInt(u32, &len_buf, .little);
    if (frame_len > max_control_frame_bytes) return PipeError.FrameTooLarge;
    const buf = allocator.alloc(u8, frame_len) catch return PipeError.OutOfMemory;
    errdefer allocator.free(buf);
    var off: usize = 0;
    while (off < frame_len) {
        const now_ms = btrfs.ondisk.monotonicMillis();
        if (now_ms >= deadline_ms) return PipeError.PipeTimeout;
        const rem_ms: u32 = @intCast(@min(deadline_ms - now_ms, @as(u64, std.math.maxInt(u32))));
        const to_read: usize = @min(pipe_chunk_bytes, frame_len - off);
        const n = try readChunkCancelable(h, buf[off .. off + to_read], io_ev, cancel_event, rem_ms);
        if (n == 0) return PipeError.UnexpectedEof;
        off += n;
    }
    return buf;
}

pub fn readFrameAlloc(allocator: std.mem.Allocator, h: PipeHandle) PipeError!?[]u8 {
    return readFrameAllocCancelable(allocator, h, null, 15000);
}

/// Closes duplicated kernel VolumeHandle and MountHandle (masking low service-context bit 0 on MountHandle).
pub fn closeDuplicatedTakeoverHandles(volume_handle: i64, mount_handle: i64) void {
    if (comptime builtin.os.tag != .windows) return;
    if (volume_handle != 0 and volume_handle != -1) {
        const vh: WinPipe.HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, @intCast(volume_handle)))));
        _ = WinPipe.CloseHandle(vh);
    }
    const raw_mount_u: usize = @as(usize, @bitCast(@as(isize, @intCast(mount_handle)))) & ~@as(usize, 1);
    if (raw_mount_u != 0 and raw_mount_u != std.math.maxInt(usize)) {
        const mh: WinPipe.HANDLE = @ptrFromInt(raw_mount_u);
        _ = WinPipe.CloseHandle(mh);
    }
}

/// Spawns a fully detached windowless standby process (`bInheritHandles = FALSE`) so caller pipes never hang.
pub fn spawnDetachedStandby(allocator: std.mem.Allocator, exe_path: []const u8, args: []const u8) PipeError!u32 {
    if (comptime builtin.os.tag != .windows) return PipeError.UnsupportedPlatform;
    const cmd_utf8 = std.fmt.allocPrint(allocator, "\"{s}\" {s}", .{ exe_path, args }) catch return PipeError.OutOfMemory;
    defer allocator.free(cmd_utf8);
    const app_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, exe_path) catch return PipeError.OutOfMemory;
    defer allocator.free(app_w);
    const cmd_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, cmd_utf8) catch return PipeError.OutOfMemory;
    defer allocator.free(cmd_w);

    var si: WinPipe.StartupInfoW = .{};
    var pi: WinPipe.ProcessInformation = .{};
    const flags = WinPipe.DETACHED_PROCESS | WinPipe.CREATE_NEW_PROCESS_GROUP | WinPipe.CREATE_NO_WINDOW;
    if (WinPipe.CreateProcessW(app_w.ptr, cmd_w.ptr, null, null, 0, flags, null, null, &si, &pi) == 0) {
        return PipeError.SpawnFailed;
    }
    if (pi.h_thread) |ht| _ = WinPipe.CloseHandle(ht);
    if (pi.h_process) |hp| _ = WinPipe.CloseHandle(hp);
    return pi.dw_process_id;
}

pub fn getCurrentExecutablePathAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedPlatform;
    var buf: [32768]u16 = undefined;
    const len = WinPipe.GetModuleFileNameW(null, &buf, buf.len);
    if (len == 0 or len >= buf.len) return error.IoFailed;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buf[0..len]);
}

pub const ProcessWaitHandle = if (builtin.os.tag == .windows) std.os.windows.HANDLE else usize;

/// Opens a waitable `SYNCHRONIZE` handle to the exact standby process BEFORE transferring kernel handles,
/// so rollback after an ambiguous takeover reply never mistakes `OpenProcess` failure for process exit.
pub fn openProcessWaitHandle(pid: u32) ?ProcessWaitHandle {
    if (comptime builtin.os.tag != .windows) return null;
    if (pid == 0) return null;
    const SYNCHRONIZE: u32 = 0x00100000;
    return WinPipe.OpenProcess(SYNCHRONIZE, 0, pid);
}

pub fn waitForHandleExitMs(h: ProcessWaitHandle, timeout_ms: u32) bool {
    if (comptime builtin.os.tag != .windows) return true;
    return WinPipe.WaitForSingleObject(h, timeout_ms) == 0;
}

pub fn closeProcessWaitHandle(h: ProcessWaitHandle) void {
    if (comptime builtin.os.tag != .windows) return;
    _ = WinPipe.CloseHandle(h);
}

pub fn waitForProcessExitMs(pid: u32, timeout_ms: u32) bool {
    if (comptime builtin.os.tag != .windows) return true;
    const SYNCHRONIZE: u32 = 0x00100000;
    const h = WinPipe.OpenProcess(SYNCHRONIZE, 0, pid) orelse return true;
    defer _ = WinPipe.CloseHandle(h);
    return WinPipe.WaitForSingleObject(h, timeout_ms) == 0;
}

pub fn terminateProcessBestEffort(pid: u32) void {
    if (comptime builtin.os.tag != .windows) return;
    const PROCESS_TERMINATE: u32 = 0x0001;
    const h = WinPipe.OpenProcess(PROCESS_TERMINATE, 0, pid) orelse return;
    defer _ = WinPipe.CloseHandle(h);
    _ = WinPipe.TerminateProcess(h, 1);
}

// --- Cross-Engine Online Maintenance Control Pipe RPC (MAINT_START / MAINT_STATUS / MAINT_CANCEL) ---

fn parseOptionalMaintTypeArg(allocator: std.mem.Allocator, arg: []const u8) error{InvalidFilter}![]const u8 {
    const trimmed = std.mem.trim(u8, arg, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] == '{') {
        const parsed = parseJsonAlloc(btrfs.maintenance.MaintenanceFilterRequest, allocator, trimmed) catch return error.InvalidFilter;
        defer parsed.deinit();
        if (parsed.value.type) |t| {
            const ft = std.mem.trim(u8, t, " \t\r\n");
            if (ft.len == 0) return "";
            const k = btrfs.maintenance.StoredStatus.Kind.parse(ft) orelse return error.InvalidFilter;
            return k.str();
        }
        return "";
    }
    const k = btrfs.maintenance.StoredStatus.Kind.parse(trimmed) orelse return error.InvalidFilter;
    return k.str();
}

pub fn handleMaintenanceControlCommandAlloc(
    allocator: std.mem.Allocator,
    fs_opt: ?*btrfs.FS,
    cmd: []const u8,
    arg: []const u8,
) !?[]u8 {
    const is_start = std.mem.eql(u8, cmd, "MAINT_START");
    const is_status = std.mem.eql(u8, cmd, "MAINT_STATUS");
    const is_cancel = std.mem.eql(u8, cmd, "MAINT_CANCEL");
    if (!is_start and !is_status and !is_cancel) return null;

    const fs = fs_opt orelse return try allocator.dupe(u8, "ERR\tUNAVAILABLE\tmounted filesystem is unavailable");
    const mgr = try fs.maintenance();

    if (is_start) {
        const parsed = parseJsonAlloc(btrfs.maintenance.MaintenanceStartRequest, allocator, arg) catch |err| {
            return try std.fmt.allocPrint(allocator, "ERR\tINVALID\t{s}", .{@errorName(err)});
        };
        defer parsed.deinit();
        const st = mgr.start(parsed.value, "pipe", null) catch |err| {
            const code: []const u8 = switch (err) {
                error.MaintenanceBusy => "BUSY",
                error.ReadOnlyFs => "READ_ONLY",
                error.InvalidPath => "INVALID",
                else => "FAILED",
            };
            return try std.fmt.allocPrint(allocator, "ERR\t{s}\t{s}", .{ code, @errorName(err) });
        };
        const st_json = try st.serializeJsonAlloc(allocator);
        defer allocator.free(st_json);
        return try std.fmt.allocPrint(allocator, "OK\t{s}", .{st_json});
    }

    const filter_type = parseOptionalMaintTypeArg(allocator, arg) catch {
        return try allocator.dupe(u8, "ERR\tINVALID\tinvalid maintenance filter type");
    };
    if (is_status) {
        const st = mgr.statusSnapshot(filter_type);
        const st_json = try st.serializeJsonAlloc(allocator);
        defer allocator.free(st_json);
        return try std.fmt.allocPrint(allocator, "OK\t{s}", .{st_json});
    }

    const st = mgr.cancel(filter_type) catch |err| {
        const code: []const u8 = if (err == error.MaintenanceNotRunning) "NOT_RUNNING" else "FAILED";
        return try std.fmt.allocPrint(allocator, "ERR\t{s}\t{s}", .{ code, @errorName(err) });
    };
    const st_json = try st.serializeJsonAlloc(allocator);
    defer allocator.free(st_json);
    return try std.fmt.allocPrint(allocator, "OK\t{s}", .{st_json});
}

pub const MaintPipeReply = union(enum) {
    ok: std.json.Parsed(btrfs.maintenance.MaintenanceStatusWire),
    err: struct { code: []u8, message: []u8 },

    pub fn deinit(self: *MaintPipeReply, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*p| p.deinit(),
            .err => |e| {
                allocator.free(e.code);
                allocator.free(e.message);
            },
        }
    }
};

fn sendMaintFrameAlloc(allocator: std.mem.Allocator, pipe_name: []const u8, frame: []const u8, timeout_ms: u32) !MaintPipeReply {
    const cli = try connectPipeClient(allocator, pipe_name, timeout_ms);
    defer closePipe(cli);
    try writeFrame(cli, frame);
    const reply = (try readFrameAlloc(allocator, cli)) orelse return error.UnexpectedEof;
    defer allocator.free(reply);

    if (std.mem.startsWith(u8, reply, "OK\t")) {
        const parsed = try parseJsonAlloc(btrfs.maintenance.MaintenanceStatusWire, allocator, reply[3..]);
        return .{ .ok = parsed };
    }
    if (std.mem.startsWith(u8, reply, "ERR\t")) {
        const rest = reply[4..];
        if (std.mem.indexOfScalar(u8, rest, '\t')) |tab| {
            return .{ .err = .{
                .code = try allocator.dupe(u8, rest[0..tab]),
                .message = try allocator.dupe(u8, rest[tab + 1 ..]),
            } };
        }
        return .{ .err = .{
            .code = try allocator.dupe(u8, "ERROR"),
            .message = try allocator.dupe(u8, rest),
        } };
    }
    return error.IoFailed;
}

pub fn sendMaintenanceStart(allocator: std.mem.Allocator, pipe_name: []const u8, req: btrfs.maintenance.MaintenanceStartRequest, timeout_ms: u32) !MaintPipeReply {
    const body = try serializeJsonAlloc(allocator, req);
    defer allocator.free(body);
    const frame = try std.fmt.allocPrint(allocator, "MAINT_START\t{s}", .{body});
    defer allocator.free(frame);
    return sendMaintFrameAlloc(allocator, pipe_name, frame, timeout_ms);
}

pub fn sendMaintenanceStatus(allocator: std.mem.Allocator, pipe_name: []const u8, filter_type: []const u8, timeout_ms: u32) !MaintPipeReply {
    if (filter_type.len == 0) {
        return sendMaintFrameAlloc(allocator, pipe_name, "MAINT_STATUS", timeout_ms);
    }
    const body = try serializeJsonAlloc(allocator, btrfs.maintenance.MaintenanceFilterRequest{ .type = filter_type });
    defer allocator.free(body);
    const frame = try std.fmt.allocPrint(allocator, "MAINT_STATUS\t{s}", .{body});
    defer allocator.free(frame);
    return sendMaintFrameAlloc(allocator, pipe_name, frame, timeout_ms);
}

pub fn sendMaintenanceCancel(allocator: std.mem.Allocator, pipe_name: []const u8, filter_type: []const u8, timeout_ms: u32) !MaintPipeReply {
    if (filter_type.len == 0) {
        return sendMaintFrameAlloc(allocator, pipe_name, "MAINT_CANCEL", timeout_ms);
    }
    const body = try serializeJsonAlloc(allocator, btrfs.maintenance.MaintenanceFilterRequest{ .type = filter_type });
    defer allocator.free(body);
    const frame = try std.fmt.allocPrint(allocator, "MAINT_CANCEL\t{s}", .{body});
    defer allocator.free(frame);
    return sendMaintFrameAlloc(allocator, pipe_name, frame, timeout_ms);
}

pub fn runMaintenanceViaPipe(
    allocator: std.mem.Allocator,
    pipe_name: []const u8,
    req: btrfs.maintenance.MaintenanceStartRequest,
    wait_timeout_ms: u64,
) !MaintPipeReply {
    var cur = try sendMaintenanceStart(allocator, pipe_name, req, 15_000);
    if (cur == .err) return cur;
    const deadline_ms = btrfs.ondisk.monotonicMillis() + @max(wait_timeout_ms, @as(u64, 5_000));
    while (std.mem.eql(u8, cur.ok.value.state, btrfs.maintenance.state_running)) {
        if (btrfs.ondisk.monotonicMillis() > deadline_ms) {
            cur.deinit(allocator);
            return error.PipeTimeout;
        }
        if (comptime builtin.os.tag == .windows) WinPipe.Sleep(40);
        const next = try sendMaintenanceStatus(allocator, pipe_name, req.type, 10_000);
        cur.deinit(allocator);
        cur = next;
        if (cur == .err) return cur;
    }
    return cur;
}

pub fn formatMaintenanceStatusLine(w: anytype, st: btrfs.maintenance.MaintenanceStatusWire) !void {
    try w.print("maintenance: id={s} type={s} state={s} progress={d}% chunks_left={d}/{d} duration_ms={d}", .{
        st.taskId orelse "",
        st.type orelse "",
        st.state,
        st.progressPct,
        st.chunksLeft,
        st.totalChunks,
        st.durationMs,
    });
    if (st.cancelRequested) try w.writeAll(" cancel_requested=true");
    if (st.summary) |sum| {
        if (sum.len > 0) try w.print(" | {s}", .{sum});
    }
    if (st.@"error") |em| {
        if (em.len > 0) try w.print(" | error={s}", .{em});
    }
}

test "LiveUpgrade defaultControlPipeName, config overrides, and JSON roundtrip" {
    const alloc = std.testing.allocator;
    const p1 = try defaultControlPipeName(alloc, "V:");
    defer alloc.free(p1);
    try std.testing.expectEqualStrings("btrfs-win-ctrl-V", p1);

    const p2 = try defaultControlPipeName(alloc, "v:\\");
    defer alloc.free(p2);
    try std.testing.expectEqualStrings("btrfs-win-ctrl-V", p2);

    const handles = [_]OpenHandleState{
        .{
            .id = 42,
            .fcbId = 10,
            .path = "/dir/test.bin",
            .name = "test.bin",
            .subvolId = 5,
            .ino = 257,
            .isDir = false,
            .streamName = "Zone.Identifier",
            .streamXattrKey = "user.ads.Zone.Identifier",
            .grantedAccess = 0x12019f,
            .refCount = 2,
        },
    };
    const payload: LiveUpgradeHandoffPayload = .{
        .oldPid = 1234,
        .volumeHandle = 0x100,
        .mountHandle = 0x201,
        .volumeName = "\\Device\\Volume{1}",
        .mountPoint = "V:",
        .volumeLabel = "TestBtrfs",
        .nextHandleId = 50,
        .handles = &handles,
        .config = .{
            .deviceSpec = "C:\\Temp\\disk.vhdx",
            .mountPoint = "V:",
            .profile = "hdd",
            .dirtyMb = 96,
        },
    };
    const json = try serializeJsonAlloc(alloc, payload);
    defer alloc.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"protocolVersion\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"oldPid\":1234") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"volumeHandle\":256") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mountHandle\":513") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"nextHandleId\":50") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"subvolId\":5") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"streamName\":\"Zone.Identifier\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"deviceSpec\":\"C:\\\\Temp\\\\disk.vhdx\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dirtyMb\":96") != null);

    var parsed = try parseJsonAlloc(LiveUpgradeHandoffPayload, alloc, json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 1234), parsed.value.oldPid);
    try std.testing.expectEqual(@as(i64, 0x201), parsed.value.mountHandle);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.handleSlice().len);
    try std.testing.expectEqual(@as(u64, 42), parsed.value.handleSlice()[0].id);
    try std.testing.expectEqualStrings("Zone.Identifier", parsed.value.handleSlice()[0].streamName.?);

    const req: LiveUpgradeHandoffRequest = .{
        .takeoverPipe = "btrfs-win-takeover-1",
        .targetPid = 9001,
        .overrideProfile = "ssd",
        .overridePostSbSync = "always",
        .overrideDirtyMb = 48,
        .overrideFileInfoTimeoutMs = metrics.file_info_timeout_infinite,
    };
    const merged = parsed.value.config.applyOverrides(req, "V:");
    try std.testing.expectEqualStrings("ssd", merged.profile);
    try std.testing.expectEqualStrings("always", merged.postSbSync.?);
    try std.testing.expectEqual(metrics.PostSbSyncMode.always, merged.effectivePostSbSync());
    try std.testing.expectEqual(metrics.PostSbSyncMode.always, merged.buildOpenOptions(null, 0).post_sb_sync);
    try std.testing.expectEqual(@as(u32, 48), merged.dirtyMb);
    try std.testing.expectEqual(@as(?u32, metrics.file_info_timeout_infinite), merged.fileInfoTimeoutMs);

    // Cross-engine Go/C# wire-format byte-for-byte camelCase verification across ALL 7 structs!
    const req_json = try serializeJsonAlloc(alloc, req);
    defer alloc.free(req_json);
    try std.testing.expect(std.mem.indexOf(u8, req_json, "\"takeoverPipe\":\"btrfs-win-takeover-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_json, "\"targetPid\":9001") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_json, "\"overridePostSbSync\":\"always\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_json, "\"overrideDirtyMb\":48") != null);
    try std.testing.expect(std.mem.indexOf(u8, req_json, "takeover_pipe") == null);
    try std.testing.expect(std.mem.indexOf(u8, req_json, "override_post_sb_sync") == null);

    // 1. Go/C# STATUS JSON sample -> Zig decode -> Zig re-encode
    const go_status_json =
        \\{"pid":4321,"mountPoint":"U:","controlPipe":"btrfs-win-ctrl-U","liveUpgradeActive":true,"fallbackReason":"","openHandles":3,"winFspServiceVersion":33554434,"deviceSpec":"C:\\Temp\\u.vhdx","postSbSync":"on-flush","lastTakeover":{"standbyRecvMs":0.5,"standbyDecodeMs":0.2,"standbyVhdxOpenMs":1.1,"standbyFsOpenMs":2.2,"standbyImportHandlesMs":0.1,"standbyStartThreadsMs":0.8,"payloadBytes":1024,"handlesTransferred":3}}
    ;
    var st_p = try parseJsonAlloc(LiveUpgradeStatusResponse, alloc, go_status_json);
    defer st_p.deinit();
    try std.testing.expectEqual(@as(u32, 4321), st_p.value.pid);
    try std.testing.expectEqualStrings("U:", st_p.value.mountPoint);
    try std.testing.expectEqualStrings("btrfs-win-ctrl-U", st_p.value.controlPipe);
    try std.testing.expect(st_p.value.liveUpgradeActive);
    try std.testing.expectEqual(@as(usize, 3), st_p.value.openHandles);
    try std.testing.expectEqual(@as(u32, 33554434), st_p.value.winFspServiceVersion);
    try std.testing.expectEqualStrings("on-flush", st_p.value.effectivePostSbSyncStr());
    try std.testing.expectEqual(@as(u64, 1024), st_p.value.lastTakeover.?.payloadBytes);
    const st_re = try serializeJsonAlloc(alloc, st_p.value);
    defer alloc.free(st_re);
    try std.testing.expect(std.mem.indexOf(u8, st_re, "\"liveUpgradeActive\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, st_re, "\"winFspServiceVersion\":33554434") != null);
    try std.testing.expect(std.mem.indexOf(u8, st_re, "\"postSbSync\":\"on-flush\"") != null);

    // 2. Go/C# OVERRIDES / HANDOFF request sample (camelCase + optional overrides)
    const go_req_json =
        \\{"takeoverPipe":"btrfs-win-takeover-99","targetPid":8888,"simulateFailure":false,"overridePostSbSync":"on-flush","overrideMetricsFile":"C:\\Temp\\m.json","overrideProfile":"ssd"}
    ;
    var req_p = try parseJsonAlloc(LiveUpgradeHandoffRequest, alloc, go_req_json);
    defer req_p.deinit();
    try std.testing.expectEqualStrings("btrfs-win-takeover-99", req_p.value.takeoverPipe);
    try std.testing.expectEqual(@as(u32, 8888), req_p.value.targetPid);
    try std.testing.expectEqualStrings("on-flush", req_p.value.effectiveOverridePostSbSync().?);
    try std.testing.expectEqualStrings("ssd", req_p.value.overrideProfile.?);

    // 3. Go/C# HANDOFF response sample (including `"error"` field and all 15 timing fields)
    const go_resp_json =
        \\{"succeeded":true,"rolledBack":false,"oldPid":100,"newPid":200,"handlesTransferred":4,"payloadBytes":2048,"hasDetailedTimings":true,"drainMs":1.2,"flushCloseMs":3.4,"exportHandlesMs":0.1,"serializeMs":0.2,"pipeSendMs":0.3,"standbyRecvMs":0.4,"standbyDecodeMs":0.5,"standbyVhdxOpenMs":1.5,"standbyFsOpenMs":2.5,"standbyImportHandlesMs":0.6,"standbyStartThreadsMs":0.7,"takeoverMs":6.2,"detachMs":0.8,"totalMs":12.3,"error":""}
    ;
    var resp_p = try parseJsonAlloc(LiveUpgradeHandoffResponse, alloc, go_resp_json);
    defer resp_p.deinit();
    try std.testing.expect(resp_p.value.succeeded);
    try std.testing.expectEqual(@as(u32, 100), resp_p.value.oldPid);
    try std.testing.expectEqual(@as(u32, 200), resp_p.value.newPid);
    try std.testing.expectEqual(@as(usize, 4), resp_p.value.handlesTransferred);
    try std.testing.expectApproxEqAbs(@as(f64, 12.3), resp_p.value.totalMs, 0.001);
    const resp_re = try serializeJsonAlloc(alloc, resp_p.value);
    defer alloc.free(resp_re);
    try std.testing.expect(std.mem.indexOf(u8, resp_re, "\"rolledBack\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_re, "\"error\":\"\"") != null);

    // 4. Go/C# TAKEOVER payload sample with Go nil handles (`"handles":null`) and C# nullable `"scanDir":null`
    const go_takeover_json =
        \\{"protocolVersion":1,"oldPid":555,"volumeHandle":128,"mountHandle":257,"volumeName":"\\Device\\Volume{X}","mountPoint":"U:","volumeLabel":"CrossVol","nextHandleId":10,"handles":null,"config":{"deviceSpec":"C:\\Temp\\u.vhdx","scanDir":null,"part":0,"mountPoint":"U:","volumeName":"CrossVol","uncPrefix":"","subvol":"","readOnly":false,"syncMode":false,"discard":false,"vhdxLog":false,"hideDotFiles":false,"caseSensitive":false,"enableStreams":true,"enableAcl":false,"debugLog":false,"compression":0,"controlPipe":"btrfs-win-ctrl-U","readyFile":"","stopFile":"","metricsFile":"C:\\Temp\\m.json","metricsIntervalSec":1,"flushIntervalMs":500,"dirtyMb":64,"profile":"default","postSbSync":"on-flush","backpressureMb":192,"nodeCacheNodes":16384,"compCacheMb":64,"stagedMaxOps":4096,"stagedMaxDirtyNodes":512,"stagedMaxDelayedRefs":2048,"fileInfoTimeoutMs":4294967295,"dirCaseCacheMaxDirs":1024,"dirCaseCacheMaxEntries":262144,"eventLog":""},"simulateTakeoverFailure":false,"requestDetailedTiming":true}
    ;
    var tk_p = try parseJsonAlloc(LiveUpgradeHandoffPayload, alloc, go_takeover_json);
    defer tk_p.deinit();
    try std.testing.expectEqual(@as(u32, 555), tk_p.value.oldPid);
    try std.testing.expectEqual(@as(usize, 0), tk_p.value.handleSlice().len);
    try std.testing.expectEqualStrings("", tk_p.value.config.scanDirStr());
    try std.testing.expectEqual(metrics.PostSbSyncMode.on_flush, tk_p.value.config.effectivePostSbSync());
    try std.testing.expectEqual(@as(?u32, metrics.file_info_timeout_infinite), tk_p.value.config.fileInfoTimeoutMs);

    // 5. Go signed `-1` sentinel for `flushIntervalMs` / `overrideFlushIntervalMs` (disables periodic flusher
    //    without overflowing and round-trips `-1` cleanly to subsequent hops)!
    const go_neg_flush_req_json =
        \\{"takeoverPipe":"btrfs-win-takeover-neg","targetPid":7777,"simulateFailure":false,"overrideFlushIntervalMs":-1,"overridePostSbSync":"always"}
    ;
    var neg_req_p = try parseJsonAlloc(LiveUpgradeHandoffRequest, alloc, go_neg_flush_req_json);
    defer neg_req_p.deinit();
    try std.testing.expectEqual(@as(?i64, -1), neg_req_p.value.overrideFlushIntervalMs);
    const neg_cfg = tk_p.value.config.applyOverrides(neg_req_p.value, "U:");
    try std.testing.expectEqual(@as(i64, -1), neg_cfg.flushIntervalMs);
    const neg_opts = neg_cfg.buildOpenOptions(null, 0);
    try std.testing.expect(neg_opts.writeback);
    try std.testing.expect(!neg_opts.async_writeback);
    try std.testing.expectEqual(@as(u64, 0), neg_opts.flush_interval_ms);
    const neg_cfg_re = try serializeJsonAlloc(alloc, neg_cfg);
    defer alloc.free(neg_cfg_re);
    try std.testing.expect(std.mem.indexOf(u8, neg_cfg_re, "\"flushIntervalMs\":-1") != null);

    var neg_cfg_p = try parseJsonAlloc(LiveUpgradeMountConfig, alloc, neg_cfg_re);
    defer neg_cfg_p.deinit();
    try std.testing.expectEqual(@as(i64, -1), neg_cfg_p.value.flushIntervalMs);

    // Strict 3-language OVERRIDES ACK verification: ONLY exact `OK\tpost_sb_sync=<always|on-flush>` is accepted!
    try std.testing.expect(!parseOverridesAckReply("OK").accepted);
    try std.testing.expect(!parseOverridesAckReply("OK\tpost_sb_sync=inherit").accepted);
    try std.testing.expect(!parseOverridesAckReply("ERR\tinvalid overrides").accepted);

    const always_ov = parseOverridesAckReply("OK\tpost_sb_sync=always");
    try std.testing.expect(always_ov.accepted);
    try std.testing.expect(always_ov.supports_post_sb_sync);
    try std.testing.expectEqual(@as(?metrics.PostSbSyncMode, .always), always_ov.ack_post_sb_sync);

    const on_flush_ov = parseOverridesAckReply("OK\tpost_sb_sync=on-flush");
    try std.testing.expect(on_flush_ov.accepted);
    try std.testing.expect(on_flush_ov.supports_post_sb_sync);
    try std.testing.expectEqual(@as(?metrics.PostSbSyncMode, .on_flush), on_flush_ov.ack_post_sb_sync);
}

test "LiveUpgrade Windows NamedPipe chunked frame roundtrip" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pipe_name = try std.fmt.allocPrint(alloc, "btrfs-win-zig-pipe-test-{d}", .{metrics.monotonicNs()});
    defer alloc.free(pipe_name);

    const srv = try createPipeServer(alloc, pipe_name);
    defer disconnectAndClosePipe(srv);

    const ClientCtx = struct {
        alloc: std.mem.Allocator,
        pipe_name: []const u8,
        ok: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *@This()) void {
            const cli = connectPipeClient(ctx.alloc, ctx.pipe_name, 5000) catch return;
            defer closePipe(cli);
            // Send 1.5 MiB multi-chunk frame!
            const big = ctx.alloc.alloc(u8, 1536 * 1024) catch return;
            defer ctx.alloc.free(big);
            for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
            writeFrameParts(cli, takeover_prefix, big) catch return;
            const reply = (readFrameAlloc(ctx.alloc, cli) catch return) orelse return;
            defer ctx.alloc.free(reply);
            if (std.mem.eql(u8, reply, "OK\t999")) {
                ctx.ok.store(true, .release);
            }
        }
    };

    var cctx: ClientCtx = .{ .alloc = alloc, .pipe_name = pipe_name };
    const th = try std.Thread.spawn(.{}, ClientCtx.run, .{&cctx});
    var joined = false;
    defer if (!joined) th.join();

    try waitForPipeClient(srv);
    const frame = (try readFrameAlloc(alloc, srv)).?;
    defer alloc.free(frame);
    try std.testing.expect(std.mem.startsWith(u8, frame, takeover_prefix));
    try std.testing.expectEqual(@as(usize, takeover_prefix.len + 1536 * 1024), frame.len);
    try std.testing.expectEqual(@as(u8, @truncate((1000000 *% 31) +% 7)), frame[takeover_prefix.len + 1000000]);
    try writeFrame(srv, "OK\t999");

    th.join();
    joined = true;
    try std.testing.expect(cctx.ok.load(.acquire));
}

test "LiveUpgrade Windows NamedPipe OVERLAPPED CancelIoEx cancellation & timeout" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pipe_name = try std.fmt.allocPrint(alloc, "btrfs-win-zig-cancel-test-{d}", .{metrics.monotonicNs()});
    defer alloc.free(pipe_name);

    const srv = try createPipeServer(alloc, pipe_name);
    const cancel_ev = try createCancelEvent();
    defer closeCancelEvent(cancel_ev);
    defer disconnectAndClosePipeCancelable(srv, cancel_ev, 0);

    // Connect a stalled client that holds the pipe open without sending any bytes!
    var done_flag: std.atomic.Value(bool) = .init(false);
    const StalledClient = struct {
        alloc: std.mem.Allocator,
        pipe_name: []const u8,
        done: *std.atomic.Value(bool),
        fn run(ctx: *@This()) void {
            const cli = connectPipeClient(ctx.alloc, ctx.pipe_name, 5000) catch return;
            defer closePipe(cli);
            while (!ctx.done.load(.acquire)) {
                WinPipe.Sleep(10);
            }
        }
    };
    var sctx: StalledClient = .{ .alloc = alloc, .pipe_name = pipe_name, .done = &done_flag };
    const cth = try std.Thread.spawn(.{}, StalledClient.run, .{&sctx});
    defer {
        done_flag.store(true, .release);
        cth.join();
    }

    try waitForPipeClientCancelable(srv, cancel_ev, 5000);

    // 1. Short read timeout must unwind cleanly via CancelIoEx + GetOverlappedResult(TRUE).
    const t_to = metrics.monotonicNs();
    try std.testing.expectError(PipeError.PipeTimeout, readFrameAllocCancelable(alloc, srv, cancel_ev, 60));
    try std.testing.expect(metrics.nsToMsF64(metrics.elapsedNs(t_to)) < 1000.0);

    // 2. Explicit CancelEvent must immediately abort a long pending ReadFile!
    const Canceller = struct {
        ev: CancelEvent,
        fn run(ev: CancelEvent) void {
            WinPipe.Sleep(40);
            signalCancelEvent(ev);
        }
    };
    const kth = try std.Thread.spawn(.{}, Canceller.run, .{cancel_ev});
    defer kth.join();

    const t_cn = metrics.monotonicNs();
    try std.testing.expectError(PipeError.Cancelled, readFrameAllocCancelable(alloc, srv, cancel_ev, 10000));
    try std.testing.expect(metrics.nsToMsF64(metrics.elapsedNs(t_cn)) < 1500.0);
}

test "LiveUpgrade HANDOFF disconnect drain with cancel_event=null preserves unread response frame" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pipe_name = try std.fmt.allocPrint(alloc, "btrfs-win-zig-drain-test-{d}", .{metrics.monotonicNs()});
    defer alloc.free(pipe_name);

    const srv = try createPipeServer(alloc, pipe_name);
    var srv_closed = false;
    defer if (!srv_closed) disconnectAndClosePipeCancelable(srv, null, 0);

    const cancel_ev = try createCancelEvent();
    defer closeCancelEvent(cancel_ev);

    var expected_payload: [470]u8 = undefined;
    for (&expected_payload, 0..) |*b, idx| b.* = @intCast('A' + (idx % 26));

    const SlowReader = struct {
        alloc: std.mem.Allocator,
        pipe_name: []const u8,
        expected: []const u8,
        ok: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *@This()) void {
            const cli = connectPipeClient(ctx.alloc, ctx.pipe_name, 5000) catch return;
            defer closePipe(cli);
            // Delay reading until AFTER server signals cancel_ev and enters disconnect drain.
            WinPipe.Sleep(80);
            const got = (readFrameAlloc(ctx.alloc, cli) catch return) orelse return;
            defer ctx.alloc.free(got);
            if (std.mem.eql(u8, got, ctx.expected)) {
                ctx.ok.store(true, .release);
            }
        }
    };
    var rctx: SlowReader = .{ .alloc = alloc, .pipe_name = pipe_name, .expected = &expected_payload };
    const rth = try std.Thread.spawn(.{}, SlowReader.run, .{&rctx});
    var rth_joined = false;
    defer if (!rth_joined) {
        if (!srv_closed) {
            disconnectAndClosePipeCancelable(srv, null, 0);
            srv_closed = true;
        }
        rth.join();
    };

    try waitForPipeClientCancelable(srv, cancel_ev, 5000);
    // Simulate HANDOFF reply path: signal cancel_ev (main loop exiting), write reply, and drain with cancel_event=null.
    signalCancelEvent(cancel_ev);
    try writeFrameCancelable(srv, &expected_payload, null, 5000);
    disconnectAndClosePipeCancelable(srv, null, 2000);
    srv_closed = true;

    rth.join();
    rth_joined = true;
    try std.testing.expect(rctx.ok.load(.acquire));
}

