const std = @import("std");
const blockdev = @import("../blockdev.zig");
const c = @import("constants.zig");
const ondisk = @import("ondisk.zig");
const metrics_mod = @import("metrics.zig");
const fs_mod = @import("fs.zig");
const FS = fs_mod.FS;
const ops = @import("ops.zig");

pub const type_scrub = "scrub";
pub const type_balance = "balance";
pub const type_discard = "discard";

pub const state_idle = "idle";
pub const state_running = "running";
pub const state_completed = "completed";
pub const state_cancelled = "cancelled";
pub const state_failed = "failed";

pub const btrfs_avail_alloc_bit_single: u64 = 0x1000000000000;
const filetime_unix_epoch_diff: u64 = 116444736000000000;

pub const WinBtrfsBalanceOptsRecord = struct {
    flags: u64 = 0,
    profiles: u64 = 0,
    devid: u64 = 0,
    drange_start: u64 = 0,
    drange_end: u64 = 0,
    vrange_start: u64 = 0,
    vrange_end: u64 = 0,
    limit_start: u64 = 0,
    limit_end: u64 = 0,
    stripes_start: u16 = 0,
    stripes_end: u16 = 0,
    usage_start: u8 = 0,
    usage_end: u8 = 0,
    convert: u64 = 0,
};

pub const MaintenanceStartRequest = struct {
    type: []const u8 = "",
    repair: bool = false,
    dconvert: ?[]const u8 = null,
    mconvert: ?[]const u8 = null,
    dusage: ?i32 = null,
    balanceData: ?bool = null,
    balanceMeta: ?bool = null,
};

pub const MaintenanceFilterRequest = struct {
    type: ?[]const u8 = null,
};

pub const ScrubStatusDetail = struct {
    repair: bool = false,
    treeBlocksChecked: usize = 0,
    treeReplicasChecked: usize = 0,
    dataExtentsChecked: usize = 0,
    dataSectorsChecked: u64 = 0,
    metadataErrors: usize = 0,
    dataErrors: usize = 0,
    repaired: usize = 0,
    unrepairable: usize = 0,
    bytesScrubbed: u64 = 0,
};

pub const BalanceStatusDetail = struct {
    dconvert: ?[]const u8 = null,
    mconvert: ?[]const u8 = null,
    dusage: u8 = 100,
    dataChunksRelocated: usize = 0,
    metaChunksRelocated: usize = 0,
    extentsMoved: usize = 0,
    chunksRemoved: usize = 0,
};

pub const DiscardStatusDetail = struct {
    devicesProcessed: usize = 0,
    rangesDiscarded: usize = 0,
    bytesDiscarded: u64 = 0,
};

/// Wire-compatible JSON status model (identical camelCase schema across Go / C# / Zig / Web).
pub const MaintenanceStatusWire = struct {
    taskId: ?[]const u8 = null,
    type: ?[]const u8 = null,
    state: []const u8 = state_idle,
    online: bool = true,
    readOnly: bool = false,
    repair: bool = false,
    cancelRequested: bool = false,
    startedAt: ?[]const u8 = null,
    finishedAt: ?[]const u8 = null,
    durationMs: i64 = 0,
    totalChunks: u64 = 0,
    chunksLeft: u64 = 0,
    progressPct: i32 = 0,
    bytesProcessed: u64 = 0,
    summary: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    errorCode: ?[]const u8 = null,
    scrub: ?ScrubStatusDetail = null,
    balance: ?BalanceStatusDetail = null,
    discard: ?DiscardStatusDetail = null,
};

