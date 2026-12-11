using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BtrfsWin.Core.WinFsp;

public sealed class WindowsSid
{
    public const int MaxSubAuthorities = 15;
    public const ulong MaxAuthority = 0xFFFF_FFFF_FFFFUL;

    public byte Revision { get; }
    public ulong Authority { get; }
    public uint[] SubAuthorities { get; }
    public string Canonical { get; }
    public byte[] Binary { get; }

    private WindowsSid(byte revision, ulong authority, uint[] subAuthorities, string canonical, byte[] binary)
    {
        Revision = revision;
        Authority = authority;
        SubAuthorities = subAuthorities;
        Canonical = canonical;
        Binary = binary;
    }

    public static readonly WindowsSid WellKnownSystem = Parse("S-1-5-18");
    public static readonly WindowsSid WellKnownAdmins = Parse("S-1-5-32-544");
    public static readonly WindowsSid WellKnownWorld = Parse("S-1-1-0");

    public static WindowsSid Parse(string raw)
    {
        if (string.IsNullOrEmpty(raw) || !string.Equals(raw.Trim(), raw, StringComparison.Ordinal))
            throw new ArgumentException($"winfsp: invalid SID '{raw}': empty or contains surrounding whitespace");
        if (!raw.StartsWith("S-", StringComparison.Ordinal))
            throw new ArgumentException($"winfsp: invalid SID '{raw}': must start with 'S-'");

        string[] parts = raw.Split('-');
        if (parts.Length < 4 || parts.Length > 3 + MaxSubAuthorities)
            throw new ArgumentException($"winfsp: invalid SID '{raw}': expected 1..{MaxSubAuthorities} sub-authorities");
        if (parts[1] != "1")
            throw new ArgumentException($"winfsp: invalid SID '{raw}': unsupported revision '{parts[1]}' (expected 1)");

        ulong auth = ParseAuthority(parts[2], raw);
        uint[] subs = new uint[parts.Length - 3];
        for (int i = 0; i < subs.Length; i++)
            subs[i] = ParseStrictDecimalUint32(parts[3 + i], raw, $"sub-authority[{i}]");

        return Build(1, auth, subs);
    }

