using System.ComponentModel;
using System.Text.Json;
using ModelContextProtocol.Server;
using SupabaseMcpServer.Services;

namespace SupabaseMcpServer.Tools;

/// <summary>
/// Supabase 数据库(PostgREST)相关 MCP 工具。
/// 过滤表达式使用 PostgREST 语法，例如 "id=eq.1&amp;name=like.*foo*"，
/// 常用操作符：eq / neq / gt / gte / lt / lte / like / ilike / in / is。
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

    [McpServerTool(Name = "insert_rows"),
     Description("向表中插入一行或多行，返回插入后的记录。")]
    public async Task<string> InsertRows(
        [Description("表名")] string table,
        [Description("要插入的记录，单个对象或对象数组，例如 {\"title\":\"a\"} 或 [{\"title\":\"a\"},{\"title\":\"b\"}]")] JsonElement records,
        [Description("是否按冲突主键做 upsert（merge-duplicates）")] bool upsert = false,
        CancellationToken ct = default)
    {
        var prefer = upsert ? "return=representation,resolution=merge-duplicates" : "return=representation";
        return await _gateway.SendAsync(
            HttpMethod.Post, $"rest/v1/{table}", records.GetRawText(),
            extraHeaders: new Dictionary<string, string> { ["Prefer"] = prefer }, ct: ct);
    }

    [McpServerTool(Name = "update_rows"),
     Description("更新表中满足条件的行。filter 必填且不能为空，防止误做全表更新。")]
    public async Task<string> UpdateRows(
        [Description("表名")] string table,
        [Description("PostgREST 过滤表达式（必填），例如 id=eq.1")] string filter,
        [Description("要更新的字段，例如 {\"done\":true}")] JsonElement values,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(filter))
            return "ERROR: filter 不能为空，防止全表更新。";
        return await _gateway.SendAsync(
            HttpMethod.Patch, $"rest/v1/{table}?{filter}", values.GetRawText(),
            extraHeaders: new Dictionary<string, string> { ["Prefer"] = "return=representation" }, ct: ct);
    }

    [McpServerTool(Name = "delete_rows"),
     Description("删除表中满足条件的行。filter 必填且不能为空，防止误做全表删除。")]
    public async Task<string> DeleteRows(
        [Description("表名")] string table,
        [Description("PostgREST 过滤表达式（必填），例如 id=eq.1")] string filter,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(filter))
            return "ERROR: filter 不能为空，防止全表删除。";
        return await _gateway.SendAsync(
            HttpMethod.Delete, $"rest/v1/{table}?{filter}",
            extraHeaders: new Dictionary<string, string> { ["Prefer"] = "return=representation" }, ct: ct);
    }

    [McpServerTool(Name = "call_rpc"),
     Description("调用数据库函数（PostgREST RPC），例如 is_admin()。")]
    public async Task<string> CallRpc(
        [Description("函数名")] string function,
        [Description("函数参数对象，例如 {\"id\":1}；无参函数传空对象 {}")] JsonElement arguments,
        CancellationToken ct = default)
    {
        return await _gateway.SendAsync(
            HttpMethod.Post, $"rest/v1/rpc/{function}", arguments.GetRawText(), ct: ct);
    }
}
