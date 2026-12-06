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
        try
        {
            return JsonSerializer.Deserialize(Body, typeInfo);
        }
        catch (JsonException ex)
        {
            throw new HttpBadRequestException(400, $"Invalid JSON request body: {ex.Message}", "INVALID_REQUEST");
        }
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

    public Task WriteErrorAsync(int statusCode, string message, string? code = null, string? mountId = null, bool? canUnmount = null) =>
        WriteJsonAsync(
            statusCode,
            new ApiErrorResponse { Error = message, Code = code, MountId = mountId, CanUnmount = canUnmount },
            BtrfsWebJsonContext.Default.ApiErrorResponse);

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
        408 => "Request Timeout",
        409 => "Conflict",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        _ => "Status",
    };
}

/// <summary>
/// Zero-dependency, zero-URLACL, NativeAOT-friendly HTTP/1.1 server built directly on TcpListener.
/// Enforces bounded connection concurrency, per-request async deadlines, strict HTTP/1.1 framing,
/// bounded chunked line/trailer decoding, and strict RFC 7578 multipart boundary parsing.
/// </summary>
public sealed class LightweightHttpServer : IDisposable
{
    private const int MaxHeaderBytes = 64 * 1024;
    private const int MaxChunkLineBytes = 4 * 1024;
    private const int MaxTrailerBytes = 16 * 1024;
    private const long MaxBodyBytes = 256L * 1024 * 1024; // 256 MiB max upload / receive stream
    private const int MaxConcurrentConnections = 64;
    private static readonly TimeSpan HeaderReadTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan BodyReadTimeout = TimeSpan.FromSeconds(120);

    private readonly TcpListener _listener;
    private readonly Func<HttpRequestContext, HttpResponseWriter, Task> _handler;
    private readonly CancellationTokenSource _cts = new();
    private readonly SemaphoreSlim _connLimit = new(MaxConcurrentConnections, MaxConcurrentConnections);
    private int _activeConns;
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

            if (!_connLimit.Wait(0))
            {
                try { client.Dispose(); } catch { }
                continue;
            }
            Interlocked.Increment(ref _activeConns);
            _ = Task.Run(async () =>
            {
                try
                {
                    await HandleClientAsync(client, ct).ConfigureAwait(false);
                }
                finally
                {
                    Interlocked.Decrement(ref _activeConns);
                    _connLimit.Release();
                }
            }, CancellationToken.None);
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
                    await res.WriteErrorAsync(bad.StatusCode, bad.Message, bad.Code, bad.MountId, bad.CanUnmount).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                if (!res.HasSent)
                {
                    try { await res.WriteErrorAsync(408, "HTTP request timed out", "REQUEST_TIMEOUT").ConfigureAwait(false); }
                    catch { }
                }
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

