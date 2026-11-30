using System.Text.Json;
using Microsoft.Extensions.Options;
using SupabaseMcpServer.Options;

namespace SupabaseMcpServer.Services;

/// <summary>
/// Keycloak access token 提供者：用 Password Grant 换取并缓存 token。
///
/// 存在的理由：Keycloak 的 accessTokenLifespan 默认 300 秒。MCP 客户端配置里的
/// Authorization 头是静态的，5 分钟后必然 401，得有人手工换 token。这里让服务端
/// 自己管这件事，客户端配置里一个 secret 都不用放。
///
/// 身份优先级（MCP → PostgREST）：
///   1. MCP 请求自带的 Bearer token —— 显式带了谁就按谁走 RLS
///   2. 本提供者缓存的 token        —— 自动模式下用固定账号
///   3. service_role               —— 管理类操作
///   4. anon                       —— 兜底
/// </summary>
public sealed class KeycloakTokenProvider
{
    private readonly HttpClient _http;
    private readonly IOptions<KeycloakOptions> _options;
    private readonly ILogger<KeycloakTokenProvider> _logger;
    private readonly SemaphoreSlim _gate = new(1, 1);

    private string? _token;
    private DateTimeOffset _expiresAt = DateTimeOffset.MinValue;

    public KeycloakTokenProvider(
        HttpClient http,
        IOptions<KeycloakOptions> options,
        ILogger<KeycloakTokenProvider> logger)
    {
        _http = http;
        _options = options;
        _logger = logger;
    }

    /// <summary>自动取 token 所需的配置是否齐全。</summary>
    public bool Enabled
    {
        get
        {
            var o = _options.Value;
            return o.AutoToken
                && !string.IsNullOrWhiteSpace(o.Issuer)
                && !string.IsNullOrWhiteSpace(o.ClientId)
                && !string.IsNullOrWhiteSpace(o.Username);
        }
    }

    /// <summary>取一个可用的 access token；失败返回 null（调用方回落 service_role / anon）。</summary>
    public async Task<string?> GetTokenAsync(CancellationToken ct = default)
    {
        if (!Enabled) return null;

        if (_token is not null && DateTimeOffset.UtcNow < _expiresAt)
            return _token;

        await _gate.WaitAsync(ct);
        try
        {
            // 双检：并发请求只有一个真的去换 token
            if (_token is not null && DateTimeOffset.UtcNow < _expiresAt)
                return _token;

            var o = _options.Value;
            var endpoint = o.Issuer.TrimEnd('/') + "/protocol/openid-connect/token";

            var form = new Dictionary<string, string>
            {
                ["grant_type"] = "password",
                ["client_id"] = o.ClientId!,
                ["username"] = o.Username!,
                ["password"] = o.Password ?? string.Empty,
            };
            if (!string.IsNullOrWhiteSpace(o.ClientSecret))
                form["client_secret"] = o.ClientSecret!;

            using var resp = await _http.PostAsync(
                endpoint, new FormUrlEncodedContent(form), ct);
            var body = await resp.Content.ReadAsStringAsync(ct);

            if (!resp.IsSuccessStatusCode)
            {
                _logger.LogError("Keycloak 取 token 失败 {Status}: {Body}",
                    (int)resp.StatusCode, body);
                return null;
            }

            using var doc = JsonDocument.Parse(body);
            if (!doc.RootElement.TryGetProperty("access_token", out var at))
            {
                _logger.LogError("Keycloak 响应里没有 access_token");
                return null;
            }

            var accessToken = at.GetString();
            if (string.IsNullOrEmpty(accessToken)) return null;

            var expiresIn = 300;
            if (doc.RootElement.TryGetProperty("expires_in", out var ei)
                && ei.TryGetInt32(out var parsed))
            {
                expiresIn = parsed;
            }

            _token = accessToken;
            _expiresAt = DateTimeOffset.UtcNow.AddSeconds(
                Math.Max(30, expiresIn - o.RefreshSkewSeconds));

            _logger.LogInformation(
                "已获取 Keycloak token（有效期 {ExpiresIn}s，提前 {Skew}s 续期）",
                expiresIn, o.RefreshSkewSeconds);
            return _token;
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "获取 Keycloak token 时出错");
            return null;
        }
        finally
        {
            _gate.Release();
        }
    }
}
