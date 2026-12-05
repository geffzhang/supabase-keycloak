using System.ComponentModel;
using System.Text.Json;
using ModelContextProtocol.Server;
using SupabaseMcpServer.Services;

namespace SupabaseMcpServer.Tools;

/// <summary>
/// Supabase Storage 相关 MCP 工具。
/// storage-api 将 JWT sub 原样写入 storage.objects.owner_id（text）；
/// 仅当 sub 是 UUID 时才写入 storage.objects.owner，因此 Keycloak sub 无需是 UUID。
/// </summary>
[McpServerToolType]
public sealed class StorageTools
{
    private const int MaxInlineDownloadBytes = 1 * 1024 * 1024; // 1MB，超出建议改用签名 URL

    private readonly SupabaseGateway _gateway;

    public StorageTools(SupabaseGateway gateway) => _gateway = gateway;

    private static string Seg(string s) => Uri.EscapeDataString(s);

    [McpServerTool(Name = "list_buckets"),
     Description("列出全部 Storage bucket（需要 service_role 权限）。")]
    public async Task<string> ListBuckets(CancellationToken ct = default)
    {
        return await _gateway.SendAsync(
            HttpMethod.Get, "storage/v1/bucket", requireServiceRole: true, ct: ct);
    }

    [McpServerTool(Name = "list_objects"),
     Description("列出某个 bucket 中的对象（按 prefix 前缀列出）。")]
    public async Task<string> ListObjects(
        [Description("bucket 名称")] string bucket,
        [Description("路径前缀，例如 \"folder/\"；根目录传空字符串")] string prefix = "",
        [Description("最大条数")] int limit = 100,
        [Description("偏移")] int offset = 0,
        [Description("按名称模糊搜索，可留空")] string? search = null,
        CancellationToken ct = default)
    {
        var body = JsonSerializer.Serialize(new
        {
            prefix,
            limit,
            offset,
            search,
            sortBy = new { column = "name", order = "asc" }
        });
        return await _gateway.SendAsync(
            HttpMethod.Post, $"storage/v1/object/list/{Seg(bucket)}", body, ct: ct);
    }

    [McpServerTool(Name = "create_signed_url"),
     Description("为对象生成带有效期的签名下载 URL。")]
    public async Task<string> CreateSignedUrl(
        [Description("bucket 名称")] string bucket,
        [Description("对象路径，例如 folder/file.png")] string path,
        [Description("有效期秒数")] int expiresIn = 3600,
        CancellationToken ct = default)
    {
        var body = JsonSerializer.Serialize(new { expiresIn });
        var result = await _gateway.SendAsync(
            HttpMethod.Post, $"storage/v1/object/sign/{Seg(bucket)}/{Seg(path)}", body, ct: ct);
        if (result.StartsWith("ERROR")) return result;
        try
        {
            using var doc = JsonDocument.Parse(result);
            var url = doc.RootElement.GetProperty("signedURL").GetString() ?? string.Empty;
            if (url.StartsWith('/')) url = _gateway.BaseUrl + "/storage/v1" + url;
            return JsonSerializer.Serialize(new { signedUrl = url, expiresIn });
        }
        catch (Exception)
        {
            return result;
        }
    }

    [McpServerTool(Name = "upload_object"),
     Description("上传文件到 bucket。内容为 base64 编码。bucket 可以是 public（配置 Supabase:Url 后网关代理）或 private。")]
    public async Task<string> UploadObject(
        [Description("bucket 名称")] string bucket,
        [Description("对象路径，例如 folder/file.txt")] string path,
        [Description("文件内容的 base64 编码")] string base64Content,
        [Description("MIME 类型")] string contentType = "application/octet-stream",
        [Description("路径已存在时是否覆盖")] bool upsert = false,
        CancellationToken ct = default)
    {
        byte[] bytes;
        try
        {
            bytes = Convert.FromBase64String(base64Content);
        }
        catch (FormatException)
        {
            return "ERROR: base64Content 不是合法的 base64 字符串。";
        }
        return await _gateway.SendBytesAsync(
            HttpMethod.Post, $"storage/v1/object/{Seg(bucket)}/{Seg(path)}",
            bytes, contentType,
            extraHeaders: new Dictionary<string, string> { ["x-upsert"] = upsert ? "true" : "false" },
            ct: ct);
    }

    [McpServerTool(Name = "download_object"),
     Description("下载对象内容，返回 base64。仅适合小文件（>1MB 请改用 create_signed_url）。")]
    public async Task<string> DownloadObject(
        [Description("bucket 名称")] string bucket,
        [Description("对象路径")] string path,
        CancellationToken ct = default)
    {
        var (ok, bytes, contentType, message) = await _gateway.DownloadAsync(
            $"storage/v1/object/{Seg(bucket)}/{Seg(path)}", ct);
        if (!ok) return message;
        if (bytes!.Length > MaxInlineDownloadBytes)
        {
            return JsonSerializer.Serialize(new
            {
                error = "文件超过 1MB，不适合内联返回，请改用 create_signed_url。",
                size = bytes.Length,
                contentType
            });
        }
        return JsonSerializer.Serialize(new
        {
            bucket,
            path,
            contentType,
            size = bytes.Length,
            base64 = Convert.ToBase64String(bytes)
        });
    }

    [McpServerTool(Name = "delete_objects"),
     Description("删除 bucket 中的一个或多个对象。")]
    public async Task<string> DeleteObjects(
        [Description("bucket 名称")] string bucket,
        [Description("要删除的对象路径数组")] string[] paths,
        CancellationToken ct = default)
    {
        if (paths.Length == 0) return "ERROR: paths 不能为空。";
        var body = JsonSerializer.Serialize(new { prefixes = paths });
        return await _gateway.SendAsync(
            HttpMethod.Delete, $"storage/v1/object/{Seg(bucket)}", body, ct: ct);
    }
}
