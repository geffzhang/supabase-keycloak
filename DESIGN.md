# 设计说明：这套架构为什么是这样

> 一句话：**把"记账"这件事的所有约束下沉到数据库，让 Agent 只能通过受校验的函数写数据。**
>
> 本文讲"为什么"，不讲"怎么做"。操作步骤见 [README.md](README.md)，
> Agent 的执行规约见 [AGENTS.md](AGENTS.md)。

---

## 0. 出发点

改造前的形态是一份 Excel 财务分录簿：一年 12 个 sheet 对应 12 个会计期间，
外加一张手工维护的"记账分析表"。它的问题不在于功能缺失，而在于**规则只存在于人的脑子里**：
借贷要平、科目要存在、期间不能改已结账、重复记账要防住 —— 这些约束靠人在填表时自觉遵守。

改造目标有三条，且互相牵制：

| 目标 | 含义 |
| --- | --- |
| **在线记账 + 在线分析** | 记账不是"填 Excel"，是调接口；分析不是"拉透视表"，是查视图 |
| **由 Agent 驱动** | 交互入口是 LLM，不是前端页面 —— 所有动作都要能被工具调用表达 |
| **自托管、开源优先** | 数据在自己手里，组件可替换、可审计 |

第三条决定了技术选型的边界，**第二条决定了架构的形状**。

第二条最关键：一旦交互方是 Agent，"这个 Agent 能做什么"就必须是一个
**可枚举、可验证、可收紧的集合**，而不是"数据库里有什么表它就能改什么表"。
本文的绝大部分设计都源于这一条。

---

## 1. 全景

```mermaid
flowchart LR
  A["Agent / MCP 客户端"] -->|"MCP streamable-http<br/>127.0.0.1:5001"| B["MCP server<br/>C# / .NET 10<br/>9 个工具"]
  B -->|"AutoToken: password grant<br/>服务端取 token 并缓存续期"| K["Keycloak<br/>:8081<br/>realm supabase"]
  B -->|"apikey + Bearer"| G["Envoy 网关 api-gw<br/>:8000"]
  K -.->|"签发 JWT（iss 逐字对齐）"| G
  G --> R["PostgREST<br/>/rest/v1/*"]
  G --> S["Storage<br/>/storage/v1/*"]
  R --> P[("Postgres<br/>supabase-db")]
  P --> F["SECURITY DEFINER 函数<br/>post_voucher 等"]
  P --> V["分析视图 v_*<br/>8 个"]
  P --> T["触发器<br/>借贷平衡 / 期间锁定"]
```

compose 定义了 14 个服务，其中 13 个常驻运行（MCP server 既可以起成容器，
也可以像本文这样本机直跑）。真正承载业务的是三个：Keycloak（身份）、
Postgres（规则）、MCP server（Agent 的手）。
PostgREST / Storage / Envoy 是 Supabase 基线自带，**一行业务逻辑都没写在里面**。

> 顺带澄清：`supabase-auth`（GoTrue）容器**也在跑，但方案 B 下不用它登录** ——
> 它的 `auth.users` 始终是空表，所有身份都由 Keycloak 签发。
> 留着它是为了不改动上游基线的 compose 定义。

| 组件 | 角色 | 业务逻辑在哪 |
| --- | --- | --- |
| Keycloak | 唯一身份源，签发 JWT | — |
| Postgres | 表、视图、函数、触发器、RLS | **全部在这里** |
| MCP server | 把 PostgREST 包装成工具 | **没有**（它只是网关） |
| Envoy | 路由 + 按 `apikey` 判权限 | — |

---

## 2. 七个关键决策

### 2.1 不做前端页面，直接上 MCP

既然交互方是 Agent，前端页面等于多写一套 UI、多维护一套权限，多出来的东西还要和
Agent 侧的行为保持一致 —— 收益是零。改成工具之后，"用户能做"和"Agent 能做"
变成同一个集合，权限只需维护一份。

