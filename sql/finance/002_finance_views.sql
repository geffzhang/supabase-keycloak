-- =====================================================================
-- 财务分录系统 · 002 · 分析视图
--
-- 这些视图替代 Excel 里手工维护的「记账分析表」。
-- 全部 security_invoker = true：查询者的 RLS 照样生效，不会跨账套泄漏。
-- =====================================================================

-- ---------- 科目树（含完整路径，便于 Agent 理解科目归属） ----------
create or replace view public.v_account_tree as
with recursive t as (
  select a.id, a.tenant_id, a.code, a.name, a.level, a.parent_id,
         a.category, a.balance_direction, a.is_leaf, a.aux_types,
         a.name::text as full_path
  from public.accounts a
  union all
  select c.id, c.tenant_id, c.code, c.name, c.level, c.parent_id,
         c.category, c.balance_direction, c.is_leaf, c.aux_types,
         t.full_path || ' / ' || c.name
  from public.accounts c
  join t on c.parent_id = t.id
)
select * from t;
alter view public.v_account_tree set (security_invoker = true);

-- ---------- 分录明细（分析的最底层） ----------
create or replace view public.v_ledger_entries as
select
  l.tenant_id,
  v.id                as voucher_id,
  p.fiscal_year,
  p.period_no,
  p.period_key,
  l.account_id,
  a.code              as account_code,
  a.name              as account_name,
  a.category,
  l.direction,
  l.amount,
  l.summary,
  v.entry_date,
  v.voucher_no,
  v.voucher_word
from public.voucher_lines l
join public.vouchers v            on v.id = l.voucher_id
join public.accounts a            on a.id = l.account_id
join public.accounting_periods p  on p.id = v.period_id
where v.status = 'posted';
alter view public.v_ledger_entries set (security_invoker = true);

-- ---------- 科目发生额（横向汇总） ----------
create or replace view public.v_account_movement as
select
  tenant_id, fiscal_year, period_key, period_no,
  account_id, account_code, account_name, category,
  -- coalesce 必要：只有贷方发生额的科目，filter 后的 sum() 是空集 → NULL，不是 0
  coalesce(sum(amount) filter (where direction = 'debit'), 0)  as debit_amount,
  coalesce(sum(amount) filter (where direction = 'credit'), 0) as credit_amount,
  coalesce(sum(case when direction = 'debit' then amount else -amount end), 0) as net_amount
from public.v_ledger_entries
group by 1,2,3,4,5,6,7,8;alter view public.v_account_movement set (security_invoker = true);

-- ---------- 试算平衡表（单期） ----------
create or replace view public.v_trial_balance as
select
  m.tenant_id, m.fiscal_year, m.period_key, m.period_no,
  m.account_id, m.account_code, m.account_name, m.category,
  m.debit_amount, m.credit_amount, m.net_amount,
  case when a.balance_direction = 'debit' then m.net_amount else -m.net_amount end as ending_balance,
  a.balance_direction
from public.v_account_movement m
join public.accounts a on a.id = m.account_id;
alter view public.v_trial_balance set (security_invoker = true);

-- ---------- 损益（按期间；从 category 推导，不手工维护科目分组） ----------
create or replace view public.v_period_pnl as
select
  tenant_id, fiscal_year, period_key, period_no,
  coalesce(sum(debit_amount), 0)  as expense_amount,
  coalesce(sum(credit_amount), 0) as income_amount,
  coalesce(sum(credit_amount), 0) - coalesce(sum(debit_amount), 0) as profit
from public.v_account_movement
where category = 'profit_loss'
group by 1,2,3,4;
alter view public.v_period_pnl set (security_invoker = true);

-- ---------- 辅助核算分析（部门/项目/客户维度透视） ----------
create or replace view public.v_aux_analysis as
select
  l.tenant_id, p.fiscal_year, p.period_no, p.period_key,
  d.type as aux_type, d.code as aux_code, d.name as aux_name,
  a.code as account_code, a.name as account_name,
  l.direction,
  sum(l.amount) as amount
from public.voucher_line_aux la
join public.voucher_lines l       on l.id = la.voucher_line_id
join public.aux_dimensions d      on d.id = la.dimension_id
join public.accounts a            on a.id = l.account_id
join public.vouchers v            on v.id = l.voucher_id
join public.accounting_periods p  on p.id = v.period_id
where v.status = 'posted'
group by 1,2,3,4,5,6,7,8,9,10;
alter view public.v_aux_analysis set (security_invoker = true);

-- ---------- 凭证登记表 ----------
create or replace view public.v_voucher_register as
select
  v.tenant_id, v.id as voucher_id, p.fiscal_year, p.period_key, p.period_no,
  v.entry_date, v.voucher_no, v.voucher_word, v.summary,
  v.status, v.attachment_count, v.created_by, v.created_at,
  count(l.id) as line_count,
  sum(l.amount) filter (where l.direction = 'debit')  as total_debit,
  sum(l.amount) filter (where l.direction = 'credit') as total_credit
from public.vouchers v
join public.accounting_periods p on p.id = v.period_id
left join public.voucher_lines l on l.voucher_id = v.id
group by 1,2,3,4,5,6,7,8,9,10,11,12;
alter view public.v_voucher_register set (security_invoker = true);

-- ---------- 月度趋势（分析表里最常做的那张） ----------
create or replace view public.v_monthly_trend as
select
  tenant_id, fiscal_year, period_key, period_no,
  sum(debit_amount)  as total_debit,
  sum(credit_amount) as total_credit,
  sum(case when category = 'profit_loss' then credit_amount - debit_amount else 0 end) as profit,
  count(distinct account_id) filter (where category = 'profit_loss') as pnl_account_count
from public.v_account_movement
group by 1,2,3,4;
alter view public.v_monthly_trend set (security_invoker = true);
