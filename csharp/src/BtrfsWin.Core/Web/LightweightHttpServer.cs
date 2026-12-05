using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;

namespace BtrfsWin.Core.Web;

public sealed class HttpRequestContext
{
    public required string Method { get; init; }
    public required string RawTarget { get; init; }
    public required string Path { get; init; }
    public required Dictionary<string, string> Query { get; init; }
    public required Dictionary<string, string> Headers { get; init; }
    public required byte[] Body { get; init; }

    public string? GetQuery(string key) =>
        Query.TryGetValue(key, out string? v) ? v : null;

    public string? GetHeader(string key) =>
        Headers.TryGetValue(key, out string? v) ? v : null;

    public T? ReadJson<T>(JsonTypeInfo<T> typeInfo) where T : class
    {
        if (Body.Length == 0)
            return null;
        return JsonSerializer.Deserialize(Body, typeInfo);
    }
}

public sealed class HttpResponseWriter
{
    private readonly Stream _stream;
    private bool _sent;

    public HttpResponseWriter(Stream stream)
    {
        _stream = stream;
    }

    public bool HasSent => _sent;

    public Task WriteJsonAsync<T>(int statusCode, T payload, JsonTypeInfo<T> typeInfo)
    {
        byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(payload, typeInfo);
        return WriteBytesAsync(statusCode, "application/json; charset=utf-8", bytes);
    }

    public Task WriteErrorAsync(int statusCode, string message, string? code = null) =>
        WriteJsonAsync(statusCode, new ApiErrorResponse { Error = message, Code = code }, BtrfsWebJsonContext.Default.ApiErrorResponse);

    public async Task WriteBytesAsync(
        int statusCode,
        string contentType,
        ReadOnlyMemory<byte> body,
        Dictionary<string, string>? extraHeaders = null)
    {
        if (_sent) return;
        _sent = true;

        var sb = new StringBuilder(256);
        sb.Append("HTTP/1.1 ").Append(statusCode).Append(' ').Append(StatusPhrase(statusCode)).Append("\r\n");
        sb.Append("Content-Type: ").Append(contentType).Append("\r\n");
        sb.Append("Content-Length: ").Append(body.Length).Append("\r\n");
        sb.Append("Access-Control-Allow-Origin: *\r\n");
        sb.Append("Access-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, OPTIONS\r\n");
        sb.Append("Access-Control-Allow-Headers: Content-Type, Accept, X-Requested-With\r\n");
        sb.Append("Connection: close\r\n");
        if (extraHeaders is not null)
        {
            foreach (var (k, v) in extraHeaders)
                sb.Append(k).Append(": ").Append(v).Append("\r\n");
        }
        sb.Append("\r\n");

        byte[] hdrBytes = Encoding.ASCII.GetBytes(sb.ToString());
        await _stream.WriteAsync(hdrBytes).ConfigureAwait(false);
        if (!body.IsEmpty)
            await _stream.WriteAsync(body).ConfigureAwait(false);
        await _stream.FlushAsync().ConfigureAwait(false);
    }

    public async Task WriteNoContentAsync(int statusCode = 204)
    {
        if (_sent) return;
        _sent = true;

        var sb = new StringBuilder(256);
        sb.Append("HTTP/1.1 ").Append(statusCode).Append(' ').Append(StatusPhrase(statusCode)).Append("\r\n");
        sb.Append("Content-Length: 0\r\n");
        sb.Append("Access-Control-Allow-Origin: *\r\n");
        sb.Append("Access-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, OPTIONS\r\n");
        sb.Append("Access-Control-Allow-Headers: Content-Type, Accept, X-Requested-With\r\n");
        sb.Append("Connection: close\r\n\r\n");

        byte[] hdrBytes = Encoding.ASCII.GetBytes(sb.ToString());
        await _stream.WriteAsync(hdrBytes).ConfigureAwait(false);
        await _stream.FlushAsync().ConfigureAwait(false);
    }

    private static string StatusPhrase(int code) => code switch
    {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        _ => "Status",
    };
}

