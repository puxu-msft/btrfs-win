const std = @import("std");
const builtin = @import("builtin");

pub const DefenderError = error{
    UnsupportedPlatform,
    ConfirmationRequired,
    AdminRequired,
    EmptyTarget,
    UnsafeTarget,
    CommandFailed,
    OutOfMemory,
};

pub const risk_warning_text =
    \\WARNING: Adding a Windows Defender exclusion reduces real-time malware protection for the excluded path or process.
    \\Only exclude a specific trusted working directory or executable, and remove the exclusion with `defender remove` when done.
    \\Re-run with `-confirm` to explicitly acknowledge this risk and apply the exclusion.
    \\
;

const HANDLE = if (builtin.os.tag == .windows) std.os.windows.HANDLE else *anyopaque;
const DWORD = u32;
const BOOL = i32;
const TOKEN_QUERY: DWORD = 0x0008;
const TOKEN_INFORMATION_CLASS_ELEVATION: DWORD = 20;

const TokenElevation = extern struct {
    token_is_elevated: DWORD = 0,
};

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetFullPathNameW(
    lpFileName: [*:0]const u16,
    nBufferLength: DWORD,
    lpBuffer: ?[*]u16,
    lpFilePart: ?*?[*:0]u16,
) callconv(.winapi) DWORD;
extern "kernel32" fn GetEnvironmentVariableW(
    lpName: [*:0]const u16,
    lpBuffer: ?[*]u16,
    nSize: DWORD,
) callconv(.winapi) DWORD;

extern "advapi32" fn OpenProcessToken(
    process_handle: HANDLE,
    desired_access: DWORD,
    token_handle: *HANDLE,
) callconv(.winapi) BOOL;
extern "advapi32" fn GetTokenInformation(
    token_handle: HANDLE,
    token_information_class: DWORD,
    token_information: ?*anyopaque,
    token_information_length: DWORD,
    return_length: *DWORD,
) callconv(.winapi) BOOL;

/// Returns true iff the current process holds an elevated Administrator token.
pub fn isAdmin() bool {
    if (comptime builtin.os.tag != .windows) return false;
    var token: HANDLE = undefined;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return false;
    defer _ = CloseHandle(token);

    var elev: TokenElevation = .{};
    var ret_len: DWORD = 0;
    if (GetTokenInformation(
        token,
        TOKEN_INFORMATION_CLASS_ELEVATION,
        &elev,
        @sizeOf(TokenElevation),
        &ret_len,
    ) == 0) {
        return false;
    }
    return elev.token_is_elevated != 0;
}

/// Escapes `s` as a PowerShell single-quoted literal (`'...'` with `'` doubled to `''`).
/// Rejects ASCII control characters (including NUL, CR, LF) to prevent any line/command injection.
pub fn escapePowerShellSingleQuoted(allocator: std.mem.Allocator, s: []const u8) DefenderError![]u8 {
    for (s) |ch| {
        if (ch < 0x20 or ch == 0x7f) return DefenderError.UnsafeTarget;
    }
    var extra_quotes: usize = 0;
    for (s) |ch| {
        if (ch == '\'') extra_quotes += 1;
    }
    const out = allocator.alloc(u8, s.len + extra_quotes + 2) catch return DefenderError.OutOfMemory;
    out[0] = '\'';
    var pos: usize = 1;
    for (s) |ch| {
        if (ch == '\'') {
            out[pos] = '\'';
            out[pos + 1] = '\'';
            pos += 2;
        } else {
            out[pos] = ch;
            pos += 1;
        }
    }
    out[pos] = '\'';
    return out;
}

/// Encodes a UTF-8 PowerShell script as UTF-16LE Base64 suitable for `powershell.exe -EncodedCommand`.
pub fn encodePowerShellCommand(allocator: std.mem.Allocator, script_utf8: []const u8) DefenderError![]u8 {
    const utf16 = std.unicode.wtf8ToWtf16LeAlloc(allocator, script_utf8) catch |err| switch (err) {
        error.OutOfMemory => return DefenderError.OutOfMemory,
        else => return DefenderError.UnsafeTarget,
    };
    defer allocator.free(utf16);

    const raw_bytes = std.mem.sliceAsBytes(utf16);
    const enc_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
    const b64 = allocator.alloc(u8, enc_len) catch return DefenderError.OutOfMemory;
    _ = std.base64.standard.Encoder.encode(b64, raw_bytes);
    return b64;
}

