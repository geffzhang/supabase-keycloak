# AGENTS.md — 财务分录系统 Agent 规约

本仓库承载**自托管 Supabase（方案 B + Keycloak）** 与**财务分录系统**。
Agent 通过 **MCP（自研 C# supabase-mcp-server → PostgREST）** 完成「在线记账」与「数据分析」，
不经过前端页面。

---

## 1. 环境坐标

| 组件 | 地址 | 说明 |
| --- | --- | --- |
| Supabase API 网关 (Envoy) | `http://localhost:8000` | compose 服务名 `api-gw`，容器名 `supabase-envoy`。PostgREST 在 `/rest/v1/*`，Storage 在 `/storage/v1/*` |
| Studio | `http://localhost:8000` | Basic Auth，密码见 `.env` 的 `DASHBOARD_PASSWORD` |
| Keycloak | `http://localhost:8081` | realm `supabase`，**issuer 不带 `/auth`** |
| MCP Server | `http://127.0.0.1:5001/mcp` | Streamable HTTP。已在 MCode 注册为 `supabase-finance`，服务端自动取 Keycloak token，客户端无需带凭据 |
| Postgres | `docker exec -it supabase-db psql -U postgres -d postgres` | DDL/运维唯一入口 |

**身份**：方案 B —— 用户只存在于 Keycloak，`auth.users` 是空表。
进库的 Postgres role 永远是 `authenticated`，业务身份靠 `(select auth.jwt() ->> 'sub')`。
**不要用 `auth.uid()`**（sub 非 UUID 时直接抛异常），**不要对 `auth.users` 建外键**。

---

## 2. MCP 工具 → 财务场景映射

| 需求 | 工具 | 目标 |
| --- | --- | --- |
| 查科目 | `select_rows` | `accounts` / `v_account_tree` |
| **记账** | `call_rpc` | `post_voucher` |
| 结账 / 反结账 | `call_rpc` | `close_period` / `reopen_period` |
| 新增科目 | `call_rpc` | `create_account` |
| 试算平衡（累计） | `call_rpc` | `get_trial_balance` |
| 某科目总账 | `call_rpc` | `get_account_ledger` |
| 发生额 / 损益 / 辅助核算 / 月度趋势 | `select_rows` | `v_account_movement` / `v_period_pnl` / `v_aux_analysis` / `v_monthly_trend` |
| 凭证登记簿 | `select_rows` | `v_voucher_register` |
| 附件（发票/单据） | `upload_object` / `create_signed_url` | Storage bucket |

---

## 3. 铁律

1. **记账只能走 `call_rpc → post_voucher`。**
   MCP server 已移除 `insert_rows` / `update_rows` / `delete_rows` 三个通用表写工具
   （工具清单里没有它们，调用会得到 "Unknown tool"），写入面封闭为一组受校验的
   Postgres 函数。库层面 `vouchers` / `voucher_lines` / `accounts` 等表的
   `INSERT/UPDATE/DELETE` 权限也已从 `authenticated`、`anon` 撤销，双保险。
   这是刻意的：**Agent 只能记一笔账，改不了账套结构**。
2. **不做 DDL。** 不调用任何建表/改表语句。表结构变更走 `sql/finance/*.sql` 迁移文件，
   由人在 psql 里执行。
3. **不改已结账期间。** 触发器会拒绝，报「会计期间已结账」。如需反结账，必须由用户在
   Keycloak 里确认后调 `reopen_period`，不要自作主张。
4. **每次记账带 `p_idempotency_key`。** 用户重述同一笔、或网络重试时，靠它防重复记账。
5. **分析只查 `v_` 开头的视图或上面的 RPC 函数**，不手写多表 JOIN。
6. **科目名拿不准就查，不要猜。** 先 `select_rows` 查 `accounts`，命中多个候选时列出候选让用户选。
7. **金额一律 `numeric(18,2)`，借贷用 `direction` 单列**（`debit`/`credit`），没有借方/贷方双列。

---

## 4. 记账流程（必须按序执行）

```
用户口述  →  ①解析  ②查科目  ③本地平账校验  ④预览+确认  ⑤post_voucher  ⑥回显
```

### ① 解析

从自然语言抽出：日期、摘要、凭证字（记/收/付/转）、若干分录行
（科目编码或名称、方向、金额、辅助核算）。
日期只说「上个月」时，**换成具体日期并写进预览**让用户确认。