    private static ulong ParseAuthority(string s, string rawSid)
    {
        if (s.Length == 0)
            throw new ArgumentException($"winfsp: invalid SID '{rawSid}': empty authority");
        if (s.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
        {
            string hex = s[2..];
            if (hex.Length == 0 || hex.Length > 12)
                throw new ArgumentException($"winfsp: invalid SID '{rawSid}': invalid hex authority '{s}'");
            for (int i = 0; i < hex.Length; i++)
            {
                char c = hex[i];
                bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
                if (!ok)
                    throw new ArgumentException($"winfsp: invalid SID '{rawSid}': invalid hex digit in authority '{s}'");
            }
            if (!ulong.TryParse(hex, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out ulong hv) || hv > MaxAuthority)
                throw new ArgumentException($"winfsp: invalid SID '{rawSid}': authority '{s}' exceeds 48-bit range");
            return hv;
        }
        if (s.Length > 1 && s[0] == '0')
            throw new ArgumentException($"winfsp: invalid SID '{rawSid}': leading zero in authority '{s}'");
        for (int i = 0; i < s.Length; i++)
        {
            if (s[i] < '0' || s[i] > '9')
                throw new ArgumentException($"winfsp: invalid SID '{rawSid}': non-digit in authority '{s}'");
        }
        if (!ulong.TryParse(s, NumberStyles.None, CultureInfo.InvariantCulture, out ulong v) || v > MaxAuthority)
            throw new ArgumentException($"winfsp: invalid SID '{rawSid}': authority '{s}' exceeds 48-bit range");
        return v;
    }

    private static uint ParseStrictDecimalUint32(string s, string rawSid, string label)
    {
        if (s.Length == 0)
            throw new ArgumentException($"winfsp: invalid SID '{rawSid}': empty {label}");
        if (s.Length > 1 && s[0] == '0')
            throw new ArgumentException($"winfsp: invalid SID '{rawSid}': leading zero in {label} '{s}'");
        for (int i = 0; i < s.Length; i++)
        {
            if (s[i] < '0' || s[i] > '9')
                throw new ArgumentException($"winfsp: invalid SID '{rawSid}': invalid digit in {label} '{s}'");
        }
        if (!uint.TryParse(s, NumberStyles.None, CultureInfo.InvariantCulture, out uint v))
            throw new ArgumentException($"winfsp: invalid SID '{rawSid}': uint32 overflow in {label} '{s}'");
        return v;
    }

    internal static WindowsSid Build(byte rev, ulong auth, uint[] subs)
    {
        byte[] bin = new byte[8 + 4 * subs.Length];
        bin[0] = rev;
        bin[1] = (byte)subs.Length;
        bin[2] = (byte)(auth >> 40);
        bin[3] = (byte)(auth >> 32);
        bin[4] = (byte)(auth >> 24);
        bin[5] = (byte)(auth >> 16);
        bin[6] = (byte)(auth >> 8);
        bin[7] = (byte)auth;
        for (int i = 0; i < subs.Length; i++)
            BinaryPrimitives.WriteUInt32LittleEndian(bin.AsSpan(8 + i * 4, 4), subs[i]);

        var sb = new StringBuilder(48);
        sb.Append("S-").Append(rev).Append('-');
        if (auth <= 0xFFFF_FFFFUL)
            sb.Append(auth.ToString(CultureInfo.InvariantCulture));
        else
            sb.Append("0x").Append(auth.ToString("x", CultureInfo.InvariantCulture));
        for (int i = 0; i < subs.Length; i++)
            sb.Append('-').Append(subs[i].ToString(CultureInfo.InvariantCulture));

        return new WindowsSid(rev, auth, (uint[])subs.Clone(), sb.ToString(), bin);
    }

    public static bool TryDecodeBinary(ReadOnlySpan<byte> buf, out WindowsSid? sid, out int bytesRead)
    {
        sid = null;
        bytesRead = 0;
        if (buf.Length < 12)
            return false;
        byte rev = buf[0];
        int count = buf[1];
        if (rev != 1 || count < 1 || count > MaxSubAuthorities)
            return false;
        int need = 8 + 4 * count;
        if (buf.Length < need)
            return false;
        ulong auth = ((ulong)buf[2] << 40) |
                     ((ulong)buf[3] << 32) |
                     ((ulong)buf[4] << 24) |
                     ((ulong)buf[5] << 16) |
                     ((ulong)buf[6] << 8) |
                     buf[7];
        uint[] subs = new uint[count];
        for (int i = 0; i < count; i++)
            subs[i] = BinaryPrimitives.ReadUInt32LittleEndian(buf.Slice(8 + i * 4, 4));
        sid = Build(rev, auth, subs);
        bytesRead = need;
        return true;
    }
}

public static class WinFspSecurityDescriptorCodec
{
    private const ushort SeDaclPresent = 0x0004;
    private const ushort SeDaclProtected = 0x1000;
    private const ushort SeSelfRelative = 0x8000;
    private const uint FileAllAccess = 0x001F_01FFu;

    private static readonly byte[] DefaultDaclBytes = BuildDefaultDaclBytes();

