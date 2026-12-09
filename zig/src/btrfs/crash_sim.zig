const std = @import("std");
const blockdev = @import("../blockdev.zig");
const check = @import("check.zig");

/// Reusable, thread-safe crash-simulation block device for systematic durability & recovery testing.
///
/// Models the real storage boundary between:
/// - `volatile_buf`: OS page cache / drive volatile write cache (target of `readAt`/`writeAt`), and
/// - `durable_buf`: non-volatile media updated ONLY when `sync()` succeeds!
///
/// Supports:
/// - `simulatePowerLoss()`: discards all unsynced writes (`volatile_buf = durable_buf`) to model sudden power loss.
/// - `discard()` zeroing with `discard_persists_immediately = true` (models real SSD/VHDX UNMAP that immediately
///   zeroes discarded sectors on durable media, instantly exposing any bug that TRIMs live or pinned extents!).
/// - Deterministic barrier fault injection (`fail_sync_on_call`, `fail_sync_always`, `fail_write_after`).
/// - Zero-invasion crash-consistency snapshots (`verifyDurableImage`) at any point in a workload.
pub const CrashSimDevice = struct {
    allocator: std.mem.Allocator,
    lock: blockdev.RwLock = .{},
    volatile_buf: []u8,
    durable_buf: []u8,
    sector_size: usize = 512,
    read_only: bool = false,

    /// When true (default), `discard()` zeroes BOTH volatile and durable media immediately (worst-case SSD/VHDX UNMAP).
    discard_persists_immediately: bool = true,

    // Counters & fault-injection knobs (atomic for lock-free inspection)
    sync_calls: std.atomic.Value(u64) = .init(0),
    sync_successes: std.atomic.Value(u64) = .init(0),
    write_calls: std.atomic.Value(u64) = .init(0),
    discard_calls: std.atomic.Value(u64) = .init(0),
    discarded_bytes: std.atomic.Value(u64) = .init(0),

    fail_sync_always: std.atomic.Value(bool) = .init(false),
    /// 1-based sync call index to fail once (`0` = disabled).
    fail_sync_on_call: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, size_bytes: usize, sector_size: usize) !*CrashSimDevice {
        const vol = try allocator.alloc(u8, size_bytes);
        errdefer allocator.free(vol);
        const dur = try allocator.alloc(u8, size_bytes);
        errdefer allocator.free(dur);
        @memset(vol, 0);
        @memset(dur, 0);

        const self = try allocator.create(CrashSimDevice);
        self.* = .{
            .allocator = allocator,
            .volatile_buf = vol,
            .durable_buf = dur,
            .sector_size = if (sector_size == 0) 512 else sector_size,
        };
        return self;
    }

    pub fn deinit(self: *CrashSimDevice) void {
        const alloc = self.allocator;
        alloc.free(self.volatile_buf);
        alloc.free(self.durable_buf);
        alloc.destroy(self);
    }

    pub fn device(self: *CrashSimDevice) blockdev.Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Commits current volatile image to durable media directly (test setup helper, e.g., right after mkfs).
    pub fn markCurrentDurable(self: *CrashSimDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        @memcpy(self.durable_buf, self.volatile_buf);
    }

    /// Simulates sudden machine power loss: ALL unsynced volatile writes are lost (`volatile = durable`).
    pub fn simulatePowerLoss(self: *CrashSimDevice) void {
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        @memcpy(self.volatile_buf, self.durable_buf);
    }

    /// Returns true if volatile buffer currently diverges from durable media (unsynced writes pending).
    pub fn hasUnsyncedWrites(self: *CrashSimDevice) bool {
        self.lock.lockShared();
        defer self.lock.unlockShared();
        return !std.mem.eql(u8, self.volatile_buf, self.durable_buf);
    }

    /// Resets telemetry counters & clears fault injectors without modifying disk contents.
    pub fn resetCounters(self: *CrashSimDevice) void {
        self.sync_calls.store(0, .release);
        self.sync_successes.store(0, .release);
        self.write_calls.store(0, .release);
        self.discard_calls.store(0, .release);
        self.discarded_bytes.store(0, .release);
        self.fail_sync_always.store(false, .release);
        self.fail_sync_on_call.store(0, .release);
    }

    /// Snapshots `durable_buf` (exact post-power-loss media state) and runs full offline `checkVolume`.
    pub fn verifyDurableImage(self: *CrashSimDevice, allocator: std.mem.Allocator, check_data: bool) !check.CheckReport {
        const copy = try allocator.alloc(u8, self.durable_buf.len);
        defer allocator.free(copy);
        {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            @memcpy(copy, self.durable_buf);
        }
        var mem = blockdev.MemoryDevice.init(copy, self.sector_size, true);
        return check.checkVolume(allocator, &.{mem.device()}, .{ .check_data = check_data });
    }

    fn readAtImpl(ctx: *anyopaque, buf: []u8, off: u64) blockdev.Error!usize {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        self.lock.lockShared();
        defer self.lock.unlockShared();
        if (off > self.volatile_buf.len or buf.len > self.volatile_buf.len - off) {
            return blockdev.Error.OutOfBounds;
        }
        @memcpy(buf, self.volatile_buf[@intCast(off)..@intCast(off + buf.len)]);
        return buf.len;
    }

    fn writeAtImpl(ctx: *anyopaque, data: []const u8, off: u64) blockdev.Error!usize {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (off > self.volatile_buf.len or data.len > self.volatile_buf.len - off) {
            return blockdev.Error.OutOfBounds;
        }
        @memcpy(self.volatile_buf[@intCast(off)..@intCast(off + data.len)], data);
        _ = self.write_calls.fetchAdd(1, .monotonic);
        return data.len;
    }

    fn discardImpl(ctx: *anyopaque, off: u64, len: u64) blockdev.Error!void {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        if (self.read_only) return blockdev.Error.ReadOnly;
        if (len == 0) return;
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        if (off > self.volatile_buf.len or len > self.volatile_buf.len - off) {
            return blockdev.Error.OutOfBounds;
        }
        const s: usize = @intCast(off);
        const e: usize = @intCast(off + len);
        @memset(self.volatile_buf[s..e], 0);
        if (self.discard_persists_immediately) {
            @memset(self.durable_buf[s..e], 0);
        }
        _ = self.discard_calls.fetchAdd(1, .monotonic);
        _ = self.discarded_bytes.fetchAdd(len, .monotonic);
    }

    fn sizeImpl(ctx: *anyopaque) u64 {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        return self.volatile_buf.len;
    }

    fn sectorSizeImpl(ctx: *anyopaque) usize {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        return self.sector_size;
    }

    fn readOnlyImpl(ctx: *anyopaque) bool {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        return self.read_only;
    }

    fn syncImpl(ctx: *anyopaque) blockdev.Error!void {
        const self: *CrashSimDevice = @ptrCast(@alignCast(ctx));
        const call_idx = self.sync_calls.fetchAdd(1, .acq_rel) + 1;
        if (self.fail_sync_always.load(.acquire)) {
            return blockdev.Error.IoFailed;
        }
        const target_fail = self.fail_sync_on_call.load(.acquire);
        if (target_fail != 0 and call_idx == target_fail) {
            return blockdev.Error.IoFailed;
        }
        self.lock.lockExclusive();
        defer self.lock.unlockExclusive();
        @memcpy(self.durable_buf, self.volatile_buf);
        _ = self.sync_successes.fetchAdd(1, .monotonic);
    }

    fn closeImpl(_: *anyopaque) void {}

    const vtable: blockdev.Device.VTable = .{
        .readAt = readAtImpl,
        .writeAt = writeAtImpl,
        .discard = discardImpl,
        .size = sizeImpl,
        .sectorSize = sectorSizeImpl,
        .readOnly = readOnlyImpl,
        .sync = syncImpl,
        .close = closeImpl,
    };
};

