using System.Net.Http.Headers;
using Microsoft.Extensions.Options;
using SupabaseMcpServer.Options;

namespace SupabaseMcpServer.Services;

/// <summary>
/// 对 Supabase（PostgREST / Storage）的 HTTP 访问封装。
/// 身份策略与 supabase-keycloak「方案 B」一致：
/// 1. apikey 头始终使用 anon key（HS256 JWT，Supabase 自家密钥）；
/// 2. Authorization 头优先透传当前 MCP 请求携带的 Keycloak 用户 token，
///    让 PostgREST/Storage/RLS 按调用者身份鉴权；
/// 3. 没有用户 token 时依次回落到：自动获取的 Keycloak token → service_role → anon。
/// </summary>
public sealed class SupabaseGateway
{
    private readonly HttpClient _http;
    private readonly IHttpContextAccessor _httpContextAccessor;
    private readonly SupabaseOptions _options;
    private readonly KeycloakTokenProvider _tokenProvider;
    private readonly ILogger<SupabaseGateway> _logger;

    public SupabaseGateway(
        HttpClient http,
        IHttpContextAccessor httpContextAccessor,
        IOptions<SupabaseOptions> options,
        KeycloakTokenProvider tokenProvider,
        ILogger<SupabaseGateway> logger)
    {
        _http = http;
        _httpContextAccessor = httpContextAccessor;
        _options = options.Value;
        _tokenProvider = tokenProvider;
        _logger = logger;
    }

    public string BaseUrl => _options.Url.TrimEnd('/');

    /// <summary>当前请求的用户 token（Keycloak 签发），无则为 null。</summary>
    private string? GetUserToken()
    {
        var header = _httpContextAccessor.HttpContext?.Request.Headers.Authorization.ToString();
        if (!string.IsNullOrEmpty(header) &&
            header.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
        {
            var token = header["Bearer ".Length..].Trim();
            return string.IsNullOrEmpty(token) ? null : token;
        }
        return null;
    }

    /// <summary>
    /// 解析实际用于调用 Supabase 的身份：返回 (Authorization token, apikey 头)。
    ///
    /// ★ apikey 头必须和 token 身份一致 —— Kong 的 key-auth 是按 **apikey** 认 consumer 的，
    ///   ACL 按 consumer 所在组放行：
    ///     · apikey=anon key        → consumer=anon → 组 anon → 只能访问 /rest/v1/*（非 OpenAPI 根）
    ///     · apikey=service_role key→ consumer=service_role → 组 admin → 可访问 OpenAPI 根
    ///   所以走 service_role 时，apikey 也必须换成 service_role key，否则 Kong 按 anon 放行并拒绝。
    ///   （用户身份走 anon key 是安全的：合并后的 JWKS 里 RS256 与 HS256 两种密钥都在。）
    /// </summary>
    private async Task<(string Token, string ApiKey)> ResolveCredentialsAsync(
        bool requireServiceRole, CancellationToken ct)
    {
        if (requireServiceRole)
        {
            var key = _options.ServiceRoleKey
                ?? throw new InvalidOperationException(
                    "该操作需要 service_role key，请在配置 Supabase:ServiceRoleKey 中提供。");
            return (key, key);
        }

        var userToken = GetUserToken();
        if (!string.IsNullOrEmpty(userToken)) return (userToken, _options.AnonKey);

        var autoToken = await _tokenProvider.GetTokenAsync(ct);
        if (!string.IsNullOrEmpty(autoToken)) return (autoToken, _options.AnonKey);

        if (!string.IsNullOrEmpty(_options.ServiceRoleKey))
            return (_options.ServiceRoleKey, _options.ServiceRoleKey);

        return (_options.AnonKey, _options.AnonKey);
    }

    private async Task<HttpRequestMessage> CreateRequestAsync(
        HttpMethod method, string relativePath, bool requireServiceRole,
        IDictionary<string, string>? extraHeaders, CancellationToken ct)
    {
        var request = new HttpRequestMessage(method, relativePath);
        var (token, apiKey) = await ResolveCredentialsAsync(requireServiceRole, ct);
        request.Headers.Add("apikey", apiKey);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        if (extraHeaders is not null)
        {
            foreach (var (k, v) in extraHeaders)
                request.Headers.TryAddWithoutValidation(k, v);
        }
        return request;
    }

    private static async Task<string> ReadResultAsync(HttpResponseMessage response, CancellationToken ct)
    {
        var text = await response.Content.ReadAsStringAsync(ct);
        if (!response.IsSuccessStatusCode)
        {
            return $"ERROR {(int)response.StatusCode} {response.ReasonPhrase}: {text}";
        }
        return string.IsNullOrWhiteSpace(text) ? $"OK {(int)response.StatusCode}" : text;
    }

    /// <summary>发送 JSON 请求并返回文本结果；非 2xx 时返回 "ERROR &lt;code&gt;: &lt;body&gt;"。</summary>
    public async Task<string> SendAsync(
        HttpMethod method,
        string relativePath,
        string? jsonBody = null,
        bool requireServiceRole = false,
        IDictionary<string, string>? extraHeaders = null,
        CancellationToken ct = default)
    {
        using var request = await CreateRequestAsync(
            method, relativePath, requireServiceRole, extraHeaders, ct);
        if (jsonBody is not null)
        {
            request.Content = new StringContent(jsonBody, System.Text.Encoding.UTF8, "application/json");
        }
        try
        {
            using var response = await _http.SendAsync(request, ct);
            return await ReadResultAsync(response, ct);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _logger.LogError(ex, "Supabase request failed: {Method} {Path}", method, relativePath);
            return $"ERROR: {ex.Message}";
        }
    }

    /// <summary>发送二进制请求（Storage 上传）。</summary>
    public async Task<string> SendBytesAsync(
        HttpMethod method,
        string relativePath,
        byte[] bytes,
        string contentType,
        bool requireServiceRole = false,
        IDictionary<string, string>? extraHeaders = null,
        CancellationToken ct = default)
    {
        using var request = await CreateRequestAsync(
            method, relativePath, requireServiceRole, extraHeaders, ct);
        request.Content = new ByteArrayContent(bytes);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue(contentType);
        try
        {
            using var response = await _http.SendAsync(request, ct);
            return await ReadResultAsync(response, ct);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _logger.LogError(ex, "Supabase upload failed: {Path}", relativePath);
            return $"ERROR: {ex.Message}";
        }
    }

    /// <summary>下载二进制内容（Storage 下载）。</summary>
    public async Task<(bool Ok, byte[]? Bytes, string ContentType, string Message)> DownloadAsync(
        string relativePath,
        CancellationToken ct = default)
    {
        using var request = await CreateRequestAsync(
            HttpMethod.Get, relativePath, requireServiceRole: false, extraHeaders: null, ct);
        try
        {
            using var response = await _http.SendAsync(request, ct);
            if (!response.IsSuccessStatusCode)
            {
                var text = await response.Content.ReadAsStringAsync(ct);
                return (false, null, string.Empty, $"ERROR {(int)response.StatusCode}: {text}");
            }
            var bytes = await response.Content.ReadAsByteArrayAsync(ct);
            var contentType = response.Content.Headers.ContentType?.ToString() ?? "application/octet-stream";
            return (true, bytes, contentType, string.Empty);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _logger.LogError(ex, "Supabase download failed: {Path}", relativePath);
            return (false, null, string.Empty, $"ERROR: {ex.Message}");
        }
    }
}