pub fn buildStatusScript() []const u8 {
    return "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n" ++
        "$ErrorActionPreference = 'Stop'\n" ++
        "try {\n" ++
        "  $st = Get-MpComputerStatus\n" ++
        "  Write-Output ('AV=' + $st.AntivirusEnabled)\n" ++
        "  Write-Output ('RTP=' + $st.RealTimeProtectionEnabled)\n" ++
        "  Write-Output ('TAMPER=' + $st.IsTamperProtected)\n" ++
        "} catch {\n" ++
        "  Write-Output ('STATUS_ERR=' + $_.Exception.Message.Replace(\"`r\",' ').Replace(\"`n\",' '))\n" ++
        "}\n" ++
        "try {\n" ++
        "  $pr = Get-MpPreference\n" ++
        "  foreach ($p in @($pr.ExclusionPath)) { if ($null -ne $p -and $p -ne '') { Write-Output ('EXCL_PATH=' + $p) } }\n" ++
        "  foreach ($p in @($pr.ExclusionProcess)) { if ($null -ne $p -and $p -ne '') { Write-Output ('EXCL_PROC=' + $p) } }\n" ++
        "} catch {\n" ++
        "  Write-Output ('PREF_ERR=' + $_.Exception.Message.Replace(\"`r\",' ').Replace(\"`n\",' '))\n" ++
        "}\n";
}

pub fn buildAddExclusionScript(allocator: std.mem.Allocator, target: []const u8, is_process: bool) DefenderError![]u8 {
    const quoted = try escapePowerShellSingleQuoted(allocator, target);
    defer allocator.free(quoted);
    const param = if (is_process) "-ExclusionProcess" else "-ExclusionPath";
    return std.fmt.allocPrint(
        allocator,
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n$ErrorActionPreference = 'Stop'\nAdd-MpPreference {s} {s}\n",
        .{ param, quoted },
    ) catch return DefenderError.OutOfMemory;
}

pub fn buildRemoveExclusionScript(allocator: std.mem.Allocator, target: []const u8, is_process: bool) DefenderError![]u8 {
    const quoted = try escapePowerShellSingleQuoted(allocator, target);
    defer allocator.free(quoted);
    const param = if (is_process) "-ExclusionProcess" else "-ExclusionPath";
    return std.fmt.allocPrint(
        allocator,
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n$ErrorActionPreference = 'Stop'\nRemove-MpPreference {s} {s}\n",
        .{ param, quoted },
    ) catch return DefenderError.OutOfMemory;
}

fn readWinEnvUtf8(allocator: std.mem.Allocator, name_utf8: []const u8) ?[]u8 {
    if (comptime builtin.os.tag != .windows) return null;
    const name_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, name_utf8) catch return null;
    defer allocator.free(name_w);

    const needed = GetEnvironmentVariableW(name_w.ptr, null, 0);
    if (needed <= 1) return null;
    const buf = allocator.alloc(u16, needed) catch return null;
    defer allocator.free(buf);
    const written = GetEnvironmentVariableW(name_w.ptr, buf.ptr, needed);
    if (written == 0 or written >= needed) return null;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buf[0..written]) catch null;
}

fn resolveFullPathUtf8(allocator: std.mem.Allocator, path: []const u8) DefenderError![]u8 {
    if (comptime builtin.os.tag != .windows) {
        return allocator.dupe(u8, path) catch return DefenderError.OutOfMemory;
    }
    const in_w = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return DefenderError.OutOfMemory,
        else => return DefenderError.UnsafeTarget,
    };
    defer allocator.free(in_w);

    const needed = GetFullPathNameW(in_w.ptr, 0, null, null);
    if (needed <= 1) return DefenderError.UnsafeTarget;
    const out_w = allocator.alloc(u16, needed) catch return DefenderError.OutOfMemory;
    defer allocator.free(out_w);
    const written = GetFullPathNameW(in_w.ptr, needed, out_w.ptr, null);
    if (written == 0 or written >= needed) return DefenderError.UnsafeTarget;

    return std.unicode.wtf16LeToWtf8Alloc(allocator, out_w[0..written]) catch return DefenderError.OutOfMemory;
}

