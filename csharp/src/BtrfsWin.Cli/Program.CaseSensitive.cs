using System.Globalization;
using System.Text.Json;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Cli;

internal static partial class Program
{
    private static bool ParseCaseSensitiveToggle(string raw)
    {
        return raw.Trim().ToLowerInvariant() switch
        {
            "on" or "enable" or "enabled" or "true" or "1" => true,
            "off" or "disable" or "disabled" or "false" or "0" => false,
            _ => throw new ArgumentException($"invalid case-sensitive state '{raw}' (expected on|off|enable|disable)"),
        };
    }

    private static bool LooksLikeDriveMount(string s)
    {
        string t = s.Trim();
        if (t.Length == 2 && char.IsAsciiLetter(t[0]) && t[1] == ':')
            return true;
        if (t.Length == 3 && char.IsAsciiLetter(t[0]) && t[1] == ':' && (t[2] == '\\' || t[2] == '/'))
            return true;
        return false;
    }

    private static int CmdCaseSensitive(string[] rawArgs)
    {
        if (rawArgs.Length < 1)
            throw new ArgumentException("usage: case-sensitive get|set [-mount Z: | -control-pipe NAME] [-part N] [-subvol ID|PATH] [-scan-dir DIR] <devices_or_mount> <dir> [on|off]");

        string action = rawArgs[0].Trim().ToLowerInvariant();
        if (action is not ("get" or "set"))
            throw new ArgumentException($"case-sensitive: unsupported action '{rawArgs[0]}' (expected get or set)");

        string mountPoint = string.Empty;
        string controlPipe = string.Empty;
        int part = 0;
        string subvol = string.Empty;
        string? scanDir = null;
        int timeoutSec = 10;
        var pos = new List<string>();

        for (int i = 1; i < rawArgs.Length; i++)
        {
            string a = rawArgs[i];
            if (TryFlagVal(rawArgs, ref i, "-mount", "--mount", out string mp)) mountPoint = mp;
            else if (TryFlagVal(rawArgs, ref i, "-control-pipe", "--control-pipe", out string cp) ||
                     TryFlagVal(rawArgs, ref i, "-pipe", "--pipe", out cp)) controlPipe = cp;
            else if (TryFlagVal(rawArgs, ref i, "-part", "--part", out string ps)) part = int.Parse(ps, CultureInfo.InvariantCulture);
            else if (TryFlagVal(rawArgs, ref i, "-subvol", "--subvol", out string sv)) subvol = sv;
            else if (TryFlagVal(rawArgs, ref i, "-scan-dir", "--scan-dir", out string sd)) scanDir = sd;
            else if (TryFlagVal(rawArgs, ref i, "-timeout-sec", "--timeout-sec", out string ts)) timeoutSec = Math.Max(2, int.Parse(ts, CultureInfo.InvariantCulture));
            else if (a.StartsWith('-')) throw new ArgumentException($"unknown case-sensitive flag: {a}");
            else pos.Add(a);
        }

        string effPipe = controlPipe.Trim();
        string effMount = mountPoint.Trim();
        bool online = effPipe.Length > 0 || effMount.Length > 0;

        if (online)
        {
            string dirPath;
            bool enable = false;
            if (action == "get")
            {
                if (pos.Count == 1)
                {
                    dirPath = pos[0];
                }
                else if (pos.Count == 2 && LooksLikeDriveMount(pos[0]))
                {
                    if (effMount.Length == 0) effMount = pos[0];
                    dirPath = pos[1];
                }
                else
                {
                    throw new ArgumentException("usage: case-sensitive get -mount Z: <dir>");
                }
            }
            else
            {
                if (pos.Count == 2)
                {
                    dirPath = pos[0];
                    enable = ParseCaseSensitiveToggle(pos[1]);
                }
                else if (pos.Count == 3 && LooksLikeDriveMount(pos[0]))
                {
                    if (effMount.Length == 0) effMount = pos[0];
                    dirPath = pos[1];
                    enable = ParseCaseSensitiveToggle(pos[2]);
                }
                else
                {
                    throw new ArgumentException("usage: case-sensitive set -mount Z: <dir> <on|off>");
                }
            }
            if (effPipe.Length == 0)
                effPipe = WinFspLiveUpgrade.DefaultControlPipeName(effMount);
            return RunOnlineCaseSensitive(effPipe, action, dirPath, enable, timeoutSec);
        }

        if (pos.Count >= 2 && LooksLikeDriveMount(pos[0]))
        {
            effPipe = WinFspLiveUpgrade.DefaultControlPipeName(pos[0]);
            string dirPath = pos[1];
            bool enable = false;
            if (action == "set")
            {
                if (pos.Count != 3)
                    throw new ArgumentException("usage: case-sensitive set <mount_or_devices> <dir> <on|off>");
                enable = ParseCaseSensitiveToggle(pos[2]);
            }
            else if (pos.Count != 2)
            {
                throw new ArgumentException("usage: case-sensitive get <mount_or_devices> <dir>");
            }
            return RunOnlineCaseSensitive(effPipe, action, dirPath, enable, timeoutSec);
        }

        // Offline mode
        if (action == "get")
        {
            if (pos.Count != 2)
                throw new ArgumentException("usage: case-sensitive get [-part N] [-subvol ID|PATH] <devices> <dir>");
            using var devs = DeviceSet.Open(pos[0], readOnly: true, scanDir: scanDir, part: part);
            using var fs = BtrfsFileSystem.Open(devs);
            ulong svId = string.IsNullOrEmpty(subvol) ? fs.DefaultSubvolId : fs.ResolveSubvolumeMountPrefix(subvol).SubvolId;
            string normPath = WinFspAbi.WinPathToBtrfs(pos[1]);
            bool cs = fs.GetDirCaseSensitiveInSubvol(svId, normPath);
            Console.WriteLine($"path={normPath} case_sensitive={(cs ? "enabled" : "disabled")}");
            return 0;
        }

        if (pos.Count != 3)
            throw new ArgumentException("usage: case-sensitive set [-part N] [-subvol ID|PATH] <devices> <dir> <on|off>");
        bool setEnable = ParseCaseSensitiveToggle(pos[2]);
        using (var devs = DeviceSet.Open(pos[0], readOnly: false, scanDir: scanDir, part: part))
        using (var fs = BtrfsFileSystem.Open(devs))
        {
            ulong svId = string.IsNullOrEmpty(subvol) ? fs.DefaultSubvolId : fs.ResolveSubvolumeMountPrefix(subvol).SubvolId;
            string normPath = WinFspAbi.WinPathToBtrfs(pos[1]);
            fs.SetDirCaseSensitiveInSubvol(svId, normPath, setEnable);
            fs.Flush();
            Console.WriteLine($"path={normPath} case_sensitive={(setEnable ? "enabled" : "disabled")}");
        }
        return 0;
    }

