namespace SupabaseMcpServer.Options;

/// <summary>
/// Supabase 连接配置。对应 supabase-keycloak 项目 .env 中的 API_URL / ANON_KEY / SERVICE_ROLE_KEY。
/// </summary>
public sealed class SupabaseOptions
{
    /// <summary>Supabase API 网关地址（Envoy，compose 服务名 api-gw），例如 http://localhost:8000。</summary>
    public string Url { get; set; } = "http://localhost:8000";

    /// <summary>HS256 的 anon key，放在 apikey 请求头中（即使使用 Keycloak token 也必须带）。</summary>
    public string AnonKey { get; set; } = string.Empty;

    /// <summary>
    /// service_role key。当 MCP 请求没有携带用户 token 时作为兜底身份；
    /// Storage 管理类接口（如列出全部 bucket）也必须使用它。留空则回落到 anon key。
    /// </summary>
    public string? ServiceRoleKey { get; set; }
}