/// Pure syntactic Windows path normalizer (`/` -> `\`, strips `\\?\` / `\\.\`, collapses `.` and `..`, trims trailing `\`).
pub fn normalizeWindowsPath(allocator: std.mem.Allocator, raw_path: []const u8) DefenderError![]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return DefenderError.EmptyTarget;

    var buf = allocator.dupe(u8, trimmed) catch return DefenderError.OutOfMemory;
    defer allocator.free(buf);
    for (buf) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }

    var slice: []const u8 = buf;
    if (std.mem.startsWith(u8, slice, "\\\\?\\UNC\\") or std.mem.startsWith(u8, slice, "\\\\?\\unc\\")) {
        // Convert \\?\UNC\server\share... -> \\server\share...
        const rest = slice[8..];
        const rebuilt = std.fmt.allocPrint(allocator, "\\\\{s}", .{rest}) catch return DefenderError.OutOfMemory;
        allocator.free(buf);
        buf = rebuilt;
        slice = buf;
    } else if (std.mem.startsWith(u8, slice, "\\\\?\\") or std.mem.startsWith(u8, slice, "\\\\.\\")) {
        slice = slice[4..];
    }

    if (slice.len == 0) return DefenderError.UnsafeTarget;

    var prefix: []const u8 = "";
    var is_unc = false;
    var rest: []const u8 = slice;

    if (std.mem.startsWith(u8, slice, "\\\\")) {
        is_unc = true;
        rest = slice[2..];
    } else if (slice.len >= 2 and std.ascii.isAlphabetic(slice[0]) and slice[1] == ':') {
        prefix = slice[0..2];
        rest = slice[2..];
        if (rest.len > 0 and rest[0] == '\\') rest = rest[1..];
    } else if (slice[0] == '\\') {
        prefix = "\\";
        rest = slice[1..];
    }

    var comps: std.ArrayList([]const u8) = .empty;
    defer comps.deinit(allocator);

    var it = std.mem.splitScalar(u8, rest, '\\');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (is_unc) {
                // Never pop UNC server/share components.
                if (comps.items.len > 2) _ = comps.pop();
            } else if (comps.items.len > 0) {
                _ = comps.pop();
            }
            continue;
        }
        comps.append(allocator, seg) catch return DefenderError.OutOfMemory;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (is_unc) {
        out.appendSlice(allocator, "\\\\") catch return DefenderError.OutOfMemory;
        for (comps.items, 0..) |seg, i| {
            if (i > 0) out.append(allocator, '\\') catch return DefenderError.OutOfMemory;
            out.appendSlice(allocator, seg) catch return DefenderError.OutOfMemory;
        }
    } else if (prefix.len == 2 and prefix[1] == ':') {
        out.append(allocator, std.ascii.toUpper(prefix[0])) catch return DefenderError.OutOfMemory;
        out.append(allocator, ':') catch return DefenderError.OutOfMemory;
        if (comps.items.len == 0) {
            out.append(allocator, '\\') catch return DefenderError.OutOfMemory;
        } else {
            for (comps.items) |seg| {
                out.append(allocator, '\\') catch return DefenderError.OutOfMemory;
                out.appendSlice(allocator, seg) catch return DefenderError.OutOfMemory;
            }
        }
    } else if (std.mem.eql(u8, prefix, "\\")) {
        out.append(allocator, '\\') catch return DefenderError.OutOfMemory;
        for (comps.items, 0..) |seg, i| {
            if (i > 0) out.append(allocator, '\\') catch return DefenderError.OutOfMemory;
            out.appendSlice(allocator, seg) catch return DefenderError.OutOfMemory;
        }
    } else {
        for (comps.items, 0..) |seg, i| {
            if (i > 0) out.append(allocator, '\\') catch return DefenderError.OutOfMemory;
            out.appendSlice(allocator, seg) catch return DefenderError.OutOfMemory;
        }
    }

    return out.toOwnedSlice(allocator) catch return DefenderError.OutOfMemory;
}

fn equalsOrIsUnderDirCI(path: []const u8, dir: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "\\");
    if (d.len == 0 or path.len < d.len) return false;
    if (!std.ascii.eqlIgnoreCase(path[0..d.len], d)) return false;
    return path.len == d.len or path[d.len] == '\\';
}

