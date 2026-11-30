-- ---------- 006. 收口写面：凭证号计数器与审计日志不可直写 ----------
--
-- 背景
--   003 已经把财务业务表（vouchers / voucher_lines / accounts / …）的表级写权限
--   从 authenticated、anon 撤销，只留 post_voucher() 一个写入口。
--   但 voucher_counters 和 audit_log 从来没进过那份撤权清单，一直带着
--   public schema 新表的默认权限（arwdDxtm，即全权），于是：
--     · voucher_counters —— 凭证号计数器，而且 RLS 都没开，只拿 anon key 就能改，
--                            改坏了会导致凭证号重复或跳号；
--     · audit_log        —— 审计轨迹，可删可改等于审计失效。
--
--   同时，MCP server 已移除 insert_rows / update_rows / delete_rows 三个通用写工具
--   （见 mcp-server/Tools/DatabaseTools.cs），写入面封闭为一组受校验的 Postgres 函数：
--     post_voucher / next_voucher_no / import_batch / create_account
--     close_period / reopen_period / sync_app_role
--
-- 安全性依据
--   写这两张表的只有 next_voucher_no() 和 post_voucher()，两者都是
--   SECURITY DEFINER（以 owner 身份执行），撤销 authenticated/anon 的表级写权限
--   不影响它们。审计日志同理（只有 post_voucher / import_batch 写入）。
--   service_role 是 bypassrls，不受下面的 RLS 影响。
--
-- 保留
--   staging_voucher_rows / import_batches 的写权限不动 ——
--   scripts/import-excel.mjs 以 Keycloak 用户 token（角色 authenticated）写入
--   这两张表，是 Excel 导入的暂存通道；落地仍须走 import_batch() 做校验。
--
-- 可重复执行。

-- ---------- 1. 凭证号计数器：撤销写权限 + 补上一直没开的 RLS ----------
revoke insert, update, delete on public.voucher_counters from authenticated, anon;

alter table public.voucher_counters enable row level security;

-- 计数器仍然可读（只读），按租户隔离；写只有 next_voucher_no() 以 owner 身份做。
drop policy if exists p_tenant_read on public.voucher_counters;
create policy p_tenant_read on public.voucher_counters
  for select to authenticated
  using (tenant_id = ( select current_tenant_id() as current_tenant_id ));

-- ---------- 2. 审计日志：只读 ----------
-- RLS 已开启（策略 p_tenant_iso 覆盖 SELECT），这里只收掉写权限。
-- 表级权限先于策略判定，撤销后 insert/update/delete 一律 42501。
revoke insert, update, delete on public.audit_log from authenticated, anon;