/// <summary>
/// Zero-dependency, zero-URLACL, NativeAOT-friendly HTTP/1.1 server built directly on TcpListener.
/// Supports Content-Length, Transfer-Encoding: chunked, Expect: 100-continue, CORS, and multipart/form-data.
/// </summary>
public sealed class LightweightHttpServer : IDisposable
{
    private const int MaxHeaderBytes = 64 * 1024;
    private const long MaxBodyBytes = 256L * 1024 * 1024; // 256 MiB max upload / receive stream

    private readonly TcpListener _listener;
    private readonly Func<HttpRequestContext, HttpResponseWriter, Task> _handler;
    private readonly CancellationTokenSource _cts = new();
    private Task? _acceptLoop;
    private int _disposed;

    public string ListenAddr { get; }
    public int BoundPort => ((IPEndPoint)_listener.LocalEndpoint).Port;
    public string BoundAddress => $"{((IPEndPoint)_listener.LocalEndpoint).Address}:{BoundPort}";

    public LightweightHttpServer(string listenAddr, Func<HttpRequestContext, HttpResponseWriter, Task> handler)
    {
        _handler = handler;
        var (ip, port) = ParseListenAddress(listenAddr);
        _listener = new TcpListener(ip, port);
        _listener.Start();
        ListenAddr = $"{ip}:{BoundPort}";
    }

    public void Start()
    {
        _acceptLoop = Task.Run(() => AcceptLoopAsync(_cts.Token));
    }