/// Checks whether a normalized Windows path is safe to add as a Defender exclusion.
/// Strictly blocks system roots, drive roots, UNC roots, Windows/Program Files subtrees, and critical system dirs.
pub fn checkNormalizedPathSafe(allocator: std.mem.Allocator, norm: []const u8) DefenderError!void {
    const p = std.mem.trimEnd(u8, norm, "\\");
    if (p.len == 0) return DefenderError.UnsafeTarget;

    // Block drive root itself ("C:" from "C:\" or "C:").
    if (p.len == 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':') {
        return DefenderError.UnsafeTarget;
    }

    // Block bare rooted paths without drive ("\Windows", "\", etc.).
    if (p[0] == '\\' and (p.len == 1 or p[1] != '\\')) {
        return DefenderError.UnsafeTarget;
    }

    // Block UNC server or share roots (\\server or \\server\share).
    if (std.mem.startsWith(u8, p, "\\\\")) {
        var slash_count: usize = 0;
        for (p[2..]) |ch| {
            if (ch == '\\') slash_count += 1;
        }
        if (slash_count < 2) return DefenderError.UnsafeTarget;
    }

    // Require drive-letter absolute path or deep UNC path.
    if (p.len >= 3 and std.ascii.isAlphabetic(p[0]) and p[1] == ':' and p[2] == '\\') {
        const after_drive = p[2..]; // starts with '\'

        // High-risk system subtrees (blocked on any drive letter, including C:\Windows*, C:\Program Files*).
        const blocked_subtrees = [_][]const u8{
            "\\Windows",
            "\\Program Files",
            "\\Program Files (x86)",
            "\\ProgramData\\Microsoft\\Windows Defender",
            "\\System Volume Information",
            "\\$Recycle.Bin",
            "\\Recovery",
            "\\Boot",
        };
        for (blocked_subtrees) |sub| {
            if (equalsOrIsUnderDirCI(after_drive, sub)) return DefenderError.UnsafeTarget;
        }

        // Broad top-level roots blocked as exact matches (allow deep working subdirs like C:\Users\alice\work).
        const blocked_exact = [_][]const u8{
            "\\ProgramData",
            "\\Users",
            "\\PerfLogs",
        };
        for (blocked_exact) |exact| {
            if (std.ascii.eqlIgnoreCase(after_drive, exact)) return DefenderError.UnsafeTarget;
        }
    } else if (!std.mem.startsWith(u8, p, "\\\\")) {
        return DefenderError.UnsafeTarget;
    }

    // Also block whatever SystemRoot / WINDIR points to on this host (covers non-standard Windows installs).
    for ([_][]const u8{ "SystemRoot", "WINDIR" }) |env_name| {
        if (readWinEnvUtf8(allocator, env_name)) |env_val| {
            defer allocator.free(env_val);
            if (normalizeWindowsPath(allocator, env_val)) |env_norm| {
                defer allocator.free(env_norm);
                if (equalsOrIsUnderDirCI(p, env_norm)) return DefenderError.UnsafeTarget;
            } else |_| {}
        }
    }
}

/// Validates and normalizes a path target for `defender add`.
pub fn validateExclusionPath(allocator: std.mem.Allocator, raw_path: []const u8) DefenderError![]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return DefenderError.EmptyTarget;

    // Reject control chars, wildcards, environment variable expansions, invalid NTFS path chars, and colon outside drive prefix.
    for (trimmed, 0..) |ch, idx| {
        if (ch < 0x20 or ch == 0x7f) return DefenderError.UnsafeTarget;
        switch (ch) {
            '*', '?', '%', '"', '<', '>', '|' => return DefenderError.UnsafeTarget,
            ':' => {
                const is_drive_colon = (idx == 1 and std.ascii.isAlphabetic(trimmed[0])) or
                    (idx == 5 and (std.mem.startsWith(u8, trimmed, "\\\\?\\") or std.mem.startsWith(u8, trimmed, "\\\\.\\")) and std.ascii.isAlphabetic(trimmed[4]));
                if (!is_drive_colon) return DefenderError.UnsafeTarget;
            },
            else => {},
        }
    }

    // Quick-block raw drive-only or slash-only forms before OS expansion turns "C:" or "\" into CWD!
    if (std.mem.eql(u8, trimmed, "\\") or std.mem.eql(u8, trimmed, "/") or
        std.mem.eql(u8, trimmed, "\\\\") or std.mem.eql(u8, trimmed, "//") or
        std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, ".."))
    {
        return DefenderError.UnsafeTarget;
    }
    if (trimmed.len == 2 and std.ascii.isAlphabetic(trimmed[0]) and trimmed[1] == ':') {
        return DefenderError.UnsafeTarget;
    }
    if (trimmed.len >= 3 and std.ascii.isAlphabetic(trimmed[0]) and trimmed[1] == ':' and
        (trimmed[2] == '\\' or trimmed[2] == '/'))
    {
        // Check pure syntactic normalization first (works even for drives that don't exist).
        const syn = try normalizeWindowsPath(allocator, trimmed);
        errdefer allocator.free(syn);
        try checkNormalizedPathSafe(allocator, syn);
        return syn;
    }

    // Reject bare rooted paths like "\Windows" or "/".
    if ((trimmed[0] == '\\' or trimmed[0] == '/') and
        (trimmed.len == 1 or (trimmed[1] != '\\' and trimmed[1] != '/')))
    {
        return DefenderError.UnsafeTarget;
    }

    // Handle UNC and \\?\ / \\.\ paths syntactically, and expand relative paths via Win32 GetFullPathNameW.
    if (std.mem.startsWith(u8, trimmed, "\\\\") or std.mem.startsWith(u8, trimmed, "//")) {
        const syn = try normalizeWindowsPath(allocator, trimmed);
        errdefer allocator.free(syn);
        try checkNormalizedPathSafe(allocator, syn);
        return syn;
    }

    // Relative path (e.g. "zig\bin\btrfs-win-zig.exe") -> resolve to absolute path and check safety.
    const full = try resolveFullPathUtf8(allocator, trimmed);
    defer allocator.free(full);
    const norm = try normalizeWindowsPath(allocator, full);
    errdefer allocator.free(norm);
    try checkNormalizedPathSafe(allocator, norm);
    return norm;
}

