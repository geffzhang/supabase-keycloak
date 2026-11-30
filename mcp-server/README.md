# Supabase MCP Server

基于 [ModelContextProtocol.AspNetCore](https://www.nuget.org/packages/ModelContextProtocol.AspNetCore)（官方 C# MCP SDK）封装的 HTTP MCP 服务，让任何 MCP 客户端（LLM Agent、IDE 插件等）通过标准化工具调用对自托管 Supabase 进行数据库（PostgREST）与对象存储（Storage）操作。

认证架构与 [geffzhang/supabase-keycloak](https://github.com/geffzhang/supabase-keycloak) 的**方案 B** 一致：

- 用户 token 由 Keycloak 统一签发，`auth.users` 保持空表；
- MCP 服务本身作为 Keycloak 的 Resource Server，用 JWKS 验签；
- 验签通过的用户 token 被**透传**给 Supabase，PostgREST/Storage 的 RLS 按调用者身份生效；
- 每个请求仍携带 Supabase 的 `apikey`（anon key）头——Supabase 的 JWKS 里同时有 Keycloak RSA 公钥和 HS256 oct 密钥，两者缺一不可。

```javascript
MCP Client ──Bearer(Keycloak JWT)──► /mcp (验签) ──apikey=ANON + Bearer 透传──► api-gw:8000
                                      │                                           ├─ /rest/v1/* (PostgREST+RLS)
                                      └─ 无 token 时回落 service_role/anon        └─ /storage/v1/* (Storage+RLS)
```

本目录是 `supabase-keycloak` 仓库的一部分（栈、SQL 迁移、AGENTS.md 都在同一个版本控制单元里）。

## 工具清单（9 个）

### 数据库（PostgREST）

| 工具 | 说明 |
| --- | --- |
| `list_tables` | 列出公开 schema 下所有表/视图。**需要 service_role**（OpenAPI 根路由仅 admin 可达）|
| `select_rows` | 查询行（支持 select/filter/order/limit/offset，filter 为 PostgREST 语法，如 `id=eq.1&name=like.*foo*`）|
| `call_rpc` | 调用数据库函数，例如 `post_voucher()`、`get_trial_balance()`。**这是唯一的写入口** |

> **没有通用表写工具。** `insert_rows` / `update_rows` / `delete_rows` 已移除 ——
> 写入面封闭在一组受校验的 Postgres 函数里，Agent 不能绕过业务规则直接改表。
> 详见下方「写入面为什么是封闭的」。

### 对象存储（Storage）

| 工具 | 说明 |
| --- | --- |
| `list_buckets` | 列出全部 bucket（需 service_role）|
| `list_objects` | 按 prefix 列出 bucket 内对象，支持搜索 |
| `create_signed_url` | 生成带有效期的签名下载 URL |
| `upload_object` | 上传文件（base64 内容），支持覆盖 |
| `download_object` | 下载小文件（≤1MB 内联返回 base64，大文件请用签名 URL）|
| `delete_objects` | 批量删除对象 |

## 业务逻辑在哪：这个服务只是网关，不是逻辑层

本服务**不写业务逻辑**，它是一层薄网关：MCP 工具 → PostgREST → Postgres。
真正的规则都在数据库里，以 Postgres 函数 / 视图 / 触发器的形式存在。

```
MCP 工具  →  PostgREST (/rest/v1/*)  →  Postgres 函数 / 视图 / 触发器
（本仓库）      （supabase-rest）        （supabase-keycloak/sql/finance/）
```

以财务分录系统为例（完整说明见主仓库 README 的「业务逻辑放哪：Postgres 函数 vs Edge Function」）：

| MCP 工具 | 实际打到哪 | 说明 |
|---|---|---|
| `call_rpc` → `post_voucher` | `POST /rest/v1/rpc/post_voucher` | 记账的**唯一写入口**，PL/pgSQL 函数 |
| `call_rpc` → `get_trial_balance` | `POST /rest/v1/rpc/get_trial_balance` | SQL 函数，返回 TABLE |
| `select_rows` → `v_*` | `GET /rest/v1/<视图>` | 分析视图，`security_invoker` 所以 RLS 生效 |

**为什么记账是 Postgres 函数而不是 Edge Function**：借贷平衡靠
`deferrable initially deferred` 约束触发器（只存在于数据库事务里），
写权限硬化靠 `SECURITY DEFINER`（表级 INSERT 已从 `authenticated` 撤销，
但函数以 owner 身份照写）。Edge Function 拿不到这两个保证。

## 写入面为什么是封闭的

工具清单里**没有** `insert_rows` / `update_rows` / `delete_rows`。写入只有一条路：

```
Agent ──call_rpc──► Postgres 函数（SECURITY DEFINER）──► 表
                      post_voucher / import_batch / create_account
                      close_period / reopen_period / sync_app_role
```

三道锁叠在一起：

1. **工具层**：通用写工具不存在，模型在工具清单里根本看不到。
2. **权限层**：业务表的 `INSERT/UPDATE/DELETE` 已从 `authenticated`、`anon` 撤销
   （`sql/finance/003_finance_api.sql`），凭证号计数器与审计日志也已撤销
   （`sql/finance/006_write_surface_lockdown.sql`）。
3. **规则层**：函数内部校验借贷平衡、期间锁定、科目合法性，并写审计日志。

为什么不在权限层收工就够了：`pg_default_acl` 显示 `public` schema **新表的默认权限
已经是 `authenticated=arwdDxtm`（全权）**，以后任何迁移新建的表都会自动重新可写。
逐表 revoke 是"每次迁移都得记得再做一遍"，移除工具才是一次性收口。

> 保留的写通道只有一条，且不经过 MCP：`scripts/import-excel.mjs` 以 Keycloak 用户
> token 写入 `staging_voucher_rows` / `import_batches` 暂存区，落地仍须走
> `import_batch()` 校验。

## 配置

`appsettings.json` 或环境变量（`__` 分隔）：

| 配置 | 说明 |
| --- | --- |
| `Supabase:Url` | Supabase 网关地址，如 `http://localhost:8000`（容器内是 `http://api-gw:8000`）|
| `Supabase:AnonKey` | 对应 `.env` 里的 `ANON_KEY`（HS256 JWT，必须）|
| `Supabase:ServiceRoleKey` | `.env` 里的 `SERVICE_ROLE_KEY`（无用户 token 时的兜底身份、`list_buckets` 必需）|
| `Keycloak:Issuer` | token 的 `iss`，如 `http://localhost:8081/realms/supabase`——**不能带 `/auth` 前缀**，且必须与浏览器地址逐字一致 |
| `Keycloak:MetadataAddress` | 可选。容器内访问 Keycloak 的内部地址（如 `http://keycloak:8080/realms/supabase`），用于拉 JWKS；设置后 `Issuer` 仅用于校验 `iss` |
| `Keycloak:RequireHttpsMetadata` | 生产环境应为 `true`，本地 http 开发用 `false` |
| `Keycloak:AutoToken` | 自动取 token 模式。`true` 时客户端不用带 Bearer，服务端自己取并缓存续期（见下节）|
| `Keycloak:ClientId` / `ClientSecret` | Password Grant 的凭据。公开客户端留空 secret |
| `Keycloak:Username` / `Password` | Password Grant 的用户名口令 |
| `Keycloak:RefreshSkewSeconds` | token 剩余寿命低于该秒数时提前续期，默认 60 |

## 自动取 token 模式（推荐用于长跑的 MCP 客户端）

Keycloak 的 `accessTokenLifespan` 默认只有 **300 秒**。MCP 客户端配置里的 `Authorization`
头是静态的，5 分钟后必然 401，需要有人手工换 token。

把 `Keycloak:AutoToken` 置为 `true` 后：

- 服务端用 Password Grant 自己取 token，按 `expires_in - RefreshSkewSeconds` 缓存续期；
- MCP 客户端配置里 **一个 secret 都不用放**：

```json
{
  "mcpServers": {
    "supabase": { "type": "http", "url": "http://localhost:5001/mcp" }
  }
}
```

- 身份优先级不变：**请求自带 token > 自动获取的 token > service_role > anon**。
  显式带了 token 时仍按那个人走 RLS。

> ⚠️ AutoToken 开启后 `/mcp` 是匿名可达的，**必须只绑本机**
> （compose 里是 `127.0.0.1:5001:8080`），不能暴露到局域网或公网。
> 生产环境应关掉 AutoToken，改用 OAuth / 独立客户端凭据。

## 本地运行

需要 **.NET 10 SDK**。仓库根的 `global.json` 已把 SDK 版本钉在 10.0.x
（`rollForward: latestFeature`：用本机最新的 10.0.x，绝不会自动跳到 .NET 11），
所以装了 .NET 10 就直接能跑，不用改任何配置。

```bash
# 在仓库根目录（.env 在那里）
./mcp-server/run-mcp.sh          # Git Bash
.\mcp-server\run-mcp.ps1         # PowerShell
```

脚本会自动从仓库根的 `.env` 读取 `ANON_KEY` / `SERVICE_ROLE_KEY` 并设好全部环境变量，
密钥不回显、不落盘到别处。

```bash
# 健康检查
curl http://localhost:5001/health
# MCP 端点
http://localhost:5001/mcp        (Streamable HTTP, POST)
```

## 与 supabase-keycloak 一起部署（Docker）

编排片段在仓库根目录：`docker-compose.mcp.yml`（不用再拷了）。

```bash
./scripts/start.sh --with-mcp
# 或者手动：
docker compose -f docker-compose.yml \
  -f docker-compose.supabase-thirdparty.yml \
  -f docker-compose.keycloak.yml \
  -f docker-compose.mcp.yml up -d mcp
```

MCP 端点：`http://localhost:5001/mcp`。

> 两条容易踩的：
> - 网络是 external 的，名字 = compose 项目名 + `_default`。本仓库项目名是 `supabase`，
>   所以是 `supabase_default`（`docker network ls | grep supabase` 可查）。
> - 网关服务名是 `api-gw`（容器名 `supabase-envoy`）。compose 给 network 起了
>   `envoy` 和 `kong` 两个 alias，所以 `http://kong:8000` 也能解析，但规范写法是 `api-gw`。

## 接入 MCP 客户端

AutoToken 开启时不需要任何凭据：

```json
{
  "mcpServers": {
    "supabase-finance": {
      "type": "http",
      "url": "http://localhost:5001/mcp"
    }
  }
}
```

AutoToken 关闭时，需要用 Keycloak 换 access token 并放进 `Authorization` 头：

```bash
curl -s http://localhost:8081/realms/supabase/protocol/openid-connect/token \
  -d grant_type=password -d client_id=supabase-verify \
  -d username=demo -d password=demo-password-change-me | jq -r .access_token
```

```json
{
  "mcpServers": {
    "supabase-finance": {
      "type": "http",
      "url": "http://localhost:5001/mcp",
      "headers": { "Authorization": "Bearer <上一步拿到的 access token>" }
    }
  }
}
```

**token 过期后需要换新** —— 这是 Keycloak `accessTokenLifespan` 决定的（默认 300 秒），
也正是主仓库 README 里「删掉 Keycloak 用户后已签发 token 在 exp 前仍有效」的同一机制。
AutoToken 就是为解决这个而生的。

## 与仓库坑点相关的实现说明

1. **`apikey` 永远用 Supabase anon key**：即使 `Authorization` 换成 Keycloak token，Supabase 侧 JWKS 里的 oct 密钥也要能验 `apikey`，否则 401（仓库坑点 1）。
2. **透传 token 让 RLS 生效**：MCP 服务不用 service_role 代替用户身份（除非调用方没带 token），RLS 里的 `(select auth.jwt() ->> 'sub')` 才能拿到真实用户。
3. **sub 必须是 UUID**：`upload_object` 走 Storage 时 `storage.objects.owner` 是 uuid 列；Keycloak 自建用户满足，导入/外部 user storage 用户会 500（仓库坑点 2）。
4. **issuer 不能带 `/auth`**：`Keycloak:Issuer` 写错会表现为"验签通过但 401"（仓库坑点 4）。
5. **audience 校验默认放开**：Keycloak access token 的 `aud` 默认是 `account`，而 PostgREST 看 `role` claim。如需收紧，在 Keycloak realm 配置 audience mapper 后打开 `ValidateAudience`。
6. **网关是 Envoy，它按 `apikey` 头判权限**：本基线没有 Kong 容器（`volumes/api/kong.yml` 是遗留文件，没人挂载）。Envoy 的 `rest-v1-openapi-protected` 路由（`path: /rest/v1/`，精确匹配 OpenAPI 根）要求 `apikey` 头**精确等于** `SERVICE_ROLE_KEY`，否则 `403 RBAC: access denied`；`/rest/v1/*` 前缀路由无此限制。
   所以走 service_role 时，**`apikey` 头必须一起换成 service_role key**，只换 `Authorization` 没用 —— Envoy 看的是 `apikey`。
   用户身份则相反：`apikey` 保持 anon key，`Authorization` 放 Keycloak token。
7. **`GET /rest/v1/`（OpenAPI 根）仅 admin 可达**：`list_tables` 必须用 service_role 凭据，否则永远 403。

## 目录结构

```javascript
Program.cs                     入口：认证 + MCP 端点 + DI
Options/SupabaseOptions.cs     Supabase 配置
Options/KeycloakOptions.cs     Keycloak 配置（验签 + 自动取 token）
Services/SupabaseGateway.cs    统一 HTTP 网关（token 解析/透传/回落、apikey 一致性）
Services/KeycloakTokenProvider.cs 自动取 token + 缓存续期（解 300 秒过期）
Tools/DatabaseTools.cs         PostgREST 工具
Tools/StorageTools.cs          Storage 工具
run-mcp.ps1 / run-mcp.sh       本地启动（自动读 .env 的密钥）
Dockerfile                     多阶段镜像（sdk:10.0 → aspnet:10.0）
.dockerignore                  排除 bin/obj，不进镜像
```
