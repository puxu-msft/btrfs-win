const std = @import("std");
const builtin = @import("builtin");

const WinEnv = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetEnvironmentVariableW(
        lpName: [*:0]const u16,
        lpBuffer: ?[*]u16,
        nSize: u32,
    ) callconv(.winapi) u32;
} else struct {};

var default_wsl_state: std.atomic.Value(u8) = .init(0); // 0=unknown, 1=available, 2=unavailable
var ubuntu2404_wsl_state: std.atomic.Value(u8) = .init(0);

/// Returns true when the raw value of `BTRFS_SKIP_WSL` requests skipping WSL2 tests.
pub fn shouldSkipEnvValue(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (std.mem.eql(u8, trimmed, "0")) return false;
    if (std.ascii.eqlIgnoreCase(trimmed, "false")) return false;
    if (std.ascii.eqlIgnoreCase(trimmed, "no")) return false;
    if (std.ascii.eqlIgnoreCase(trimmed, "off")) return false;
    return true;
}

/// Checks whether `BTRFS_SKIP_WSL` is set to a truthy value in the current process environment.
pub fn isWslSkippedByEnv() bool {
    if (comptime builtin.os.tag != .windows) return true;
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral("BTRFS_SKIP_WSL");
    var wide_buf: [64]u16 = undefined;
    const n = WinEnv.GetEnvironmentVariableW(name_w, &wide_buf, wide_buf.len);
    if (n == 0) return false;
    if (n >= wide_buf.len) return true; // non-empty long value -> treat as truthy
    var ascii_buf: [64]u8 = undefined;
    var out_len: usize = 0;
    for (wide_buf[0..n]) |wc| {
        if (out_len < ascii_buf.len) {
            ascii_buf[out_len] = if (wc < 128) @intCast(wc) else '?';
            out_len += 1;
        }
    }
    return shouldSkipEnvValue(ascii_buf[0..out_len]);
}

fn probeWslCommand(allocator: std.mem.Allocator, io: std.Io, ps_cmd: []const u8) bool {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_cmd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return false;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    return res.term.success();
}

/// Ensures default WSL2 (`wsl -u root`) with `btrfs` and `mkfs.btrfs` is available; otherwise returns `error.SkipZigTest`.
pub fn requireWslBtrfs(allocator: std.mem.Allocator, io: std.Io) error{SkipZigTest}!void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    if (isWslSkippedByEnv()) return error.SkipZigTest;

    const cached = default_wsl_state.load(.acquire);
    if (cached == 1) return;
    if (cached == 2) return error.SkipZigTest;

    const ok = probeWslCommand(
        allocator,
        io,
        "'' | wsl -u root -- bash -c 'command -v btrfs >/dev/null 2>&1 && command -v mkfs.btrfs >/dev/null 2>&1'; exit $LASTEXITCODE",
    );
    default_wsl_state.store(if (ok) 1 else 2, .release);
    if (!ok) return error.SkipZigTest;
}

/// Ensures `wsl -d Ubuntu-24.04 -u root` (used by `tests/golden.ps1`) with `btrfs` and `mkfs.btrfs` is available;
/// otherwise returns `error.SkipZigTest`.
pub fn requireWslUbuntu2404Btrfs(allocator: std.mem.Allocator, io: std.Io) error{SkipZigTest}!void {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    if (isWslSkippedByEnv()) return error.SkipZigTest;

    const cached = ubuntu2404_wsl_state.load(.acquire);
    if (cached == 1) return;
    if (cached == 2) return error.SkipZigTest;

    const ok = probeWslCommand(
        allocator,
        io,
        "'' | wsl -d Ubuntu-24.04 -u root -- bash -c 'command -v btrfs >/dev/null 2>&1 && command -v mkfs.btrfs >/dev/null 2>&1'; exit $LASTEXITCODE",
    );
    ubuntu2404_wsl_state.store(if (ok) 1 else 2, .release);
    if (!ok) return error.SkipZigTest;
}

test "wsl_test_util: BTRFS_SKIP_WSL env value parsing" {
    try std.testing.expect(shouldSkipEnvValue("1"));
    try std.testing.expect(shouldSkipEnvValue("true"));
    try std.testing.expect(shouldSkipEnvValue("TRUE"));
    try std.testing.expect(shouldSkipEnvValue(" yes "));
    try std.testing.expect(!shouldSkipEnvValue(""));
    try std.testing.expect(!shouldSkipEnvValue("   "));
    try std.testing.expect(!shouldSkipEnvValue("0"));
    try std.testing.expect(!shouldSkipEnvValue("false"));
    try std.testing.expect(!shouldSkipEnvValue("FALSE"));
    try std.testing.expect(!shouldSkipEnvValue("no"));
    try std.testing.expect(!shouldSkipEnvValue("off"));
}
