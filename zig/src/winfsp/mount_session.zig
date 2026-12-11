const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const vhdx = @import("../vhdx.zig");
const btrfs = @import("../btrfs/btrfs.zig");
const abi = @import("abi.zig");
const live_upgrade = @import("live_upgrade.zig");
const winfsp_host = if (builtin.os.tag == .windows) @import("host_windows.zig") else @import("winfsp.zig").host;

pub const Host = winfsp_host.Host;

/// Owns an opened Btrfs device set together with its mounted FS engine.
pub const OpenedVolume = struct {
    dev_set: blockdev.OpenedDeviceSet,
    fs: *btrfs.FS,

    pub fn openWithVhdx(
        allocator: std.mem.Allocator,
        io: std.Io,
        spec: []const u8,
        scan_dir: []const u8,
        read_only: bool,
        opts: btrfs.OpenOptions,
        vhdx_opts: vhdx.VhdxOpenOptions,
        part: u32,
    ) !OpenedVolume {
        var dev_set = try blockdev.OpenedDeviceSet.openSpecWithScanDirAndOptions(
            allocator,
            io,
            spec,
            scan_dir,
            read_only,
            vhdx_opts,
            part,
        );
        errdefer dev_set.close();
        var eff_opts = opts;
        if (eff_opts.vhdx_open_ns == 0) eff_opts.vhdx_open_ns = dev_set.open_duration_ns;
        const fs = try btrfs.FS.openMulti(allocator, dev_set.devices(), eff_opts);
        return .{ .dev_set = dev_set, .fs = fs };
    }

    pub fn close(self: *OpenedVolume) void {
        self.fs.close();
        self.dev_set.close();
    }
};

