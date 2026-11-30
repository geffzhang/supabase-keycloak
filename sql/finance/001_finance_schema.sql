-- =====================================================================
-- 财务分录系统 · 001 · 表结构
--
-- 适配 supabase-keycloak「方案 B」的三条硬约束（来自 sql/roles-and-rls.sql）：
--   1. 归属列用 text 存 Keycloak sub，不用 uuid（导入用户 sub 可能不是 UUID）
--   2. 不对 auth.users 建外键（方案 B 下 auth.users 是空表）
--   3. 不用 auth.uid()，统一 (select auth.jwt() ->> 'sub')
--
-- 全部 if not exists，可重复执行。
-- =====================================================================

-- ---------- 1. 账套（租户） ----------
create table if not exists public.tenants (
  id                 uuid primary key default gen_random_uuid(),
  code               text not null unique,
  name               text not null,
  is_default         boolean not null default false,
  fiscal_start_month int  not null default 1 check (fiscal_start_month between 1 and 12),
  currency           text not null default 'CNY',
  created_at         timestamptz not null default now()
);

-- ---------- 2. 账套成员（Keycloak sub → 账套 → 角色） ----------
-- 与既有 user_roles 同一套路：Keycloak 角色不会变成 Postgres 角色。
create table if not exists public.tenant_members (
  subject    text primary key,
  tenant_id  uuid not null references public.tenants(id) on delete cascade,
  app_role   text not null default 'accountant'
             check (app_role in ('viewer','accountant','admin')),
  updated_at timestamptz not null default now()
);

-- ---------- 3. 会计期间（月结/结账控制点） ----------
create table if not exists public.accounting_periods (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  fiscal_year int  not null,
  period_no   int  not null check (period_no between 1 and 12),
  period_key  text not null,
  status      text not null default 'open' check (status in ('open','closed')),
  closed_at   timestamptz,
  closed_by   text,
  unique (tenant_id, period_key)
);
create index if not exists idx_periods_tenant_fy
  on public.accounting_periods (tenant_id, fiscal_year);

-- ---------- 4. 会计科目 ----------
create table if not exists public.accounts (
  id                uuid primary key default gen_random_uuid(),
  tenant_id         uuid not null references public.tenants(id) on delete cascade,
  code              text not null,
  name              text not null,
  parent_id         uuid references public.accounts(id),
  level             int  not null default 1,
  category          text not null check (category in
                      ('asset','liability','equity','cost','profit_loss')),
  balance_direction text not null check (balance_direction in ('debit','credit')),
  is_leaf           boolean not null default true,
  aux_types         text[] not null default '{}',
  created_at        timestamptz not null default now(),
  unique (tenant_id, code)
);
create index if not exists idx_accounts_tenant_parent on public.accounts (tenant_id, parent_id);
create index if not exists idx_accounts_tenant_name    on public.accounts (tenant_id, name);

-- ---------- 5. 辅助核算维度（部门/项目/客户/供应商/员工/存货） ----------
create table if not exists public.aux_dimensions (
  id         uuid primary key default gen_random_uuid(),
  tenant_id  uuid not null references public.tenants(id) on delete cascade,
  type       text not null check (type in
               ('customer','supplier','employee','project','department','item')),
  code       text not null,
  name       text not null,
  created_at timestamptz not null default now(),
  unique (tenant_id, type, code)
);
create index if not exists idx_aux_tenant_type on public.aux_dimensions (tenant_id, type);

-- ---------- 6. 凭证（表头） ----------
create table if not exists public.vouchers (
  id               uuid primary key default gen_random_uuid(),
  tenant_id        uuid not null references public.tenants(id) on delete cascade,
  fiscal_year      int  not null,
  period_id        uuid not null references public.accounting_periods(id),
  entry_date       date not null,
  voucher_no       int  not null,
  voucher_word     text not null default '记' check (voucher_word in ('记','收','付','转')),
  summary          text,
  status           text not null default 'posted' check (status in ('draft','posted','void')),
  idempotency_key  text,
  attachment_count int  not null default 0,
  created_by       text,     -- Keycloak sub
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  unique (tenant_id, fiscal_year, voucher_no)
);
create unique index if not exists idx_vouchers_idempotency
  on public.vouchers (tenant_id, idempotency_key) where idempotency_key is not null;
create index if not exists idx_vouchers_period on public.vouchers (tenant_id, period_id);
create index if not exists idx_vouchers_date   on public.vouchers (tenant_id, entry_date);

-- ---------- 7. 凭证号计数器（年度内连续编号） ----------
create table if not exists public.voucher_counters (
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  fiscal_year int  not null,
  next_no     int  not null default 1,
  primary key (tenant_id, fiscal_year)
);

-- ---------- 8. 分录行 ----------
create table if not exists public.voucher_lines (
  id         uuid primary key default gen_random_uuid(),
  tenant_id  uuid not null references public.tenants(id) on delete cascade,
  voucher_id uuid not null references public.vouchers(id) on delete cascade,
  line_no    int  not null,
  account_id uuid not null references public.accounts(id),
  direction  text not null check (direction in ('debit','credit')),
  amount     numeric(18,2) not null check (amount > 0),
  summary    text,
  created_at timestamptz not null default now(),
  unique (voucher_id, line_no)
);
create index if not exists idx_lines_tenant_account on public.voucher_lines (tenant_id, account_id);
create index if not exists idx_lines_voucher         on public.voucher_lines (voucher_id);

-- ---------- 9. 分录行 ↔ 辅助核算（多对多） ----------
create table if not exists public.voucher_line_aux (
  voucher_line_id uuid not null references public.voucher_lines(id) on delete cascade,
  dimension_id    uuid not null references public.aux_dimensions(id) on delete cascade,
  primary key (voucher_line_id, dimension_id)
);
create index if not exists idx_line_aux_dimension on public.voucher_line_aux (dimension_id);

-- ---------- 10. 审计日志（谁、何时、记了什么） ----------
create table if not exists public.audit_log (
  id          bigserial primary key,
  tenant_id   uuid,
  occurred_at timestamptz not null default now(),
  actor       text,
  action      text not null,
  entity      text,
  entity_id   uuid,
  payload     jsonb,
  detail      jsonb
);
create index if not exists idx_audit_tenant_time on public.audit_log (tenant_id, occurred_at desc);
create index if not exists idx_audit_entity      on public.audit_log (entity, entity_id);

-- ---------- 11. Excel 导入暂存（暂存 → 校验 → 落地） ----------
create table if not exists public.staging_voucher_rows (
  id           bigserial primary key,
  tenant_id    uuid not null,
  batch_id     uuid not null,
  sheet_name   text,
  excel_row_no int,
  entry_date   date,
  voucher_no   int,
  voucher_word text,
  summary      text,
  account_code text,
  account_name text,
  direction    text check (direction in ('debit','credit')),
  amount       numeric(18,2),
  aux_payload  jsonb,
  raw_row      jsonb,
  error        text,
  created_at   timestamptz not null default now()
);
create index if not exists idx_staging_batch on public.staging_voucher_rows (batch_id);
create index if not exists idx_staging_error on public.staging_voucher_rows (batch_id) where error is not null;