代价是失去了交互式表单那种"结构化输入"的能力。缓解办法是把结构化要求搬进
协议本身：`post_voucher` 的参数是具名的 `p_entry_date` / `p_lines` / `p_idempotency_key`，
不是自由 JSON（见 2.3）。

### 2.2 自研 MCP server，而不是用官方 MCP

Supabase 生态里现成的有两个：官方托管的 Supabase MCP，以及 Studio 的 `/mcp` 路由。
都没法用，原因不是不好用，而是**它们的前提不成立**：

- **官方 MCP 需要 service_role 或平台托管态**，而本栈是自托管 + 方案 B（用户只存在于 Keycloak）。
  它也没有 `execute_sql` —— **不能做 DDL**。迁移、种子、运维都需要 DDL。
- **Studio 的 `/mcp` 拿不到调用者身份**，RLS 形同虚设。

自研的那个 server 刻意做得很薄：**它不含任何业务逻辑**，只是一层 HTTP 转发，
把 PostgREST / Storage 的能力翻译成 9 个工具。这带来一个好处：
它天然继承 PostgREST 的 RLS 行为，不需要自己实现一遍行级过滤。

### 2.3 业务逻辑放 Postgres 函数，而不是 Edge Function

Supabase 上两条路都能"跑服务端代码"，但性质完全不同。选错了要么丢掉事务与约束，
要么丢掉 Node 生态。

| | Postgres 函数 | Edge Function |
| --- | --- | --- |
| 跑在哪 | Postgres 进程内 | Deno 运行时（独立容器） |
| 事务 | ✅ 与表写入同一事务 | ❌ 不共享 |
| 触发器 / 约束 | ✅ 数据库强制，绕不过 | ❌ 应用层自觉检查，能被绕过 |
| 延迟约束 | ✅ `deferrable initially deferred` | ❌ 不适用 |
| 谁能调 | 任何拿到 JWT 的客户端（RLS 生效） | 任何人（要自己校验 JWT） |

记账必须用 Postgres 函数，有三条硬理由：

**1. 借贷平衡要靠数据库约束。**
`post_voucher` 用 `deferrable initially deferred` 的约束触发器（`assert_voucher_balanced`）
判定借贷平不平：批量插入时先插完，事务提交那一刻统一判定。
`deferrable` 这个语义**只存在于数据库事务里**。Edge Function 没有共享事务，
做不了"提交时校验"，只能改成应用层检查 —— 而应用层检查是可以被绕过的。

**2. 权限硬化靠的是 `SECURITY DEFINER`。**
表级 INSERT 权限可以从 `authenticated` 撤销，而 `SECURITY DEFINER` 函数以 owner
身份执行，照样能写：

```
Agent 直写 vouchers 表          ->  工具不存在 / 403
Agent call_rpc → post_voucher   ->  ok: true，已记账：2026 年 1 号凭证
```

Agent 因此只能"记一笔账"，改不了账套结构。换成 Edge Function，它必须持 `service_role` key
才能写库 —— 那 Agent 侧就拿到了整个库的写权限，硬化直接漏掉。

**3. 跨表原子性。** 凭证主表 + 分录行 + 辅助核算 + 审计日志四张表在同一个事务里，
任何一步失败全部回滚，不会留下半张凭证。

只有一类需求例外：**需要 Node/Deno 生态的库**。本栈里唯一撞上的是 Excel 解析
（SheetJS），所以解析放在 Node 脚本 `scripts/import-excel.mjs`，
但**校验与落地放回 Postgres 函数 `import_batch`**：

```
Excel 解析（Node，xlsx 库）                  ← 需要 Node 生态 + 文件 IO
        ↓ staging_voucher_rows 暂存（隔离区，脏数据无碍）
校验 + 落地（Postgres 函数 import_batch）     ← 需要事务、约束、RLS
        ↓ v_* 视图
分析（MCP → PostgREST，只读视图）
```

判定逻辑只有一份实现，且受事务保护。

### 2.4 写入面是封闭的：三道锁

这是整套架构的核心命题：**Agent 拿到的是"能记账"，不是"能写表"。**