    private static async Task<HttpRequestContext?> ReadHttpRequestAsync(NetworkStream stream, CancellationToken serverCt)
    {
        using var headerCts = CancellationTokenSource.CreateLinkedTokenSource(serverCt);
        headerCts.CancelAfter(HeaderReadTimeout);
        CancellationToken headerCt = headerCts.Token;

        using var ms = new MemoryStream(4096);
        byte[] tmp = new byte[8192];
        int headerEnd = -1;

        while (headerEnd < 0)
        {
            int n = await stream.ReadAsync(tmp, headerCt).ConfigureAwait(false);
            if (n == 0)
                return null;
            ms.Write(tmp, 0, n);
            if (ms.Length > MaxHeaderBytes)
                throw new HttpBadRequestException(400, "HTTP headers exceed 64 KiB limit", "HEADERS_TOO_LARGE");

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

        // http-resource-framing: strictly detect duplicate/conflicting Content-Length & Transfer-Encoding headers!
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        long? parsedContentLength = null;
        string? transferEncoding = null;

        for (int i = 1; i < lines.Length; i++)
        {
            int colon = lines[i].IndexOf(':');
            if (colon <= 0)
                throw new HttpBadRequestException(400, $"Malformed HTTP header line '{lines[i]}'");
            string hk = lines[i][..colon].Trim();
            string hv = lines[i][(colon + 1)..].Trim();

            if (hk.Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
            {
                foreach (string clTok in hv.Split(','))
                {
                    string t = clTok.Trim();
                    if (!long.TryParse(t, NumberStyles.None, CultureInfo.InvariantCulture, out long v))
                        throw new HttpBadRequestException(400, $"Invalid Content-Length header '{hv}'", "INVALID_FRAMING");
                    if (parsedContentLength.HasValue && parsedContentLength.Value != v)
                        throw new HttpBadRequestException(400, "Conflicting duplicate Content-Length headers", "INVALID_FRAMING");
                    parsedContentLength = v;
                }
            }
            else if (hk.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase))
            {
                transferEncoding = transferEncoding is null ? hv : $"{transferEncoding}, {hv}";
            }

            headers[hk] = hv;
        }

        if (transferEncoding is not null && parsedContentLength.HasValue)
            throw new HttpBadRequestException(400, "Conflicting Transfer-Encoding and Content-Length headers", "INVALID_FRAMING");

        bool isChunked = false;
        if (transferEncoding is not null)
        {
            var codings = transferEncoding.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            if (codings.Length != 1 || !codings[0].Equals("chunked", StringComparison.OrdinalIgnoreCase))
                throw new HttpBadRequestException(501, $"Unsupported Transfer-Encoding '{transferEncoding}'", "UNSUPPORTED_TRANSFER_ENCODING");
            isChunked = true;
        }

        using var bodyCts = CancellationTokenSource.CreateLinkedTokenSource(serverCt);
        bodyCts.CancelAfter(BodyReadTimeout);
        CancellationToken bodyCt = bodyCts.Token;

        // Send 100-continue if requested (curl / HttpClient uploads)
        if (headers.TryGetValue("Expect", out string? expect) &&
            expect.Contains("100-continue", StringComparison.OrdinalIgnoreCase))
        {
            await stream.WriteAsync("HTTP/1.1 100 Continue\r\n\r\n"u8.ToArray(), bodyCt).ConfigureAwait(false);
            await stream.FlushAsync(bodyCt).ConfigureAwait(false);
        }

        int alreadyReadBody = (int)ms.Length - bodyOffset;
        byte[] bodyBytes;

        if (isChunked)
        {
            bodyBytes = await ReadChunkedBodyAsync(stream, ms.GetBuffer(), bodyOffset, alreadyReadBody, bodyCt).ConfigureAwait(false);
        }
        else if (parsedContentLength.HasValue)
        {
            long contentLen = parsedContentLength.Value;
            if (contentLen < 0 || contentLen > MaxBodyBytes)
                throw new HttpBadRequestException(413, $"Request body too large ({contentLen} bytes)", "PAYLOAD_TOO_LARGE");
            bodyBytes = new byte[contentLen];
            int copied = Math.Min(alreadyReadBody, (int)contentLen);
            if (copied > 0)
                Buffer.BlockCopy(ms.GetBuffer(), bodyOffset, bodyBytes, 0, copied);
            int total = copied;
            while (total < contentLen)
            {
                int n = await stream.ReadAsync(bodyBytes.AsMemory(total, (int)contentLen - total), bodyCt).ConfigureAwait(false);
                if (n == 0)
                    throw new HttpBadRequestException(400, "Unexpected EOF reading request body", "TRUNCATED_BODY");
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

        void CompactBufferIfNeeded()
        {
            if (parsePos >= 65536 && parsePos >= raw.Length / 2)
            {
                int rem = (int)raw.Length - parsePos;
                if (rem > 0)
                    Buffer.BlockCopy(raw.GetBuffer(), parsePos, raw.GetBuffer(), 0, rem);
                raw.SetLength(rem);
                parsePos = 0;
            }
        }

        async Task EnsureAvailableAsync(int needed)
        {
            while (raw.Length - parsePos < needed)
            {
                int n = await stream.ReadAsync(tmp, ct).ConfigureAwait(false);
                if (n == 0)
                    throw new HttpBadRequestException(400, "Unexpected EOF in chunked body", "TRUNCATED_BODY");
                raw.Position = raw.Length;
                raw.Write(tmp, 0, n);
                if (raw.Length - parsePos > MaxBodyBytes + 1024 * 1024)
                    throw new HttpBadRequestException(413, "Chunked request body too large", "PAYLOAD_TOO_LARGE");
            }
        }

        async Task<string> ReadLineBoundedAsync(int maxLineBytes)
        {
            while (true)
            {
                int avail = (int)raw.Length - parsePos;
                ReadOnlySpan<byte> span = raw.GetBuffer().AsSpan(parsePos, avail);
                int idx = span.IndexOf("\r\n"u8);
                if (idx >= 0)
                {
                    if (idx > maxLineBytes)
                        throw new HttpBadRequestException(400, "Chunked framing line exceeds limit", "INVALID_FRAMING");
                    string line = Encoding.ASCII.GetString(raw.GetBuffer(), parsePos, idx);
                    parsePos += idx + 2;
                    return line;
                }
                if (avail > maxLineBytes)
                    throw new HttpBadRequestException(400, "Chunked framing line exceeds limit", "INVALID_FRAMING");

                int n = await stream.ReadAsync(tmp, ct).ConfigureAwait(false);
                if (n == 0)
                    throw new HttpBadRequestException(400, "Unexpected EOF reading chunk framing", "TRUNCATED_BODY");
                raw.Position = raw.Length;
                raw.Write(tmp, 0, n);
            }
        }

        while (true)
        {
            string sizeLine = (await ReadLineBoundedAsync(MaxChunkLineBytes).ConfigureAwait(false)).Trim();
            int semi = sizeLine.IndexOf(';');
            if (semi >= 0) sizeLine = sizeLine[..semi].Trim();
            if (sizeLine.Length == 0 ||
                !int.TryParse(sizeLine, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out int chunkSize) ||
                chunkSize < 0)
            {
                throw new HttpBadRequestException(400, $"Invalid chunk size '{sizeLine}'", "INVALID_FRAMING");
            }

            if (chunkSize == 0)
            {
                // Strictly consume bounded trailers until empty CRLF terminator line!
                int trailerBytes = 0;
                while (true)
                {
                    string tLine = await ReadLineBoundedAsync(MaxChunkLineBytes).ConfigureAwait(false);
                    if (tLine.Length == 0)
                        break;
                    trailerBytes += tLine.Length + 2;
                    if (trailerBytes > MaxTrailerBytes)
                        throw new HttpBadRequestException(400, "Chunked trailers exceed limit", "INVALID_FRAMING");
                }
                break;
            }

            if (decoded.Length + chunkSize > MaxBodyBytes)
                throw new HttpBadRequestException(413, "Chunked request body exceeds limit", "PAYLOAD_TOO_LARGE");

            await EnsureAvailableAsync(chunkSize + 2).ConfigureAwait(false);
            byte[] buf = raw.GetBuffer();
            if (buf[parsePos + chunkSize] != (byte)'\r' || buf[parsePos + chunkSize + 1] != (byte)'\n')
                throw new HttpBadRequestException(400, "Missing CRLF terminator after chunk payload", "INVALID_FRAMING");

            decoded.Write(buf, parsePos, chunkSize);
            parsePos += chunkSize + 2;
            CompactBufferIfNeeded();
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
    /// Strict RFC 7578 multipart/form-data parser: validates exact boundary lines (CRLF/LF + "--boundary" + CRLF/LF or "--")
    /// and REQUIRES an explicit closing boundary "--boundary--" so embedded prefixes or truncated streams never corrupt files
    /// (http-multipart-delimiters).
    /// </summary>
    public static bool IsMultipartContentType(string? contentType) =>
        !string.IsNullOrEmpty(contentType) &&
        contentType.Contains("multipart/form-data", StringComparison.OrdinalIgnoreCase);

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

        if (!IsMultipartContentType(contentType))
            return false;

        string? boundary = null;
        foreach (string seg in contentType!.Split(';'))
        {
            string trimmed = seg.Trim();
            if (trimmed.StartsWith("boundary=", StringComparison.OrdinalIgnoreCase))
            {
                boundary = trimmed[9..].Trim().Trim('"');
                break;
            }
        }
        if (string.IsNullOrEmpty(boundary) || boundary.Length > 70)
            return false;

        byte[] delim = Encoding.ASCII.GetBytes("--" + boundary);
        if (body.Length < delim.Length + 2)
            return false;

        // First boundary must appear at offset 0 (or after preamble ending with CRLF/LF).
        int pos;
        if (body.StartsWith(delim))
        {
            pos = 0;
        }
        else
        {
            pos = FindNextBoundaryLine(body, 0, delim, out _);
            if (pos < 0)
                return false;
        }

        bool sawClosingBoundary = false;
        while (pos >= 0)
        {
            int afterDelim = pos + delim.Length;
            if (afterDelim + 2 <= body.Length && body[afterDelim] == (byte)'-' && body[afterDelim + 1] == (byte)'-')
            {
                // Verify closing boundary ends cleanly (EOF or optional transport padding + CRLF/LF).
                int tail = afterDelim + 2;
                while (tail < body.Length && (body[tail] == (byte)' ' || body[tail] == (byte)'\t'))
                    tail++;
                if (tail == body.Length ||
                    body[tail] == (byte)'\n' ||
                    (tail + 1 < body.Length && body[tail] == (byte)'\r' && body[tail + 1] == (byte)'\n'))
                {
                    sawClosingBoundary = true;
                    break;
                }
                return false;
            }

            int partStart;
            if (afterDelim + 2 <= body.Length && body[afterDelim] == (byte)'\r' && body[afterDelim + 1] == (byte)'\n')
                partStart = afterDelim + 2;
            else if (afterDelim + 1 <= body.Length && body[afterDelim] == (byte)'\n')
                partStart = afterDelim + 1;
            else
                return false; // Invalid boundary line (e.g. prefix match inside data)

            int nextBoundaryLine = FindNextBoundaryLine(body, partStart, delim, out int partEnd);
            if (nextBoundaryLine < 0)
                return false; // Truncated multipart body missing closing boundary!

            ReadOnlySpan<byte> part = body.Slice(partStart, partEnd - partStart);
            int hdrEnd = part.IndexOf("\r\n\r\n"u8);
            int hdrSkip = 4;
            if (hdrEnd < 0)
            {
                hdrEnd = part.IndexOf("\n\n"u8);
                hdrSkip = 2;
            }
            if (hdrEnd < 0)
                return false; // Malformed part without header/body separator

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

            pos = nextBoundaryLine;
        }

        return sawClosingBoundary;
    }

    /// <summary>
    /// Searches <paramref name="body"/> from <paramref name="searchFrom"/> for a valid boundary line preceded by
    /// CRLF or LF and followed by CRLF, LF, or "--" (closing delimiter), ignoring any embedded raw prefix occurrences.
    /// </summary>
    private static int FindNextBoundaryLine(ReadOnlySpan<byte> body, int searchFrom, ReadOnlySpan<byte> delim, out int partEnd)
    {
        partEnd = -1;
        int cursor = searchFrom;
        while (cursor < body.Length)
        {
            int rel = body[cursor..].IndexOf(delim);
            if (rel < 0)
                return -1;
            int idx = cursor + rel;

            // Boundary MUST be preceded by CRLF or LF (and that preceding line break belongs to the boundary, not part data).
            int lineBreakLen = 0;
            if (idx >= searchFrom + 2 && body[idx - 2] == (byte)'\r' && body[idx - 1] == (byte)'\n')
                lineBreakLen = 2;
            else if (idx >= searchFrom + 1 && body[idx - 1] == (byte)'\n')
                lineBreakLen = 1;
            else
            {
                cursor = idx + 1;
                continue;
            }

            // Boundary MUST be followed by CRLF, LF, or "--" (+ optional whitespace + CRLF/LF/EOF).
            int after = idx + delim.Length;
            bool validAfter = false;
            if (after + 2 <= body.Length && body[after] == (byte)'\r' && body[after + 1] == (byte)'\n')
                validAfter = true;
            else if (after + 1 <= body.Length && body[after] == (byte)'\n')
                validAfter = true;
            else if (after + 2 <= body.Length && body[after] == (byte)'-' && body[after + 1] == (byte)'-')
                validAfter = true;

            if (validAfter)
            {
                partEnd = idx - lineBreakLen;
                return idx;
            }

            cursor = idx + 1;
        }
        return -1;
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
        // Wait briefly for active client handlers to drain cleanly.
        var drainDeadline = DateTime.UtcNow.AddSeconds(3);
        while (Volatile.Read(ref _activeConns) > 0 && DateTime.UtcNow < drainDeadline)
            Thread.Sleep(20);
        _connLimit.Dispose();
        _cts.Dispose();
    }
}

public sealed class HttpBadRequestException : Exception
{
    public int StatusCode { get; }
    public string? Code { get; }
    public string? MountId { get; }
    public bool? CanUnmount { get; }

    public HttpBadRequestException(int statusCode, string message, string? code = null, string? mountId = null, bool? canUnmount = null)
        : base(message)
    {
        StatusCode = statusCode;
        Code = code;
        MountId = mountId;
        CanUnmount = canUnmount;
    }
}
