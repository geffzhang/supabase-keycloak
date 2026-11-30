-- =====================================================================
-- 财务分录系统 · 003 · API 函数 + RLS + 权限硬化
--
-- 本文件是整套方案的安全核心，做三件事：
--   1. 把「记账」收敛成唯一的写入口 public.post_voucher()
--   2. 用触发器把「借贷平衡」「结账后锁定」变成数据库级不变量
--   3. 撤销表级写权限 —— 即使有通用表写工具（历史上 MCP 的
--      insert_rows/update_rows/delete_rows，现已从 MCP 移除），
--      对财务表也全部失效，Agent 想改表也改不了
-- =====================================================================

-- ---------- 0. 当前账套 ----------
-- 优先级：JWT 的 tenant_id claim → tenant_members 映射 → 唯一默认账套
create or replace function public.current_tenant_id()
returns uuid
language sql stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(
    case
      when (select auth.jwt() ->> 'tenant_id')
             ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      then (select auth.jwt() ->> 'tenant_id')::uuid
    end,
    (select tm.tenant_id
       from public.tenant_members tm
      where tm.subject = (select auth.jwt() ->> 'sub')),
    (select t.id from public.tenants t
      where t.is_default order by t.created_at limit 1)
  );
$$;

grant execute on function public.current_tenant_id() to authenticated, service_role;

-- ---------- 1. 管理员判定（财务账套内） ----------
create or replace function public.finance_is_admin()
returns boolean
language sql stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1 from public.tenant_members tm
     where tm.subject = (select auth.jwt() ->> 'sub')
       and tm.app_role = 'admin'
       and tm.tenant_id = public.current_tenant_id()
  );
$$;

grant execute on function public.finance_is_admin() to authenticated, service_role;

-- ---------- 2. 凭证号生成（年度内连续） ----------
create or replace function public.next_voucher_no(p_tenant uuid, p_fiscal_year int)
returns int
language plpgsql volatile
security definer
set search_path = public, pg_temp
as $$
declare v_no int;
begin
  insert into public.voucher_counters (tenant_id, fiscal_year, next_no)
  values (p_tenant, p_fiscal_year, 1)
  on conflict (tenant_id, fiscal_year)
  do update set next_no = public.voucher_counters.next_no + 1
  returning next_no into v_no;
  return v_no;
end $$;

-- ---------- 3. 不变量一：借贷平衡 ----------
-- deferrable initially deferred：批量插入时先插完，事务提交时才判定。
create or replace function public.assert_voucher_balanced()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_voucher uuid;
  v_debit  numeric;
  v_credit numeric;
begin
  v_voucher := case when tg_op = 'DELETE' then old.voucher_id else new.voucher_id end;

  select coalesce(sum(amount) filter (where direction = 'debit'), 0),
         coalesce(sum(amount) filter (where direction = 'credit'), 0)
    into v_debit, v_credit
    from public.voucher_lines
   where voucher_id = v_voucher;

  if v_debit <> v_credit then
    raise exception '凭证借贷不平：借方 % / 贷方 %（差额 %）',
      v_debit, v_credit, v_debit - v_credit;
  end if;

  -- 行被移到别的凭证时，旧凭证也要复检
  if tg_op = 'UPDATE' and old.voucher_id <> new.voucher_id then
    select coalesce(sum(amount) filter (where direction = 'debit'), 0),
           coalesce(sum(amount) filter (where direction = 'credit'), 0)
      into v_debit, v_credit
      from public.voucher_lines where voucher_id = old.voucher_id;
    if v_debit <> v_credit then
      raise exception '原凭证借贷不平：借方 % / 贷方 %', v_debit, v_credit;
    end if;
  end if;

  return null;
end $$;

drop trigger if exists trg_voucher_balance on public.voucher_lines;
create constraint trigger trg_voucher_balance
  after insert or update or delete on public.voucher_lines
  deferrable initially deferred
  for each row execute function public.assert_voucher_balanced();

