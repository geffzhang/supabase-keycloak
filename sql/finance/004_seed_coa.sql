-- =====================================================================
-- 财务分录系统 · 004 · 种子数据（默认账套 + 企业会计准则科目表）
--
-- 幂等：可重复执行。科目表是受控资产，走 psql/service_role 维护，
-- 不开放给 MCP 直接写入（只能通过 create_account() 受控新增）。
-- =====================================================================

-- ---------- 默认账套 ----------
insert into public.tenants (code, name, is_default)
values ('DEFAULT', '默认账套', true)
on conflict (code) do nothing;

-- ---------- 一级科目 ----------
-- 注意：PostgreSQL 对 INSERT ... SELECT ... ON CONFLICT 有解析歧义，
-- 必须把 SELECT 包进派生表，否则 ON CONFLICT 会被当成 SELECT 的 ON 子句。
insert into public.accounts
  (tenant_id, code, name, category, balance_direction, level, is_leaf, aux_types)
select s.tenant_id, s.code, s.name, s.category, s.balance_direction, s.level, s.is_leaf, s.aux_types
from (
  select t.id as tenant_id, v.code, v.name, v.category, v.balance_direction,
         1 as level, true as is_leaf, v.aux_types
  from public.tenants t
  join (values
  -- 资产
  ('1001','库存现金','asset','debit','{}'::text[]),
  ('1002','银行存款','asset','debit','{}'::text[]),
  ('1012','其他货币资金','asset','debit','{}'::text[]),
  ('1101','短期投资','asset','debit','{}'::text[]),
  ('1121','应收票据','asset','debit','{}'::text[]),
  ('1122','应收账款','asset','debit','{"customer"}'::text[]),
  ('1123','预付账款','asset','debit','{"supplier"}'::text[]),
  ('1221','其他应收款','asset','debit','{"employee"}'::text[]),
  ('1231','坏账准备','asset','credit','{}'::text[]),
  ('1401','材料采购','asset','debit','{}'::text[]),
  ('1403','原材料','asset','debit','{}'::text[]),
  ('1405','库存商品','asset','debit','{"item"}'::text[]),
  ('1408','委托加工物资','asset','debit','{}'::text[]),
  ('1471','存货跌价准备','asset','credit','{}'::text[]),
  ('1601','固定资产','asset','debit','{}'::text[]),
  ('1602','累计折旧','asset','credit','{}'::text[]),
  ('1604','在建工程','asset','debit','{"project"}'::text[]),
  ('1605','工程物资','asset','debit','{}'::text[]),
  ('1606','固定资产清理','asset','debit','{}'::text[]),
  ('1701','无形资产','asset','debit','{}'::text[]),
  ('1702','累计摊销','asset','credit','{}'::text[]),
  ('1801','长期待摊费用','asset','debit','{}'::text[]),
  -- 负债
  ('2001','短期借款','liability','credit','{}'::text[]),
  ('2201','应付票据','liability','credit','{}'::text[]),
  ('2202','应付账款','liability','credit','{"supplier"}'::text[]),
  ('2203','预收账款','liability','credit','{"customer"}'::text[]),
  ('2211','应付职工薪酬','liability','credit','{"employee"}'::text[]),
  ('2221','应交税费','liability','credit','{}'::text[]),
  ('2231','应付利息','liability','credit','{}'::text[]),
  ('2241','其他应付款','liability','credit','{}'::text[]),
  ('2401','递延收益','liability','credit','{}'::text[]),
  ('2501','长期借款','liability','credit','{}'::text[]),
  ('2701','长期应付款','liability','credit','{}'::text[]),
  -- 所有者权益
  ('4001','实收资本','equity','credit','{}'::text[]),
  ('4002','资本公积','equity','credit','{}'::text[]),
  ('4101','盈余公积','equity','credit','{}'::text[]),
  ('4103','本年利润','equity','credit','{}'::text[]),
  ('4104','利润分配','equity','credit','{}'::text[]),
  -- 成本
  ('5001','生产成本','cost','debit','{"project"}'::text[]),
  ('5101','制造费用','cost','debit','{"department"}'::text[]),
  -- 损益（收入类贷方，费用类借方）
  ('6001','主营业务收入','profit_loss','credit','{}'::text[]),
  ('6051','其他业务收入','profit_loss','credit','{}'::text[]),
  ('6111','投资收益','profit_loss','credit','{}'::text[]),
  ('6301','营业外收入','profit_loss','credit','{}'::text[]),
  ('6401','主营业务成本','profit_loss','debit','{"item"}'::text[]),
  ('6402','其他业务成本','profit_loss','debit','{}'::text[]),
  ('6403','税金及附加','profit_loss','debit','{}'::text[]),
  ('6601','销售费用','profit_loss','debit','{"department"}'::text[]),
  ('6602','管理费用','profit_loss','debit','{"department","project"}'::text[]),
  ('6603','财务费用','profit_loss','debit','{}'::text[]),
  ('6711','营业外支出','profit_loss','debit','{}'::text[]),
  ('6801','所得税费用','profit_loss','debit','{}'::text[])
) as v(code, name, category, balance_direction, aux_types)
  on t.id = t.id
) s
on conflict (tenant_id, code) do nothing;

