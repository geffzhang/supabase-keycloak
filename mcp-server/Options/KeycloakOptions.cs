namespace SupabaseMcpServer.Options;

/// <summary>
/// Keycloak 相关配置：验签（Resource Server）+ 自动取 token。
/// </summary>
public sealed class KeycloakOptions
{
    /// <summary>
    /// token 里的 iss，必须与浏览器地址逐字一致，且不能带 /auth 前缀。
    /// 例如 http://localhost:8081/realms/supabase。
    /// </summary>
    public string Issuer { get; set; } = string.Empty;

    /// <summary>
    /// 可选：拉 JWKS/发现文档用的地址（容器内可达）。
    /// 例如 http://keycloak:8080/realms/supabase。设置后 Issuer 仅用于校验 iss。
    /// </summary>
    public string? MetadataAddress { get; set; }

    /// <summary>生产环境应为 true；本地 http 开发用 false。</summary>
    public bool RequireHttpsMetadata { get; set; }

    /// <summary>
    /// 自动取 token 模式。
    ///
    /// 为什么需要：Keycloak 的 accessTokenLifespan 默认只有 300 秒，而 MCP 客户端
    /// 配置里的 Authorization 头是静态的，5 分钟后必然 401，需要人工换 token。
    /// 开启后由服务端自己用 Password Grant 取 token 并缓存续期，客户端不用碰 token。
    ///
    /// 优先级仍然保留显式 token：MCP 请求带了 Bearer 就按那个人走 RLS。
    /// </summary>
    public bool AutoToken { get; set; }

    /// <summary>Password Grant 的 client_id（该 client 必须 directAccessGrantsEnabled）。</summary>
    public string? ClientId { get; set; }

    /// <summary>client_secret；公开客户端（public）留空即可。</summary>
    public string? ClientSecret { get; set; }

    /// <summary>Password Grant 的用户名。</summary>
    public string? Username { get; set; }

    /// <summary>Password Grant 的密码。</summary>
    public string? Password { get; set; }

    /// <summary>token 剩余寿命低于该秒数时提前续期，避免卡在失效边界。</summary>
    public int RefreshSkewSeconds { get; set; } = 60;
}
