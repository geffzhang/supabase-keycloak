-- =====================================================================
-- 财务分录系统 · 005 · Excel 导入管线
--
-- 三段式：解析(脚本) → 暂存+校验(数据库) → 落地(数据库)。
-- 好处：错了能改，暂存区是隔离区，不污染正式表；校验规则只有一份。
--
-- 落地时不逐行 INSERT vouchers，而是把整张凭证的若干分录行汇总成一次
-- INSERT ... SELECT，这样借贷平衡约束触发器在事务提交时统一判定。
-- =====================================================================

-- ---------- 批次登记 ----------
create table if not exists public.import_batches (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references public.tenants(id) on delete cascade,
  source_file text,
  sheet_count int,
  row_count   int,
  status      text not null default 'staged'
              check (status in ('staged','validated','imported','rejected')),
  report      jsonb,
  created_by  text,
  created_at  timestamptz not null default now(),
  finished_at timestamptz
);

alter table public.import_batches enable row level security;

drop policy if exists p_tenant_iso on public.import_batches;
create policy p_tenant_iso on public.import_batches
  for all to authenticated
  using (tenant_id = (select public.current_tenant_id()))
  with check (tenant_id = (select public.current_tenant_id()));

grant select on public.import_batches to authenticated;

-- 账套由调用者身份决定：不给 INSERT 传 tenant_id，默认取当前身份所属账套。
-- 这样导入脚本不必（也不能）自己指定账套，避免写错到别人的账上。
alter table public.import_batches
  alter column tenant_id set default public.current_tenant_id();
alter table public.staging_voucher_rows
  alter column tenant_id set default public.current_tenant_id();

