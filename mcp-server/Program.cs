using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.Extensions.Options;
using Microsoft.IdentityModel.Tokens;
using SupabaseMcpServer.Options;
using SupabaseMcpServer.Services;

var builder = WebApplication.CreateBuilder(args);

builder.Services.Configure<SupabaseOptions>(builder.Configuration.GetSection("Supabase"));
builder.Services.Configure<KeycloakOptions>(builder.Configuration.GetSection("Keycloak"));

var supabaseUrl = builder.Configuration["Supabase:Url"]
    ?? throw new InvalidOperationException("缺少配置 Supabase:Url");
var issuer = builder.Configuration["Keycloak:Issuer"]
    ?? throw new InvalidOperationException("缺少配置 Keycloak:Issuer");
var requireHttpsMetadata = builder.Configuration.GetValue<bool?>("Keycloak:RequireHttpsMetadata") ?? false;
var autoToken = builder.Configuration.GetValue<bool?>("Keycloak:AutoToken") ?? false;

// ---- 认证：把 MCP 服务本身作为 Keycloak 的 Resource Server ----
// 与 supabase-keycloak 方案 B 一致：token 由 Keycloak 签发，这里只验签。
// 注意 issuer 不能带 /auth 前缀（Keycloak 17+ 已去掉），例如 http://localhost:8081/realms/supabase。
builder.Services.AddAuthentication(JwtBearerDefaults.AuthenticationScheme)
    .AddJwtBearer(options =>
    {
        options.Authority = issuer;
        options.RequireHttpsMetadata = requireHttpsMetadata;
        // 容器内访问 Keycloak 的内部地址（可选）。token 里的 iss 必须是外部地址
        // （如 http://localhost:8081/realms/supabase），但元数据要从容器可达地址拉，
        // 例如 http://keycloak:8080/realms/supabase。设置后 Authority 仅用于校验 iss。
        var metadataAddress = builder.Configuration["Keycloak:MetadataAddress"];
        if (!string.IsNullOrEmpty(metadataAddress))
        {
            options.MetadataAddress = metadataAddress.TrimEnd('/') + "/.well-known/openid-configuration";
        }
        options.TokenValidationParameters = new TokenValidationParameters
        {
            ValidateIssuer = true,
            ValidIssuer = issuer,
            // Keycloak 的 access token 默认 aud 是 "account"，而 PostgREST 看的是 role claim，
            // 这里放开 audience 校验（如需收紧可在 realm 中配置 audience mapper 后开启）。
            ValidateAudience = false,
            ValidateLifetime = true,
            ClockSkew = TimeSpan.FromSeconds(30),
        };
    });
builder.Services.AddAuthorization();
builder.Services.AddHttpContextAccessor();

// 取 token 用独立的 HttpClient（要走 Keycloak 的绝对地址，不能复用 Supabase 的 BaseAddress）。
//
// ★ 必须是单例：token 缓存住在实例字段里。AddHttpClient<T> 注册的是 transient，
//   每个 DI scope 都会 new 一个，缓存等于没有 —— 表现为每次工具调用都重新打一次
//   Keycloak token 接口（多 ~100ms 且把 Keycloak 打满）。
builder.Services.AddHttpClient("keycloak-token");
builder.Services.AddSingleton(sp => new KeycloakTokenProvider(
    sp.GetRequiredService<IHttpClientFactory>().CreateClient("keycloak-token"),
    sp.GetRequiredService<IOptions<KeycloakOptions>>(),
    sp.GetRequiredService<ILogger<KeycloakTokenProvider>>()));

builder.Services.AddHttpClient<SupabaseGateway>((sp, client) =>
{
    var opts = sp.GetRequiredService<IOptions<SupabaseOptions>>().Value;
    client.BaseAddress = new Uri(opts.Url.TrimEnd('/') + "/");
    client.Timeout = TimeSpan.FromSeconds(100);
});

builder.Services.AddMcpServer()
    .WithHttpTransport(options =>
    {
        // 无状态模式：每个 JSON-RPC 请求独立处理，自带 Authorization 头，
        // 适合按调用者身份透传 token 的场景。
        options.Stateless = true;
    })
    .WithToolsFromAssembly();

var app = builder.Build();

app.UseAuthentication();
app.UseAuthorization();

app.MapGet("/health", () => Results.Ok(new
{
    status = "ok",
    supabase = supabaseUrl,
    issuer,
    autoToken
})).AllowAnonymous();

if (autoToken)
{
    // 自动取 token 模式：客户端不需要（也不该）在配置里放 Bearer。
    // 身份由服务端用 Password Grant 取得并缓存续期。
    // 安全前提：本服务只监听本机（compose 里绑 127.0.0.1）。
    app.Logger.LogWarning(
        "Keycloak:AutoToken 已开启，/mcp 不再要求客户端携带 Bearer —— 请确保本服务未暴露到公网。");
    app.MapMcp("/mcp").AllowAnonymous();
}
else
{
    // MCP 端点：Streamable HTTP，路径 /mcp，要求携带 Keycloak 签发的 Bearer token。
    app.MapMcp("/mcp").RequireAuthorization();
}

app.Run();