    private static byte[] BuildDefaultDaclBytes()
    {
        WindowsSid[] sids = [WindowsSid.WellKnownSystem, WindowsSid.WellKnownAdmins, WindowsSid.WellKnownWorld];
        int aclSize = 8;
        foreach (var s in sids)
            aclSize += 8 + s.Binary.Length;

        byte[] buf = new byte[aclSize];
        buf[0] = 2; // ACL_REVISION
        buf[1] = 0;
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(2, 2), (ushort)aclSize);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(4, 2), (ushort)sids.Length);
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(6, 2), 0);
        int off = 8;
        foreach (var s in sids)
        {
            int aceSize = 8 + s.Binary.Length;
            buf[off] = 0; // ACCESS_ALLOWED_ACE_TYPE
            buf[off + 1] = 0;
            BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(off + 2, 2), (ushort)aceSize);
            BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(off + 4, 4), FileAllAccess);
            s.Binary.CopyTo(buf.AsSpan(off + 8));
            off += aceSize;
        }
        return buf;
    }

    public static byte[] SynthesizeSelfRelativeSd(WindowsSid ownerSid, WindowsSid groupSid)
    {
        const int hdrLen = 20;
        int daclOff = hdrLen;
        int ownerOff = daclOff + DefaultDaclBytes.Length;
        int groupOff = ownerOff + ownerSid.Binary.Length;
        int totalLen = groupOff + groupSid.Binary.Length;

        byte[] buf = new byte[totalLen];
        buf[0] = 1; // SECURITY_DESCRIPTOR_REVISION
        buf[1] = 0;
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(2, 2), (ushort)(SeSelfRelative | SeDaclPresent | SeDaclProtected));
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), (uint)ownerOff);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(8, 4), (uint)groupOff);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(12, 4), 0); // no SACL
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(16, 4), (uint)daclOff);
        DefaultDaclBytes.CopyTo(buf.AsSpan(daclOff));
        ownerSid.Binary.CopyTo(buf.AsSpan(ownerOff));
        groupSid.Binary.CopyTo(buf.AsSpan(groupOff));
        return buf;
    }

    public static bool TryExtractParties(ReadOnlySpan<byte> sd, out WindowsSid? owner, out WindowsSid? group)
    {
        owner = null;
        group = null;
        if (sd.Length < 20 || sd[0] != 1)
            return false;
        ushort control = BinaryPrimitives.ReadUInt16LittleEndian(sd.Slice(2, 2));
        if ((control & SeSelfRelative) == 0)
            return false;

        uint offOwner = BinaryPrimitives.ReadUInt32LittleEndian(sd.Slice(4, 4));
        uint offGroup = BinaryPrimitives.ReadUInt32LittleEndian(sd.Slice(8, 4));

        if (offOwner != 0)
        {
            if (offOwner < 20 || (int)offOwner >= sd.Length)
                return false;
            if (!WindowsSid.TryDecodeBinary(sd.Slice((int)offOwner), out owner, out _))
                return false;
        }
        if (offGroup != 0)
        {
            if (offGroup < 20 || (int)offGroup >= sd.Length)
                return false;
            if (!WindowsSid.TryDecodeBinary(sd.Slice((int)offGroup), out group, out _))
                return false;
        }
        return true;
    }
}

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed class UidMapFileDto
{
    [JsonPropertyName("version")]
    public int? Version { get; set; }

    [JsonPropertyName("default_uid")]
    public uint? DefaultUid { get; set; }

    [JsonPropertyName("default_gid")]
    public uint? DefaultGid { get; set; }

    [JsonPropertyName("users")]
    public List<UidMapUserDto>? Users { get; set; }

    [JsonPropertyName("groups")]
    public List<UidMapGroupDto>? Groups { get; set; }
}

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed class UidMapUserDto
{
    [JsonPropertyName("sid")]
    public string? Sid { get; set; }

    [JsonPropertyName("uid")]
    public uint? Uid { get; set; }

    [JsonPropertyName("gid")]
    public uint? Gid { get; set; }
}