-- ---------- 校验并落地 ----------
-- 返回：{ ok, imported_rows, imported_vouchers, failed_rows, errors[] }
create or replace function public.import_batch(p_batch_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_batch  public.import_batches%rowtype;
  v_ok_rows int := 0;
  v_bad_rows int := 0;
  v_vouchers int := 0;
  v_errors jsonb := '[]'::jsonb;
  v_period public.accounting_periods%rowtype;
  v_voucher_id uuid;
  v_group record;
  v_lines jsonb;
  v_debit numeric;
  v_credit numeric;
begin
  if v_tenant is null then
    return jsonb_build_object('ok', false, 'code', 'NO_TENANT',
      'error', '当前身份没有绑定账套');
  end if;

  select * into v_batch from public.import_batches
   where id = p_batch_id and tenant_id = v_tenant;
  if not found then
    return jsonb_build_object('ok', false, 'code', 'BATCH_NOT_FOUND',
      'error', '批次不存在: ' || p_batch_id::text);
  end if;

  -- 1. 清掉上一轮的校验结果（可重跑）
  update public.staging_voucher_rows set error = null where batch_id = p_batch_id;

  -- 2. 行级校验
  update public.staging_voucher_rows s
     set error = '科目编码为空'
   where s.batch_id = p_batch_id and s.error is null
     and (s.account_code is null or btrim(s.account_code) = '');

  update public.staging_voucher_rows s
     set error = '科目不存在: ' || s.account_code
   where s.batch_id = p_batch_id and s.error is null
     and not exists (
       select 1 from public.accounts a
        where a.tenant_id = v_tenant and a.code = btrim(s.account_code));

  update public.staging_voucher_rows s
     set error = '不是明细科目: ' || s.account_code
   where s.batch_id = p_batch_id and s.error is null
     and exists (
       select 1 from public.accounts a
        where a.tenant_id = v_tenant and a.code = btrim(s.account_code)
          and not a.is_leaf);

  update public.staging_voucher_rows s
     set error = '方向非法(需 debit/credit)'
   where s.batch_id = p_batch_id and s.error is null
     and (s.direction is null or s.direction not in ('debit','credit'));

  update public.staging_voucher_rows s
     set error = '金额必须大于 0'
   where s.batch_id = p_batch_id and s.error is null
     and (s.amount is null or s.amount <= 0);

  update public.staging_voucher_rows s
     set error = '日期为空'
   where s.batch_id = p_batch_id and s.error is null and s.entry_date is null;

  -- 3. 凭证级校验：同一张凭证必须借贷平衡
  for v_group in
    select s.sheet_name, s.entry_date, coalesce(s.voucher_no, 0) as voucher_no,
           sum(case when s.direction = 'debit'  then s.amount else 0 end) as debit,
           sum(case when s.direction = 'credit' then s.amount else 0 end) as credit,
           count(*) as line_count
      from public.staging_voucher_rows s
     where s.batch_id = p_batch_id and s.error is null
     group by s.sheet_name, s.entry_date, coalesce(s.voucher_no, 0)
  loop
    if v_group.debit <> v_group.credit then
      update public.staging_voucher_rows s
         set error = format('借贷不平：借方 %s / 贷方 %s', v_group.debit, v_group.credit)
       where s.batch_id = p_batch_id and s.error is null
         and s.sheet_name is not distinct from v_group.sheet_name
         and s.entry_date is not distinct from v_group.entry_date
         and coalesce(s.voucher_no, 0) = v_group.voucher_no;
    end if;
  end loop;

  select count(*) filter (where error is null),
         count(*) filter (where error is not null)
    into v_ok_rows, v_bad_rows
    from public.staging_voucher_rows where batch_id = p_batch_id;

  -- 4. 落地（只取无错误的行）
  for v_group in
    select s.sheet_name, s.entry_date, s.voucher_word,
           min(coalesce(s.voucher_no, 0)) as voucher_no,
           jsonb_agg(jsonb_build_object(
             'account_code', btrim(s.account_code),
             'direction', s.direction,
             'amount', s.amount,
             'summary', s.summary
           ) order by s.id) as lines
      from public.staging_voucher_rows s
     where s.batch_id = p_batch_id and s.error is null
     group by s.sheet_name, s.entry_date, s.voucher_word
  loop
    -- 期间
    insert into public.accounting_periods (tenant_id, fiscal_year, period_no, period_key)
    values (v_tenant,
            extract(year from v_group.entry_date)::int,
            extract(month from v_group.entry_date)::int,
            to_char(v_group.entry_date, 'YYYY-MM'))
    on conflict (tenant_id, period_key) do nothing;

    select * into v_period from public.accounting_periods
     where tenant_id = v_tenant and period_key = to_char(v_group.entry_date, 'YYYY-MM');

    if v_period.status = 'closed' then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object(
        'sheet', v_group.sheet_name,
        'error', format('%s 已结账，跳过该期间', v_period.period_key)));
      continue;
    end if;

    -- 凭证号：Excel 里有就用，没有就按顺序生成
    if v_group.voucher_no = 0 then
      v_group.voucher_no := public.next_voucher_no(v_tenant, v_period.fiscal_year);
    elsif exists (select 1 from public.vouchers
                   where tenant_id = v_tenant
                     and fiscal_year = v_period.fiscal_year
                     and voucher_no = v_group.voucher_no) then
      v_errors := v_errors || jsonb_build_array(jsonb_build_object(
        'sheet', v_group.sheet_name,
        'voucher_no', v_group.voucher_no,
        'error', '凭证号已存在，跳过'));
      continue;
    end if;

    insert into public.vouchers
      (tenant_id, fiscal_year, period_id, entry_date, voucher_no, voucher_word,
       summary, status, created_by)
    values
      (v_tenant, v_period.fiscal_year, v_period.id, v_group.entry_date,
       v_group.voucher_no, coalesce(nullif(v_group.voucher_word,''),'记'),
       (select s.summary from public.staging_voucher_rows s
         where s.batch_id = p_batch_id and s.error is null
           and s.sheet_name is not distinct from v_group.sheet_name
           and s.entry_date is not distinct from v_group.entry_date
         order by s.id limit 1),
       'posted', (select auth.jwt() ->> 'sub'))
    returning id into v_voucher_id;

    insert into public.voucher_lines
      (tenant_id, voucher_id, line_no, account_id, direction, amount, summary)
    select
      v_tenant, v_voucher_id, (j.ord - 1)::int,
      (select id from public.accounts a
        where a.tenant_id = v_tenant and a.code = j.line->>'account_code'),
      j.line->>'direction',
      (j.line->>'amount')::numeric,
      j.line->>'summary'
    from jsonb_array_elements(v_group.lines) with ordinality as j(line, ord);

    v_vouchers := v_vouchers + 1;
  end loop;

  -- 5. 报告
  update public.import_batches
     set status = case when v_bad_rows = 0 then 'imported' else 'rejected' end,
         report = jsonb_build_object(
           'ok_rows', v_ok_rows, 'bad_rows', v_bad_rows,
           'imported_vouchers', v_vouchers, 'errors', v_errors),
         finished_at = now()
   where id = p_batch_id and tenant_id = v_tenant;

  select jsonb_build_object(
    'ok', true,
    'batch_id', p_batch_id,
    'imported_rows', v_ok_rows,
    'failed_rows', v_bad_rows,
    'imported_vouchers', v_vouchers,
    'errors', v_errors,
    'detail', (select report from public.import_batches where id = p_batch_id)
  ) into v_errors;

  return v_errors;
end $$;

revoke all on function public.import_batch(uuid) from public, anon;
grant execute on function public.import_batch(uuid) to authenticated, service_role;

grant insert, update on public.import_batches to authenticated, service_role;

notify pgrst, 'reload schema';