-- ---------- 二级科目 ----------
insert into public.accounts
  (tenant_id, code, name, parent_id, category, balance_direction, level, is_leaf, aux_types)
select s.tenant_id, s.code, s.name, s.parent_id, s.category, s.balance_direction, 2, true, s.aux_types
from (
  select t.id as tenant_id, v.code, v.name, p.id as parent_id, v.category, v.balance_direction, v.aux_types
  from public.tenants t
  cross join (values
  ('100201','银行存款-工商银行','1002','asset','debit','{}'::text[]),
  ('100202','银行存款-建设银行','1002','asset','debit','{}'::text[]),
  ('100203','银行存款-招商银行','1002','asset','debit','{}'::text[]),
  ('140301','原材料-主料','1403','asset','debit','{}'::text[]),
  ('140302','原材料-辅料','1403','asset','debit','{}'::text[]),
  ('221101','应付职工薪酬-工资','2211','liability','credit','{"employee"}'::text[]),
  ('221102','应付职工薪酬-社会保险费','2211','liability','credit','{"employee"}'::text[]),
  ('221103','应付职工薪酬-住房公积金','2211','liability','credit','{"employee"}'::text[]),
  ('222101','应交税费-应交增值税(销项税额)','2221','liability','credit','{}'::text[]),
  ('222102','应交税费-应交增值税(进项税额)','2221','liability','debit','{}'::text[]),
  ('222103','应交税费-应交增值税(转出未交增值税)','2221','liability','credit','{}'::text[]),
  ('222104','应交税费-应交企业所得税','2221','liability','credit','{}'::text[]),
  ('222105','应交税费-应交个人所得税','2221','liability','credit','{}'::text[]),
  ('660101','销售费用-广告宣传费','6601','profit_loss','debit','{"department"}'::text[]),
  ('660102','销售费用-销售佣金','6601','profit_loss','debit','{"department"}'::text[]),
  ('660103','销售费用-差旅费','6601','profit_loss','debit','{"department"}'::text[]),
  ('660201','管理费用-工资','6602','profit_loss','debit','{"department","employee"}'::text[]),
  ('660202','管理费用-社会保险费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660203','管理费用-办公费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660204','管理费用-差旅费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660205','管理费用-折旧费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660206','管理费用-水电费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660207','管理费用-租赁费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660208','管理费用-业务招待费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660209','管理费用-咨询服务费','6602','profit_loss','debit','{"department"}'::text[]),
  ('660301','财务费用-利息支出','6603','profit_loss','debit','{}'::text[]),
  ('660302','财务费用-手续费','6603','profit_loss','debit','{}'::text[]),
  ('660303','财务费用-汇兑损益','6603','profit_loss','debit','{}'::text[])
  ) as v(code, name, parent_code, category, balance_direction, aux_types)
  join public.accounts p on p.tenant_id = t.id and p.code = v.parent_code
) s
on conflict (tenant_id, code) do nothing;

-- ---------- 常用辅助核算维度 ----------
insert into public.aux_dimensions (tenant_id, type, code, name)
select s.tenant_id, s.type, s.code, s.name
from (
  select t.id as tenant_id, v.type, v.code, v.name
  from public.tenants t
  join (values
  ('department','D001','财务部'),
  ('department','D002','业务部'),
  ('department','D003','行政部'),
  ('project','   P001','常规项目'),
  ('employee',  'E001','张三'),
  ('employee',  'E002','李四')
  ) as v(type, code, name) on true
) s
on conflict (tenant_id, type, code) do nothing;

-- ---------- 首次使用时把当前登录用户绑到默认账套 ----------
-- 幂等：已绑定则不动。
insert into public.tenant_members (subject, tenant_id, app_role)
select s.subject, s.tenant_id, 'admin'
from (
  select (select auth.jwt() ->> 'sub') as subject, t.id as tenant_id
  from public.tenants t
  where t.is_default and (select auth.jwt() ->> 'sub') is not null
) s
on conflict (subject) do nothing;

notify pgrst, 'reload schema';
