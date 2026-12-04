# 自托管 Supabase 对接 Keycloak（用户由 Keycloak 统一管理）

**推荐方案：B —— PostgREST / Storage / Realtime 直接信任 Keycloak 签发的 JWT。**
Token 由 Keycloak 签发、Supabase 只验不签，`auth.users` 保持空表，
用户只有一个权威源。

方案 A（GoTrue 换发 token）在文末保留说明，**但它和"用户统一在 Keycloak"
的要求冲突**：会让 GoTrue 在 `auth.users` 里建一份用户镜像，等于双份用户。

> 📐 **想知道"为什么这样设计"**，看 **[DESIGN.md](DESIGN.md)** —— 七个关键决策的理由、
> 三道写入锁、安全模型与可复现的验证证据。本 README 只讲"怎么做"。

## 为什么必须选 B

| | 方案 A（GoTrue 包一层）| 方案 B（推荐）|
|---|---|---|
| 用户存储在哪 | `auth.users` 一份 + Keycloak 一份 | 只在 Keycloak |
| Keycloak 删用户 | `auth.users` 仍留着，要另外清 | 立刻是唯一真相 |
| 改密码 / 加角色 | 要和 GoTrue 同步 | Keycloak 一处生效 |
| 用户列表 | 两处，且会不一致 | 一处 |
| 代价 | Auth 全套功能可用 | 失去 GoTrue 的会话/MFA/踢人 |

既然要求"用户由 Keycloak 统一管理"，A 的双份存储就是必须付的代价，所以选 B。

## 快速开始

三步，全部随机化密钥，不需要手工填 `.env`。

```bash
# 1) 生成 .env：随机化所有口令，并用新的 JWT_SECRET 重签 ANON/SERVICE_ROLE
./scripts/init-env.sh

# 2) 起 Keycloak + Supabase（自动处理顺序依赖、合并 JWKS、等健康）
./scripts/start.sh

# 2') 顺带起 MCP 服务（可选，会多构建一个 .NET 镜像）
./scripts/start.sh --with-mcp

# 2'') 可选：Storage 改用 S3 后端（pgsty/silo）+ CDN 缓存层
./scripts/start.sh --with-silo

# 2''') 可选：Studio 独立端口 3001（Basic Auth）+ 日志（Logflare/Vector）
./scripts/start.sh --studio-public --with-logs

# 3) 端到端验证
KC_TEST_USER=demo KC_TEST_PASS=demo-password-change-me \
KEYCLOAK_CLIENT_ID=supabase-verify \
SUPABASE_URL=http://localhost:8000 \
SUPABASE_KEY=$(grep '^ANON_KEY=' .env | cut -d= -f2) \
KEYCLOAK_HOST=localhost:8081 KC_SCHEME=http \
./scripts/verify.sh b
```

期望最后一行是 `全部通过`。首次启动约 3–5 分钟（db 要跑几十个 init-script）。

**`start.sh` 做了什么**（顺序是硬依赖）：

1. 校验 `.env` 无重复键 —— 两份模板拼接会让空值覆盖有效值，导致全站 401
2. 起 Keycloak，等 `/health/ready`（在 **9000** 管理口，不是 8081）
3. `sync-jwks.sh` 把 Keycloak 公钥 + `JWT_SECRET` 的 oct 密钥**合并**成 JWKS
4. 先单独起 db 并等健康，再起其余服务（避免 `depends_on` 卡在 db unhealthy）
5. 等 rest / storage / realtime 健康

**服务地址**：Supabase API `http://localhost:8000`（Studio 同址，Basic Auth 密码见
`.env` 的 `DASHBOARD_PASSWORD`）、Keycloak `http://localhost:8081`（管理员见 `.env`）。

| 可选开关 | 新增地址 | 说明 |
|---|---|---|
| `--studio-public` | `http://localhost:3001` | Studio 独立端口，仍带 Basic Auth（同 `DASHBOARD_PASSWORD`）。便于单独配 HTTPS 反代 |
| `--with-silo` | `http://localhost:8100` | Storage 的 CDN 入口，只缓存 public bucket |
| `--with-logs` | Studio 左侧 Logs 菜单 | Logflare + Vector，日志落到 `_analytics` schema |
| `--with-mcp` | `http://localhost:5001/mcp` | MCP 服务（Streamable HTTP）|

加了 `--with-mcp` 还会起 MCP 服务：`http://localhost:5001/mcp`（Streamable HTTP）。
本机直跑（不走容器）：`./mcp-server/run-mcp.sh` 或 `.\mcp-server\run-mcp.ps1`。