    public static (IPAddress Ip, int Port) ParseListenAddress(string listenAddr)
    {
        string raw = string.IsNullOrWhiteSpace(listenAddr) ? "127.0.0.1:8787" : listenAddr.Trim();
        if (raw.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
            raw = raw[7..].TrimEnd('/');

        string hostPart;
        string portPart;
        if (raw.StartsWith('['))
        {
            int endBracket = raw.IndexOf(']');
            if (endBracket < 0)
                throw new ArgumentException($"Invalid IPv6 listen address: {listenAddr}");
            hostPart = raw[1..endBracket];
            portPart = endBracket + 2 <= raw.Length && raw[endBracket + 1] == ':' ? raw[(endBracket + 2)..] : "8787";
        }
        else
        {
            int colon = raw.LastIndexOf(':');
            if (colon < 0)
            {
                hostPart = raw;
                portPart = "8787";
            }
            else
            {
                hostPart = raw[..colon];
                portPart = raw[(colon + 1)..];
            }
        }

        int port = int.Parse(portPart, CultureInfo.InvariantCulture);
        if (port is < 0 or > 65535)
            throw new ArgumentOutOfRangeException(nameof(listenAddr), $"Invalid port {port}");

        IPAddress ip;
        if (string.IsNullOrEmpty(hostPart) || hostPart is "0.0.0.0" or "*" or "+")
            ip = IPAddress.Any;
        else if (hostPart.Equals("localhost", StringComparison.OrdinalIgnoreCase))
            ip = IPAddress.Loopback;
        else if (!IPAddress.TryParse(hostPart, out ip!))
            throw new ArgumentException($"Invalid listen IP/host '{hostPart}' in '{listenAddr}'");

        return (ip, port);
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await _listener.AcceptTcpClientAsync(ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch (SocketException)
            {
                if (ct.IsCancellationRequested) break;
                continue;
            }

            _ = Task.Run(() => HandleClientAsync(client, ct), CancellationToken.None);
        }
    }

    private async Task HandleClientAsync(TcpClient client, CancellationToken ct)
    {
        using (client)
        {
            client.NoDelay = true;
            client.ReceiveTimeout = 60_000;
            client.SendTimeout = 60_000;
            await using var stream = client.GetStream();
            var res = new HttpResponseWriter(stream);

            try
            {
                var req = await ReadHttpRequestAsync(stream, ct).ConfigureAwait(false);
                if (req is null)
                    return;

                if (req.Method.Equals("OPTIONS", StringComparison.OrdinalIgnoreCase))
                {
                    await res.WriteNoContentAsync(204).ConfigureAwait(false);
                    return;
                }

                await _handler(req, res).ConfigureAwait(false);
                if (!res.HasSent)
                    await res.WriteNoContentAsync(204).ConfigureAwait(false);
            }
            catch (HttpBadRequestException bad)
            {
                if (!res.HasSent)
                    await res.WriteErrorAsync(bad.StatusCode, bad.Message, bad.Code).ConfigureAwait(false);
            }
            catch (Exception ex)
            {
                if (!res.HasSent)
                {
                    try { await res.WriteErrorAsync(500, ex.Message, "INTERNAL_ERROR").ConfigureAwait(false); }
                    catch { }
                }
            }
        }
    }

    private static async Task<HttpRequestContext?> ReadHttpRequestAsync(NetworkStream stream, CancellationToken ct)
    {
        using var ms = new MemoryStream(4096);
        byte[] tmp = new byte[8192];
        int headerEnd = -1;

        while (headerEnd < 0)
        {
            int n = await stream.ReadAsync(tmp, ct).ConfigureAwait(false);
            if (n == 0)
                return null;
            ms.Write(tmp, 0, n);
            if (ms.Length > MaxHeaderBytes)
                throw new HttpBadRequestException(400, "HTTP headers exceed limit");

            ReadOnlySpan<byte> buf = ms.GetBuffer().AsSpan(0, (int)ms.Length);
            headerEnd = buf.IndexOf("\r\n\r\n"u8);
        }

        int bodyOffset = headerEnd + 4;
        string headerText = Encoding.ASCII.GetString(ms.GetBuffer(), 0, headerEnd);
        string[] lines = headerText.Split("\r\n");
        if (lines.Length == 0)
            throw new HttpBadRequestException(400, "Empty HTTP request");

        string[] reqLine = lines[0].Split(' ');
        if (reqLine.Length < 2)
            throw new HttpBadRequestException(400, "Malformed HTTP request line");

        string method = reqLine[0].ToUpperInvariant();
        string rawTarget = reqLine[1];

        string pathPart = rawTarget;
        string queryPart = string.Empty;
        int qIdx = rawTarget.IndexOf('?');
        if (qIdx >= 0)
        {
            pathPart = rawTarget[..qIdx];
            queryPart = rawTarget[(qIdx + 1)..];
        }
        string decodedPath = Uri.UnescapeDataString(pathPart);
        var query = ParseQueryString(queryPart);

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 1; i < lines.Length; i++)
        {
            int colon = lines[i].IndexOf(':');
            if (colon <= 0) continue;
            string hk = lines[i][..colon].Trim();
            string hv = lines[i][(colon + 1)..].Trim();
            headers[hk] = hv;
        }

        // Send 100-continue if requested (curl / HttpClient uploads)
        if (headers.TryGetValue("Expect", out string? expect) &&
            expect.Contains("100-continue", StringComparison.OrdinalIgnoreCase))
        {
            await stream.WriteAsync("HTTP/1.1 100 Continue\r\n\r\n"u8.ToArray(), ct).ConfigureAwait(false);
            await stream.FlushAsync(ct).ConfigureAwait(false);
        }

        int alreadyReadBody = (int)ms.Length - bodyOffset;
        byte[] bodyBytes;

        if (headers.TryGetValue("Transfer-Encoding", out string? te) &&
            te.Contains("chunked", StringComparison.OrdinalIgnoreCase))
        {
            bodyBytes = await ReadChunkedBodyAsync(stream, ms.GetBuffer(), bodyOffset, alreadyReadBody, ct).ConfigureAwait(false);
        }
        else if (headers.TryGetValue("Content-Length", out string? clStr) &&
                 long.TryParse(clStr, NumberStyles.Integer, CultureInfo.InvariantCulture, out long contentLen))
        {
            if (contentLen < 0 || contentLen > MaxBodyBytes)
                throw new HttpBadRequestException(413, $"Request body too large ({contentLen} bytes)");
            bodyBytes = new byte[contentLen];
            int copied = Math.Min(alreadyReadBody, (int)contentLen);
            if (copied > 0)
                Buffer.BlockCopy(ms.GetBuffer(), bodyOffset, bodyBytes, 0, copied);
            int total = copied;
            while (total < contentLen)
            {
                int n = await stream.ReadAsync(bodyBytes.AsMemory(total, (int)contentLen - total), ct).ConfigureAwait(false);
                if (n == 0)
                    throw new HttpBadRequestException(400, "Unexpected EOF reading request body");
                total += n;
            }
        }
        else
        {
            bodyBytes = [];
        }

        return new HttpRequestContext
        {
            Method = method,
            RawTarget = rawTarget,
            Path = decodedPath,
            Query = query,
            Headers = headers,
            Body = bodyBytes,
        };
    }