test "CrashSimDevice: volatile vs durable separation, power-loss rollback, immediate zeroing TRIM, and fault injection" {
    const alloc = std.testing.allocator;
    var sim = try CrashSimDevice.init(alloc, 64 * 1024, 512);
    defer sim.deinit();
    const dev = sim.device();

    // Unsynced write is visible to reads, then evaporated on power loss.
    _ = try dev.writeAt("VOLATILE", 4096);
    try std.testing.expect(sim.hasUnsyncedWrites());
    var rbuf: [8]u8 = undefined;
    _ = try dev.readAt(&rbuf, 4096);
    try std.testing.expectEqualStrings("VOLATILE", &rbuf);

    const zero8: [8]u8 = @splat(0);
    sim.simulatePowerLoss();
    _ = try dev.readAt(&rbuf, 4096);
    try std.testing.expectEqualSlices(u8, &zero8, &rbuf);

    // Synced write survives power loss; sync fault injection rejects barrier without promoting volatile data.
    _ = try dev.writeAt("DURABLE!", 4096);
    try dev.sync();
    try std.testing.expect(!sim.hasUnsyncedWrites());

    sim.fail_sync_on_call.store(2, .release);
    _ = try dev.writeAt("UNSYNCED", 4096);
    try std.testing.expectError(blockdev.Error.IoFailed, dev.sync());
    sim.simulatePowerLoss();
    _ = try dev.readAt(&rbuf, 4096);
    try std.testing.expectEqualStrings("DURABLE!", &rbuf);

    // Immediate zeroing TRIM wipes both volatile & durable buffers.
    try dev.discard(4096, 8);
    sim.simulatePowerLoss();
    _ = try dev.readAt(&rbuf, 4096);
    try std.testing.expectEqualSlices(u8, &zero8, &rbuf);
}