realm 会自动导入，含 seed 用户 `demo`（口令 `demo-password-change-me`）与
`supabase-verify` client（**仅供本地验证脚本，生产请删**）。

## 文件

| 文件 | 作用 |
|---|---|
| `docker-compose.yml` | **官方基线原样副本**（supabase@4ead4b0），不要改它 |
| `volumes/` | 官方挂载文件（envoy / db 初始化 / realtime 等 25 个）|
| `env.template` | 官方 `.env.example` 副本，`init-env.sh` 以它为基线 |
| `BASELINE.txt` | 基线版本与升级步骤 |
| `docker-compose.keycloak.yml` | Keycloak + 自己的 Postgres，可独立 `up` |
| `docker-compose.supabase-thirdparty.yml` | **方案 B**：rest/storage/realtime 注入 JWKS |
| `docker-compose.supabase-auth.yml` | 方案 A 用（本场景不需要，保留备查）|
| `docker-compose.silo.yml` | S3 后端 + CDN：pgsty/silo 服务、建桶任务、storage 覆盖、nginx 缓存 |
| `cdn/nginx.conf` | CDN 缓存边界：只缓存 public bucket 匿名读，签名 URL 一律透传 |
| `sql/storage-silo-rls.sql` | Storage 的 bucket 与 RLS：归属判据用 `owner_id`（不是 `owner`）|
| `scripts/verify-storage.sh` | Storage 专项端到端判据（11 项，含两组负向门禁）|
| `docker-compose.studio.yml` | Studio 独立端口 3001（nginx 反代 + Basic Auth）|
| `studio/nginx.conf` | Studio 反代配置；密码文件 `studio/htpasswd` 由 init-env.sh 生成（gitignore）|
| `scripts/verify-studio.sh` | Studio 独立端口判据（无密码/错密码 401 + 正确密码 200）|
| `docker-compose.logs.yml` | 官方 logs overlay（同基线 commit）：Logflare + Vector |
| `logs/vector.yml` | 官方 Vector 采集配置（同基线 commit）|
| `scripts/verify-logs.sh` | 日志链路判据：唯一标记 → 查 `_analytics` 后端表 |
| `keycloak/realm-supabase.json` | 可导入 realm：两个 client、claim mapper、固定 UUID 的 demo 用户 |
| `scripts/init-env.sh` | 从官方模板生成 `.env`：随机化密钥、重签 ANON/SERVICE_ROLE、自检 |
| `scripts/start.sh` | 一键启动，处理顺序依赖与健康等待 |
| `scripts/sync-jwks.sh` | **合并** Keycloak 公钥 + legacy HS256 写入 `.env` |
| `scripts/verify.sh` | 端到端验证（`b`），含 sub 形态与 anon 存活判据 |
| `scripts/wait-keycloak.sh` | 探 `/health/ready`（镜像里没有 curl，从宿主机探）|
| `sql/roles-and-rls.sql` | 角色表、`is_admin()`、RLS 写法与两个坑 |
| `sql/finance/` | 财务分录系统：表结构、8 个分析视图、`post_voucher` 唯一写入口、Excel 导入 |
| `scripts/import-excel.mjs` | Excel → 暂存 → 校验 → 落地（解析用 SheetJS，判定在库里）|
| `AGENTS.md` | Agent 记账与分析规约：铁律、查询模板、排错速查表 |
| `DESIGN.md` | **设计说明**：七个关键决策的理由、三道写入锁、安全模型、验证证据 |
| `mcp-server/` | 自研 MCP 服务（C# / .NET 10）：PostgREST + Storage 的 9 个工具，AutoToken 模式 |
| `docker-compose.mcp.yml` | MCP 服务的编排片段（`./scripts/start.sh --with-mcp` 会自动带上）|

## 五条一旦搞错就很难查的坑

### 1. JWKS 必须"合并"，不能只放 Keycloak 公钥

这是实际踩到的。`supabase-js` 每个请求带两个头：

```
apikey: <ANON_KEY>              ← HS256 JWT，用 JWT_SECRET 签的
Authorization: Bearer <token>   ← 用户 token（这里才是 Keycloak 签的）
```

如果把 `PGRST_JWT_SECRET` 整个换成 Keycloak 的 JWKS，PostgREST / Storage /
Realtime 就再也验不过 `anon` 和 `service_role` 这两把 HS256 密钥了 ——
未登录请求 401、Dashboard 打不开、后端 service_role 全废。现象特别像
"Keycloak 配错了"，其实是把自己家的钥匙丢了。