| 锁 | 机制 | 挡住的 |
| --- | --- | --- |
| **工具层** | MCP 工具清单里**没有**通用表写工具（`insert_rows` / `update_rows` / `delete_rows` 已移除），只剩 `list_tables` / `select_rows` / `call_rpc` + 6 个 Storage 工具 | Agent 看不见写表能力 |
| **权限层** | 业务表的 `INSERT/UPDATE/DELETE` 从 `authenticated`、`anon` 撤销；凭证号计数器与审计日志另有一道（迁移 006） | 绕过 MCP 直打 PostgREST 也不行 |
| **规则层** | 函数内部校验借贷平衡、期间锁定、科目合法性，并写审计日志 | 走对了门，规则也不让过 |

**为什么不只靠权限层？** 因为逐表撤销会漂移。查一下就知道：

```sql
select pg_get_userbyid(defaclrole) as grantee, defaclacl
from pg_default_acl
where defaclnamespace = 'public'::regnamespace;
-- postgres | {postgres=arwdDxtm/postgres,anon=arwdDxtm/postgres,
--              authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres}
-- postgres | {postgres=X/postgres,...}        ← 序列
-- postgres | {postgres=rwU/postgres,...}      ← 函数
```

`arwdDxtm` 是**全权**。也就是说 `public` schema 里**新建的表默认就对 `authenticated`
和 `anon` 全权可写**。逐表 revoke 是一句"每次迁移都得记得再做一遍"的规则，
而工具层移除是一次性收口 —— 只要工具清单里没有写表能力，新表再多也不影响。

**另一个容易被忽略的理由是 LLM 的行为特性。** 工具清单就是模型的能力声明：
模型看到 `insert_rows` 就会用它去满足"帮我加一行"的指令，它不会推理
"这张表是不是被硬化过"。`delete_rows(table, filter)` 更是危险形状的典型 ——
filter 是模型现场编的字符串，`id=neq.00000000-0000-0000-0000-000000000000` 就能删光一个租户的所有行。
"filter 必填"这种防护在 LLM 面前形同虚设。

Storage 那边保留 `upload_object` / `delete_objects` 是合理的：对象路径是确定的、
有 bucket 策略兜底，且"删若干个对象"没有"删任意表的任意行"的对应物。

### 2.5 身份用 Keycloak（方案 B）

| | 方案 A（GoTrue 换发 token） | 方案 B（本栈采用） |
| --- | --- | --- |
| 用户存储 | `auth.users` 一份 + Keycloak 一份 | **只在 Keycloak** |
| Keycloak 删用户 | `auth.users` 仍留着，要另外清 | 立刻是唯一真相 |
| 改密码 / 加角色 | 要和 GoTrue 同步 | Keycloak 一处生效 |
| 代价 | Auth 全套功能可用 | 失去 GoTrue 的会话 / MFA / 踢人 |

要求"用户由 Keycloak 统一管理"时，方案 A 的双份存储就是必须付的代价，所以选 B。
B 的连带约束是三条，踩过才知道：

- **归属列存 `text` 形式的 sub**，不用 `auth.uid()` —— sub 非 UUID 时 `auth.uid()` 直接抛异常而不是返回 null。
- **不对 `auth.users` 建外键** —— 方案 B 下那张表是空的，外键会让整个模型自相矛盾。
- **身份取 `(select auth.jwt() ->> 'sub')`**，外层 `select` 走 InitPlan 缓存，
  否则每个 policy 对每行都要重新解析一次 json。

还有一个隐蔽但致命的点：**JWKS 必须"合并"不能"替换"**。
`supabase-js` 每个请求带两个头 —— `apikey` 是 HS256 的 anon key，`Authorization` 才是 Keycloak 签的用户 token。
如果把 `PGRST_JWT_SECRET` 整个换成 Keycloak 的 JWKS，就再也验不过 anon 和 service_role 这两把自家钥匙，
未登录请求全 401、Dashboard 打不开。正确做法是把 `JWT_SECRET` 转成 RFC 7517 的 `oct` 密钥
**并入** JWKS，RSA 和 oct 两种都在，缺一不可。