const blocked_process_names = [_][]const u8{
    "cmd.exe",
    "powershell.exe",
    "pwsh.exe",
    "explorer.exe",
    "svchost.exe",
    "lsass.exe",
    "csrss.exe",
    "services.exe",
    "wininit.exe",
    "smss.exe",
    "winlogon.exe",
    "mshta.exe",
    "wscript.exe",
    "cscript.exe",
    "rundll32.exe",
    "regsvr32.exe",
    "msiexec.exe",
    "conhost.exe",
    "taskhostw.exe",
    "dllhost.exe",
    "certutil.exe",
    "bitsadmin.exe",
    "msmpeng.exe",
    "nissrv.exe",
    "system",
};

fn isBlockedProcessBasename(name: []const u8) bool {
    for (blocked_process_names) |b| {
        if (std.ascii.eqlIgnoreCase(name, b)) return true;
    }
    return false;
}

/// Validates a process name or full executable path for `defender add -process`.
pub fn validateExclusionProcess(allocator: std.mem.Allocator, raw_proc: []const u8) DefenderError![]u8 {
    const trimmed = std.mem.trim(u8, raw_proc, " \t\r\n");
    if (trimmed.len == 0) return DefenderError.EmptyTarget;

    for (trimmed) |ch| {
        if (ch < 0x20 or ch == 0x7f) return DefenderError.UnsafeTarget;
        switch (ch) {
            '*', '?', '%', '"', '<', '>', '|', ';', ',' => return DefenderError.UnsafeTarget,
            else => {},
        }
    }

    const has_sep = std.mem.indexOfAny(u8, trimmed, "\\/:") != null;
    if (has_sep) {
        const norm = try validateExclusionPath(allocator, trimmed);
        errdefer allocator.free(norm);
        const base = std.fs.path.basenameWindows(norm);
        if (base.len == 0 or isBlockedProcessBasename(base)) {
            return DefenderError.UnsafeTarget;
        }
        return norm;
    }

    if (std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..") or
        trimmed[0] == '.' or trimmed[trimmed.len - 1] == '.')
    {
        return DefenderError.UnsafeTarget;
    }
    if (isBlockedProcessBasename(trimmed)) return DefenderError.UnsafeTarget;

    return allocator.dupe(u8, trimmed) catch return DefenderError.OutOfMemory;
}

/// Validates target for `defender remove` (blocks empty and control characters while allowing removal of any existing entry).
pub fn validateRemoveTarget(allocator: std.mem.Allocator, raw_target: []const u8) DefenderError![]u8 {
    const trimmed = std.mem.trim(u8, raw_target, " \t\r\n");
    if (trimmed.len == 0) return DefenderError.EmptyTarget;
    for (trimmed) |ch| {
        if (ch < 0x20 or ch == 0x7f) return DefenderError.UnsafeTarget;
    }
    return allocator.dupe(u8, trimmed) catch return DefenderError.OutOfMemory;
}

/// Pure validation gate for `defender add` (tests confirmation guard + target validation without spawning PowerShell).
pub fn validateAddRequest(
    allocator: std.mem.Allocator,
    target: []const u8,
    is_process: bool,
    confirmed: bool,
) DefenderError![]u8 {
    if (!confirmed) return DefenderError.ConfirmationRequired;
    return if (is_process)
        validateExclusionProcess(allocator, target)
    else
        validateExclusionPath(allocator, target);
}