[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed class UidMapGroupDto
{
    [JsonPropertyName("sid")]
    public string? Sid { get; set; }

    [JsonPropertyName("gid")]
    public uint? Gid { get; set; }
}

[JsonSourceGenerationOptions(
    PropertyNameCaseInsensitive = false,
    AllowTrailingCommas = false,
    ReadCommentHandling = JsonCommentHandling.Disallow)]
[JsonSerializable(typeof(UidMapFileDto))]
[JsonSerializable(typeof(UidMapUserDto))]
[JsonSerializable(typeof(UidMapGroupDto))]
internal sealed partial class UidMapJsonContext : JsonSerializerContext;

public sealed class WinFspUidMap
{
    public const int SchemaVersion = 1;
    private const int MaxSynthesizedSdCacheEntries = 4096;

    private readonly record struct ResolvedUser(WindowsSid Sid, uint Uid, uint? Gid);

    private readonly Dictionary<string, ResolvedUser> _sidToUser = new(StringComparer.Ordinal);
    private readonly Dictionary<uint, WindowsSid> _uidToSid = [];
    private readonly Dictionary<string, uint> _sidToGroup = new(StringComparer.Ordinal);
    private readonly Dictionary<uint, WindowsSid> _gidToSid = [];
    private readonly ConcurrentDictionary<ulong, byte[]> _sdCache = new();

    public bool Enabled => true;
    public bool FileConfigured { get; }
    public bool HasDefaultUid { get; }
    public uint DefaultUid { get; }
    public bool HasDefaultGid { get; }
    public uint DefaultGid { get; }
    public int UserCount => _sidToUser.Count;
    public int GroupCount => _sidToGroup.Count;

    private WinFspUidMap(
        bool fileConfigured,
        bool hasDefaultUid,
        uint defaultUid,
        bool hasDefaultGid,
        uint defaultGid)
    {
        FileConfigured = fileConfigured;
        HasDefaultUid = hasDefaultUid;
        DefaultUid = defaultUid;
        HasDefaultGid = hasDefaultGid;
        DefaultGid = defaultGid;
    }

    public static WinFspUidMap? Load(string? mapPath, uint? cliUid, uint? cliGid)
    {
        string trimmed = (mapPath ?? string.Empty).Trim();
        if (trimmed.Length == 0 && !cliUid.HasValue && !cliGid.HasValue)
            return null;

        UidMapFileDto? file = null;
        if (trimmed.Length > 0)
        {
            string ext = Path.GetExtension(trimmed).ToLowerInvariant();
            if (ext != ".json" && ext != ".toml")
                throw new ArgumentException($"winfsp: unsupported -uid-map file extension '{ext}' (expected .json or .toml)");
            byte[] raw = File.ReadAllBytes(trimmed);
            file = ext == ".json" ? ParseJson(raw) : ParseToml(raw);
        }
        return Build(file, cliUid, cliGid, trimmed.Length > 0);
    }

    public static WinFspUidMap? Build(UidMapFileDto? file, uint? cliUid, uint? cliGid, bool fileConfigured)
    {
        if (file is null && !cliUid.HasValue && !cliGid.HasValue)
            return null;

        bool hasDefUid = false;
        uint defUid = 0;
        bool hasDefGid = false;
        uint defGid = 0;

        if (file is not null)
        {
            if (!file.Version.HasValue)
                throw new ArgumentException($"uid-map: missing required 'version' field (expected {SchemaVersion})");
            if (file.Version.Value != SchemaVersion)
                throw new ArgumentException($"uid-map: unsupported version {file.Version.Value} (expected {SchemaVersion})");
            if (file.DefaultUid.HasValue)
            {
                hasDefUid = true;
                defUid = file.DefaultUid.Value;
            }
            if (file.DefaultGid.HasValue)
            {
                hasDefGid = true;
                defGid = file.DefaultGid.Value;
            }
        }

        if (cliUid.HasValue)
        {
            hasDefUid = true;
            defUid = cliUid.Value;
        }
        if (cliGid.HasValue)
        {
            hasDefGid = true;
            defGid = cliGid.Value;
        }

        var map = new WinFspUidMap(fileConfigured, hasDefUid, defUid, hasDefGid, defGid);

        if (file?.Users is not null)
        {
            for (int i = 0; i < file.Users.Count; i++)
            {
                var u = file.Users[i] ?? throw new ArgumentException($"uid-map: users[{i}] is null");
                var sid = WindowsSid.Parse(u.Sid ?? string.Empty);
                if (!u.Uid.HasValue)
                    throw new ArgumentException($"uid-map: users[{i}] ({sid.Canonical}): missing required 'uid'");
                if (map._sidToUser.ContainsKey(sid.Canonical))
                    throw new ArgumentException($"uid-map: users[{i}]: duplicate user SID '{sid.Canonical}'");
                if (map._uidToSid.TryGetValue(u.Uid.Value, out var prevSid))
                    throw new ArgumentException($"uid-map: users[{i}]: duplicate uid {u.Uid.Value} (conflicts with SID '{prevSid.Canonical}')");

                map._sidToUser[sid.Canonical] = new ResolvedUser(sid, u.Uid.Value, u.Gid);
                map._uidToSid[u.Uid.Value] = sid;
            }
        }

        if (file?.Groups is not null)
        {
            for (int i = 0; i < file.Groups.Count; i++)
            {
                var g = file.Groups[i] ?? throw new ArgumentException($"uid-map: groups[{i}] is null");
                var sid = WindowsSid.Parse(g.Sid ?? string.Empty);
                if (!g.Gid.HasValue)
                    throw new ArgumentException($"uid-map: groups[{i}] ({sid.Canonical}): missing required 'gid'");
                if (map._sidToGroup.ContainsKey(sid.Canonical))
                    throw new ArgumentException($"uid-map: groups[{i}]: duplicate group SID '{sid.Canonical}'");
                if (map._gidToSid.TryGetValue(g.Gid.Value, out var prevSid))
                    throw new ArgumentException($"uid-map: groups[{i}]: duplicate gid {g.Gid.Value} (conflicts with SID '{prevSid.Canonical}')");

                map._sidToGroup[sid.Canonical] = g.Gid.Value;
                map._gidToSid[g.Gid.Value] = sid;
            }
        }

        return map;
    }

    public static UidMapFileDto ParseJson(ReadOnlySpan<byte> raw)
    {
        if (raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF)
            raw = raw[3..];
        UidMapFileDto? dto;
        try
        {
            dto = JsonSerializer.Deserialize(raw, UidMapJsonContext.Default.UidMapFileDto);
        }
        catch (JsonException ex)
        {
            throw new ArgumentException($"uid-map: invalid JSON: {ex.Message}", ex);
        }
        return dto ?? throw new ArgumentException("uid-map: JSON document is null");
    }

    public static UidMapFileDto ParseToml(ReadOnlySpan<byte> raw)
    {
        if (raw.Length >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF)
            raw = raw[3..];
        string text = Encoding.UTF8.GetString(raw);
        string[] lines = text.Split('\n');

        int section = 0; // 0=top, 1=users, 2=groups
        var dto = new UidMapFileDto { Users = [], Groups = [] };
        var topSeen = new HashSet<string>(StringComparer.Ordinal);
        HashSet<string>? curKeys = null;

        for (int idx = 0; idx < lines.Length; idx++)
        {
            int lineNo = idx + 1;
            string line = lines[idx].TrimEnd('\r');
            string trimmed = StripTomlCommentAndTrim(line, lineNo);
            if (trimmed.Length == 0)
                continue;

            if (trimmed[0] == '[')
            {
                if (!trimmed.StartsWith("[[", StringComparison.Ordinal) || !trimmed.EndsWith("]]", StringComparison.Ordinal))
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: unsupported table header '{trimmed}' (expected [[users]] or [[groups]])");
                string secName = trimmed[2..^2].Trim();
                if (secName == "users")
                {
                    section = 1;
                    dto.Users!.Add(new UidMapUserDto());
                    curKeys = new HashSet<string>(StringComparer.Ordinal);
                }
                else if (secName == "groups")
                {
                    section = 2;
                    dto.Groups!.Add(new UidMapGroupDto());
                    curKeys = new HashSet<string>(StringComparer.Ordinal);
                }
                else
                {
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: unknown section [[{secName}]]");
                }
                continue;
            }

            int eq = trimmed.IndexOf('=');
            if (eq <= 0)
                throw new ArgumentException($"uid-map: TOML line {lineNo}: expected key = value assignment");
            string key = trimmed[..eq].Trim();
            string valStr = trimmed[(eq + 1)..].Trim();
            if (!IsValidTomlBareKey(key))
                throw new ArgumentException($"uid-map: TOML line {lineNo}: invalid key '{key}'");
            if (valStr.Length == 0)
                throw new ArgumentException($"uid-map: TOML line {lineNo}: missing value for key '{key}'");

            if (section == 0)
            {
                if (!topSeen.Add(key))
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: duplicate top-level key '{key}'");
                switch (key)
                {
                    case "version":
                        dto.Version = checked((int)ParseTomlUint32(valStr, lineNo, key));
                        break;
                    case "default_uid":
                        dto.DefaultUid = ParseTomlUint32(valStr, lineNo, key);
                        break;
                    case "default_gid":
                        dto.DefaultGid = ParseTomlUint32(valStr, lineNo, key);
                        break;
                    case "users":
                    case "groups":
                        if (valStr != "[]")
                            throw new ArgumentException($"uid-map: TOML line {lineNo}: use [[{key}]] array-of-tables syntax");
                        break;
                    default:
                        throw new ArgumentException($"uid-map: TOML line {lineNo}: unknown top-level key '{key}'");
                }
            }
            else if (section == 1)
            {
                if (!curKeys!.Add(key))
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: duplicate key '{key}' in [[users]]");
                var ent = dto.Users![^1];
                switch (key)
                {
                    case "sid": ent.Sid = ParseTomlString(valStr, lineNo, key); break;
                    case "uid": ent.Uid = ParseTomlUint32(valStr, lineNo, key); break;
                    case "gid": ent.Gid = ParseTomlUint32(valStr, lineNo, key); break;
                    default: throw new ArgumentException($"uid-map: TOML line {lineNo}: unknown key '{key}' in [[users]]");
                }
            }
            else
            {
                if (!curKeys!.Add(key))
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: duplicate key '{key}' in [[groups]]");
                var ent = dto.Groups![^1];
                switch (key)
                {
                    case "sid": ent.Sid = ParseTomlString(valStr, lineNo, key); break;
                    case "gid": ent.Gid = ParseTomlUint32(valStr, lineNo, key); break;
                    default: throw new ArgumentException($"uid-map: TOML line {lineNo}: unknown key '{key}' in [[groups]]");
                }
            }
        }
        return dto;
    }

    private static bool IsValidTomlBareKey(string key)
    {
        if (key.Length == 0) return false;
        for (int i = 0; i < key.Length; i++)
        {
            char c = key[i];
            bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
            if (!ok) return false;
        }
        return true;
    }

    private static string StripTomlCommentAndTrim(string line, int lineNo)
    {
        bool inDouble = false;
        bool inSingle = false;
        bool escaped = false;
        int cut = line.Length;
        for (int i = 0; i < line.Length; i++)
        {
            char c = line[i];
            if (inDouble)
            {
                if (escaped) { escaped = false; continue; }
                if (c == '\\') escaped = true;
                else if (c == '"') inDouble = false;
                continue;
            }
            if (inSingle)
            {
                if (c == '\'') inSingle = false;
                continue;
            }
            if (c == '"') inDouble = true;
            else if (c == '\'') inSingle = true;
            else if (c == '#') { cut = i; break; }
        }
        if (inDouble || inSingle)
            throw new ArgumentException($"uid-map: TOML line {lineNo}: unterminated string literal");
        return line[..cut].Trim();
    }

    private static string ParseTomlString(string raw, int lineNo, string key)
    {
        if (raw.Length < 2)
            throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: expected quoted string");
        if (raw[0] == '\'' && raw[^1] == '\'')
        {
            string inner = raw[1..^1];
            if (inner.Contains('\''))
                throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: invalid literal string");
            for (int i = 0; i < inner.Length; i++)
            {
                if (inner[i] < 0x20 && inner[i] != '\t')
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: control character in string");
            }
            return inner;
        }
        if (raw[0] == '"' && raw[^1] == '"')
        {
            string inner = raw[1..^1];
            var sb = new StringBuilder(inner.Length);
            for (int i = 0; i < inner.Length; i++)
            {
                char c = inner[i];
                if (c < 0x20 && c != '\t')
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: control character in string");
                if (c == '"')
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: unescaped quote in string");
                if (c == '\\')
                {
                    if (++i >= inner.Length)
                        throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: dangling escape");
                    sb.Append(inner[i] switch
                    {
                        '"' => '"',
                        '\\' => '\\',
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        _ => throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: unsupported escape \\{inner[i]}"),
                    });
                }
                else
                {
                    sb.Append(c);
                }
            }
            return sb.ToString();
        }
        throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: expected quoted string");
    }

    private static uint ParseTomlUint32(string raw, int lineNo, string key)
    {
        if (raw.Length == 0)
            throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: empty integer");
        var sb = new StringBuilder(raw.Length);
        for (int i = 0; i < raw.Length; i++)
        {
            char c = raw[i];
            if (c == '_')
            {
                if (i == 0 || i == raw.Length - 1 || raw[i - 1] < '0' || raw[i - 1] > '9' || raw[i + 1] < '0' || raw[i + 1] > '9')
                    throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: invalid underscore placement in '{raw}'");
                continue;
            }
            if (c < '0' || c > '9')
                throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: invalid uint32 integer '{raw}'");
            sb.Append(c);
        }
        string ds = sb.ToString();
        if (ds.Length > 1 && ds[0] == '0')
            throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: leading zero in '{raw}'");
        if (!uint.TryParse(ds, NumberStyles.None, CultureInfo.InvariantCulture, out uint v))
            throw new ArgumentException($"uid-map: TOML line {lineNo}: {key}: uint32 overflow in '{raw}'");
        return v;
    }

    public (uint Uid, uint Gid) ResolveForCreate(WindowsSid? ownerSid, WindowsSid? groupSid)
    {
        uint uid = DefaultUid;
        uint gid = DefaultGid;
        ResolvedUser? matchedUser = null;

        if (ownerSid is not null && _sidToUser.TryGetValue(ownerSid.Canonical, out var u))
        {
            uid = u.Uid;
            matchedUser = u;
        }
        if (groupSid is not null && _sidToGroup.TryGetValue(groupSid.Canonical, out uint g))
        {
            gid = g;
            return (uid, gid);
        }
        if (matchedUser is { Gid: uint primaryGid })
            gid = primaryGid;
        return (uid, gid);
    }

    public (uint? Uid, uint? Gid) ResolveForSetSecurity(uint secInfo, WindowsSid? ownerSid, WindowsSid? groupSid)
    {
        uint? newUid = null;
        uint? newGid = null;
        ResolvedUser? matchedUser = null;

        if ((secInfo & WinFspAbi.OwnerSecurityInformation) != 0 && ownerSid is not null)
        {
            if (_sidToUser.TryGetValue(ownerSid.Canonical, out var u))
            {
                newUid = u.Uid;
                matchedUser = u;
            }
            else if (HasDefaultUid)
            {
                newUid = DefaultUid;
            }
        }
        if ((secInfo & WinFspAbi.GroupSecurityInformation) != 0 && groupSid is not null)
        {
            if (_sidToGroup.TryGetValue(groupSid.Canonical, out uint g))
            {
                newGid = g;
            }
            else if (matchedUser is { Gid: uint primaryGid })
            {
                newGid = primaryGid;
            }
            else if (HasDefaultGid)
            {
                newGid = DefaultGid;
            }
        }
        return (newUid, newGid);
    }

    public bool TrySynthesizeSdForInode(uint uid, uint gid, out byte[] sd)
    {
        sd = [];
        if (_uidToSid.Count == 0 && _gidToSid.Count == 0)
            return false;
        bool hasOwner = _uidToSid.TryGetValue(uid, out var ownerSid);
        bool hasGroup = _gidToSid.TryGetValue(gid, out var groupSid);
        if (!hasOwner && !hasGroup)
            return false;

        ownerSid ??= WindowsSid.WellKnownAdmins;
        groupSid ??= WindowsSid.WellKnownAdmins;

        ulong cacheKey = ((ulong)uid << 32) | gid;
        if (_sdCache.TryGetValue(cacheKey, out var cached))
        {
            sd = cached;
            return true;
        }

        byte[] built = WinFspSecurityDescriptorCodec.SynthesizeSelfRelativeSd(ownerSid, groupSid);
        if (_sdCache.Count >= MaxSynthesizedSdCacheEntries)
            _sdCache.Clear();
        _sdCache[cacheKey] = built;
        sd = built;
        return true;
    }
}

public sealed class CaseSensitiveControlRequest
{
    public string Path { get; set; } = string.Empty;
    public bool Enable { get; set; }
}

public sealed class CaseSensitiveControlResponse
{
    public string Path { get; set; } = string.Empty;
    public bool CaseSensitive { get; set; }
    public bool VolumeCaseSensitive { get; set; }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = false)]