/// Owns a mounted WinFsp host, its active Btrfs volume/FS engine, configuration,
/// metrics snapshots, clean unmount sequencing, and Plan D live-upgrade handoff/rollback.
pub const MountSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    host: *Host,
    active_vol: ?OpenedVolume,
    engine_lock: blockdev.RwLock = .{},
    cfg: live_upgrade.LiveUpgradeMountConfig,
    eff_mp: []u8,
    event_log: ?*btrfs.metrics.BtrfsEventLog,
    effective_ro: bool,
    takeover_timings: ?live_upgrade.StandbyTakeoverTimings,
    metrics_gate_lock: blockdev.RwLock = .{},
    metrics_gate_cond: blockdev.CondVar = .{},
    metrics_paused: bool = false,
    metrics_writing: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        host: *Host,
        initial_vol: OpenedVolume,
        cfg: live_upgrade.LiveUpgradeMountConfig,
        event_log: ?*btrfs.metrics.BtrfsEventLog,
        effective_ro: bool,
        takeover_timings: ?live_upgrade.StandbyTakeoverTimings,
    ) !MountSession {
        const eff_mp = try host.effectiveMountPoint(allocator);
        return .{
            .allocator = allocator,
            .io = io,
            .host = host,
            .active_vol = initial_vol,
            .cfg = cfg,
            .eff_mp = eff_mp,
            .event_log = event_log,
            .effective_ro = effective_ro,
            .takeover_timings = takeover_timings,
        };
    }

    /// Always stops the WinFsp host before closing the underlying FS/devices so no callback
    /// can touch freed engine state, even on error unwind.
    pub fn deinit(self: *MountSession) void {
        if (!self.host.wasHandedOff()) {
            self.host.stop() catch {};
        }
        self.engine_lock.lockExclusive();
        if (self.active_vol) |*v| {
            v.close();
            self.active_vol = null;
        }
        self.engine_lock.unlockExclusive();
        self.host.deinit();
        self.allocator.free(self.eff_mp);
    }

    pub fn isReadOnlyEffective(self: *MountSession) bool {
        self.engine_lock.lockShared();
        defer self.engine_lock.unlockShared();
        return self.effective_ro or (if (self.active_vol) |*v| v.fs.isReadOnly() else true);
    }

    pub fn isReadOnlyForced(self: *MountSession) bool {
        self.engine_lock.lockShared();
        defer self.engine_lock.unlockShared();
        return if (self.active_vol) |*v| v.fs.isReadOnlyForced() else false;
    }

    pub fn writeMetricsSnapshot(self: *MountSession) void {
        if (self.cfg.metricsFile.len == 0) return;
        {
            self.metrics_gate_lock.lockExclusive();
            defer self.metrics_gate_lock.unlockExclusive();
            if (self.metrics_paused or self.metrics_writing) return;
            self.metrics_writing = true;
        }
        defer {
            self.metrics_gate_lock.lockExclusive();
            self.metrics_writing = false;
            self.metrics_gate_cond.broadcast();
            self.metrics_gate_lock.unlockExclusive();
        }
        self.engine_lock.lockShared();
        defer self.engine_lock.unlockShared();
        self.writeMetricsSnapshotLocked();
    }

    pub fn pauseMetricsWriter(self: *MountSession) void {
        self.metrics_gate_lock.lockExclusive();
        defer self.metrics_gate_lock.unlockExclusive();
        self.metrics_paused = true;
        while (self.metrics_writing) {
            self.metrics_gate_cond.wait(&self.metrics_gate_lock);
        }
    }

    pub fn resumeMetricsWriter(self: *MountSession) void {
        self.metrics_gate_lock.lockExclusive();
        self.metrics_paused = false;
        self.metrics_gate_cond.broadcast();
        self.metrics_gate_lock.unlockExclusive();
    }

    fn writeMetricsSnapshotLocked(self: *MountSession) void {
        if (self.cfg.metricsFile.len == 0) return;
        const v = &(self.active_vol orelse return);
        const eff_fit: u32 = if (comptime builtin.os.tag == .windows)
            self.host.effective_file_info_timeout_ms
        else
            btrfs.metrics.file_info_timeout_infinite;
        const cc_dirs: usize = if (comptime builtin.os.tag == .windows) self.host.case_cache_max_dirs else 1024;
        const cc_entries: usize = if (comptime builtin.os.tag == .windows) self.host.case_cache_max_entries else 262_144;
        const is_live: bool = if (comptime builtin.os.tag == .windows) self.host.liveUpgradeActive() else false;

        const vhdx_agg = v.dev_set.aggregateVhdxMetrics();
        const snap_in = v.fs.buildMetricsSnapshotInput(
            v.dev_set.open_duration_ns,
            if (vhdx_agg.devices > 0) vhdx_agg else null,
            &self.host.metrics,
            eff_fit,
            cc_dirs,
            cc_entries,
            is_live,
            self.cfg.enableStreams,
        );
        const json = btrfs.metrics.serializeMetricsSnapshotJson(self.allocator, snap_in) catch return;
        defer self.allocator.free(json);
        btrfs.metrics.writeFileAtomic(self.allocator, self.cfg.metricsFile, json) catch {};
    }

    pub fn logLifecycleStart(self: *MountSession, prev_pid: u32) void {
        const el = self.event_log orelse return;
        self.engine_lock.lockShared();
        defer self.engine_lock.unlockShared();
        const v = &(self.active_vol orelse return);

        const is_live = if (comptime builtin.os.tag == .windows) self.host.liveUpgradeActive() else false;
        const eff_fit: u32 = if (comptime builtin.os.tag == .windows)
            self.host.effective_file_info_timeout_ms
        else
            btrfs.metrics.file_info_timeout_infinite;

        const cfg_json = formatConfigSummaryJson(self.allocator, v.fs, eff_fit, is_live, self.host) catch "";
        defer if (cfg_json.len > 0) self.allocator.free(cfg_json);

        var ev_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer ev_buf.deinit();
        const ew = &ev_buf.writer;
        ew.writeAll("\"mount_point\":") catch {};
        btrfs.metrics.writeJsonEscaped(ew, self.eff_mp) catch {};
        ew.writeAll(",\"device_spec\":") catch {};
        btrfs.metrics.writeJsonEscaped(ew, self.cfg.deviceSpec) catch {};
        if (self.takeover_timings) |tt| {
            ew.print(
                ",\"old_pid\":{d},\"handles_transferred\":{d},\"payload_bytes\":{d},\"standby_recv_ms\":{d:.3},\"standby_decode_ms\":{d:.3},\"standby_vhdx_open_ms\":{d:.3},\"standby_fs_open_ms\":{d:.3},\"standby_import_handles_ms\":{d:.3},\"standby_start_threads_ms\":{d:.3}",
                .{ prev_pid, tt.handlesTransferred, tt.payloadBytes, tt.standbyRecvMs, tt.standbyDecodeMs, tt.standbyVhdxOpenMs, tt.standbyFsOpenMs, tt.standbyImportHandlesMs, tt.standbyStartThreadsMs },
            ) catch {};
            if (cfg_json.len > 0) {
                ew.writeByte(',') catch {};
                ew.writeAll(cfg_json) catch {};
            }
            el.writeEventRawFields("takeover_completed", ev_buf.written());
        } else {
            const m = &v.fs.metrics;
            ew.print(
                ",\"read_only\":{},\"vhdx_open_us\":{d},\"chunk_tree_load_us\":{d},\"root_tree_load_us\":{d}",
                .{
                    self.effective_ro,
                    btrfs.metrics.nsToUs(m.vhdx_open_ns.load(.monotonic)),
                    btrfs.metrics.nsToUs(m.chunk_tree_load_ns.load(.monotonic)),
                    btrfs.metrics.nsToUs(m.root_tree_load_ns.load(.monotonic)),
                },
            ) catch {};
            if (cfg_json.len > 0) {
                ew.writeByte(',') catch {};
                ew.writeAll(cfg_json) catch {};
            }
            el.writeEventRawFields("mount_started", ev_buf.written());
        }
    }

    /// Stops the WinFsp host (when not handed off), flushes & syncs dirty data to disk,
    /// writes final metrics & event log, and surfaces any flush/sync durability failure.
    pub fn unmountCleanly(self: *MountSession) !void {
        if (self.host.wasHandedOff()) return;
        var unmount_err: ?anyerror = null;
        self.host.stop() catch |err| {
            unmount_err = err;
        };

        self.engine_lock.lockExclusive();
        if (self.active_vol) |*v| {
            v.fs.flushAndSyncForClose() catch |err| {
                if (unmount_err == null) unmount_err = err;
            };
            self.writeMetricsSnapshotLocked();
            if (self.event_log) |el| {
                var eb: std.Io.Writer.Allocating = .init(self.allocator);
                defer eb.deinit();
                const ew = &eb.writer;
                ew.writeAll("\"mount_point\":") catch {};
                btrfs.metrics.writeJsonEscaped(ew, self.eff_mp) catch {};
                ew.print(",\"generation\":{d},\"commits_total\":{d}", .{
                    v.fs.superblock().generation,
                    v.fs.metrics.commits_total.load(.monotonic),
                }) catch {};
                if (unmount_err) |ue| {
                    ew.writeAll(",\"flush_error\":") catch {};
                    btrfs.metrics.writeJsonEscaped(ew, @errorName(ue)) catch {};
                }
                el.writeEventRawFields("unmount_completed", eb.written());
            }
        }
        self.engine_lock.unlockExclusive();

        if (unmount_err) |ue| return ue;
    }

    pub fn buildStatusResponse(self: *const MountSession) live_upgrade.LiveUpgradeStatusResponse {
        if (comptime builtin.os.tag != .windows) return .{};
        return .{
            .pid = btrfs.metrics.currentProcessId(),
            .mountPoint = self.eff_mp,
            .controlPipe = self.cfg.controlPipe,
            .liveUpgradeActive = self.host.liveUpgradeActive(),
            .fallbackReason = self.host.live_upgrade_fallback_reason,
            .openHandles = self.host.openHandleCount(),
            .winFspServiceVersion = self.host.api.service_version,
            .deviceSpec = self.cfg.deviceSpec,
            .postSbSync = self.cfg.effectivePostSbSync().name(),
            .adsLayout = self.cfg.effectiveAdsLayout().name(),
            .lastTakeover = self.takeover_timings,
        };
    }

    pub fn handleMaintenanceControlCommandAlloc(self: *MountSession, cmd: []const u8, arg: []const u8) !?[]u8 {
        self.engine_lock.lockShared();
        defer self.engine_lock.unlockShared();
        const fs_opt: ?*btrfs.FS = if (self.active_vol) |*v| v.fs else null;
        return live_upgrade.handleMaintenanceControlCommandAlloc(self.allocator, fs_opt, cmd, arg);
    }

    pub fn handleCaseSensitiveControlCommandAlloc(self: *MountSession, cmd: []const u8, arg: []const u8) !?[]u8 {
        if (!std.mem.eql(u8, cmd, "CASE_GET") and !std.mem.eql(u8, cmd, "CASE_SET")) return null;
        if (comptime builtin.os.tag != .windows) {
            return try self.allocator.dupe(u8, "ERR\tunsupported platform");
        }
        const Req = struct {
            path: []const u8 = "/",
            enable: bool = false,
        };
        const Resp = struct {
            path: []const u8,
            caseSensitive: bool,
            volumeCaseSensitive: bool,
        };
        var parsed = live_upgrade.parseJsonAlloc(Req, self.allocator, arg) catch |err| {
            return try std.fmt.allocPrint(self.allocator, "ERR\tinvalid request JSON: {s}", .{@errorName(err)});
        };
        defer parsed.deinit();
        const raw_target = std.mem.trim(u8, parsed.value.path, " \t\r\n");
        const norm_path = try abi.winPathToBtrfs(self.allocator, if (raw_target.len == 0) "/" else raw_target);
        defer self.allocator.free(norm_path);

        self.engine_lock.lockShared();
        defer self.engine_lock.unlockShared();
        if (self.active_vol == null) {
            return try self.allocator.dupe(u8, "ERR\tmount host is not active");
        }

        if (std.mem.eql(u8, cmd, "CASE_SET")) {
            self.host.setDirCaseSensitiveByPath(self.allocator, norm_path, parsed.value.enable) catch |err| {
                return try std.fmt.allocPrint(self.allocator, "ERR\t{s}", .{@errorName(err)});
            };
        }
        const cs = self.host.getDirCaseSensitiveByPath(self.allocator, norm_path) catch |err| {
            return try std.fmt.allocPrint(self.allocator, "ERR\t{s}", .{@errorName(err)});
        };
        const body = try live_upgrade.serializeJsonAlloc(self.allocator, Resp{
            .path = norm_path,
            .caseSensitive = cs,
            .volumeCaseSensitive = self.host.case_sensitive,
        });
        defer self.allocator.free(body);
        return try std.fmt.allocPrint(self.allocator, "OK\t{s}", .{body});
    }

    pub fn executeHandoff(self: *MountSession, req_json: []const u8) live_upgrade.LiveUpgradeHandoffResponse {
        if (comptime builtin.os.tag != .windows) return .{};
        const lu = live_upgrade;
        const total_t0 = btrfs.metrics.monotonicNs();
        var resp: lu.LiveUpgradeHandoffResponse = .{
            .oldPid = btrfs.metrics.currentProcessId(),
            .hasDetailedTimings = true,
        };
        if (!self.host.liveUpgradeActive()) {
            resp.@"error" = self.allocator.dupe(u8, "live upgrade not active") catch "";
            return resp;
        }
        {
            self.engine_lock.lockShared();
            const busy = if (self.active_vol) |*v| v.fs.hasActiveMaintenance() else false;
            self.engine_lock.unlockShared();
            if (busy) {
                resp.@"error" = self.allocator.dupe(u8, "live upgrade rejected: online maintenance task is currently running on this volume") catch "";
                return resp;
            }
        }

        var req_parsed = lu.parseJsonAlloc(lu.LiveUpgradeHandoffRequest, self.allocator, req_json) catch |err| {
            resp.@"error" = std.fmt.allocPrint(self.allocator, "invalid handoff request: {s}", .{@errorName(err)}) catch "";
            return resp;
        };
        defer req_parsed.deinit();
        const req = req_parsed.value;

        // Acquire a waitable SYNCHRONIZE handle to the exact standby process BEFORE draining or closing
        // the active volume, so ambiguous-reply rollback never mistakes OpenProcess failure for process exit!
        const standby_wait_handle = lu.openProcessWaitHandle(req.targetPid) orelse {
            resp.@"error" = std.fmt.allocPrint(self.allocator, "unable to open standby pid={d} for exit synchronization", .{req.targetPid}) catch "";
            return resp;
        };
        defer lu.closeProcessWaitHandle(standby_wait_handle);

        // Pause background metrics writer BEFORE acquiring engine_lock / entering the drain freeze window
        // so zero metrics.json disk I/O runs during live handoff (resumed only on rollback).
        self.pauseMetricsWriter();

        self.engine_lock.lockExclusive();
        defer self.engine_lock.unlockExclusive();

        // 1. Drain custom OVERLAPPED threads WITHOUT FspFsctlStop0/Stop.
        const drain_t0 = btrfs.metrics.monotonicNs();
        self.host.drainForLiveHandoff() catch |err| {
            self.resumeMetricsWriter();
            resp.@"error" = std.fmt.allocPrint(self.allocator, "drain failed: {s}", .{@errorName(err)}) catch "";
            return resp;
        };
        resp.drainMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(drain_t0));

        // Re-check maintenance AFTER dispatcher drain (eliminates TOCTOU window where a WinFsp IOCTL
        // spawned a maintenance worker before drainForLiveHandoff completed).
        if (self.active_vol) |*v| {
            if (v.fs.hasActiveMaintenance()) {
                if (self.host.resumeAfterHandoffRollback(v.fs, v.dev_set.devices()[0])) {
                    resp.rolledBack = true;
                    self.resumeMetricsWriter();
                } else |_| {
                    resp.rolledBack = false;
                }
                resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
                resp.@"error" = self.allocator.dupe(u8, "live upgrade rejected: online maintenance task started during handoff drain") catch "";
                return resp;
            }
        }

        // 2. Strictly flush & sync dirty writeback + staged metadata BEFORE closing FS/VHDX.
        const fc_t0 = btrfs.metrics.monotonicNs();
        if (self.active_vol) |*v| {
            v.fs.flushAndSyncForClose() catch |err| {
                resp.flushCloseMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(fc_t0));
                const forced_ro = v.fs.isReadOnlyForced();
                if (self.host.resumeAfterHandoffRollback(v.fs, v.dev_set.devices()[0])) {
                    resp.rolledBack = !forced_ro;
                    self.resumeMetricsWriter();
                } else |_| {
                    resp.rolledBack = false;
                }
                resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
                resp.@"error" = std.fmt.allocPrint(self.allocator, "pre-handoff flush/sync failed (forced_ro={}): {s}", .{
                    forced_ro, @errorName(err),
                }) catch "";
                self.logRollbackEvent(resp.@"error", resp.rolledBack, resp.totalMs);
                return resp;
            };
            self.host.detachEngineForHandoff();
            v.close();
            self.active_vol = null;
        }
        resp.flushCloseMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(fc_t0));

        // 3. Export handles & duplicate kernel VolumeHandle + MountHandle into target standby PID.
        const exp_t0 = btrfs.metrics.monotonicNs();
        const exported = self.host.exportOpenHandlesAlloc(self.allocator) catch |err| {
            return self.rollbackAndReturn(&resp, total_t0, "export handles failed", @errorName(err));
        };
        defer Host.freeExportedHandles(self.allocator, exported.handles);
        const dup_handles = self.host.duplicateKernelHandlesToProcess(req.targetPid) catch |err| {
            return self.rollbackAndReturn(&resp, total_t0, "DuplicateHandle failed", @errorName(err));
        };
        const vol_name = self.host.kernelVolumeNameAlloc(self.allocator) catch "";
        defer if (vol_name.len > 0) self.allocator.free(vol_name);
        const vol_label = self.host.currentVolumeLabelAlloc(self.allocator) catch "";
        defer if (vol_label.len > 0) self.allocator.free(vol_label);
        resp.exportHandlesMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(exp_t0));
        resp.handlesTransferred = exported.handles.len;

        // 4. Serialize handoff payload.
        const ser_t0 = btrfs.metrics.monotonicNs();
        const merged_cfg = self.cfg.applyOverrides(req, self.eff_mp);
        const payload: lu.LiveUpgradeHandoffPayload = .{
            .protocolVersion = lu.current_protocol_version,
            .oldPid = btrfs.metrics.currentProcessId(),
            .volumeHandle = dup_handles.volume_handle,
            .mountHandle = dup_handles.mount_handle,
            .volumeName = vol_name,
            .mountPoint = self.eff_mp,
            .volumeLabel = if (req.overrideVolumeName) |ov| (if (ov.len > 0) ov else vol_label) else vol_label,
            .nextHandleId = exported.next_handle_id,
            .handles = exported.handles,
            .config = merged_cfg,
            .simulateTakeoverFailure = req.simulateFailure,
            .requestDetailedTiming = true,
        };
        const payload_json = lu.serializeJsonAlloc(self.allocator, payload) catch |err| {
            return self.rollbackAndReturn(&resp, total_t0, "serialize payload failed", @errorName(err));
        };
        defer self.allocator.free(payload_json);
        resp.serializeMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(ser_t0));
        resp.payloadBytes = lu.takeover_prefix.len + payload_json.len;

        // 5. Connect to standby takeover pipe, send TAKEOVER frame, await confirmation.
        const take_t0 = btrfs.metrics.monotonicNs();
        const cli = lu.connectPipeClient(self.allocator, req.takeoverPipe, 10000) catch |err| {
            return self.rollbackAndReturn(&resp, total_t0, "connect takeover pipe failed", @errorName(err));
        };
        defer lu.closePipe(cli);

        const send_t0 = btrfs.metrics.monotonicNs();
        lu.writeFrameParts(cli, lu.takeover_prefix, payload_json) catch |err| {
            return self.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, standby_wait_handle, "send takeover frame failed", @errorName(err));
        };
        resp.pipeSendMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(send_t0));

        const reply_opt = lu.readFrameAlloc(self.allocator, cli) catch |err| {
            return self.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, standby_wait_handle, "read takeover reply failed", @errorName(err));
        };
        resp.takeoverMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(take_t0));

        const reply = reply_opt orelse {
            return self.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, standby_wait_handle, "standby closed pipe without reply", "eof");
        };
        defer self.allocator.free(reply);

        if (!std.mem.startsWith(u8, reply, "OK\t")) {
            const reason = if (std.mem.startsWith(u8, reply, "ERR\t")) reply[4..] else reply;
            return self.confirmStandbyDeadAndRollback(&resp, total_t0, req.targetPid, standby_wait_handle, "standby rejected takeover", reason);
        }

        const rest_ok = reply[3..];
        if (std.mem.indexOfScalar(u8, rest_ok, '\t')) |tp| {
            resp.newPid = std.fmt.parseInt(u32, rest_ok[0..tp], 10) catch req.targetPid;
            if (lu.parseJsonAlloc(lu.StandbyTakeoverTimings, self.allocator, rest_ok[tp + 1 ..])) |st_p| {
                defer st_p.deinit();
                resp.standbyRecvMs = st_p.value.standbyRecvMs;
                resp.standbyDecodeMs = st_p.value.standbyDecodeMs;
                resp.standbyVhdxOpenMs = st_p.value.standbyVhdxOpenMs;
                resp.standbyFsOpenMs = st_p.value.standbyFsOpenMs;
                resp.standbyImportHandlesMs = st_p.value.standbyImportHandlesMs;
                resp.standbyStartThreadsMs = st_p.value.standbyStartThreadsMs;
            } else |_| {}
        } else {
            resp.newPid = std.fmt.parseInt(u32, rest_ok, 10) catch req.targetPid;
        }

        // 6. Standby confirmed active: detach locally (keeps kernel volume alive in standby).
        const det_t0 = btrfs.metrics.monotonicNs();
        self.host.completeHandoffAndDetach();
        resp.detachMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(det_t0));
        resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
        resp.succeeded = true;

        if (self.event_log) |el| {
            var eb: std.Io.Writer.Allocating = .init(self.allocator);
            defer eb.deinit();
            const ew = &eb.writer;
            ew.print(
                "\"old_pid\":{d},\"new_pid\":{d},\"handles_transferred\":{d},\"drain_ms\":{d:.3},\"flush_close_ms\":{d:.3},\"takeover_ms\":{d:.3},\"detach_ms\":{d:.3},\"total_ms\":{d:.3}",
                .{ resp.oldPid, resp.newPid, resp.handlesTransferred, resp.drainMs, resp.flushCloseMs, resp.takeoverMs, resp.detachMs, resp.totalMs },
            ) catch {};
            el.writeEventRawFields("live_upgrade_handoff", eb.written());
        }
        return resp;
    }

    fn confirmStandbyDeadAndRollback(
        self: *MountSession,
        resp: *live_upgrade.LiveUpgradeHandoffResponse,
        total_t0: u64,
        standby_pid: u32,
        standby_wait_handle: live_upgrade.ProcessWaitHandle,
        prefix: []const u8,
        detail: []const u8,
    ) live_upgrade.LiveUpgradeHandoffResponse {
        if (!live_upgrade.waitForHandleExitMs(standby_wait_handle, 3000)) {
            self.host.completeHandoffAndDetach();
            resp.rolledBack = false;
            resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
            resp.@"error" = std.fmt.allocPrint(self.allocator, "{s}: {s} (standby pid={d} still alive; refusing dual-dispatcher rollback)", .{
                prefix, detail, standby_pid,
            }) catch "";
            self.logRollbackEvent(resp.@"error", false, resp.totalMs);
            return resp.*;
        }
        return self.rollbackAndReturn(resp, total_t0, prefix, detail);
    }

    fn rollbackAndReturn(
        self: *MountSession,
        resp: *live_upgrade.LiveUpgradeHandoffResponse,
        total_t0: u64,
        prefix: []const u8,
        detail: []const u8,
    ) live_upgrade.LiveUpgradeHandoffResponse {
        const open_opts = self.cfg.buildOpenOptions(self.event_log, 0);
        const open_ro = self.cfg.readOnly or (self.cfg.degraded and !self.cfg.degradedRw);
        var rollback_detail: ?[]const u8 = null;
        if (OpenedVolume.openWithVhdx(
            self.allocator,
            self.io,
            self.cfg.deviceSpec,
            self.cfg.scanDirStr(),
            open_ro,
            open_opts,
            .{ .enable_log_journal = self.cfg.vhdxLog and !open_ro },
            self.cfg.part,
        )) |reopened| {
            var reopened_vol = reopened;
            if (self.cfg.subvol.len > 0) {
                _ = reopened_vol.fs.setMountSubvol(self.cfg.subvol) catch {};
            }
            if (self.host.resumeAfterHandoffRollback(reopened_vol.fs, reopened_vol.dev_set.devices()[0])) {
                self.active_vol = reopened_vol;
                resp.rolledBack = true;
                self.resumeMetricsWriter();
            } else |res_err| {
                self.host.detachEngineForHandoff();
                reopened_vol.close();
                resp.rolledBack = false;
                rollback_detail = @errorName(res_err);
            }
        } else |open_err| {
            resp.rolledBack = false;
            rollback_detail = @errorName(open_err);
        }

        resp.totalMs = btrfs.metrics.nsToMsF64(btrfs.metrics.elapsedNs(total_t0));
        resp.@"error" = if (rollback_detail) |rb_err|
            std.fmt.allocPrint(self.allocator, "{s}: {s} (rollback failed: {s})", .{ prefix, detail, rb_err }) catch ""
        else
            std.fmt.allocPrint(self.allocator, "{s}: {s}", .{ prefix, detail }) catch "";
        self.logRollbackEvent(resp.@"error", resp.rolledBack, resp.totalMs);
        return resp.*;
    }

    fn logRollbackEvent(self: *const MountSession, reason: []const u8, rolled_back: bool, total_ms: f64) void {
        const el = self.event_log orelse return;
        var eb: std.Io.Writer.Allocating = .init(self.allocator);
        defer eb.deinit();
        const ew = &eb.writer;
        ew.writeAll("\"reason\":") catch {};
        btrfs.metrics.writeJsonEscaped(ew, reason) catch {};
        ew.print(",\"rolled_back\":{},\"total_ms\":{d:.3}", .{ rolled_back, total_ms }) catch {};
        el.writeEventRawFields("live_upgrade_rollback", eb.written());
    }
};

