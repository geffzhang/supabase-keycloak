-- Storage on S3 (pgsty/silo) 的 bucket 与 RLS 策略。
--
-- 换后端不改变权限模型：文件存在 S3 还是本地盘，与「谁能读」无关。
-- 权限仍然由 storage.objects / storage.buckets 上的 RLS 决定，PostgREST
-- 与 Storage API 都在方案 B 下验 Keycloak 的 JWT。
--
-- ┌─ 最重要的一条：归属列用 owner_id，不用 owner ──────────────────┐
-- │ storage-api v1.89.12 的写库代码（dist/storage/database/pg.js）  │
-- │   owner:    isUuid(data.owner) ? data.owner : undefined        │
-- │   owner_id: data.owner                                          │
-- │ 即 JWT sub 原样写进 owner_id(text)，只有 sub 恰好是 UUID 时才   │
-- │ 同时写进 owner(uuid)。方案 B 下 sub 来自 Keycloak，外部用户或   │
-- │ user storage 可能是 "f:provider:xxx"，用 owner(uuid) 比对会在   │
-- │ 上传时直接 500 invalid input syntax for type uuid。             │
-- │ 因此所有策略一律比对 owner_id = (select auth.jwt() ->> 'sub')。 │
-- └────────────────────────────────────────────────────────────────┘
--
-- 幂等：可重复执行。执行方式：
--   docker cp sql/storage-silo-rls.sql supabase-db:/tmp/storage-rls.sql
--   docker exec supabase-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 -f /tmp/storage-rls.sql

-- ── 1. 逻辑 bucket ──────────────────────────────────────────────
-- S3 后端只有一个物理桶（SILO_BUCKET），这里的 bucket 是
-- storage.buckets 里的逻辑分区，对应 S3 对象名的路径前缀。
insert into storage.buckets (id, name, public, file_size_limit)
values
  ('documents', 'documents', false, 52428800),
  ('assets',    'assets',    true,  52428800)
on conflict (id) do update
  set public          = excluded.public,
      file_size_limit = excluded.file_size_limit;

-- ── 2. 清理旧策略（保证可重复执行）─────────────────────────────
drop policy if exists "silo_assets_public_read"    on storage.objects;
drop policy if exists "silo_assets_owner_write"    on storage.objects;
drop policy if exists "silo_assets_owner_update"   on storage.objects;
drop policy if exists "silo_documents_owner_read"  on storage.objects;
drop policy if exists "silo_documents_owner_write" on storage.objects;
drop policy if exists "silo_documents_owner_update" on storage.objects;
drop policy if exists "silo_owner_delete"          on storage.objects;
drop policy if exists "silo_buckets_read"          on storage.buckets;

-- ── 3. bucket 列表：登录用户可读全部，匿名只读 public ──────────
create policy "silo_buckets_read"
  on storage.buckets for select
  to anon, authenticated
  using (public or auth.role() = 'authenticated');

-- ── 4. public bucket：任何人可读，写入仍按 owner_id 隔离 ───────
-- 注意 public 只放开 select。上传/删除没有对应策略，
-- 所以匿名用户不能往公开桶写文件；登录后也只能写自己前缀下的。
create policy "silo_assets_public_read"
  on storage.objects for select
  to anon, authenticated
  using (bucket_id = 'assets');

-- public 只描述「读」：匿名可读，但写入仍要登录且只能写自己 owner_id 下。
-- 漏了这两条会让 public bucket 上传 403 new row violates RLS policy。
create policy "silo_assets_owner_write"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'assets'
    and owner_id = (select auth.jwt() ->> 'sub')
  );

create policy "silo_assets_owner_update"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'assets'
    and owner_id = (select auth.jwt() ->> 'sub')
  )
  with check (
    bucket_id = 'assets'
    and owner_id = (select auth.jwt() ->> 'sub')
  );

-- ── 5. private bucket：按 sub 分目录，owner_id 逐行隔离 ────────
-- 路径约定：<sub>/<filename>。storage.objects.owner_id 是 Storage
-- 从 JWT sub 自动写入的 text 列，与路径首段应当一致。
create policy "silo_documents_owner_read"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'documents'
    and owner_id = (select auth.jwt() ->> 'sub')
  );

create policy "silo_documents_owner_write"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'documents'
    and owner_id = (select auth.jwt() ->> 'sub')
  );

-- upsert（x-upsert: true）覆盖已有对象时走 UPDATE，必须有对应策略。
-- 比对 owner_id 而不是路径：写库时 owner_id 来自 JWT sub，
-- 路径首段只是约定，不能当作鉴权依据（用户可以上传到任意路径）。
create policy "silo_documents_owner_update"
  on storage.objects for update
  to authenticated
  using (
    bucket_id = 'documents'
    and owner_id = (select auth.jwt() ->> 'sub')
  )
  with check (
    bucket_id = 'documents'
    and owner_id = (select auth.jwt() ->> 'sub')
  );

create policy "silo_owner_delete"
  on storage.objects for delete
  to authenticated
  using (owner_id = (select auth.jwt() ->> 'sub'));

-- ── 6. 写权限收口 ───────────────────────────────────────────────
-- 方案 B 下用户不通过 auth.users，service_role 才是管理通道。
-- 撤销 anon 对所有 storage 表的写权限，只保留 service_role。
revoke insert, update, delete on storage.objects, storage.buckets from anon;
revoke update on storage.objects, storage.buckets from authenticated;

-- ── 7. 判据自检（在 psql 里跑，任一查询返回 0 行都要停下来查）──
-- 策略存在性：
--   select policyname from pg_policies where schemaname='storage' and tablename='objects';
-- 归属列类型必须是 text（不是 uuid）：
--   select data_type from information_schema.columns
--   where table_schema='storage' and table_name='objects' and column_name='owner_id';
-- 负向判据（见 scripts/verify-storage.sh 第 10 步）：
--   用户 A 上传的文件，用户 B 用签名 URL 也读不到 —— 只验「A 能读」
--   会在 RLS 被整体跳过时假绿。