pub const Status = struct {
    is_admin: bool = false,
    antivirus_enabled: ?bool = null,
    realtime_protection_enabled: ?bool = null,
    tamper_protection_enabled: ?bool = null,
    status_error: ?[]u8 = null,
    preference_error: ?[]u8 = null,
    exclusion_paths: [][]u8 = &.{},
    exclusion_processes: [][]u8 = &.{},

    pub fn deinit(self: *Status, allocator: std.mem.Allocator) void {
        if (self.status_error) |s| allocator.free(s);
        if (self.preference_error) |s| allocator.free(s);
        for (self.exclusion_paths) |p| allocator.free(p);
        allocator.free(self.exclusion_paths);
        for (self.exclusion_processes) |p| allocator.free(p);
        allocator.free(self.exclusion_processes);
        self.* = .{};
    }
};

fn parsePsBool(s: []const u8) ?bool {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "true")) return true;
    if (std.ascii.eqlIgnoreCase(t, "false")) return false;
    return null;
}

pub fn parseStatusOutput(allocator: std.mem.Allocator, is_admin: bool, raw_stdout: []const u8) DefenderError!Status {
    var st: Status = .{ .is_admin = is_admin };
    var paths: std.ArrayList([]u8) = .empty;
    var procs: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
        for (procs.items) |p| allocator.free(p);
        procs.deinit(allocator);
        if (st.status_error) |s| allocator.free(s);
        if (st.preference_error) |s| allocator.free(s);
    }

    var it = std.mem.splitScalar(u8, raw_stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "AV=")) {
            st.antivirus_enabled = parsePsBool(line[3..]);
        } else if (std.mem.startsWith(u8, line, "RTP=")) {
            st.realtime_protection_enabled = parsePsBool(line[4..]);
        } else if (std.mem.startsWith(u8, line, "TAMPER=")) {
            st.tamper_protection_enabled = parsePsBool(line[7..]);
        } else if (std.mem.startsWith(u8, line, "STATUS_ERR=")) {
            if (st.status_error) |old| allocator.free(old);
            st.status_error = allocator.dupe(u8, line[11..]) catch return DefenderError.OutOfMemory;
        } else if (std.mem.startsWith(u8, line, "PREF_ERR=")) {
            if (st.preference_error) |old| allocator.free(old);
            st.preference_error = allocator.dupe(u8, line[9..]) catch return DefenderError.OutOfMemory;
        } else if (std.mem.startsWith(u8, line, "EXCL_PATH=")) {
            const val = allocator.dupe(u8, line[10..]) catch return DefenderError.OutOfMemory;
            paths.append(allocator, val) catch {
                allocator.free(val);
                return DefenderError.OutOfMemory;
            };
        } else if (std.mem.startsWith(u8, line, "EXCL_PROC=")) {
            const val = allocator.dupe(u8, line[10..]) catch return DefenderError.OutOfMemory;
            procs.append(allocator, val) catch {
                allocator.free(val);
                return DefenderError.OutOfMemory;
            };
        }
    }

    st.exclusion_paths = paths.toOwnedSlice(allocator) catch return DefenderError.OutOfMemory;
    st.exclusion_processes = procs.toOwnedSlice(allocator) catch return DefenderError.OutOfMemory;
    return st;
}