fn formatConfigSummaryJson(
    allocator: std.mem.Allocator,
    fs: *btrfs.FS,
    file_info_timeout_ms: u32,
    live_upgrade_active: bool,
    host_ptr: anytype,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    const sb = fs.superblock();
    const dirty_mb = @as(f64, @floatFromInt(fs.dirty_threshold_bytes)) / (1024.0 * 1024.0);
    const bp_mb = @as(f64, @floatFromInt(fs.dirty_backpressure_bytes)) / (1024.0 * 1024.0);
    const flush_ms: i64 = if (fs.writeback_enabled and fs.flush_interval_ms > 0) @intCast(fs.flush_interval_ms) else -1;
    try w.writeAll("\"profile\":");
    try btrfs.metrics.writeJsonEscaped(w, fs.profile.name());
    try w.writeAll(",\"post_sb_sync\":");
    try btrfs.metrics.writeJsonEscaped(w, fs.post_sb_sync.name());
    try w.writeAll(",\"compression\":");
    try btrfs.metrics.writeJsonEscaped(w, btrfs.compress.compressAlgoName(fs.default_compress));
    try w.writeAll(",\"csum\":");
    try btrfs.metrics.writeJsonEscaped(w, btrfs.csum.csumTypeName(sb.csum_type));
    try w.print(
        ",\"dirty_mb\":{d:.2},\"backpressure_mb\":{d:.2},\"flush_interval_ms\":{d},\"node_cache_capacity\":{d},\"file_info_timeout_ms\":",
        .{ dirty_mb, bp_mb, flush_ms, fs.node_cache.capacity() },
    );
    if (file_info_timeout_ms == btrfs.metrics.file_info_timeout_infinite) {
        try w.writeAll("\"infinite\"");
    } else {
        try w.print("{d}", .{file_info_timeout_ms});
    }
    try w.writeAll(",\"ads_layout\":");
    try btrfs.metrics.writeJsonEscaped(w, fs.ads_layout.name());
    try w.print(",\"live_upgrade_active\":{}", .{live_upgrade_active});
    if (comptime builtin.os.tag == .windows) {
        if (host_ptr.uid_map) |um| {
            try w.print(
                ",\"uid_map_enabled\":true,\"uid_map_file_configured\":{},\"uid_map_users\":{d},\"uid_map_groups\":{d},\"default_uid\":{d},\"default_gid\":{d}",
                .{ um.file_configured, um.userCount(), um.groupCount(), um.default_uid, um.default_gid },
            );
        } else {
            try w.writeAll(",\"uid_map_enabled\":false,\"uid_map_file_configured\":false,\"uid_map_users\":0,\"uid_map_groups\":0");
        }
    } else {
        try w.writeAll(",\"uid_map_enabled\":false,\"uid_map_file_configured\":false,\"uid_map_users\":0,\"uid_map_groups\":0");
    }
    return out.toOwnedSlice();
}

