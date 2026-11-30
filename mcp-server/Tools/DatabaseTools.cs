using System.ComponentModel;
using System.Text.Json;
using ModelContextProtocol.Server;
using SupabaseMcpServer.Services;

namespace SupabaseMcpServer.Tools;

/// <summary>
/// Supabase 数据库(PostgREST)相关 MCP 工具。
/// 过滤表达式使用 PostgREST 语法，例如 "id=eq.1&amp;name=like.*foo*"，
/// 常用操作符：eq / neq / gt / gte / lt / lte / like / ilike / in / is。
///
/// ★ 本类只提供读（list_tables / select_rows）和函数调用（call_rpc）。
///   通用表写工具（insert_rows / update_rows / delete_rows）已移除 ——
///   写入面封闭为一组受校验的 Postgres 函数（post_voucher / import_batch /
///   create_account / close_period / sync_app_role …），
///   Agent 不能绕过业务规则直接改表。
/// </summary>
[McpServerToolType]
public sealed class DatabaseTools
{
    private readonly SupabaseGateway _gateway;

    public DatabaseTools(SupabaseGateway gateway) => _gateway = gateway;

    private static string BuildQuery(
        string? select = null, string? filter = null, string? order = null,
        int? limit = null, int? offset = null)
    {
        var parts = new List<string>();
        if (!string.IsNullOrWhiteSpace(select)) parts.Add($"select={Uri.EscapeDataString(select)}");
        if (!string.IsNullOrWhiteSpace(filter)) parts.Add(filter!); // filter 保持原始 PostgREST 语法，不再编码
        if (!string.IsNullOrWhiteSpace(order)) parts.Add($"order={order}");
        if (limit.HasValue) parts.Add($"limit={limit}");
        if (offset.HasValue && offset > 0) parts.Add($"offset={offset}");
        return parts.Count == 0 ? string.Empty : "?" + string.Join("&", parts);
    }

    [McpServerTool(Name = "list_tables"),
     Description("列出 Supabase 公开 schema 下所有可访问的表和视图（来自 PostgREST OpenAPI 描述）。需要 service_role 权限（OpenAPI 根路由仅 admin 可达）。")]
    public async Task<string> ListTables(CancellationToken ct = default)
    {
        var result = await _gateway.SendAsync(HttpMethod.Get, "rest/v1/", requireServiceRole: true, ct: ct);
        if (result.StartsWith("ERROR")) return result;
        try
        {
            using var doc = JsonDocument.Parse(result);
            var names = new List<string>();
            if (doc.RootElement.TryGetProperty("paths", out var paths))
            {
                foreach (var prop in paths.EnumerateObject())
                {
                    var name = prop.Name.TrimStart('/');
                    if (!string.IsNullOrEmpty(name)) names.Add(name);
                }
            }
            return names.Count == 0
                ? "未发现任何表（当前 token 可能无权访问）。"
                : JsonSerializer.Serialize(names);
        }
        catch (JsonException)
        {
            return result; // 非 JSON 时原样返回
        }
    }

    [McpServerTool(Name = "select_rows"),
     Description("从表中查询数据行。filter 使用 PostgREST 过滤语法，例如 id=eq.1&name=like.*张*，多条件用 & 连接；留空表示不加过滤（受 limit 限制）。")]
    public async Task<string> SelectRows(
        [Description("表或视图名，例如 todos")] string table,
        [Description("要返回的列，逗号分隔，默认 *")] string select = "*",
        [Description("PostgREST 过滤表达式，例如 id=eq.1；可留空")] string? filter = null,
        [Description("排序，例如 created_at.desc、name.asc")] string? order = null,
        [Description("最大返回行数")] int limit = 50,
        [Description("跳过行数（分页）")] int offset = 0,
        CancellationToken ct = default)
    {
        var query = BuildQuery(select, filter, order, limit, offset);
        return await _gateway.SendAsync(HttpMethod.Get, $"rest/v1/{table}{query}", ct: ct);
    }

    [McpServerTool(Name = "call_rpc"),
     Description("调用数据库函数（PostgREST RPC），例如 post_voucher()、get_trial_balance()。这是本服务唯一的写入口 —— 通用表写工具已移除。")]
    public async Task<string> CallRpc(
        [Description("函数名")] string function,
        [Description("函数参数对象，例如 {\"id\":1}；无参函数传空对象 {}")] JsonElement arguments,
        CancellationToken ct = default)
    {
        return await _gateway.SendAsync(
            HttpMethod.Post, $"rest/v1/rpc/{function}", arguments.GetRawText(), ct: ct);
    }
}