    private static async Task<byte[]> ReadChunkedBodyAsync(
        NetworkStream stream,
        byte[] initialBuf,
        int offset,
        int count,
        CancellationToken ct)
    {
        using var raw = new MemoryStream();
        if (count > 0)
            raw.Write(initialBuf, offset, count);

        using var decoded = new MemoryStream();
        int parsePos = 0;
        byte[] tmp = new byte[8192];

        async Task EnsureAvailableAsync(int needed)
        {
            while (raw.Length - parsePos < needed)
            {
                int n = await stream.ReadAsync(tmp, ct).ConfigureAwait(false);
                if (n == 0)
                    throw new HttpBadRequestException(400, "Unexpected EOF in chunked body");
                raw.Position = raw.Length;
                raw.Write(tmp, 0, n);
                if (raw.Length > MaxBodyBytes + 1024 * 1024)
                    throw new HttpBadRequestException(413, "Chunked request body too large");
            }
        }

        async Task<string> ReadLineAsync()
        {
            while (true)
            {
                ReadOnlySpan<byte> span = raw.GetBuffer().AsSpan(parsePos, (int)raw.Length - parsePos);
                int idx = span.IndexOf("\r\n"u8);
                if (idx >= 0)
                {
                    string line = Encoding.ASCII.GetString(raw.GetBuffer(), parsePos, idx);
                    parsePos += idx + 2;
                    return line;
                }
                int n = await stream.ReadAsync(tmp, ct).ConfigureAwait(false);
                if (n == 0)
                    throw new HttpBadRequestException(400, "Unexpected EOF reading chunk size");
                raw.Position = raw.Length;
                raw.Write(tmp, 0, n);
            }
        }

        while (true)
        {
            string sizeLine = (await ReadLineAsync().ConfigureAwait(false)).Trim();
            int semi = sizeLine.IndexOf(';');
            if (semi >= 0) sizeLine = sizeLine[..semi].Trim();
            if (!int.TryParse(sizeLine, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out int chunkSize) || chunkSize < 0)
                throw new HttpBadRequestException(400, $"Invalid chunk size '{sizeLine}'");
            if (chunkSize == 0)
                break;
            if (decoded.Length + chunkSize > MaxBodyBytes)
                throw new HttpBadRequestException(413, "Chunked request body exceeds limit");

            await EnsureAvailableAsync(chunkSize + 2).ConfigureAwait(false);
            decoded.Write(raw.GetBuffer(), parsePos, chunkSize);
            parsePos += chunkSize + 2; // skip trailing \r\n
        }

        return decoded.ToArray();
    }

    public static Dictionary<string, string> ParseQueryString(string query)
    {
        var dict = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (string.IsNullOrEmpty(query))
            return dict;
        foreach (string pair in query.Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = pair.IndexOf('=');
            if (eq < 0)
            {
                dict[DecodeQueryComponent(pair)] = string.Empty;
            }
            else
            {
                dict[DecodeQueryComponent(pair[..eq])] = DecodeQueryComponent(pair[(eq + 1)..]);
            }
        }
        return dict;
    }

    private static string DecodeQueryComponent(string s) =>
        Uri.UnescapeDataString(s.Replace('+', ' '));