test "MountSession pauseMetricsWriter waits for in-flight write and blocks snapshots until resumed" {
    var dummy_session: MountSession = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .host = undefined,
        .active_vol = null,
        .cfg = .{ .metricsFile = "unused.json" },
        .eff_mp = &.{},
        .event_log = null,
        .effective_ro = false,
        .takeover_timings = null,
    };

    // Simulate an in-flight metrics write: pauseMetricsWriter MUST wait on condvar until metrics_writing clears!
    {
        dummy_session.metrics_gate_lock.lockExclusive();
        dummy_session.metrics_writing = true;
        dummy_session.metrics_gate_lock.unlockExclusive();
    }
    const PauseWaiter = struct {
        sess: *MountSession,
        done: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *@This()) void {
            ctx.sess.pauseMetricsWriter();
            ctx.done.store(true, .release);
        }
    };
    var pw: PauseWaiter = .{ .sess = &dummy_session };
    const th = try std.Thread.spawn(.{}, PauseWaiter.run, .{&pw});
    var joined = false;
    defer if (!joined) {
        dummy_session.metrics_gate_lock.lockExclusive();
        dummy_session.metrics_writing = false;
        dummy_session.metrics_gate_cond.broadcast();
        dummy_session.metrics_gate_lock.unlockExclusive();
        th.join();
    };

    std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    {
        dummy_session.metrics_gate_lock.lockExclusive();
        defer dummy_session.metrics_gate_lock.unlockExclusive();
        try std.testing.expect(dummy_session.metrics_paused);
    }
    try std.testing.expect(!pw.done.load(.acquire));

    // Releasing metrics_writing signals condvar and allows pauseMetricsWriter to finish immediately.
    {
        dummy_session.metrics_gate_lock.lockExclusive();
        dummy_session.metrics_writing = false;
        dummy_session.metrics_gate_cond.broadcast();
        dummy_session.metrics_gate_lock.unlockExclusive();
    }
    th.join();
    joined = true;
    try std.testing.expect(pw.done.load(.acquire));

    // While paused, writeMetricsSnapshot() MUST short-circuit before touching host/engine_lock!
    dummy_session.writeMetricsSnapshot();
    {
        dummy_session.metrics_gate_lock.lockExclusive();
        defer dummy_session.metrics_gate_lock.unlockExclusive();
        try std.testing.expect(dummy_session.metrics_paused);
    }

    // resumeMetricsWriter() clears the pause gate (rollback path).
    dummy_session.resumeMetricsWriter();
    {
        dummy_session.metrics_gate_lock.lockExclusive();
        defer dummy_session.metrics_gate_lock.unlockExclusive();
        try std.testing.expect(!dummy_session.metrics_paused);
    }
}