[JsonSerializable(typeof(CaseSensitiveControlRequest))]
[JsonSerializable(typeof(CaseSensitiveControlResponse))]
internal sealed partial class CaseSensitiveControlJsonContext : JsonSerializerContext;

public static class WinFspCaseSensitivePipe
{
    public static string SerializeRequest(CaseSensitiveControlRequest req) =>
        JsonSerializer.Serialize(req, CaseSensitiveControlJsonContext.Default.CaseSensitiveControlRequest);

    public static CaseSensitiveControlResponse DeserializeResponse(string json) =>
        JsonSerializer.Deserialize(json, CaseSensitiveControlJsonContext.Default.CaseSensitiveControlResponse)
        ?? throw new IOException("case-sensitive: empty JSON response");

    public static bool TryHandleControlCommand(WinFspHost? host, string cmd, string arg, out string reply)
    {
        reply = string.Empty;
        if (cmd != "CASE_GET" && cmd != "CASE_SET")
            return false;
        if (host is null)
        {
            reply = "ERR\tmount host is not active";
            return true;
        }

        try
        {
            var req = JsonSerializer.Deserialize(arg, CaseSensitiveControlJsonContext.Default.CaseSensitiveControlRequest);
            if (req is null)
            {
                reply = "ERR\tinvalid request JSON";
                return true;
            }
            string target = string.IsNullOrWhiteSpace(req.Path) ? "/" : req.Path.Trim();
            if (cmd == "CASE_SET")
                host.SetDirCaseSensitiveByPath(target, req.Enable);
            bool cs = host.GetDirCaseSensitiveByPath(target);
            var resp = new CaseSensitiveControlResponse
            {
                Path = WinFspAbi.WinPathToBtrfs(target),
                CaseSensitive = cs,
                VolumeCaseSensitive = host.VolumeCaseSensitive,
            };
            reply = "OK\t" + JsonSerializer.Serialize(resp, CaseSensitiveControlJsonContext.Default.CaseSensitiveControlResponse);
        }
        catch (Exception ex)
        {
            reply = "ERR\t" + ex.Message.Replace('\r', ' ').Replace('\n', ' ').Replace('\t', ' ');
        }
        return true;
    }
}