-- ---------- 4. 不变量二：结账后锁定 ----------
create or replace function public.guard_period_lock()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare v_status text;
begin
  select p.status into v_status
    from public.vouchers v
    join public.accounting_periods p on p.id = v.period_id
   where v.id = case when tg_op = 'DELETE' then old.voucher_id else new.voucher_id end;

  if v_status = 'closed' then
    raise exception '会计期间已结账，不允许修改凭证';
  end if;

  -- ★ BEFORE 触发器必须返回 new（否则返回 NULL 会静默取消本次 INSERT/UPDATE）
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end $$;

drop trigger if exists trg_voucher_period_guard on public.voucher_lines;
create trigger trg_voucher_period_guard
  before insert or update or delete on public.voucher_lines
  for each row execute function public.guard_period_lock();

drop trigger if exists trg_voucher_head_period_guard on public.vouchers;
create trigger trg_voucher_head_period_guard
  before update of entry_date, period_id, fiscal_year on public.vouchers
  for each row execute function public.guard_period_lock();

-- ---------- 5. 唯一写入口：post_voucher ----------
-- 签名刻意用多个具名参数而不是单个 jsonb：
-- PostgREST 对「单 jsonb 参数」会把整个请求体直接当成该参数，
-- 那样 p_payload 会被多包一层，取值全部落空。多参数没有这个歧义。
create or replace function public.post_voucher(
  p_entry_date      date,
  p_lines           jsonb,
  p_summary         text default null,
  p_voucher_word    text default '记',
  p_tenant_id       uuid default null,
  p_idempotency_key text default null,
  p_voucher_no      int  default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant     uuid;
  v_period     public.accounting_periods%rowtype;
  v_voucher_id uuid;
  v_no         int;
  v_actor      text := (select auth.jwt() ->> 'sub');
  v_errors     text[] := '{}'::text[];
  v_line       jsonb;
  v_acc        public.accounts%rowtype;
  v_code       text;
  v_dir        text;
  v_amt        numeric(18,2);
  v_line_sum   text;
  v_aux        jsonb;
  v_dim_key    text;
  v_dim_val    text;
  v_dim_id     uuid;
  v_line_id    uuid;
  v_line_no    int := 0;
  v_debit      numeric(18,2) := 0;
  v_credit     numeric(18,2) := 0;
begin
  -- 0. 账套：只认调用者自己的账套，不接受外部指定
  v_tenant := public.current_tenant_id();
  if v_tenant is null then
    return jsonb_build_object('ok', false, 'code', 'NO_TENANT',
      'error', '当前身份没有绑定账套，无法记账');
  end if;
  if p_tenant_id is not null and p_tenant_id <> v_tenant then
    return jsonb_build_object('ok', false, 'code', 'TENANT_MISMATCH',
      'error', '不能替其他账套记账');
  end if;

  if p_entry_date is null then
    return jsonb_build_object('ok', false, 'code', 'DATE_REQUIRED',
      'error', '缺少 entry_date');
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array'
     or jsonb_array_length(p_lines) = 0 then
    return jsonb_build_object('ok', false, 'code', 'NO_LINES',
      'error', 'p_lines 必须是非空数组');
  end if;

  -- 1. 幂等：同一个 idempotency_key 不会记两次账
  if p_idempotency_key is not null then
    select v.id, v.voucher_no into v_voucher_id, v_no
      from public.vouchers v
     where v.tenant_id = v_tenant and v.idempotency_key = p_idempotency_key;
    if found then
      return jsonb_build_object('ok', true, 'duplicate', true,
        'voucher_id', v_voucher_id, 'voucher_no', v_no,
        'message', '相同 idempotency_key 的凭证已存在，未重复记账');
    end if;
  end if;

  -- 2. 会计期间（不存在则自动开）
  insert into public.accounting_periods (tenant_id, fiscal_year, period_no, period_key)
  values (v_tenant,
          extract(year from p_entry_date)::int,
          extract(month from p_entry_date)::int,
          to_char(p_entry_date, 'YYYY-MM'))
  on conflict (tenant_id, period_key) do nothing;

  select * into v_period from public.accounting_periods
   where tenant_id = v_tenant and period_key = to_char(p_entry_date, 'YYYY-MM');

  if v_period.status = 'closed' then
    return jsonb_build_object('ok', false, 'code', 'PERIOD_CLOSED',
      'error', format('%s 已结账，不能新增凭证', v_period.period_key));
  end if;

  -- 3. 逐行校验（先全部校验完再落库，避免写一半）
  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_line_no := v_line_no + 1;
    v_code := trim(coalesce(v_line ->> 'account_code', ''));
    v_dir  := lower(trim(coalesce(v_line ->> 'direction', '')));
    v_amt  := coalesce(nullif(v_line ->> 'amount', '')::numeric, 0);

    if v_code = '' then
      v_errors := array_append(v_errors, format('第%s行：缺少 account_code', v_line_no));
    else
      select * into v_acc from public.accounts
       where tenant_id = v_tenant and code = v_code;
      if not found then
        v_errors := array_append(v_errors, format('第%s行：科目不存在 %s', v_line_no, v_code));
      elsif not v_acc.is_leaf then
        v_errors := array_append(v_errors,
          format('第%s行：%s %s 不是明细科目，不能记账', v_line_no, v_code, v_acc.name));
      end if;
    end if;

    if v_dir not in ('debit','credit') then
      v_errors := array_append(v_errors, format('第%s行：direction 必须是 debit 或 credit', v_line_no));
    end if;
    if v_amt <= 0 then
      v_errors := array_append(v_errors, format('第%s行：金额必须大于 0', v_line_no));
    end if;

    -- 辅助核算必须已存在，不静默新建（避免打错字产生垃圾维度）
    v_aux := v_line -> 'aux';
    if v_aux is not null and jsonb_typeof(v_aux) = 'object' then
      for v_dim_key, v_dim_val in select key, value from jsonb_each_text(v_aux) loop
        if not exists (
          select 1 from public.aux_dimensions d
           where d.tenant_id = v_tenant and d.type = v_dim_key
             and (d.code = v_dim_val or d.name = v_dim_val)) then
          v_errors := array_append(v_errors,
            format('第%s行：辅助核算不存在 %s=%s', v_line_no, v_dim_key, v_dim_val));
        end if;
      end loop;
    end if;

    if v_dir = 'debit' then
      v_debit := v_debit + v_amt;
    elsif v_dir = 'credit' then
      v_credit := v_credit + v_amt;
    end if;
  end loop;

  if v_debit <> v_credit then
    v_errors := array_append(v_errors, format('借贷不平：借方 %s / 贷方 %s，差额 %s',
      v_debit, v_credit, v_debit - v_credit));
  end if;

  if array_length(v_errors, 1) > 0 then
    return jsonb_build_object('ok', false, 'code', 'VALIDATION_FAILED',
      'errors', to_jsonb(v_errors),
      'total_debit', v_debit, 'total_credit', v_credit);
  end if;

  -- 4. 凭证号
  if p_voucher_no is null then
    v_no := public.next_voucher_no(v_tenant, v_period.fiscal_year);
  else
    v_no := p_voucher_no;
    if exists (select 1 from public.vouchers
                where tenant_id = v_tenant and fiscal_year = v_period.fiscal_year
                  and voucher_no = v_no) then
      return jsonb_build_object('ok', false, 'code', 'DUPLICATE_VOUCHER_NO',
        'error', format('%s 年度凭证号 %s 已存在', v_period.fiscal_year, v_no));
    end if;
  end if;

  -- 5. 凭证主表
  insert into public.vouchers
    (tenant_id, fiscal_year, period_id, entry_date, voucher_no, voucher_word,
     summary, status, idempotency_key, created_by)
  values
    (v_tenant, v_period.fiscal_year, v_period.id, p_entry_date, v_no,
     coalesce(nullif(p_voucher_word, ''), '记'), p_summary, 'posted',
     p_idempotency_key, v_actor)
  returning id into v_voucher_id;

  -- 6. 分录行 + 辅助核算
  v_line_no := 0;
  for v_line in select value from jsonb_array_elements(p_lines) loop
    v_line_no := v_line_no + 1;
    v_code := trim(v_line ->> 'account_code');
    v_dir  := lower(trim(v_line ->> 'direction'));
    v_amt  := (v_line ->> 'amount')::numeric;
    v_line_sum := coalesce(nullif(v_line ->> 'summary', ''), p_summary);

    insert into public.voucher_lines
      (tenant_id, voucher_id, line_no, account_id, direction, amount, summary)
    values
      (v_tenant, v_voucher_id, v_line_no,
       (select id from public.accounts where tenant_id = v_tenant and code = v_code),
       v_dir, v_amt, v_line_sum)
    returning id into v_line_id;

    v_aux := v_line -> 'aux';
    if v_aux is not null and jsonb_typeof(v_aux) = 'object' then
      for v_dim_key, v_dim_val in select key, value from jsonb_each_text(v_aux) loop
        select d.id into v_dim_id
          from public.aux_dimensions d
         where d.tenant_id = v_tenant and d.type = v_dim_key
           and (d.code = v_dim_val or d.name = v_dim_val)
         limit 1;
        insert into public.voucher_line_aux (voucher_line_id, dimension_id)
        values (v_line_id, v_dim_id);
      end loop;
    end if;
  end loop;

  -- 7. 审计
  insert into public.audit_log (tenant_id, actor, action, entity, entity_id, payload)
  values (v_tenant, v_actor, 'post_voucher', 'vouchers', v_voucher_id,
          jsonb_build_object('entry_date', p_entry_date, 'summary', p_summary,
                             'voucher_no', v_no, 'lines', p_lines));

  return jsonb_build_object(
    'ok', true,
    'voucher_id', v_voucher_id,
    'voucher_no', v_no,
    'voucher_word', coalesce(nullif(p_voucher_word, ''), '记'),
    'entry_date', p_entry_date,
    'period_key', v_period.period_key,
    'line_count', v_line_no,
    'total_debit', v_debit,
    'total_credit', v_credit,
    'message', format('已记账：%s 年 %s 号凭证，%s 行，借贷各 %s',
      v_period.fiscal_year, v_no, v_line_no, v_debit));
end $$;

-- ---------- 6. 科目维护（受控新增明细科目） ----------
create or replace function public.create_account(
  p_code              text,
  p_name              text,
  p_category          text,
  p_balance_direction text,
  p_parent_code       text default null,
  p_aux_types         text[] default '{}',
  p_tenant_id         uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid := coalesce(p_tenant_id, public.current_tenant_id());
  v_parent uuid;
  v_level  int := 1;
  v_id     uuid;
begin
  if not public.finance_is_admin() then
    return jsonb_build_object('ok', false, 'code', 'FORBIDDEN',
      'error', '只有管理员可以新增科目');
  end if;
  if p_category not in ('asset','liability','equity','cost','profit_loss')
     or p_balance_direction not in ('debit','credit') then
    return jsonb_build_object('ok', false, 'code', 'BAD_ARGS',
      'error', 'category 或 balance_direction 取值非法');
  end if;

  if p_parent_code is not null then
    select id, level into v_parent, v_level
      from public.accounts where tenant_id = v_tenant and code = p_parent_code;
    if not found then
      return jsonb_build_object('ok', false, 'code', 'PARENT_NOT_FOUND',
        'error', format('上级科目不存在 %s', p_parent_code));
    end if;
    v_level := v_level + 1;
  end if;

  insert into public.accounts
    (tenant_id, code, name, parent_id, level, category, balance_direction, is_leaf, aux_types)
  values
    (v_tenant, p_code, p_name, v_parent, v_level, p_category, p_balance_direction, true, p_aux_types)
  on conflict (tenant_id, code) do update
    set name = excluded.name,
        category = excluded.category,
        balance_direction = excluded.balance_direction,
        aux_types = excluded.aux_types
  returning id into v_id;

  return jsonb_build_object('ok', true, 'account_id', v_id, 'code', p_code, 'name', p_name);
end $$;

-- ---------- 7. 结账 / 反结账 ----------
create or replace function public.close_period(p_period_key text, p_tenant_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_tenant uuid := coalesce(p_tenant_id, public.current_tenant_id());
begin
  if not public.finance_is_admin() then
    return jsonb_build_object('ok', false, 'code', 'FORBIDDEN', 'error', '只有管理员可以结账');
  end if;
  update public.accounting_periods
     set status = 'closed', closed_at = now(), closed_by = (select auth.jwt() ->> 'sub')
   where tenant_id = v_tenant and period_key = p_period_key and status = 'open';
  if not found then
    return jsonb_build_object('ok', false, 'code', 'NO_PERIOD',
      'error', format('期间 %s 不存在或已结账', p_period_key));
  end if;
  return jsonb_build_object('ok', true, 'period_key', p_period_key,
    'message', format('%s 已结账，期间内凭证已锁定', p_period_key));
end $$;

create or replace function public.reopen_period(p_period_key text, p_tenant_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_tenant uuid := coalesce(p_tenant_id, public.current_tenant_id());
begin
  if not public.finance_is_admin() then
    return jsonb_build_object('ok', false, 'code', 'FORBIDDEN', 'error', '只有管理员可以反结账');
  end if;
  update public.accounting_periods
     set status = 'open', closed_at = null, closed_by = null
   where tenant_id = v_tenant and period_key = p_period_key and status = 'closed';
  if not found then
    return jsonb_build_object('ok', false, 'code', 'NO_PERIOD',
      'error', format('期间 %s 不存在或未结账', p_period_key));
  end if;
  return jsonb_build_object('ok', true, 'period_key', p_period_key,
    'message', format('%s 已反结账', p_period_key));
end $$;

-- ---------- 8. 读接口：累计试算平衡 / 总账 ----------
-- 刻意用 invoker（不写 security definer）：视图是 security_invoker，
-- 调用者的 RLS 照样生效，不会跨账套串数据。
create or replace function public.get_trial_balance(
  p_fiscal_year  int,
  p_until_period int  default null,
  p_tenant_id    uuid default null
)
returns table (
  account_code text, account_name text, category text,
  total_debit numeric, total_credit numeric,
  ending_balance numeric, balance_direction text
)
language sql stable
set search_path = public, pg_temp
as $$
  with t as (
    select m.tenant_id, m.account_id, m.account_code, m.account_name, m.category,
           coalesce(sum(m.debit_amount), 0)  as total_debit,
           coalesce(sum(m.credit_amount), 0) as total_credit
      from public.v_account_movement m
     where m.fiscal_year = p_fiscal_year
       and (p_until_period is null or m.period_no <= p_until_period)
       and (p_tenant_id is null or m.tenant_id = p_tenant_id)
     group by 1,2,3,4,5
  )
  select t.account_code, t.account_name, t.category,
         t.total_debit, t.total_credit,
         case when a.balance_direction = 'debit'
              then t.total_debit - t.total_credit
              else t.total_credit - t.total_debit end,
         a.balance_direction
    from t join public.accounts a on a.id = t.account_id
   order by t.account_code;
$$;

create or replace function public.get_account_ledger(
  p_account_code text,
  p_from         date,
  p_to           date,
  p_tenant_id    uuid default null
)
returns table (
  entry_date date, voucher_no int, voucher_word text, summary text,
  direction text, amount numeric, running_balance numeric
)
language sql stable
set search_path = public, pg_temp
as $$
  with e as (
    select l.entry_date, l.voucher_no, l.voucher_word, l.summary,
           l.direction, l.amount,
           case when l.direction = 'debit' then l.amount else -l.amount end as signed_amount,
           a.balance_direction
      from public.v_ledger_entries l
      join public.accounts a on a.id = l.account_id
     where l.account_code = p_account_code
       and l.entry_date between p_from and p_to
       and (p_tenant_id is null or l.tenant_id = p_tenant_id)
  ),
  -- 窗口函数必须单独一层：同层里混着普通列会被判成聚合，GROUP BY 报错
  r as (
    select e.entry_date, e.voucher_no, e.voucher_word, e.summary,
           e.direction, e.amount,
           (sum(e.signed_amount) over (order by e.entry_date, e.voucher_no
               rows between unbounded preceding and current row))
           * case when (array_agg(e.balance_direction) over ())[1] = 'credit'
                  then -1 else 1 end as running_balance
      from e
  )
  select r.entry_date, r.voucher_no, r.voucher_word, r.summary,
         r.direction, r.amount, r.running_balance
    from r
   order by r.entry_date, r.voucher_no;
$$;

-- ---------- 9. RLS ----------
alter table public.tenants            enable row level security;
alter table public.tenant_members     enable row level security;
alter table public.accounting_periods enable row level security;
alter table public.accounts           enable row level security;
alter table public.aux_dimensions     enable row level security;
alter table public.vouchers           enable row level security;
alter table public.voucher_lines      enable row level security;
alter table public.voucher_line_aux   enable row level security;
alter table public.audit_log          enable row level security;
alter table public.staging_voucher_rows enable row level security;

drop policy if exists p_tenant_iso on public.tenants;
create policy p_tenant_iso on public.tenants
  for select to authenticated
  using (id = (select public.current_tenant_id()));

do $$
declare t text;
begin
  foreach t in array array[
    'tenant_members','accounting_periods','accounts','aux_dimensions',
    'vouchers','voucher_lines','audit_log','staging_voucher_rows'
  ] loop
    execute format('drop policy if exists p_tenant_iso on public.%I', t);
    execute format($p$create policy p_tenant_iso on public.%I
      for all to authenticated
      using (tenant_id = (select public.current_tenant_id()))
      with check (tenant_id = (select public.current_tenant_id()))$p$, t);
  end loop;
end $$;

drop policy if exists p_tenant_iso on public.voucher_line_aux;
create policy p_tenant_iso on public.voucher_line_aux
  for all to authenticated
  using (exists (select 1 from public.voucher_lines l
                  where l.id = voucher_line_id
                    and l.tenant_id = (select public.current_tenant_id())))
  with check (exists (select 1 from public.voucher_lines l
                  where l.id = voucher_line_id
                    and l.tenant_id = (select public.current_tenant_id())));

-- ---------- 10. 权限硬化 ----------
grant usage on schema public to authenticated, anon;

grant select on
  public.tenants, public.tenant_members, public.accounting_periods,
  public.accounts, public.aux_dimensions, public.vouchers, public.voucher_lines,
  public.voucher_line_aux, public.audit_log, public.staging_voucher_rows
  to authenticated;

grant select on
  public.v_account_tree, public.v_ledger_entries, public.v_account_movement,
  public.v_trial_balance, public.v_period_pnl, public.v_aux_analysis,
  public.v_voucher_register, public.v_monthly_trend
  to authenticated;

-- ★★★ 关键硬化 ★★★
-- 表级写权限全部撤销。MCP 已不提供通用表写工具，这里是第二道锁：
-- 就算有别的客户端直接打 PostgREST，对这些表也会被拒（401/403），
-- 唯一的写入口是 post_voucher()。
revoke insert, update, delete on
  public.vouchers, public.voucher_lines, public.voucher_line_aux,
  public.accounts, public.aux_dimensions, public.accounting_periods,
  public.tenant_members, public.tenants
  from authenticated, anon;

-- 导入暂存区允许写入（隔离区，脏数据无碍），落地仍须走函数
grant insert, update, delete on public.staging_voucher_rows to authenticated, service_role;

revoke all on function public.post_voucher(date, jsonb, text, text, uuid, text, int)
  from public, anon;
grant execute on function public.post_voucher(date, jsonb, text, text, uuid, text, int)
  to authenticated, service_role;

revoke all on function public.create_account(text, text, text, text, text, text[], uuid)
  from public, anon;
grant execute on function public.create_account(text, text, text, text, text, text[], uuid)
  to authenticated, service_role;

revoke all on function public.close_period(text, uuid) from public, anon;
grant execute on function public.close_period(text, uuid) to authenticated, service_role;

revoke all on function public.reopen_period(text, uuid) from public, anon;
grant execute on function public.reopen_period(text, uuid) to authenticated, service_role;

grant execute on function public.get_trial_balance(int, int, uuid) to authenticated, service_role;
grant execute on function public.get_account_ledger(text, date, date, uuid) to authenticated, service_role;

grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
grant execute on all functions in schema public to service_role;

-- PostgREST 重新加载 schema 缓存，暴露新函数与视图
notify pgrst, 'reload schema';
