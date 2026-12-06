const std = @import("std");
const builtin = @import("builtin");
const blockdev = @import("../blockdev.zig");
const btrfs = @import("../btrfs/btrfs.zig");

pub const abi = @import("abi.zig");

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
        flush_interval_ms: u64 = 1000,
        hide_dot_files: bool = false,
        case_sensitive: bool = false,
        enable_streams: bool = false,
        enable_acl: bool = false,
        debug_log: bool = false,
    };

    pub const Host = struct {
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
        pub fn stop(_: *@This()) !void {}
    };
};

pub const host = if (builtin.os.tag == .windows) @import("host_windows.zig") else StubHost;

pub const Host = host.Host;
pub const MountOptions = host.MountOptions;

test {
    if (comptime builtin.os.tag == .windows) {
        _ = abi;
        _ = host;
    }
}