`sync-jwks.sh` 会把 `JWT_SECRET` 转成 RFC 7517 的 `oct` 密钥并入 JWKS：

```json
{"keys":[
  {"kid":"...","kty":"RSA","alg":"RS256", "...":"..."},        // 验 Keycloak 用户 token
  {"kty":"oct","k":"<base64url(JWT_SECRET)>","alg":"HS256"}     // 验 anon/service_role
]}
```

`verify.sh` 第 4c 步用 anon key 打一次 REST 来守住这条。

### 2. Keycloak 用户的 sub 必须是 UUID

`storage.objects.owner` 是 **`uuid`** 列（migration `0017` 只删了外键，
没改列类型；`0018` 另外加了 `owner_id text` 用来取代它）。
sub 不是 UUID 时上传文件直接：

```
500 invalid input syntax for type uuid: "auth0|user_abc123"
```

Keycloak 自建用户的 sub 天生是 UUID v4，默认没问题；风险在**导入用户**
或用外部 user storage（sub 会变成 `f:provider:xxx`）。
`verify.sh` 第 4b 步检查这一条。

realm JSON 里给 demo 用户固定了 id，避免重新导入时 UUID 漂移导致
`owner` 对不上：

```json
"id": "d0000000-0000-4000-8000-000000000001"
```

### 3. JWKS 是启动时快照，不会自动刷新

Cloud 上的 Third-Party Auth 会周期去拉 `jwks_uri`；**自托管不会**。
Keycloak 轮换密钥后旧 kid 的 token 立刻 401。轮换流程：

```bash
./scripts/sync-jwks.sh
docker compose -f docker-compose.yml -f docker-compose.supabase-thirdparty.yml \
  up -d --force-recreate rest storage realtime
```

`restart` 不算，它不重读环境变量。

### 4. issuer 不能带 `/auth`

Keycloak 17 之后路径前缀去掉了。`https://kc/auth/realms/x` 会 404，
正确是 `https://kc/realms/x`。而 `KC_HOSTNAME`（compose 里的 `--hostname`）
决定 token 里的 `iss`，写成容器内地址会导致"验签通过但 iss 对不上"，
表现为莫名其妙的 401。反代后面必须 `--proxy-headers=xforwarded`，
且 `.env` 里的 `KEYCLOAK_HOST` 与浏览器地址栏逐字一致。

`verify.sh` 第 1 步会拒掉带 `/auth` 的 issuer。

### 5. 网关是 Envoy，它按 `apikey` 头判权限

本基线的网关不是 Kong，而是 **Envoy**（compose 服务名 `api-gw`，容器名 `supabase-envoy`，
镜像 `envoyproxy/envoy:v1.39.6`）。它在 `volumes/api/envoy/lds.template.yaml` 里配了两条路由：

| 路由 | 匹配 | 权限要求 |
|---|---|---|
| `rest-v1-openapi-protected` | `path: /rest/v1/`（**精确**，PostgREST 的 OpenAPI 根）| RBAC `ALLOW`，唯一策略 `admin`：`apikey` 头必须**精确等于** `SERVICE_ROLE_KEY`（或 `SERVICE_ROLE_KEY_ASYMMETRIC`）|
| `rest-v1-protected` | `prefix: /rest/v1/`（表 / 视图 / RPC 全部）| 无此限制 |

不满足就是 Envoy RBAC 过滤器的 **`403 RBAC: access denied`**。

> ⚠️ `volumes/api/kong.yml` 是**基线遗留文件，没有任何服务挂载它**（`api-gw` 只挂
> `volumes/api/envoy/*`）。别照着 kong.yml 理解这个栈。

由此推论出两条实操规则：

- **凡是要走 OpenAPI 根的请求（如 MCP 的 `list_tables`），`apikey` 头必须是
  service_role key。** 只把 `Authorization` 换成 service_role 没用 —— Envoy 看的是
  `apikey`。
- **用户身份则是 `apikey` 用 anon key + `Authorization` 用 Keycloak token**：
  Envoy 的 Lua 过滤器把 `apikey` 翻译成对应 JWT 下发给 PostgREST，而客户端自己带的
  Bearer token 才是 PostgREST 实际验签的对象，RLS 按它生效。

## Studio 能做什么、不能做什么