/// Fixed-buffer owned status record stored inside OnlineMaintenanceManager (zero leaks across updates).
pub const StoredStatus = struct {
    task_id_buf: [32]u8 = @splat(0),
    task_id_len: usize = 0,
    kind: Kind = .none,
    state: State = .idle,
    read_only: bool = false,
    repair: bool = false,
    cancel_requested: bool = false,
    started_at_buf: [32]u8 = @splat(0),
    started_at_len: usize = 0,
    finished_at_buf: [32]u8 = @splat(0),
    finished_at_len: usize = 0,
    duration_ms: i64 = 0,
    total_chunks: u64 = 0,
    chunks_left: u64 = 0,
    progress_pct: i32 = 0,
    bytes_processed: u64 = 0,
    summary_buf: [256]u8 = @splat(0),
    summary_len: usize = 0,
    error_buf: [256]u8 = @splat(0),
    error_len: usize = 0,
    error_code_buf: [32]u8 = @splat(0),
    error_code_len: usize = 0,
    dconvert_buf: [16]u8 = @splat(0),
    dconvert_len: usize = 0,
    mconvert_buf: [16]u8 = @splat(0),
    mconvert_len: usize = 0,
    has_scrub: bool = false,
    scrub: ScrubStatusDetail = .{},
    has_balance: bool = false,
    balance: BalanceStatusDetail = .{},
    has_discard: bool = false,
    discard: DiscardStatusDetail = .{},

    pub const Kind = enum(u8) {
        none,
        scrub,
        balance,
        discard,

        pub fn str(self: Kind) []const u8 {
            return switch (self) {
                .none => "",
                .scrub => type_scrub,
                .balance => type_balance,
                .discard => type_discard,
            };
        }

        pub fn parse(raw: []const u8) ?Kind {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (std.ascii.eqlIgnoreCase(s, type_scrub)) return .scrub;
            if (std.ascii.eqlIgnoreCase(s, type_balance)) return .balance;
            if (std.ascii.eqlIgnoreCase(s, type_discard)) return .discard;
            return null;
        }
    };

    pub const State = enum(u8) {
        idle,
        running,
        completed,
        cancelled,
        failed,

        pub fn str(self: State) []const u8 {
            return switch (self) {
                .idle => state_idle,
                .running => state_running,
                .completed => state_completed,
                .cancelled => state_cancelled,
                .failed => state_failed,
            };
        }
    };

    pub fn taskId(self: *const StoredStatus) []const u8 {
        return self.task_id_buf[0..self.task_id_len];
    }
    pub fn startedAt(self: *const StoredStatus) []const u8 {
        return self.started_at_buf[0..self.started_at_len];
    }
    pub fn finishedAt(self: *const StoredStatus) []const u8 {
        return self.finished_at_buf[0..self.finished_at_len];
    }
    pub fn summary(self: *const StoredStatus) []const u8 {
        return self.summary_buf[0..self.summary_len];
    }
    pub fn errorMsg(self: *const StoredStatus) []const u8 {
        return self.error_buf[0..self.error_len];
    }
    pub fn errorCode(self: *const StoredStatus) []const u8 {
        return self.error_code_buf[0..self.error_code_len];
    }
    pub fn dconvert(self: *const StoredStatus) []const u8 {
        return self.dconvert_buf[0..self.dconvert_len];
    }
    pub fn mconvert(self: *const StoredStatus) []const u8 {
        return self.mconvert_buf[0..self.mconvert_len];
    }

    fn copyInto(dst: []u8, len_out: *usize, src: []const u8) void {
        const n = @min(dst.len, src.len);
        @memcpy(dst[0..n], src[0..n]);
        len_out.* = n;
    }

    pub fn serializeJsonAlloc(self: *const StoredStatus, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.writeByte('{');
        var first = true;
        const comma = struct {
            fn put(wr: anytype, f: *bool) !void {
                if (!f.*) try wr.writeByte(',');
                f.* = false;
            }
        }.put;

        if (self.task_id_len > 0) {
            try comma(w, &first);
            try w.writeAll("\"taskId\":");
            try metrics_mod.writeJsonEscaped(w, self.taskId());
        }
        if (self.kind != .none) {
            try comma(w, &first);
            try w.writeAll("\"type\":");
            try metrics_mod.writeJsonEscaped(w, self.kind.str());
        }
        try comma(w, &first);
        try w.writeAll("\"state\":");
        try metrics_mod.writeJsonEscaped(w, self.state.str());
        try w.print(",\"online\":true,\"readOnly\":{},\"repair\":{},\"cancelRequested\":{}", .{
            self.read_only,
            self.repair,
            self.cancel_requested,
        });
        if (self.started_at_len > 0) {
            try w.writeAll(",\"startedAt\":");
            try metrics_mod.writeJsonEscaped(w, self.startedAt());
        }
        if (self.finished_at_len > 0) {
            try w.writeAll(",\"finishedAt\":");
            try metrics_mod.writeJsonEscaped(w, self.finishedAt());
        }
        try w.print(",\"durationMs\":{d},\"totalChunks\":{d},\"chunksLeft\":{d},\"progressPct\":{d},\"bytesProcessed\":{d}", .{
            self.duration_ms,
            self.total_chunks,
            self.chunks_left,
            self.progress_pct,
            self.bytes_processed,
        });
        if (self.summary_len > 0) {
            try w.writeAll(",\"summary\":");
            try metrics_mod.writeJsonEscaped(w, self.summary());
        }
        if (self.error_len > 0) {
            try w.writeAll(",\"error\":");
            try metrics_mod.writeJsonEscaped(w, self.errorMsg());
        }
        if (self.error_code_len > 0) {
            try w.writeAll(",\"errorCode\":");
            try metrics_mod.writeJsonEscaped(w, self.errorCode());
        }
        if (self.has_scrub) {
            const sc = self.scrub;
            try w.print(
                ",\"scrub\":{{\"repair\":{},\"treeBlocksChecked\":{d},\"treeReplicasChecked\":{d},\"dataExtentsChecked\":{d},\"dataSectorsChecked\":{d},\"metadataErrors\":{d},\"dataErrors\":{d},\"repaired\":{d},\"unrepairable\":{d},\"bytesScrubbed\":{d}}}",
                .{
                    sc.repair,
                    sc.treeBlocksChecked,
                    sc.treeReplicasChecked,
                    sc.dataExtentsChecked,
                    sc.dataSectorsChecked,
                    sc.metadataErrors,
                    sc.dataErrors,
                    sc.repaired,
                    sc.unrepairable,
                    sc.bytesScrubbed,
                },
            );
        }
        if (self.has_balance) {
            const b = self.balance;
            try w.writeAll(",\"balance\":{");
            var bf = true;
            if (self.dconvert_len > 0) {
                try comma(w, &bf);
                try w.writeAll("\"dconvert\":");
                try metrics_mod.writeJsonEscaped(w, self.dconvert());
            }
            if (self.mconvert_len > 0) {
                try comma(w, &bf);
                try w.writeAll("\"mconvert\":");
                try metrics_mod.writeJsonEscaped(w, self.mconvert());
            }
            try comma(w, &bf);
            try w.print(
                "\"dusage\":{d},\"dataChunksRelocated\":{d},\"metaChunksRelocated\":{d},\"extentsMoved\":{d},\"chunksRemoved\":{d}}}",
                .{ b.dusage, b.dataChunksRelocated, b.metaChunksRelocated, b.extentsMoved, b.chunksRemoved },
            );
        }
        if (self.has_discard) {
            const d = self.discard;
            try w.print(
                ",\"discard\":{{\"devicesProcessed\":{d},\"rangesDiscarded\":{d},\"bytesDiscarded\":{d}}}",
                .{ d.devicesProcessed, d.rangesDiscarded, d.bytesDiscarded },
            );
        }
        try w.writeByte('}');
        return out.toOwnedSlice();
    }
};