    private static int RunOnlineCaseSensitive(string pipeName, string action, string dirPath, bool enable, int timeoutSec)
    {
        int timeoutMs = Math.Max(2, timeoutSec) * 1000;
        using var pipe = WinFspLiveUpgrade.ConnectControlPipeClient(pipeName, timeoutMs);
        string cmd = action == "set" ? "CASE_SET" : "CASE_GET";
        string reqJson = WinFspCaseSensitivePipe.SerializeRequest(
            new CaseSensitiveControlRequest { Path = WinFspAbi.WinPathToBtrfs(dirPath), Enable = enable });
        WinFspLiveUpgrade.WriteFrame(pipe, $"{cmd}\t{reqJson}");
        string? reply = WinFspLiveUpgrade.ReadFrame(pipe);
        if (reply is null)
            throw new IOException($"case-sensitive: control pipe '{pipeName}' closed without reply");
        if (reply.StartsWith("ERR\t", StringComparison.Ordinal))
            throw new InvalidOperationException($"case-sensitive: {reply[4..]}");
        if (!reply.StartsWith("OK\t", StringComparison.Ordinal))
            throw new IOException($"case-sensitive: unexpected reply '{reply}'");

        var resp = WinFspCaseSensitivePipe.DeserializeResponse(reply[3..]);
        Console.WriteLine($"path={resp.Path} case_sensitive={(resp.CaseSensitive ? "enabled" : "disabled")} volume_case_sensitive={resp.VolumeCaseSensitive.ToString().ToLowerInvariant()}");
        return 0;
    }
}