const PsRunResult = struct {
    stdout: []u8,
    stderr: []u8,
    success: bool,

    fn deinit(self: *PsRunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn runPowerShellEncoded(allocator: std.mem.Allocator, io: std.Io, script_utf8: []const u8) DefenderError!PsRunResult {
    if (comptime builtin.os.tag != .windows) return DefenderError.UnsupportedPlatform;
    const b64 = try encodePowerShellCommand(allocator, script_utf8);
    defer allocator.free(b64);

    const res = std.process.run(allocator, io, .{
        .argv = &.{
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
            b64,
        },
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(1 * 1024 * 1024),
    }) catch return DefenderError.CommandFailed;

    return .{
        .stdout = res.stdout,
        .stderr = res.stderr,
        .success = res.term.success(),
    };
}

/// Queries read-only Windows Defender protection & exclusion status.
pub fn getStatus(allocator: std.mem.Allocator, io: std.Io) DefenderError!Status {
    if (comptime builtin.os.tag != .windows) return DefenderError.UnsupportedPlatform;
    const admin = isAdmin();
    var res = try runPowerShellEncoded(allocator, io, buildStatusScript());
    defer res.deinit(allocator);
    if (!res.success) return DefenderError.CommandFailed;
    return parseStatusOutput(allocator, admin, res.stdout);
}

/// Adds a Defender path or process exclusion after explicit `-confirm`, target safety check, and admin check.
/// Returns the validated/normalized target string (caller owns memory).
pub fn addExclusion(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_target: []const u8,
    is_process: bool,
    confirmed: bool,
) DefenderError![]u8 {
    if (comptime builtin.os.tag != .windows) return DefenderError.UnsupportedPlatform;
    const validated = try validateAddRequest(allocator, raw_target, is_process, confirmed);
    errdefer allocator.free(validated);

    if (!isAdmin()) return DefenderError.AdminRequired;

    const script = try buildAddExclusionScript(allocator, validated, is_process);
    defer allocator.free(script);

    var res = try runPowerShellEncoded(allocator, io, script);
    defer res.deinit(allocator);
    if (!res.success) return DefenderError.CommandFailed;
    return validated;
}

/// Removes a Defender path or process exclusion after target sanitization and admin check.
/// Returns the trimmed target string (caller owns memory).
pub fn removeExclusion(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_target: []const u8,
    is_process: bool,
) DefenderError![]u8 {
    if (comptime builtin.os.tag != .windows) return DefenderError.UnsupportedPlatform;
    const validated = try validateRemoveTarget(allocator, raw_target);
    errdefer allocator.free(validated);

    if (!isAdmin()) return DefenderError.AdminRequired;

    const script = try buildRemoveExclusionScript(allocator, validated, is_process);
    defer allocator.free(script);

    var res = try runPowerShellEncoded(allocator, io, script);
    defer res.deinit(allocator);
    if (!res.success) return DefenderError.CommandFailed;
    return validated;
}

// --- Unit Tests (zero system side effects, zero memory leaks) ---

test "defender: -confirm guard rejects add before any privilege or OS action" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        DefenderError.ConfirmationRequired,
        validateAddRequest(allocator, "F:\\src\\btrfs-win\\tmp", false, false),
    );
    try std.testing.expectError(
        DefenderError.ConfirmationRequired,
        validateAddRequest(allocator, "btrfs-win-zig.exe", true, false),
    );
}

test "defender: path safety guard rejects system roots, drive roots, traversal, wildcards, and system dirs" {
    const allocator = std.testing.allocator;

    const unsafe_paths = [_][]const u8{
        "\\",
        "/",
        "\\\\",
        "C:",
        "C:\\",
        "c:/",
        "D:\\",
        "D:",
        "C:\\Windows",
        "c:\\windows\\system32",
        "C:/Windows/System32/drivers",
        "C:\\Program Files",
        "C:\\Program Files\\Common Files",
        "C:\\Program Files (x86)",
        "C:\\Program Files (x86)\\Foo",
        "C:\\ProgramData",
        "C:\\ProgramData\\Microsoft\\Windows Defender\\Platform",
        "C:\\Users",
        "C:\\Users\\",
        "C:\\tmp\\..\\Windows",
        "C:\\tmp\\..\\..\\C:",
        "C:\\tmp\\..",
        "\\\\?\\C:\\",
        "\\\\?\\C:\\Windows\\System32",
        "\\\\server\\share",
        "F:\\src\\*",
        "F:\\src\\?foo",
        "%SystemRoot%\\Temp",
        "F:\\bad\npath",
        "F:\\bad\x00path",
    };
    for (unsafe_paths) |bad| {
        try std.testing.expectError(DefenderError.UnsafeTarget, validateExclusionPath(allocator, bad));
    }
    try std.testing.expectError(DefenderError.EmptyTarget, validateExclusionPath(allocator, "   "));

    // Valid specific working paths MUST be accepted and normalized cleanly.
    const ok1 = try validateExclusionPath(allocator, "f:/src/btrfs-win/tmp/");
    defer allocator.free(ok1);
    try std.testing.expectEqualStrings("F:\\src\\btrfs-win\\tmp", ok1);

    const ok2 = try validateExclusionPath(allocator, "C:\\Users\\alice\\btrfs-work");
    defer allocator.free(ok2);
    try std.testing.expectEqualStrings("C:\\Users\\alice\\btrfs-work", ok2);

    const ok3 = try validateExclusionPath(allocator, "D:\\O'Brien\\btrfs;test");
    defer allocator.free(ok3);
    try std.testing.expectEqualStrings("D:\\O'Brien\\btrfs;test", ok3);
}