pub const WinBtrfsScrubQuerySnapshot = struct {
    running: bool = false,
    start_time_ft: u64 = 0,
    finish_time_ft: u64 = 0,
    start_mono_ns: u64 = 0,
    chunks_left: u64 = 0,
    total_chunks: u64 = 0,
    data_scrubbed: u64 = 0,
    duration_100ns: u64 = 0,
    err: ?anyerror = null,
    num_errors: u32 = 0,
};

pub const WinBtrfsBalanceQuerySnapshot = struct {
    running: bool = false,
    has_error: bool = false,
    chunks_left: u64 = 0,
    total_chunks: u64 = 0,
    err: ?anyerror = null,
    opts: [3]WinBtrfsBalanceOptsRecord = .{ .{}, .{}, .{} },
};

fn nowFileTime() u64 {
    const ts = ondisk.Timespec.nowUtc();
    if (ts.sec < 0) return filetime_unix_epoch_diff;
    const ticks: u64 = @as(u64, @intCast(ts.sec)) * 10_000_000 + @as(u64, ts.nsec) / 100;
    return ticks + filetime_unix_epoch_diff;
}

fn encodeWinBtrfsConvert(profile: u64) u64 {
    const masked = profile & c.block_group_profile_mask;
    return if (masked == 0) btrfs_avail_alloc_bit_single else masked;
}

fn computeProgressPct(total: u64, left: u64, state: StoredStatus.State) i32 {
    if (state == .completed) return 100;
    if (total == 0 or left >= total) return 0;
    const pct: i32 = @intCast(((total - left) * 100) / total);
    return if (pct > 99 and state == .running) 99 else pct;
}