### 2.6 MCP server 自己管 token（AutoToken）

Keycloak 的 `accessTokenLifespan` 默认只有 **300 秒**。MCP 客户端配置里的 `Authorization`
头是静态的，5 分钟后必然 401，需要有人手工换 token —— 而 Agent 不会去换。

所以 token 由服务端自己取：Password Grant 拿到 token，按 `expires_in - RefreshSkewSeconds`
缓存续期。客户端配置里**一个 secret 都不用放**：

```json
{ "mcpServers": { "supabase": { "type": "http", "url": "http://localhost:5001/mcp" } } }
```

身份优先级不变：**请求自带 token > 自动获取的 token > service_role > anon**。
显式带了 token 时仍按那个人走 RLS。

> 前提条件：`AutoToken` 开启后 `/mcp` 是匿名可达的，**必须只绑 127.0.0.1**。
> compose 里是 `127.0.0.1:5001:8080`，不能暴露到局域网或公网。

实现上有个坑值得记：token 缓存住在实例字段里，所以 provider 必须注册为**单例**。
用 `AddHttpClient<T>()` 注册的是 transient，每个 DI scope 都会 new 一个，缓存等于没有 ——
表现为每次工具调用都重新打一次 Keycloak token 接口。

### 2.7 网关身份必须 `apikey` 与 token 对齐

本基线的网关不是 Kong，而是 **Envoy**（compose 服务名 `api-gw`，容器名 `supabase-envoy`）。
它在 `volumes/api/envoy/lds.template.yaml` 里配了两条路由：

| 路由 | 匹配 | 权限要求 |
| --- | --- | --- |
| `rest-v1-openapi-protected` | `path: /rest/v1/`（**精确**，PostgREST 的 OpenAPI 根） | RBAC `ALLOW`，唯一策略 `admin`：`apikey` 头必须**精确等于** `SERVICE_ROLE_KEY` |
| `rest-v1-protected` | `prefix: /rest/v1/`（表 / 视图 / RPC 全部） | 无此限制 |

> ⚠️ `volumes/api/kong.yml` 是**基线遗留文件，没有任何服务挂载它**。别照着它理解这个栈。

由此推出两条实操规则，也是 MCP server 里 `ResolveCredentialsAsync` 存在的原因：

- **走 OpenAPI 根的请求（如 `list_tables`）**：`apikey` 头必须是 service_role key。
  只把 `Authorization` 换成 service_role 没用 —— Envoy 看的是 `apikey`。
- **用户身份则相反**：`apikey` 保持 anon key，`Authorization` 放 Keycloak token。
  Envoy 的 Lua 过滤器把 `apikey` 翻译成对应 JWT 下发给 PostgREST，
  而客户端自己带的 Bearer token 才是 PostgREST 实际验签的对象，RLS 按它生效。

一句话：**`apikey` 与 token 的身份必须一致**。这是"网关在身份之上还有一层"带来的额外约束。

---

## 3. 安全模型

一句话：**MCP server 是网关，不是策略引擎**。
它决定不了"这个查询是你想表达的，还是被 prompt 注入编出来的"——
凡是数据库角色能做的，Agent 就能做。所以真正的边界在数据库。

这也是公开生态里主流 Postgres MCP server 的共同结论
（微软的 `@microsoft/postgres-mcp` 文档原话是 "a gateway, not a policy engine"，
AWS Labs 的 server 提供 `--privilege_check` 直接拒绝 `BYPASSRLS` 角色）。
本栈比它们的"read-only 开关"更进一步：不只是角色只读，而是**写入面收成一组
受校验的函数**，Agent 拿到的是"能记账"而不是"能写表"。

### 能力矩阵