    /// <summary>
    /// Minimal AOT-safe multipart/form-data parser for file upload and btrfs receive endpoints.
    /// </summary>
    public static bool TryParseMultipart(
        string? contentType,
        ReadOnlySpan<byte> body,
        out Dictionary<string, string> fields,
        out byte[]? fileData,
        out string? fileName)
    {
        fields = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        fileData = null;
        fileName = null;

        if (string.IsNullOrEmpty(contentType) ||
            !contentType.Contains("multipart/form-data", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        string? boundary = null;
        foreach (string seg in contentType.Split(';'))
        {
            string trimmed = seg.Trim();
            if (trimmed.StartsWith("boundary=", StringComparison.OrdinalIgnoreCase))
            {
                boundary = trimmed[9..].Trim().Trim('"');
                break;
            }
        }
        if (string.IsNullOrEmpty(boundary))
            return false;

        byte[] delim = Encoding.ASCII.GetBytes("--" + boundary);
        int pos = body.IndexOf(delim);
        if (pos < 0)
            return false;

        while (pos >= 0)
        {
            pos += delim.Length;
            if (pos + 2 <= body.Length && body[pos] == (byte)'-' && body[pos + 1] == (byte)'-')
                break;
            if (pos + 2 <= body.Length && body[pos] == (byte)'\r' && body[pos + 1] == (byte)'\n')
                pos += 2;
            else if (pos < body.Length && body[pos] == (byte)'\n')
                pos += 1;

            int nextDelim = body[pos..].IndexOf(delim);
            if (nextDelim < 0)
                break;

            ReadOnlySpan<byte> part = body.Slice(pos, nextDelim);
            if (part.Length >= 2 && part[^2] == (byte)'\r' && part[^1] == (byte)'\n')
                part = part[..^2];
            else if (part.Length >= 1 && part[^1] == (byte)'\n')
                part = part[..^1];

            int hdrEnd = part.IndexOf("\r\n\r\n"u8);
            int hdrSkip = 4;
            if (hdrEnd < 0)
            {
                hdrEnd = part.IndexOf("\n\n"u8);
                hdrSkip = 2;
            }
            if (hdrEnd >= 0)
            {
                string partHdr = Encoding.UTF8.GetString(part[..hdrEnd]);
                ReadOnlySpan<byte> partBody = part[(hdrEnd + hdrSkip)..];
                string? name = ExtractHeaderParam(partHdr, "name");
                string? fn = ExtractHeaderParam(partHdr, "filename");

                if (fn is not null || string.Equals(name, "file", StringComparison.OrdinalIgnoreCase))
                {
                    fileData = partBody.ToArray();
                    fileName = fn;
                }
                else if (!string.IsNullOrEmpty(name))
                {
                    fields[name] = Encoding.UTF8.GetString(partBody);
                }
            }

            pos += nextDelim;
        }

        return true;
    }

    private static string? ExtractHeaderParam(string headerBlock, string paramName)
    {
        foreach (string rawLine in headerBlock.Split('\n'))
        {
            string line = rawLine.Trim();
            if (!line.StartsWith("Content-Disposition:", StringComparison.OrdinalIgnoreCase))
                continue;
            foreach (string seg in line.Split(';'))
            {
                int eq = seg.IndexOf('=');
                if (eq <= 0) continue;
                string key = seg[..eq].Trim();
                if (!key.Equals(paramName, StringComparison.OrdinalIgnoreCase))
                    continue;
                string val = seg[(eq + 1)..].Trim();
                if (val.Length >= 2 && val[0] == '"' && val[^1] == '"')
                    val = val[1..^1];
                return val;
            }
        }
        return null;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;
        _cts.Cancel();
        try { _listener.Stop(); } catch { }
        try { _acceptLoop?.Wait(TimeSpan.FromSeconds(3)); } catch { }
        _cts.Dispose();
    }
}

public sealed class HttpBadRequestException : Exception
{
    public int StatusCode { get; }
    public string? Code { get; }

    public HttpBadRequestException(int statusCode, string message, string? code = null) : base(message)
    {
        StatusCode = statusCode;
        Code = code;
    }
}