Studio 自带**可视化表编辑**（Table Editor，走 `supabase/postgres-meta`）和 **SQL
编辑器**。日志管理（Logs Explorer）从 2026-06 起被官方拆成 opt-in overlay，基线
`docker-compose.yml` 里写死了 `ENABLED_FEATURES_LOGS_ALL: "false"`，所以默认没有
Logs 菜单。加 `--with-logs` 才会起 Logflare + Vector 并打开菜单。

两个必须知道的边界：

1. **方案 B 下 Studio 的 Authentication → Users 是空的。** `auth.users` 保持空表，
   用户只在 Keycloak。这不是故障。
2. **不要在 SQL 编辑器里直接改业务表。** Studio 用 `POSTGRES_USER_READ_WRITE: postgres`，
   等于超级用户，会绕过三道写入锁。查询没问题，写入要走 `sql/finance/` 的受校验函数。

Studio 公开访问用 `--studio-public`（独立端口 3001，仍带 Basic Auth）。**不要裸奔**：
Studio 持有 Postgres 超级用户权限，生产环境必须在 3001 前面挂 TLS 终止（Caddy /
云负载均衡），且不要把 Basic Auth 当成唯一防线。

## 客户端怎么接

方案 B 下**不要**用 `supabase.auth.*` 登录，登录完全交给 Keycloak：

```ts
import Keycloak from 'keycloak-js'
import { createClient } from '@supabase/supabase-js'

const kc = new Keycloak({
  url: 'https://kc.example.com',
  realm: 'supabase',
  clientId: 'supabase-spa',   // public client，PKCE
})
await kc.init({ onLoad: 'login-required', pkceMethod: 'S256' })

const supabase = createClient(
  'https://supabase.example.com',
  '<anon key>',
  {
    // 关键：用 accessToken 函数，不要手写 Authorization 头
    accessToken: async () => kc.token ?? null,
  }
)
```

三点注意：

- **别用 `supabase.auth.getUser()`** —— 它只认 GoTrue 自己签的 token。
  要验身份用 `kc.tokenParsed`，或在后端用 JWKS 自己验。
- **`signOut()` 对 Keycloak 无效**，只清 Supabase 侧本地状态。
  真登出要走 `kc.logout()`（Keycloak 的 `end_session_endpoint`）。
- 若同一前端还要用 Supabase Auth，必须加限制性策略防 sub 撞车；
  只部署 Keycloak 则不需要。

## 角色与 RLS

Keycloak 的 `app_admin` **不会**变成 Postgres 角色。进库的 role 永远是
`authenticated`，写成 `to app_admin` 会报 `role "app_admin" does not exist`。
正确做法见 `sql/roles-and-rls.sql`：建 `user_roles` 表 + `is_admin()` 函数。

另外**不要用 `auth.uid()`**：sub 不是合法 UUID 时它抛异常而不是返回 null。
统一用 `(select auth.jwt() ->> 'sub')`，外层 `select` 是为了走 InitPlan 缓存
（否则每个 policy 对每行都要重新解析一次 json）。

### Storage 的归属列是 `owner_id`，不是 `owner`

`storage.objects` 有两列：`owner`（uuid）和 `owner_id`（text）。实测 storage-api
v1.89.12 的写库逻辑是：JWT sub 原样写进 `owner_id`，只有 sub 恰好是 UUID 时才
**同时**写进 `owner`。所以 RLS 必须比对 `owner_id`：

```sql
create policy "own files" on storage.objects for select to authenticated
using (bucket_id = 'documents'
       and owner_id = (select auth.jwt() ->> 'sub'));
```

用 `owner` 比对会在外部用户 / user storage 的 sub（`f:provider:xxx`）上直接 500。
完整策略见 `sql/storage-silo-rls.sql`。

### S3 后端 + CDN（`--with-silo`）