| 能力 | Agent | 谁能做 |
| --- | --- | --- |
| 读表 / 读视图 | ✅ | `authenticated` + RLS |
| 记账 | ✅ | `post_voucher`（唯一入口） |
| 结账 / 反结账 | ✅ | `close_period` / `reopen_period`（需确认） |
| 新增科目 | ✅ | `create_account`（仅管理员） |
| 直写业务表 | ❌ | 表级权限已撤销 → 403 |
| 改凭证号计数器 | ❌ | 权限已撤销 + RLS 已开 → 403 |
| 改 / 删审计日志 | ❌ | 权限已撤销 → 403 |
| DDL | ❌ | MCP 无 DDL 能力；走 psql |

### Storage 换 S3 后端：权限模型不变，缓存边界要重新划

文件默认存在本地盘。`--with-silo` 把 `storage-api` 的后端切到 pgsty/silo，
文件字节落 S3。**这不是权限决策，是存储决策**，`storage.objects` 的 RLS
一行没改。真正需要重新设计的是 CDN：加了缓存层之后，「谁可读」不再只由
RLS 决定，缓存也可能成为一条读取路径。

所以 CDN 的缓存边界按「这条路径是否本来就匿名可读」来划：

```
public bucket 的匿名读  → 缓存（本来谁都能读，缓存不扩大权限）
签名 URL / 私有对象读    → BYPASS（带 token，进共享缓存 = 把私有文件公开）
带 Authorization 的请求 → BYPASS（否则不同用户的身份内容会串号）
```

这里有个容易踩空的地方：公开 bucket 仍然要求 `apikey` 头，因为 Envoy 网关
对所有 `/storage/v1/*` 都查这个头。`apikey` 是公开的全站一致值，进缓存 key
是安全的；`Authorization` 则必须 bypass。nginx 配置里两条都写死了，
并由 `verify-storage.sh` 第 10、11 步用 `X-Cache-Status` 判据守住。

另一个反直觉的点：`storage-api` 对公开对象返回 `cache-control: no-cache`。
照它做的话 CDN 永远 MISS，等于没接。之所以能安全忽略，是因为 S3 模式下
每次覆盖上传都会生成一个新版本对象名，已发布的 URL 内容不可变。
缓存 1 小时不会读到旧内容。

### Studio 独立端口：认证不能省

Studio 用 `POSTGRES_USER_READ_WRITE: postgres`，是整套栈里权限最高的控制台。
基线里它只在 `api-gw:8000` 的 `/` 路径下，由 Envoy 的 Basic Auth 保护；但 8000
同时承载所有 API，无法单独给 Studio 配域名和证书。

`--studio-public` 在 3001 起一层 nginx 反代，把 Studio 单独暴露。**认证复用同一个
`DASHBOARD_PASSWORD`**，格式也和 Envoy 一致（`{SHA}<base64>`），由 `init-env.sh`
生成 htpasswd。这样两个入口的口令永远同步，不会出现「改了一个忘了另一个」。

判据必须有负向：`verify-studio.sh` 同时验无密码 401、错密码 401、正确密码 200。
只验「正确密码能进」的话，把认证整体关掉判据照样绿。假绿测试也做过：把
htpasswd 换成错误密码，第 3 步立刻红。

日志 overlay 的判据走独立实现：不猜 Logflare 的 HTTP API（1.50.15 的 `/api/logs`
返回的是 HTML 登录页），而是直接查 Postgres `_analytics.log_events_*` 表里的
唯一标记。查「任意日志非空」会在旧日志存在时假绿，所以每次用新 UUID 标记。

### 为什么判据必须钉在 `owner_id`

storage-api v1.89.12 的写库代码（`dist/storage/database/pg.js`）里：

```js
owner:    isUuid(data.owner) ? data.owner : undefined,
owner_id: data.owner,
```

sub 原样进 `owner_id`（text），只有 sub 是 UUID 时才另外写 `owner`（uuid）。
方案 B 的 sub 来自 Keycloak，外部用户或 user storage 可能是 `f:provider:xxx`。
比对 `owner` 会让这类租户上传直接 500，比对 `owner_id` 才成立。