### ② 查科目

```json
{ "table": "accounts",
  "filter": "tenant_id=eq.<TID>&code=in.(1001,660203)",
  "select": "code,name,is_leaf,balance_direction,aux_types" }
```

名称模糊时用 `ilike`：

```json
{ "table": "accounts", "filter": "name=ilike.*办公*", "select": "code,name,is_leaf" }
```

- 科目不存在 → 列出最接近的候选，或建议用 `create_account` 新建（仅管理员）。
- 科目 `is_leaf = false` → 不是明细科目，不能记账，必须下沉到末级。

### ③ 本地平账

借贷合计不等时**在调用数据库之前**就停下来，把差额指出来，不要指望数据库报错。
数据库的 `post_voucher` 也会再校验一次（双保险）。

### ④ 预览 + 确认

把下面的表展示给用户，**等确认后再写**：

```
日期 2026-11-30   凭证字 记   摘要 办公用品采购
┌──────┬────────────┬──────┬──────────┐
│ 借/贷 │ 科目        │ 编码  │ 金额      │
├──────┼────────────┼──────┼──────────┤
│ 借    │ 库存现金     │ 1001 │ 1,000.00 │
│ 贷    │ 管理费用-办公费│660203│ 1,000.00 │
├──────┴────────────┴──────┼──────────┤
│ 合计借 1,000.00  合计贷 1,000.00  ✓ 平 │
└──────────────────────────┴──────────┘
```

同时明确指出：科目存不存在、辅助核算维度是否存在、有没有歧义。

### ⑤ 调用

```json
{ "function": "post_voucher",
  "arguments": {
    "p_entry_date": "2026-11-30",
    "p_summary": "办公用品采购",
    "p_voucher_word": "记",
    "p_idempotency_key": "<uuid v4>",
    "p_lines": [
      { "account_code": "1001", "direction": "debit",  "amount": 1000.00, "summary": "办公用品采购" },
      { "account_code": "660203", "direction": "credit", "amount": 1000.00,
        "summary": "办公用品采购", "aux": { "department": "财务部" } }
    ]
  } }
```

返回 `{"ok": false, "errors": [...]}` 时，把错误**原样转述**给用户，
不要自己改金额或科目再试——错误通常来自用户口径，Agent 猜不出来。

### ⑥ 回显

```
已记账：2026 年 12 号凭证，2 行，借贷各 1,000.00
```

---

## 5. 分析查询模板

### 试算平衡（累计到某期）
```json
{ "function": "get_trial_balance",
  "arguments": { "p_fiscal_year": 2026, "p_until_period": 11 } }
```

### 某科目总账（含逐笔余额）
```json
{ "function": "get_account_ledger",
  "arguments": { "p_account_code": "1002",
                 "p_from": "2026-01-01", "p_to": "2026-12-31" } }
```

### 月度损益
```json
{ "table": "v_period_pnl",
  "filter": "fiscal_year=eq.2026", "order": "period_no.asc" }
```

### 科目发生额
```json
{ "table": "v_account_movement",
  "filter": "fiscal_year=eq.2026&period_key=eq.2026-11",
  "order": "account_code.asc" }
```

### 辅助核算透视（部门/项目/客户）
```json
{ "table": "v_aux_analysis",
  "filter": "fiscal_year=eq.2026&aux_type=eq.department",
  "select": "aux_name,account_code,account_name,direction,amount" }
```

### 凭证登记簿
```json
{ "table": "v_voucher_register",
  "filter": "fiscal_year=eq.2026", "order": "entry_date.asc,voucher_no.asc" }
```

---

## 6. PostgREST filter 语法备忘

`field=op.value`，多条件用 `&` 连接：

| 写法 | 含义 |
| --- | --- |
| `code=eq.1001` | 等于 |
| `name=ilike.*办公*` | 模糊（`*` 通配） |
| `amount=gte.1000` | 大于等于 |
| `entry_date=gte.2026-01-01` | 日期比较（ISO 字符串） |
| `period_key=in.(2026-10,2026-11)` | 集合 |
| `deleted=is.null` | 空值 |

字段名必须是**真实列名**，不是视图别名。

---

## 7. 口径约定

- `direction`：`debit` = 借方，`credit` = 贷方。
- `balance_direction`（科目余额方向）：资产/成本 = `debit`，负债/权益 = `credit`；
  损益类看科目本身（收入贷方、费用借方）。