文件默认落在 `volumes/storage` 本地盘。加 `--with-silo` 后改用
[pgsty/silo](https://github.com/pgsty/silo)（MinIO 上游停止社区分发后由 Pigsty
维护的 fork，保留 S3 协议与 `MINIO_*` 变量）作 S3 后端，并在 :8100 起一层
nginx CDN。

**换后端不改权限模型。** RLS 还是上面那套，只是文件字节存在 S3。CDN 的缓存
边界是安全关键：

| 路径 | 是否缓存 | 原因 |
|---|---|---|
| `/storage/v1/object/public/*` | ✅ 1h | public bucket 本来匿名可读，缓存不扩大权限 |
| `/object/sign/*`、`/object/<bucket>/*` | ❌ BYPASS | 签名 URL 带 token，进共享缓存等于越权 |
| 带 `Authorization` 的任何请求 | ❌ BYPASS | 防止不同用户身份内容串号 |

公开 bucket 仍要求 `apikey` 头（Envoy 网关契约），它是公开的全站一致值，
可以进缓存 key。`storage-api` 对公开对象返回 `cache-control: no-cache`，
nginx 配置里显式忽略该头，否则 CDN 永不命中。

专项验证（11 项，含负向门禁）：

```bash
./scripts/verify-storage.sh
```

## 业务逻辑放哪：Postgres 函数 vs Edge Function

Supabase 上有两条路都能"跑服务端代码"，但性质完全不同。选错了要么丢掉事务与
约束，要么丢掉 Node 生态。

### 一句话区分

| | Postgres 函数 | Edge Function |
|---|---|---|
| 跑在哪 | Postgres 进程内（`supabase-db` 容器）| Deno 运行时（`supabase-edge-functions` 容器）|
| 写什么 | SQL / PL/pgSQL | TypeScript (Deno) |
| 暴露方式 | PostgREST RPC：`POST /rest/v1/rpc/<fn>` | HTTP 触发：`POST /functions/v1/<name>` |
| 谁能调 | 任何能拿到 JWT 的客户端（RLS 生效）| 任何人（要自己校验 JWT）|
| 事务 | ✅ 与表写入同一事务 | ❌ 独立进程自己开连接，**不共享事务** |
| 触发器 / 约束 | ✅ 数据库强制，绕不过去 | ❌ 应用层自觉检查，能被绕过 |
| 延迟约束 | ✅ `deferrable initially deferred` | ❌ 不适用 |
| 性能 | 无容器间往返，实测 10–60ms | 多一次容器间 HTTP |

### 怎么确认某个东西是哪一种

```sql
select p.proname, l.lanname as lang, p.prokind as kind,
       p.prosecdef as secdef, p.provolatile as volat,
       pg_get_function_result(p.oid) as result
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
join pg_language  l on l.oid = p.prolang
where p.proname = 'post_voucher';
```

```
 proname      | lang     | kind | secdef | volat | result
--------------+----------+------+--------+-------+---------
 post_voucher | plpgsql  | f    | t      | v     | jsonb
```

- `lang` 是 `plpgsql` / `sql` → **Postgres 函数**
- `prokind='f'` → 普通函数（`p` 是 procedure，`a` 是聚合）
- `prosecdef=true` → `SECURITY DEFINER`（以 owner 身份执行，可越过表级权限）
- `provolatile='v'` → 可写库（`'s'` stable，`'i'` immutable）

再打两个端点对照，一眼看出走的是哪条路：

```
POST /rest/v1/rpc/post_voucher   -> 200   ← PostgREST RPC
POST /functions/v1/post_voucher   -> 404   ← 没有这个 Edge Function
```

Edge Functions 的源码在 `supabase/functions/`；本仓库那个容器里只有官方示例
（`hello`、`main`），没有任何业务代码。

### 本栈的实际分工

财务分录系统（`sql/finance/`）里 **全部是 Postgres 函数，一个 Edge Function 都没有**：

| 函数 | 语言 | 干什么 |
|---|---|---|
| `post_voucher` | plpgsql | 记账的**唯一写入口**：校验 → 写凭证/分录行/辅助核算/审计 |
| `import_batch` | plpgsql | Excel 导入的校验与落地 |
| `get_trial_balance` | sql | 累计试算平衡 |
| `get_account_ledger` | sql | 某科目总账（含逐笔余额）|
| `current_tenant_id` | sql | 当前身份所属账套 |
| `create_account` | plpgsql | 科目维护（仅管理员）|
| `close_period` / `reopen_period` | plpgsql | 结账 / 反结账，期间锁定 |
| `finance_is_admin` | sql | 账套内管理员判定 |

### 为什么记账必须放 Postgres 函数

这不是风格偏好，是有硬约束的。

**1. 借贷平衡要靠数据库约束，不能靠应用层自觉。**

`post_voucher` 用 `deferrable initially deferred` 的约束触发器做借贷平衡：
批量插入时先插完，事务提交那一刻统一判定平不平。
`deferrable` 这个语义**只存在于数据库事务里**。Edge Function 没有共享事务，
做不了"提交时校验"，只能改成应用层检查 —— 而应用层检查是可以被绕过的。

**2. 权限硬化靠的是 `SECURITY DEFINER`。**

表级 INSERT 权限可以从 `authenticated` 撤销，而 `SECURITY DEFINER` 函数以 owner
身份执行，照样能写：

```
MCP 直写 vouchers 表              ->  工具不存在（写入面已收口到函数）
MCP call_rpc → post_voucher       ->  ok: true，已记账：2026 年 1 号凭证
```

这样 Agent 只能"记一笔账"，改不了账套结构。如果改用 Edge Function，它必须持
`service_role` key 才能写库 —— 那 Agent 侧就拿到了完整写权限，硬化直接漏掉。

**3. 跨表原子性。** 凭证主表 + 分录行 + 辅助核算 + 审计日志四张表在同一个事务里，
任何一步失败全部回滚，不会留下半张凭证。

### 什么时候该上 Edge Function

需要下面这些时才是它的主场：

- **调外部 API**：银行对账、税务申报、发票查验、第三方汇率
- **跑长任务**：大批量文件处理、报表生成、批量导出
- **需要 Node/Deno 生态的库**：xlsx 解析、PDF 处理、加密签名
- **需要自定义 HTTP 路由 / 中间件**：不是标准 CRUD 的 API 形态
- **需要密钥托管**：用 `create_edge_function_secret` 把凭据放 Dashboard，不进代码

本栈里唯一接近这个需求的是 **Excel 解析** —— 需要 SheetJS（`xlsx` 包），
所以做成 Node 脚本 `scripts/import-excel.mjs`；但**校验规则和落地逻辑**放进了
`import_batch()` 这个 Postgres 函数，保证判定只有一份实现、且受事务保护：

```
Excel 解析（Node 脚本，xlsx 库）          ← 需要 Node 生态 + 文件 IO
        ↓ staging_voucher_rows 暂存（隔离区，脏数据无碍）
校验 + 落地（Postgres 函数 import_batch）  ← 需要事务、约束、RLS
        ↓ v_* 视图
分析（MCP → PostgREST，只读视图）
```

### 选型速查

| 需求 | 选 |
|---|---|
| 写业务表 | **Postgres 函数** |
| 必须在事务里、跨表原子 | **Postgres 函数** |
| 要被数据库约束/触发器保护 | **Postgres 函数** |
| 要让 RLS 决定可见性 | **Postgres 函数** |
| 调外部 API | Edge Function |
| 解析 Excel / PDF | Edge Function 或外部脚本 |
| 长任务、异步 | Edge Function |
| 读报表 | PostgREST 视图（`select_rows`）|

### 常见误区

- **"Edge Function 才是 Supabase 的服务端，写业务当然用它"** —— 它和数据库不在
  一个事务里，拿不到约束保护。凡是"写业务表"的事，先问一句"能不能做成
  Postgres 函数"。
- **"RPC 只能做简单查询"** —— `SECURITY DEFINER` + 事务 + 触发器，
  PostgREST RPC 能做的事比想象中多。
- **"用 service_role 更省事"** —— 那是给服务端管理任务用的，拿来当业务写入口
  等于把整个库的写权限交给调用方。
- **触发器里 `return null` 就完事了** —— BEFORE 触发器返回 `NULL` 会**静默取消**
  本次 INSERT/UPDATE。必须 `return new`（DELETE 时 `return old`）。

## 登出与"立刻禁用"

Keycloak 删用户后，**已签发的 token 在 `exp` 前仍然有效**
（`accessTokenLifespan` 默认 300 秒）。要立刻生效需要：

- 把 `accessTokenLifespan` 调短（代价是刷新更频繁），或
- 在 RLS 里再查一次状态表 / 黑名单

不能只靠"删掉 Keycloak 用户"。

---

## 附：为什么方案 A 不适合本场景

方案 A 让 GoTrue 把 Keycloak 当成一个 OIDC provider
（`GOTRUE_EXTERNAL_KEYCLOAK_*`），登录后 GoTrue 换发自己的 JWT。
好处是 `auth.uid()`、会话管理、MFA 都能用。

但它会在 `auth.users` 里建一份用户记录 —— 这就是双份用户存储：

- Keycloak 改名 / 改邮箱，`auth.users` 不会自动跟着变
- Keycloak 删用户，`auth.users` 里仍然留着，要另外清
- 用户列表、角色以哪边为准会变成长期的口径问题

将来若因为要 MFA / 会话吊销而考虑切回 A，那是架构变更而非配置调整。
配置片段留在 `docker-compose.supabase-auth.yml` 备查。