判据本身也用两个独立实现交叉核对：sub 从 JWT 解出，owner_id 从 psql 查，
两边逐字比对。都从 token 取的话，「token 解析错了」会让两边同错而假绿。

---

## 4. 证据

设计说明如果只有论断没有证据，就是营销文。以下是本仓库可复现的验证结果。

**工具层**（`tools/list` 返回 9 个工具）：

```
call_rpc, create_signed_url, delete_objects, download_object,
list_buckets, list_objects, list_tables, select_rows, upload_object
```

被移除的三个写工具，调用返回 `Unknown tool: 'insert_rows'`（而不是 403）——
工具本身不存在。

**权限层**（绕开 MCP，用真实 Keycloak 用户 token 直打 PostgREST）：

| 操作 | authenticated | anon |
| --- | --- | --- |
| `UPDATE voucher_counters` | **403** | **401** |
| `INSERT audit_log` | **403** | **401** |
| `DELETE audit_log` | **403** | — |
| `INSERT staging_voucher_rows` | **201**（导入通道，必须保留） | 401（RLS 挡住） |

**规则层**（走对了门，规则也不让过）：

```
借贷不平  ->  {"ok": false, "code": "VALIDATION_FAILED",
              "errors": ["借贷不平：借方 1000.00 / 贷方 999.00，差额 1.00"]}
              且凭证数 before=3 after=3（未落库）

幂等重放  ->  {"ok": true, "duplicate": true, ...}（未重复记账）
```

**可移植性**：所有业务逻辑都在标准 Postgres 里，`pg_dump` 就能整体搬走。
换掉 MCP server、换掉 PostgREST、换掉 Envoy，都不影响记账规则。

---

## 5. 已知边界

诚实地列出来，而不是留给后来人踩：

| 边界 | 现状 | 建议 |
| --- | --- | --- |
| **`pg_default_acl` 未收紧** | 新建 public 表默认对 `authenticated`/`anon` 全权可写 | `ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon, authenticated`，代价是以后每张新表都要显式 grant |
| **`anon` 在暂存表上仍留表级 grant** | 实测被 RLS 挡住（401），安全上无影响，但权限表上不干净 | 可一并 revoke，不影响 `import-excel.mjs`（它用 authenticated） |
| **`service_role` 是 `BYPASSRLS`** | 它是管理角色，绕不过去 | 这是设计如此；注意别把它当业务写入口用 |
| **单租户实现** | `tenant_id` 字段已就位，但当前只有 1 个账套 | 多租户前需要补租户隔离的负向测试 |
| **`ModelContextProtocol.AspNetCore` 停在 2.4.0** | 已是最新发布版，无 .NET 10 专用包；net8.0 资产被 net10.0 正常消费 | 等待上游发布 |
| **MCP 协议版本上限** | SDK 2.4.0 支持到 `2025-11-25`；发 `2026-07-28` 会 400 | 客户端用 `2025-06-18` 或 `2025-11-25` |

---

## 6. 延伸阅读

- **微软 `@microsoft/postgres-mcp`** —— 文档里把"MCP server 是网关不是策略引擎"
  这件事讲得最清楚，还给了十条加固清单（含"给 agent 只读角色"、"开 pgaudit"、"statement timeout"）。
- **AWS Labs Postgres MCP server** —— `--privilege_check` 直接拒绝 superuser / `BYPASSRLS` 角色，
  本栈的 `service_role` 正好属于这类。
- **⚠️ 不要用官方 `@modelcontextprotocol/server-postgres`** —— 2025-07 已归档、npm 包已弃用，
  且 Datadog 披露过可绕过其只读保护的 SQL 注入。但它每周仍有 8–10 万下载量，很多人还在用。
  它的教训正好印证本文的论点：**只读开关不是安全边界，数据库角色才是。**
- [PostgreSQL 文档：Row Security Policies](https://www.postgresql.org/docs/current/ddl-rowsecurity.html)
- [PostgREST 文档：角色与 JWT 认证](https://postgrest.org/en/stable/references/auth.html)