- 期间键 `period_key` 格式 `YYYY-MM`；`fiscal_year` 是自然年（`fiscal_start_month` 目前固定 1）。
- 金额单位与录入一致，不做单位换算。
- 试算平衡表里 `ending_balance` 已按科目余额方向取过符号，正数 = 该方向的余额。

---

## 8. 数据库迁移文件

`sql/finance/` 顺序执行，可重复执行：

| 文件 | 内容 |
| --- | --- |
| `001_finance_schema.sql` | 表结构（账套/期间/科目/辅助核算/凭证/分录行/审计/导入暂存） |
| `002_finance_views.sql` | 分析视图（替代 Excel 的「记账分析表」） |
| `003_finance_api.sql` | `post_voucher` 等函数 + RLS + **写权限硬化** |
| `004_seed_coa.sql` | 默认账套 + 企业会计准则科目表 + 常用辅助核算 |
| `005_import_api.sql` | Excel 导入：`import_batches` 表 + `import_batch()` 校验落地 |
| `006_write_surface_lockdown.sql` | 收口写面：撤销凭证号计数器与审计日志的写权限，给计数器补 RLS |

设计理由见 [`DESIGN.md`](DESIGN.md)。

执行方式（MCP 做不到，必须走 psql）：

```bash
docker cp sql/finance/001_finance_schema.sql supabase-db:/tmp/001.sql
docker exec supabase-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 -f /tmp/001.sql
```

> `INSERT ... SELECT ... ON CONFLICT` 有 PostgreSQL 解析歧义，写迁移时要把 SELECT 包进派生表。
> 窗口函数必须单独一层 CTE，不能和普通列混在同一层。

---

## 9. 排错速查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `403 RBAC: access denied` | 网关是 **Envoy**：`/rest/v1/`（OpenAPI 根，精确路径）要求 `apikey` 头**精确等于** `SERVICE_ROLE_KEY` | 管理类操作要 `apikey = service_role key`，只换 `Authorization` 没用 |
| `Unknown tool: 'insert_rows'` | 通用表写工具已从 MCP 移除，这是**预期行为** | 走 `call_rpc → post_voucher` |
| `permission denied for table vouchers` | 写权限硬化生效了（绕过 MCP 直打 PostgREST 时也会遇到） | 走 `call_rpc → post_voucher` |
| `permission denied for table audit_log` / `voucher_counters` | 迁移 006 收口了这两张表的写权限 | 正常，审计与计数器只能由函数写 |
| `401` 且日志里反复出现取 token | Keycloak `accessTokenLifespan=300`，MCP 客户端静态 header 必然过期 | 开启 `Keycloak:AutoToken`（服务端自取并缓存） |
| `null value in column "voucher_line_id"` | BEFORE 触发器 `return null` 会**静默取消** INSERT | BEFORE 触发器必须 `return new` |
| `syntax error at or near "do"` | `INSERT ... SELECT ... ON CONFLICT` 解析歧义 | 把 SELECT 包进派生表 `from ( ... ) s` |
| `column "x" must appear in the GROUP BY` | 窗口函数和普通列混在同一层 | 窗口函数单独放一层 CTE |
| 迁移脚本卡住不动 | PostgREST 正在做 schema 内省，持有 ACCESS SHARE 锁，挡住了 `ALTER TABLE` | 迁移前 `docker stop supabase-rest`，迁移完再起 |

## 10. Excel 导入（历史数据）

流程：**暂存 → 校验 → 落地**，不一把梭。

1. 解析 xlsx（12 个 sheet = 12 个月）→ 写 `staging_voucher_rows`（`batch_id` 标记批次）。
2. 校验并填 `error` 列：科目不存在 / 非明细科目 / 金额非正 / 日期越界 / 凭证号重复。
3. 人工确认 `account_mapping_candidates` 里的科目映射歧义。
4. 校验通过的行才落到 `vouchers` / `voucher_lines`。

**四个真实坑**：

- 科目编码前导零被 Excel 吞掉（`0001` → `1`）。解析时按文本读，或让用户先导 CSV。
- 合并单元格：凭证号/摘要在首行，其余行要向下填充（ffill）。
- 合计行、空行、标题行混在数据里，要剔除。
- 常见模板是「借方金额」「贷方金额」两列并存，一行只填一列；转成 `direction + amount` 单列时，
  两列都有值或都没值都算异常。
