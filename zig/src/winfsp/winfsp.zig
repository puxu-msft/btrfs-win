const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const btrfs = @import("../btrfs/btrfs.zig");

pub const abi = @import("abi.zig");
pub const dir_case_cache = @import("dir_case_cache.zig");
pub const live_upgrade = @import("live_upgrade.zig");
pub const mount_session = @import("mount_session.zig");

const StubHost = struct {
    pub const MountOptions = struct {
        mount_point: []const u8 = "",
        unc_prefix: []const u8 = "",
        volume_name: []const u8 = "",
        read_only: bool = false,
        writeback: bool = true,
        sync_mode: bool = false,
        discard: bool = false,
        compress: u8 = btrfs.constants.compress_none,
        flush_interval_ms: u64 = 5000,
        hide_dot_files: bool = false,
        case_sensitive: bool = false,
        enable_streams: bool = true,
        enable_acl: bool = false,
        debug_log: bool = false,
        file_info_timeout_ms: ?u32 = null,
        dir_case_cache_max_dirs: usize = dir_case_cache.DirCaseCache.default_max_dirs,
        dir_case_cache_max_entries: usize = dir_case_cache.DirCaseCache.default_max_total_entries,
        enable_live_upgrade: bool = true,
    };

    pub const Host = struct {
        metrics: btrfs.metrics.WinFspMetrics = .{},
        pub fn mount(_: std.mem.Allocator, _: *btrfs.FS, _: blockdev.Device, _: StubHost.MountOptions) !*@This() {
            return error.UnsupportedPlatform;
        }
        pub fn deinit(_: *@This()) void {}
        pub fn effectiveMountPoint(_: *@This(), allocator: std.mem.Allocator) ![]u8 {
            return allocator.dupe(u8, "");
        }
        pub fn isStopped(_: *@This()) bool {
            return true;
        }
        pub fn wasHandedOff(_: *@This()) bool {
            return false;
        }
        pub fn stop(_: *@This()) !void {}
    };
};

pub const host = if (builtin.os.tag == .windows) @import("host_windows.zig") else StubHost;

pub const Host = host.Host;
pub const MountOptions = host.MountOptions;
pub const OpenedVolume = mount_session.OpenedVolume;
pub const MountSession = mount_session.MountSession;

test {
    _ = abi;
    _ = dir_case_cache;
    _ = live_upgrade;
    _ = mount_session;
    if (comptime builtin.os.tag == .windows) {
        _ = host;
    }
}