test "defender: process safety guard blocks system interpreters and allows specific binaries" {
    const allocator = std.testing.allocator;

    for ([_][]const u8{
        "powershell.exe",
        "POWERSHELL.EXE",
        "cmd.exe",
        "svchost.exe",
        "C:\\Windows\\System32\\cmd.exe",
        "C:\\Windows\\notepad.exe",
        "btrfs*.exe",
        "bad;evil.exe",
        ".",
        "..",
    }) |bad| {
        try std.testing.expectError(DefenderError.UnsafeTarget, validateExclusionProcess(allocator, bad));
    }

    const p1 = try validateExclusionProcess(allocator, "btrfs-win-zig.exe");
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("btrfs-win-zig.exe", p1);

    const p2 = try validateExclusionProcess(allocator, "F:/src/btrfs-win/zig/bin/btrfs-win-zig.exe");
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("F:\\src\\btrfs-win\\zig\\bin\\btrfs-win-zig.exe", p2);
}

test "defender: single-quote escaping and UTF-16LE Base64 EncodedCommand construction" {
    const allocator = std.testing.allocator;

    const escaped = try escapePowerShellSingleQuoted(allocator, "D:\\O'Brien\\$(calc);rm -rf");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("'D:\\O''Brien\\$(calc);rm -rf'", escaped);

    try std.testing.expectError(DefenderError.UnsafeTarget, escapePowerShellSingleQuoted(allocator, "line1\nline2"));
    try std.testing.expectError(DefenderError.UnsafeTarget, escapePowerShellSingleQuoted(allocator, "line1\rline2"));

    // Verify exact UTF-16LE Base64 encoding of "AB" -> [0x41, 0x00, 0x42, 0x00] -> "QQBCAA=="
    const b64_ab = try encodePowerShellCommand(allocator, "AB");
    defer allocator.free(b64_ab);
    try std.testing.expectEqualStrings("QQBCAA==", b64_ab);

    const add_script = try buildAddExclusionScript(allocator, "D:\\O'Brien\\work", false);
    defer allocator.free(add_script);
    try std.testing.expect(std.mem.indexOf(u8, add_script, "Add-MpPreference -ExclusionPath 'D:\\O''Brien\\work'") != null);

    const rm_script = try buildRemoveExclusionScript(allocator, "btrfs-win-zig.exe", true);
    defer allocator.free(rm_script);
    try std.testing.expect(std.mem.indexOf(u8, rm_script, "Remove-MpPreference -ExclusionProcess 'btrfs-win-zig.exe'") != null);

    const enc_add = try encodePowerShellCommand(allocator, add_script);
    defer allocator.free(enc_add);
    // Decode Base64 back to UTF-16LE and verify byte-for-byte roundtrip to UTF-8.
    const dec_len = try std.base64.standard.Decoder.calcSizeForSlice(enc_add);
    const dec_bytes = try allocator.alloc(u8, dec_len);
    defer allocator.free(dec_bytes);
    try std.base64.standard.Decoder.decode(dec_bytes, enc_add);
    try std.testing.expectEqual(@as(usize, 0), dec_bytes.len % 2);
    const u16_slice = try allocator.alloc(u16, dec_bytes.len / 2);
    defer allocator.free(u16_slice);
    for (0..u16_slice.len) |i| {
        u16_slice[i] = std.mem.readInt(u16, dec_bytes[i * 2 ..][0..2], .little);
    }
    const roundtrip = try std.unicode.wtf16LeToWtf8Alloc(allocator, u16_slice);
    defer allocator.free(roundtrip);
    try std.testing.expectEqualStrings(add_script, roundtrip);
}

test "defender: parseStatusOutput parses values and lists without leaks" {
    const allocator = std.testing.allocator;
    const sample =
        \\AV=True
        \\RTP=True
        \\TAMPER=False
        \\EXCL_PATH=F:\src\btrfs-win\tmp
        \\EXCL_PATH=D:\scratch
        \\EXCL_PROC=btrfs-win-zig.exe
        \\
    ;
    var st = try parseStatusOutput(allocator, false, sample);
    defer st.deinit(allocator);
    try std.testing.expect(!st.is_admin);
    try std.testing.expectEqual(@as(?bool, true), st.antivirus_enabled);
    try std.testing.expectEqual(@as(?bool, true), st.realtime_protection_enabled);
    try std.testing.expectEqual(@as(?bool, false), st.tamper_protection_enabled);
    try std.testing.expectEqual(@as(usize, 2), st.exclusion_paths.len);
    try std.testing.expectEqualStrings("F:\\src\\btrfs-win\\tmp", st.exclusion_paths[0]);
    try std.testing.expectEqualStrings("D:\\scratch", st.exclusion_paths[1]);
    try std.testing.expectEqual(@as(usize, 1), st.exclusion_processes.len);
    try std.testing.expectEqualStrings("btrfs-win-zig.exe", st.exclusion_processes[0]);
}