/// Coordinates at most one active online maintenance task (scrub / balance / discard) per mounted FS.
pub const OnlineMaintenanceManager = struct {
    fs: *FS,
    lock: blockdev.RwLock = .{},
    in_flight_cond: blockdev.CondVar = .{},
    in_flight_count: usize = 0,
    closing: bool = false,
    seq: u64 = 0,

    active: bool = false,
    active_kind: StoredStatus.Kind = .none,
    active_repair: bool = false,
    active_start_ns: u64 = 0,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    worker_thread: ?std.Thread = null,

    partial_scrub_rep: ops.ScrubReport = .{},
    partial_balance_rep: ops.BalanceReport = .{},
    partial_discard_rep: ops.DiscardReport = .{},

    current: StoredStatus = .{},
    last_scrub: ?StoredStatus = null,
    last_balance: ?StoredStatus = null,
    last_discard: ?StoredStatus = null,

    scrub_snap: WinBtrfsScrubQuerySnapshot = .{},
    balance_snap: WinBtrfsBalanceQuerySnapshot = .{},

    pub fn init(allocator: std.mem.Allocator, fs: *FS) !*OnlineMaintenanceManager {
        const self = try allocator.create(OnlineMaintenanceManager);
        self.* = .{
            .fs = fs,
            .current = .{ .state = .idle, .read_only = fs.isReadOnlyAtomic() },
        };
        return self;
    }

    pub fn deinit(self: *OnlineMaintenanceManager, allocator: std.mem.Allocator) void {
        self.shutdown();
        allocator.destroy(self);
    }

    pub fn isRunning(self: *OnlineMaintenanceManager) bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.active;
    }

    pub fn activeIsReadOnlyScrub(self: *OnlineMaintenanceManager) bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.active and self.active_kind == .scrub and !self.active_repair;
    }

    /// Cancels any active task and waits unconditionally for BOTH async workers AND synchronous
    /// `runDiscardSync` callers to finish and release all references before `FS` teardown.
    pub fn shutdown(self: *OnlineMaintenanceManager) void {
        var join_th: ?std.Thread = null;
        {
            self.lock.lockExclusive();
            self.closing = true;
            if (self.active) {
                self.cancel_flag.store(true, .release);
                self.current.cancel_requested = true;
            }
            while (self.in_flight_count > 0) {
                self.in_flight_cond.wait(&self.lock);
            }
            join_th = self.worker_thread;
            self.worker_thread = null;
            self.lock.unlockExclusive();
        }
        if (join_th) |th| th.join();
    }

    /// Acquires `self.lock` exclusively, joining any previously completed worker thread first
    /// so `worker_thread` is guaranteed null whenever `!self.active` (zero thread handle leaks).
    fn lockExclusiveReapingFinishedWorker(self: *OnlineMaintenanceManager) void {
        while (true) {
            self.lock.lockExclusive();
            if (!self.active and self.worker_thread != null) {
                const old_th = self.worker_thread.?;
                self.worker_thread = null;
                self.lock.unlockExclusive();
                old_th.join();
                continue;
            }
            return;
        }
    }

    fn exitInFlight(self: *OnlineMaintenanceManager) void {
        self.lock.lockExclusive();
        if (self.in_flight_count > 0) self.in_flight_count -= 1;
        if (self.in_flight_count == 0) self.in_flight_cond.broadcast();
        self.lock.unlockExclusive();
    }

    pub fn statusSnapshot(self: *OnlineMaintenanceManager, filter_type: []const u8) StoredStatus {
        self.lock.lockShared();
        defer self.lock.unlockShared();

        const fk = StoredStatus.Kind.parse(filter_type);
        var snap: StoredStatus = if (fk) |k| switch (k) {
            .scrub => if (self.active and self.active_kind == .scrub)
                self.current
            else if (self.last_scrub) |ls|
                ls
            else
                .{ .kind = .scrub, .state = .idle, .read_only = self.fs.isReadOnlyAtomic() },
            .balance => if (self.active and self.active_kind == .balance)
                self.current
            else if (self.last_balance) |lb|
                lb
            else
                .{ .kind = .balance, .state = .idle, .read_only = self.fs.isReadOnlyAtomic() },
            .discard => if (self.active and self.active_kind == .discard)
                self.current
            else if (self.last_discard) |ld|
                ld
            else
                .{ .kind = .discard, .state = .idle, .read_only = self.fs.isReadOnlyAtomic() },
            .none => self.current,
        } else self.current;

        if (snap.state == .running and self.active_start_ns != 0) {
            snap.duration_ms = @intCast(metrics_mod.elapsedNs(self.active_start_ns) / 1_000_000);
        }
        snap.read_only = self.fs.isReadOnlyAtomic();
        return snap;
    }

    pub fn scrubQuerySnapshot(self: *OnlineMaintenanceManager) WinBtrfsScrubQuerySnapshot {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        var s = self.scrub_snap;
        if (s.running and s.start_mono_ns != 0) {
            s.duration_100ns = metrics_mod.elapsedNs(s.start_mono_ns) / 100;
        }
        return s;
    }

    pub fn balanceQuerySnapshot(self: *OnlineMaintenanceManager) WinBtrfsBalanceQuerySnapshot {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return self.balance_snap;
    }

    pub fn cancel(self: *OnlineMaintenanceManager, filter_type: []const u8) !StoredStatus {
        return self.cancelAuthorized(filter_type, true, false);
    }

    pub fn cancelAuthorized(
        self: *OnlineMaintenanceManager,
        filter_type: []const u8,
        has_write_access: bool,
        read_only_mount: bool,
    ) !StoredStatus {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        const trimmed = std.mem.trim(u8, filter_type, " \t\r\n");
        if (!self.active) return fs_mod.FsError.MaintenanceNotRunning;
        if (trimmed.len > 0) {
            const fk = StoredStatus.Kind.parse(trimmed) orelse return fs_mod.FsError.MaintenanceNotRunning;
            if (self.active_kind != fk) return fs_mod.FsError.MaintenanceNotRunning;
        }
        const requires_write = (self.active_kind != .scrub) or self.active_repair;
        if (requires_write) {
            if (read_only_mount or self.fs.isReadOnlyAtomic()) return fs_mod.FsError.ReadOnlyFs;
            if (!has_write_access) return fs_mod.FsError.MaintenanceAccessDenied;
        }
        self.cancel_flag.store(true, .release);
        self.current.cancel_requested = true;
        var snap = self.current;
        if (self.active_start_ns != 0) {
            snap.duration_ms = @intCast(metrics_mod.elapsedNs(self.active_start_ns) / 1_000_000);
        }
        return snap;
    }

    pub fn start(
        self: *OnlineMaintenanceManager,
        req: MaintenanceStartRequest,
        source: []const u8,
        raw_winbtrfs_opts: ?[3]WinBtrfsBalanceOptsRecord,
    ) !StoredStatus {
        const kind = StoredStatus.Kind.parse(req.type) orelse return fs_mod.FsError.InvalidPath;

        var bal_opts: ops.BalanceOptions = .{};
        var dconv_str: []const u8 = "";
        var mconv_str: []const u8 = "";
        var dusage_opt: ?u8 = null;

        if (kind == .balance) {
            if (req.dconvert) |dc| {
                const trimmed = std.mem.trim(u8, dc, " \t\r\n");
                if (trimmed.len > 0) {
                    bal_opts.data_profile = ondisk.parseRaidProfile(trimmed) orelse return fs_mod.FsError.InvalidPath;
                    dconv_str = trimmed;
                }
            }
            if (req.mconvert) |mc| {
                const trimmed = std.mem.trim(u8, mc, " \t\r\n");
                if (trimmed.len > 0) {
                    bal_opts.meta_profile = ondisk.parseRaidProfile(trimmed) orelse return fs_mod.FsError.InvalidPath;
                    mconv_str = trimmed;
                }
            }
            if (req.dusage) |du| {
                if (du < 0 or du > 100) return fs_mod.FsError.InvalidPath;
                bal_opts.data_usage_max_pct = @intCast(du);
                dusage_opt = @intCast(du);
            }
            bal_opts.balance_data = req.balanceData;
            bal_opts.balance_meta = req.balanceMeta;
        }

        const is_write = (kind == .scrub and req.repair) or kind == .balance or kind == .discard;
        if (is_write and self.fs.isReadOnlyAtomic()) {
            if (self.fs.event_log) |el| el.logMaintenanceRejected(kind.str(), source, "read_only");
            return fs_mod.FsError.ReadOnlyFs;
        }

        var ret: StoredStatus = .{};
        var task_id_local: [32]u8 = @splat(0);
        var task_id_len: usize = 0;

        {
            self.lockExclusiveReapingFinishedWorker();
            errdefer self.lock.unlockExclusive();

            if (self.closing) return fs_mod.FsError.ReadOnlyFs;
            if (self.active) {
                _ = self.fs.metrics.maint_busy_rejected_total.fetchAdd(1, .monotonic);
                if (self.fs.event_log) |el| el.logMaintenanceRejected(kind.str(), source, "busy");
                return fs_mod.FsError.MaintenanceBusy;
            }

            self.seq += 1;
            const tid_slice = std.fmt.bufPrint(&task_id_local, "maint-{d}", .{self.seq}) catch "maint";
            task_id_len = tid_slice.len;

            const start_ns = metrics_mod.monotonicNs();
            const start_ft = nowFileTime();
            var ts_buf: [32]u8 = undefined;
            const ts_str = metrics_mod.formatUtcIso8601(&ts_buf);

            var st: StoredStatus = .{
                .kind = kind,
                .state = .running,
                .read_only = self.fs.isReadOnlyAtomic(),
                .repair = (kind == .scrub and req.repair),
            };
            StoredStatus.copyInto(&st.task_id_buf, &st.task_id_len, tid_slice);
            StoredStatus.copyInto(&st.started_at_buf, &st.started_at_len, ts_str);

            switch (kind) {
                .scrub => {
                    st.has_scrub = true;
                    st.scrub = .{ .repair = req.repair };
                    self.scrub_snap = .{
                        .running = true,
                        .start_time_ft = start_ft,
                        .start_mono_ns = start_ns,
                    };
                },
                .balance => {
                    st.has_balance = true;
                    st.balance = .{ .dusage = bal_opts.data_usage_max_pct };
                    StoredStatus.copyInto(&st.dconvert_buf, &st.dconvert_len, dconv_str);
                    StoredStatus.copyInto(&st.mconvert_buf, &st.mconvert_len, mconv_str);
                    var raw_opts: [3]WinBtrfsBalanceOptsRecord = .{ .{}, .{}, .{} };
                    if (raw_winbtrfs_opts) |ro| {
                        raw_opts = ro;
                    } else {
                        if (bal_opts.data_profile != null or dusage_opt != null or (bal_opts.data_profile == null and bal_opts.meta_profile == null)) {
                            raw_opts[0].flags = 0x001;
                            if (bal_opts.data_profile) |dp| {
                                raw_opts[0].flags |= 0x100;
                                raw_opts[0].convert = encodeWinBtrfsConvert(dp);
                            }
                            if (dusage_opt) |du| {
                                raw_opts[0].flags |= 0x080;
                                raw_opts[0].usage_end = du;
                            }
                        }
                        if (bal_opts.meta_profile) |mp| {
                            raw_opts[1].flags = 0x001 | 0x100;
                            raw_opts[1].convert = encodeWinBtrfsConvert(mp);
                        }
                    }
                    self.balance_snap = .{
                        .running = true,
                        .opts = raw_opts,
                    };
                },
                .discard => {
                    st.has_discard = true;
                    st.discard = .{};
                },
                .none => unreachable,
            }

            self.cancel_flag.store(false, .release);
            self.partial_scrub_rep = .{};
            self.partial_balance_rep = .{};
            self.partial_discard_rep = .{};
            self.active = true;
            self.active_kind = kind;
            self.active_repair = st.repair;
            self.active_start_ns = start_ns;
            self.current = st;
            self.in_flight_count += 1;
            ret = st;

            const th = std.Thread.spawn(.{}, workerEntry, .{
                self,
                kind,
                req.repair,
                bal_opts,
                start_ns,
            }) catch |err| {
                self.active = false;
                if (self.in_flight_count > 0) self.in_flight_count -= 1;
                if (self.in_flight_count == 0) self.in_flight_cond.broadcast();
                self.current.state = .failed;
                return err;
            };
            self.worker_thread = th;
            self.lock.unlockExclusive();
        }

        if (self.fs.event_log) |el| {
            el.logMaintenanceStarted(task_id_local[0..task_id_len], kind.str(), source, req.repair, dconv_str, mconv_str, dusage_opt);
        }
        return ret;
    }

    pub fn runDiscardSync(self: *OnlineMaintenanceManager, source: []const u8) !ops.DiscardReport {
        if (self.fs.isReadOnlyAtomic()) {
            if (self.fs.event_log) |el| el.logMaintenanceRejected(type_discard, source, "read_only");
            return fs_mod.FsError.ReadOnlyFs;
        }

        var task_id_local: [32]u8 = @splat(0);
        var task_id_len: usize = 0;
        const start_ns = metrics_mod.monotonicNs();

        {
            self.lockExclusiveReapingFinishedWorker();
            errdefer self.lock.unlockExclusive();
            if (self.closing) return fs_mod.FsError.ReadOnlyFs;
            if (self.active) {
                _ = self.fs.metrics.maint_busy_rejected_total.fetchAdd(1, .monotonic);
                if (self.fs.event_log) |el| el.logMaintenanceRejected(type_discard, source, "busy");
                return fs_mod.FsError.MaintenanceBusy;
            }
            self.seq += 1;
            const tid_slice = std.fmt.bufPrint(&task_id_local, "maint-{d}", .{self.seq}) catch "maint";
            task_id_len = tid_slice.len;
            var ts_buf: [32]u8 = undefined;
            const ts_str = metrics_mod.formatUtcIso8601(&ts_buf);

            self.cancel_flag.store(false, .release);
            self.partial_discard_rep = .{};
            self.active = true;
            self.active_kind = .discard;
            self.active_repair = false;
            self.active_start_ns = start_ns;
            self.in_flight_count += 1;
            self.current = .{
                .kind = .discard,
                .state = .running,
                .read_only = false,
                .has_discard = true,
                .discard = .{},
            };
            StoredStatus.copyInto(&self.current.task_id_buf, &self.current.task_id_len, tid_slice);
            StoredStatus.copyInto(&self.current.started_at_buf, &self.current.started_at_len, ts_str);
            self.lock.unlockExclusive();
        }
        defer self.exitInFlight();

        if (self.fs.event_log) |el| {
            el.logMaintenanceStarted(task_id_local[0..task_id_len], type_discard, source, false, "", "", null);
        }

        const cb: ops.DiscardProgressCb = .{
            .ctx = self,
            .func = onDiscardProgress,
        };
        if (ops.discardWithControl(self.fs, &self.cancel_flag, cb)) |rep| {
            self.finishDiscard(start_ns, rep, null);
            return rep;
        } else |err| {
            self.lock.lockShared();
            const partial = self.partial_discard_rep;
            self.lock.unlockShared();
            self.finishDiscard(start_ns, partial, err);
            return err;
        }
    }

    fn onScrubProgress(ctx: *anyopaque, p: ops.ScrubProgress) void {
        const self: *OnlineMaintenanceManager = @ptrCast(@alignCast(ctx));
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        self.partial_scrub_rep = p.report;
        self.current.total_chunks = p.total_chunks;
        self.current.chunks_left = p.chunks_left;
        self.current.progress_pct = computeProgressPct(p.total_chunks, p.chunks_left, .running);
        self.current.bytes_processed = p.bytes_scrubbed;
        self.current.scrub = .{
            .repair = self.active_repair,
            .treeBlocksChecked = p.report.meta_blocks_checked,
            .treeReplicasChecked = p.report.mirrors_checked,
            .dataExtentsChecked = p.report.data_extents_checked,
            .dataSectorsChecked = p.bytes_scrubbed / @max(@as(u64, 1), self.fs.sb.sectorsize),
            .metadataErrors = 0,
            .dataErrors = p.report.corrupt_mirrors,
            .repaired = p.report.repaired_mirrors,
            .unrepairable = p.report.unrepairable_errors,
            .bytesScrubbed = p.bytes_scrubbed,
        };
        self.scrub_snap.total_chunks = p.total_chunks;
        self.scrub_snap.chunks_left = p.chunks_left;
        self.scrub_snap.data_scrubbed = p.bytes_scrubbed;
        self.scrub_snap.num_errors = @intCast(p.report.totalErrors());
    }

    fn onBalanceProgress(ctx: *anyopaque, p: ops.BalanceProgress) void {
        const self: *OnlineMaintenanceManager = @ptrCast(@alignCast(ctx));
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        self.partial_balance_rep = p.report;
        self.current.total_chunks = p.total_chunks;
        self.current.chunks_left = p.chunks_left;
        self.current.progress_pct = computeProgressPct(p.total_chunks, p.chunks_left, .running);
        self.current.balance.dataChunksRelocated = p.report.data_chunks_relocated;
        self.current.balance.metaChunksRelocated = p.report.meta_chunks_relocated;
        self.current.balance.extentsMoved = p.report.data_extents_moved;
        self.current.balance.chunksRemoved = p.report.data_chunks_relocated + p.report.meta_chunks_relocated;
        self.balance_snap.total_chunks = p.total_chunks;
        self.balance_snap.chunks_left = p.chunks_left;
    }

    fn onDiscardProgress(ctx: *anyopaque, p: ops.DiscardProgress) void {
        const self: *OnlineMaintenanceManager = @ptrCast(@alignCast(ctx));
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        self.partial_discard_rep = p.report;
        self.current.total_chunks = p.total_ranges;
        self.current.chunks_left = p.ranges_left;
        self.current.progress_pct = computeProgressPct(p.total_ranges, p.ranges_left, .running);
        self.current.bytes_processed = p.report.bytes_discarded;
        self.current.discard = .{
            .devicesProcessed = self.fs.devices.items.len,
            .rangesDiscarded = p.report.extents_discarded,
            .bytesDiscarded = p.report.bytes_discarded,
        };
    }

    fn finishDiscard(self: *OnlineMaintenanceManager, start_ns: u64, rep: ops.DiscardReport, err_opt: ?anyerror) void {
        const dur_ns = metrics_mod.elapsedNs(start_ns);
        const dur_ms = metrics_mod.nsToMsF64(dur_ns);
        var fin_buf: [32]u8 = undefined;
        const fin_str = metrics_mod.formatUtcIso8601(&fin_buf);

        _ = self.fs.metrics.maint_discard_runs.fetchAdd(1, .monotonic);
        _ = self.fs.metrics.maint_discard_duration_ns.fetchAdd(dur_ns, .monotonic);
        _ = self.fs.metrics.maint_discard_ranges.fetchAdd(rep.extents_discarded, .monotonic);
        _ = self.fs.metrics.maint_discard_bytes.fetchAdd(rep.bytes_discarded, .monotonic);

        var st_val: StoredStatus.State = .completed;
        var err_msg: []const u8 = "";
        var err_code: []const u8 = "";
        if (err_opt) |err| {
            if (err == fs_mod.FsError.MaintenanceCancelled) {
                st_val = .cancelled;
                err_code = "CANCELLED";
                _ = self.fs.metrics.maint_cancelled_total.fetchAdd(1, .monotonic);
            } else {
                st_val = .failed;
                err_code = "DISCARD_FAILED";
                _ = self.fs.metrics.maint_failed_total.fetchAdd(1, .monotonic);
            }
            err_msg = @errorName(err);
        }

        var sum_buf: [256]u8 = undefined;
        const sum_str = std.fmt.bufPrint(&sum_buf, "discard: extents={d} bytes={d}", .{ rep.extents_discarded, rep.bytes_discarded }) catch "discard";

        var task_id_copy: [32]u8 = undefined;
        var task_id_len: usize = 0;

        {
            self.lock.lockExclusive();
            defer self.lock.unlockExclusive();
            self.current.state = st_val;
            StoredStatus.copyInto(&self.current.finished_at_buf, &self.current.finished_at_len, fin_str);
            self.current.duration_ms = @intCast(dur_ns / 1_000_000);
            if (st_val == .completed) {
                self.current.chunks_left = 0;
                self.current.progress_pct = 100;
            }
            self.current.bytes_processed = rep.bytes_discarded;
            StoredStatus.copyInto(&self.current.summary_buf, &self.current.summary_len, sum_str);
            StoredStatus.copyInto(&self.current.error_buf, &self.current.error_len, err_msg);
            StoredStatus.copyInto(&self.current.error_code_buf, &self.current.error_code_len, err_code);
            self.current.discard = .{
                .devicesProcessed = self.fs.devices.items.len,
                .rangesDiscarded = rep.extents_discarded,
                .bytesDiscarded = rep.bytes_discarded,
            };
            self.last_discard = self.current;
            task_id_len = self.current.task_id_len;
            @memcpy(task_id_copy[0..task_id_len], self.current.task_id_buf[0..task_id_len]);
            self.active = false;
        }

        if (self.fs.event_log) |el| {
            el.logMaintenanceCompleted(task_id_copy[0..task_id_len], type_discard, st_val.str(), dur_ms, rep.bytes_discarded, sum_str, err_msg);
        }
    }

    fn workerEntry(
        self: *OnlineMaintenanceManager,
        kind: StoredStatus.Kind,
        repair: bool,
        bal_opts: ops.BalanceOptions,
        start_ns: u64,
    ) void {
        defer self.exitInFlight();
        switch (kind) {
            .scrub => {
                const cb: ops.ScrubProgressCb = .{ .ctx = self, .func = onScrubProgress };
                var rep: ops.ScrubReport = .{};
                var err_opt: ?anyerror = null;
                if (ops.scrubWithControl(self.fs, repair, &self.cancel_flag, cb)) |r| {
                    rep = r;
                } else |e| {
                    err_opt = e;
                    self.lock.lockShared();
                    rep = self.partial_scrub_rep;
                    self.lock.unlockShared();
                }

                const dur_ns = metrics_mod.elapsedNs(start_ns);
                const dur_ms = metrics_mod.nsToMsF64(dur_ns);
                var fin_buf: [32]u8 = undefined;
                const fin_str = metrics_mod.formatUtcIso8601(&fin_buf);
                const fin_ft = nowFileTime();

                _ = self.fs.metrics.maint_scrub_runs.fetchAdd(1, .monotonic);
                _ = self.fs.metrics.maint_scrub_duration_ns.fetchAdd(dur_ns, .monotonic);
                _ = self.fs.metrics.maint_scrub_errors.fetchAdd(rep.totalErrors(), .monotonic);
                _ = self.fs.metrics.maint_scrub_repaired.fetchAdd(rep.repaired_mirrors, .monotonic);

                var st_val: StoredStatus.State = .completed;
                var err_msg: []const u8 = "";
                var err_code: []const u8 = "";
                if (err_opt) |err| {
                    if (err == fs_mod.FsError.MaintenanceCancelled) {
                        st_val = .cancelled;
                        err_code = "CANCELLED";
                        _ = self.fs.metrics.maint_cancelled_total.fetchAdd(1, .monotonic);
                    } else {
                        st_val = .failed;
                        err_code = "SCRUB_FAILED";
                        _ = self.fs.metrics.maint_failed_total.fetchAdd(1, .monotonic);
                    }
                    err_msg = @errorName(err);
                }

                var sum_buf: [320]u8 = undefined;
                const sum_str = std.fmt.bufPrint(&sum_buf, "scrub: meta_blocks={d} data_extents={d} mirrors={d} bytes={d} corrupt={d} repaired={d} parity_errors={d} parity_repaired={d} unrepairable={d}", .{
                    rep.meta_blocks_checked,
                    rep.data_extents_checked,
                    rep.mirrors_checked,
                    rep.bytes_scrubbed,
                    rep.corrupt_mirrors,
                    rep.repaired_mirrors,
                    rep.parity_errors,
                    rep.parity_repaired,
                    rep.unrepairable_errors,
                }) catch "scrub";

                var task_id_copy: [32]u8 = undefined;
                var task_id_len: usize = 0;
                {
                    self.lock.lockExclusive();
                    defer self.lock.unlockExclusive();
                    self.current.state = st_val;
                    StoredStatus.copyInto(&self.current.finished_at_buf, &self.current.finished_at_len, fin_str);
                    self.current.duration_ms = @intCast(dur_ns / 1_000_000);
                    if (st_val == .completed) {
                        self.current.chunks_left = 0;
                        self.current.progress_pct = 100;
                    }
                    self.current.bytes_processed = rep.bytes_scrubbed;
                    StoredStatus.copyInto(&self.current.summary_buf, &self.current.summary_len, sum_str);
                    StoredStatus.copyInto(&self.current.error_buf, &self.current.error_len, err_msg);
                    StoredStatus.copyInto(&self.current.error_code_buf, &self.current.error_code_len, err_code);
                    self.current.scrub = .{
                        .repair = repair,
                        .treeBlocksChecked = rep.meta_blocks_checked,
                        .treeReplicasChecked = rep.mirrors_checked,
                        .dataExtentsChecked = rep.data_extents_checked,
                        .dataSectorsChecked = rep.bytes_scrubbed / @max(@as(u64, 1), self.fs.sb.sectorsize),
                        .metadataErrors = 0,
                        .dataErrors = rep.corrupt_mirrors,
                        .repaired = rep.repaired_mirrors,
                        .unrepairable = rep.unrepairable_errors,
                        .bytesScrubbed = rep.bytes_scrubbed,
                    };
                    self.scrub_snap.running = false;
                    self.scrub_snap.finish_time_ft = fin_ft;
                    self.scrub_snap.duration_100ns = dur_ns / 100;
                    self.scrub_snap.data_scrubbed = rep.bytes_scrubbed;
                    self.scrub_snap.num_errors = @intCast(rep.totalErrors());
                    if (st_val == .completed) self.scrub_snap.chunks_left = 0;
                    self.scrub_snap.err = err_opt;
                    self.last_scrub = self.current;
                    task_id_len = self.current.task_id_len;
                    @memcpy(task_id_copy[0..task_id_len], self.current.task_id_buf[0..task_id_len]);
                    self.active = false;
                }
                if (self.fs.event_log) |el| {
                    el.logMaintenanceCompleted(task_id_copy[0..task_id_len], type_scrub, st_val.str(), dur_ms, rep.bytes_scrubbed, sum_str, err_msg);
                }
            },

            .balance => {
                const cb: ops.BalanceProgressCb = .{ .ctx = self, .func = onBalanceProgress };
                var rep: ops.BalanceReport = .{};
                var err_opt: ?anyerror = null;
                if (ops.balanceWithControl(self.fs, bal_opts, &self.cancel_flag, cb)) |r| {
                    rep = r;
                } else |e| {
                    err_opt = e;
                    self.lock.lockShared();
                    rep = self.partial_balance_rep;
                    self.lock.unlockShared();
                }

                const dur_ns = metrics_mod.elapsedNs(start_ns);
                const dur_ms = metrics_mod.nsToMsF64(dur_ns);
                var fin_buf: [32]u8 = undefined;
                const fin_str = metrics_mod.formatUtcIso8601(&fin_buf);

                _ = self.fs.metrics.maint_balance_runs.fetchAdd(1, .monotonic);
                _ = self.fs.metrics.maint_balance_duration_ns.fetchAdd(dur_ns, .monotonic);
                _ = self.fs.metrics.maint_balance_chunks_relocated.fetchAdd(rep.data_chunks_relocated + rep.meta_chunks_relocated, .monotonic);
                _ = self.fs.metrics.maint_balance_extents_moved.fetchAdd(rep.data_extents_moved, .monotonic);

                var st_val: StoredStatus.State = .completed;
                var err_msg: []const u8 = "";
                var err_code: []const u8 = "";
                if (err_opt) |err| {
                    if (err == fs_mod.FsError.MaintenanceCancelled) {
                        st_val = .cancelled;
                        err_code = "CANCELLED";
                        _ = self.fs.metrics.maint_cancelled_total.fetchAdd(1, .monotonic);
                    } else {
                        st_val = .failed;
                        err_code = "BALANCE_FAILED";
                        _ = self.fs.metrics.maint_failed_total.fetchAdd(1, .monotonic);
                    }
                    err_msg = @errorName(err);
                }

                var sum_buf: [256]u8 = undefined;
                const sum_str = std.fmt.bufPrint(&sum_buf, "balance: data_chunks={d} meta_chunks={d} data_extents_moved={d}", .{
                    rep.data_chunks_relocated,
                    rep.meta_chunks_relocated,
                    rep.data_extents_moved,
                }) catch "balance";

                var task_id_copy: [32]u8 = undefined;
                var task_id_len: usize = 0;
                {
                    self.lock.lockExclusive();
                    defer self.lock.unlockExclusive();
                    self.current.state = st_val;
                    StoredStatus.copyInto(&self.current.finished_at_buf, &self.current.finished_at_len, fin_str);
                    self.current.duration_ms = @intCast(dur_ns / 1_000_000);
                    if (st_val == .completed) {
                        self.current.chunks_left = 0;
                        self.current.progress_pct = 100;
                    }
                    StoredStatus.copyInto(&self.current.summary_buf, &self.current.summary_len, sum_str);
                    StoredStatus.copyInto(&self.current.error_buf, &self.current.error_len, err_msg);
                    StoredStatus.copyInto(&self.current.error_code_buf, &self.current.error_code_len, err_code);
                    self.current.balance.dataChunksRelocated = rep.data_chunks_relocated;
                    self.current.balance.metaChunksRelocated = rep.meta_chunks_relocated;
                    self.current.balance.extentsMoved = rep.data_extents_moved;
                    self.current.balance.chunksRemoved = rep.data_chunks_relocated + rep.meta_chunks_relocated;
                    self.balance_snap.running = false;
                    if (st_val == .completed) self.balance_snap.chunks_left = 0;
                    self.balance_snap.has_error = err_opt != null and err_opt.? != fs_mod.FsError.MaintenanceCancelled;
                    self.balance_snap.err = err_opt;
                    self.last_balance = self.current;
                    task_id_len = self.current.task_id_len;
                    @memcpy(task_id_copy[0..task_id_len], self.current.task_id_buf[0..task_id_len]);
                    self.active = false;
                }
                if (self.fs.event_log) |el| {
                    el.logMaintenanceCompleted(task_id_copy[0..task_id_len], type_balance, st_val.str(), dur_ms, 0, sum_str, err_msg);
                }
            },

            .discard => {
                const cb: ops.DiscardProgressCb = .{ .ctx = self, .func = onDiscardProgress };
                if (ops.discardWithControl(self.fs, &self.cancel_flag, cb)) |rep| {
                    self.finishDiscard(start_ns, rep, null);
                } else |err| {
                    self.lock.lockShared();
                    const partial = self.partial_discard_rep;
                    self.lock.unlockShared();
                    self.finishDiscard(start_ns, partial, err);
                }
            },

            .none => {},
        }
    }
};
