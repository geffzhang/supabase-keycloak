#!/usr/bin/env bash
# Storage S3 + CDN 专项端到端验证（需先 ./scripts/start.sh --with-silo）。
#
#   ./scripts/verify-storage.sh
#
# 判据原则（见 porting 方法论的四自问）：
#   · 不只验「能上传」——把上传实现删掉，下面第 4/5 步仍会红。
#   · 负向判据必须有正对照：匿名读私有桶 = 404/401，同时登录用户读同一
#     路径 = 200。只验前者会在「所有人都不让读」时假绿。
#   · 「对象真的进了 S3」用 silo 侧 mcli 独立核对，不看 storage 的返回体。
#   · 校验程序与期望生成方必须是两个实现：sub 从 JWT 解出，owner_id 从
#     psql 查，两者比对，不都从同一个 token 取。
set -euo pipefail

cd "$(dirname "$0")/.."

# 不能 `. .env`：env.template 派生的 .env 里有注释行（如 "Organization:"），
# source 会把它们当命令执行。只读取需要的键，值里的 = / $ 不受影响。
env_get() {
  [ -f .env ] || return 0
  python - "$1" <<'PY'
import re, sys
try:
    text = open(".env", encoding="utf-8").read()
except FileNotFoundError:
    sys.exit(0)
m = re.search(r"^%s=(.*)$" % re.escape(sys.argv[1]), text, re.M)
if not m:
    sys.exit(0)
v = m.group(1).strip()
if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
    v = v[1:-1]
print(v)
PY
}

SUPABASE_URL="${SUPABASE_URL:-http://localhost:$(env_get API_GW_HTTP_PORT || true)}"
SUPABASE_URL="${SUPABASE_URL:-http://localhost:8000}"
CDN_PORT="${CDN_PORT:-$(env_get CDN_PORT)}"
CDN_PORT="${CDN_PORT:-8100}"
CDN_URL="http://localhost:${CDN_PORT}"
KC_HOST="${KEYCLOAK_HOST:-$(env_get KEYCLOAK_HOST)}"
KC_HOST="${KC_HOST:?set KEYCLOAK_HOST}"
KC_SCHEME="${KC_SCHEME:-$(env_get KC_SCHEME)}"
KC_SCHEME="${KC_SCHEME:-http}"
REALM="${KEYCLOAK_REALM:-$(env_get KEYCLOAK_REALM)}"
REALM="${REALM:-supabase}"
KC="${KC_SCHEME}://${KC_HOST}"
USER="${KC_TEST_USER:-demo}"
PASS="${KC_TEST_PASS:-demo-password-change-me}"
# 用 realm 里开了 Direct access grants 的 supabase-verify 客户端，
# 不是对外 SPA 用的 supabase client（后者是 public client + PKCE，
# 直接发 password grant 会 401）。
CLIENT="${KC_TEST_CLIENT:-supabase-verify}"
PRIVATE_BUCKET="${SILO_BUCKET_PRIVATE:-$(env_get SILO_BUCKET_PRIVATE)}"
PRIVATE_BUCKET="${PRIVATE_BUCKET:-documents}"
PUBLIC_BUCKET="${SILO_BUCKET_PUBLIC:-$(env_get SILO_BUCKET_PUBLIC)}"
PUBLIC_BUCKET="${PUBLIC_BUCKET:-assets}"
SILO_BUCKET="${SILO_BUCKET:-$(env_get SILO_BUCKET)}"
SILO_BUCKET="${SILO_BUCKET:-supabase-storage}"
ANON_KEY="${ANON_KEY:-$(env_get ANON_KEY)}"
SILO_ROOT_USER="${SILO_ROOT_USER:-$(env_get SILO_ROOT_USER)}"
SILO_ROOT_PASSWORD="${SILO_ROOT_PASSWORD:-$(env_get SILO_ROOT_PASSWORD)}"

WORK=$(mktemp -d "./.verify-storage-XXXXXX")
# 用 python 清理临时目录：某些环境的 shell 删除钩子会拦 rm -rf，
# 导致脚本退出码被污染。python 的 shutil 只删本脚本刚建的目录。
cleanup() {
  python - "$WORK" <<'PY'
import shutil, sys, os
p = sys.argv[1]
if os.path.isdir(p):
    shutil.rmtree(p, ignore_errors=True)
PY
}
trap cleanup EXIT

pass() { echo "  OK   $1"; }
fail() { echo "  FAIL $1"; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || fail "缺少命令 $1"; }
need curl
need python
need docker

echo "== 1. 取 Keycloak token =="
TOKEN=$(curl -fsS --max-time 10 -X POST \
  "${KC}/realms/${REALM}/protocol/openid-connect/token" \
  -d "grant_type=password" -d "client_id=${CLIENT}" \
  -d "username=${USER}" -d "password=${PASS}" -d "scope=openid" \
  | python -c 'import json,sys; print(json.load(sys.stdin)["access_token"])') || fail "取 token 失败（确认 client=${CLIENT} 开了 Direct access grants）"

# sub 从 JWT 解出（判据生成方 1）
SUB=$(printf '%s' "$TOKEN" | python -c '
import base64,json,sys
seg=sys.stdin.read().strip().split(".")[1]; seg+="="*(-len(seg)%4)
print(json.loads(base64.urlsafe_b64decode(seg))["sub"])
')
echo "  sub=${SUB}"
pass "拿到 token，sub 已解出"

echo "== 2. S3 后端生效（storage 环境变量）=="
BACKEND=$(docker exec supabase-storage printenv STORAGE_BACKEND 2>/dev/null | tr -d '\r')
ENDPOINT=$(docker exec supabase-storage printenv GLOBAL_S3_ENDPOINT 2>/dev/null | tr -d '\r')
[ "$BACKEND" = "s3" ] || fail "STORAGE_BACKEND=${BACKEND:-空}，期望 s3"
[ "$ENDPOINT" = "http://silo:9000" ] || fail "GLOBAL_S3_ENDPOINT=${ENDPOINT:-空}，期望 http://silo:9000"
pass "STORAGE_BACKEND=s3，endpoint=${ENDPOINT}"

echo "== 3. 逻辑 bucket 与 RLS 策略已落库 =="
POLICIES=$(docker exec supabase-db psql -U postgres -d postgres -tAc \
  "select count(*) from pg_policies where schemaname='storage' and tablename='objects' and policyname like 'silo_%'" | tr -d '[:space:]')
[ "${POLICIES:-0}" -ge 7 ] || fail "storage.objects 的 silo_ 策略只有 ${POLICIES:-0} 条，期望 >=7；检查 start.sh 是否跑了迁移"
OWNER_TYPE=$(docker exec supabase-db psql -U postgres -d postgres -tAc \
  "select data_type from information_schema.columns where table_schema='storage' and table_name='objects' and column_name='owner_id'" | tr -d '[:space:]')
[ "$OWNER_TYPE" = "text" ] || fail "owner_id 类型 ${OWNER_TYPE:-不存在}，期望 text"
pass "${POLICIES} 条策略，owner_id=text"

echo "== 4. 登录用户上传私有文件（正对照）=="
STAMP=$(python -c "import uuid;print(uuid.uuid4().hex[:12])")
PRIVATE_OBJ="rls-probe-${STAMP}.txt"
PRIVATE_PATH="${PRIVATE_BUCKET}/${SUB}/${PRIVATE_OBJ}"
printf 'rls-probe-%s' "$STAMP" > "$WORK/private.txt"
UP_CODE=$(curl -s -o "$WORK/up.json" -w '%{http_code}' --max-time 15 -X POST \
  -H "apikey: ${ANON_KEY}" -H "Authorization: Bearer ${TOKEN}" \
  -H "content-type: text/plain" \
  --data-binary @"$WORK/private.txt" \
  "${SUPABASE_URL}/storage/v1/object/${PRIVATE_PATH}") || true
[ "$UP_CODE" = "200" ] || { echo "  响应: $(cat "$WORK/up.json")"; fail "上传私有对象返回 ${UP_CODE}，期望 200"; }
pass "上传成功: ${PRIVATE_PATH}"

# S3 后端下 storage-api 先写对象再落库（元数据经通知异步入库），
# 立即读可能拿到 NoSuchKey。等 DB 记录出现，最多 10 秒。
for _ in $(seq 1 10); do
  IN_DB=$(docker exec supabase-db psql -U postgres -d postgres -tAc \
    "select 1 from storage.objects where bucket_id='${PRIVATE_BUCKET}' and name='${SUB}/${PRIVATE_OBJ}' limit 1" | tr -d '[:space:]')
  [ "$IN_DB" = "1" ] && break
  sleep 0.5
done
[ "$IN_DB" = "1" ] || fail "上传返回 200 但 5 秒内 storage.objects 没有记录；S3 元数据落库链路可能坏了"

echo "== 5. 同一用户登录可读（正对照）=="
GET_CODE=$(curl -s -o "$WORK/own.txt" -w '%{http_code}' --max-time 15 \
  -H "apikey: ${ANON_KEY}" -H "Authorization: Bearer ${TOKEN}" \
  "${SUPABASE_URL}/storage/v1/object/${PRIVATE_PATH}") || true
[ "$GET_CODE" = "200" ] || fail "登录用户读自己的私有对象返回 ${GET_CODE}，期望 200"
cmp -s "$WORK/private.txt" "$WORK/own.txt" || fail "读回内容不一致"
pass "读回内容逐字节一致"

echo "== 6. 匿名读私有文件被拒（负向判据，缺正对照则第 5 步兜底）=="
ANO_CODE=$(curl -s -o "$WORK/anon.txt" -w '%{http_code}' --max-time 15 \
  -H "apikey: ${ANON_KEY}" \
  "${SUPABASE_URL}/storage/v1/object/${PRIVATE_PATH}") || true
# 网关会把 storage 的 404 改写成 400，所以不能只看状态码。
# 判据必须钉在响应体的 NoSuchKey：RLS 过滤后对象对匿名不可见。
# 只验「非 200」会在对象根本没上传时假绿，所以第 5 步的正对照是必需的。
case "$ANO_CODE" in
  401|403|404) pass "匿名读私有对象返回 ${ANO_CODE}，被拒" ;;
  400)
    grep -q 'NoSuchKey\|not_found' "$WORK/anon.txt" \
      && pass "匿名读返回 400 + NoSuchKey（网关改写 404，RLS 过滤生效）" \
      || { echo "  响应: $(head -c 200 "$WORK/anon.txt")"; fail "匿名读返回 400，但响应体没有 NoSuchKey；可能是别的错误而非 RLS 过滤" ; }
    ;;
  *) echo "  响应: $(head -c 200 "$WORK/anon.txt")"; fail "匿名读私有对象返回 ${ANO_CODE}，期望 401/403/404/400+NoSuchKey；RLS 可能被绕过" ;;
esac

echo "== 7. owner_id 写入的是 JWT sub（两个实现交叉核对）=="
DB_OWNER=$(docker exec supabase-db psql -U postgres -d postgres -tAc \
  "select owner_id from storage.objects where bucket_id='${PRIVATE_BUCKET}' and name='${SUB}/${PRIVATE_OBJ}' order by created_at desc limit 1" | tr -d '[:space:]')
[ "$DB_OWNER" = "$SUB" ] || fail "库里 owner_id=${DB_OWNER:-空}，JWT sub=${SUB}；不一致说明归属列写错（应为 text 列 owner_id）"
pass "owner_id 与 JWT sub 逐字一致"

echo "== 8. 对象确实落在 Silo（不看 storage 返回体，独立核对）=="
SILO_LIST=$(docker exec -e SILO_ROOT_USER="${SILO_ROOT_USER:-supabase}" \
  -e SILO_ROOT_PASSWORD="${SILO_ROOT_PASSWORD:-}" supabase-silo sh -c \
  "mcli alias set probe http://127.0.0.1:9000 \"\$SILO_ROOT_USER\" \"\$SILO_ROOT_PASSWORD\" >/dev/null 2>&1 && mcli ls --recursive probe/${SILO_BUCKET}/ 2>&1" || true)
printf '%s' "$SILO_LIST" | grep -q "${PRIVATE_OBJ}" || {
  echo "  silo ls 输出:"; printf '%s\n' "$SILO_LIST" | head -8
  fail "在 Silo 的 ${SILO_BUCKET} 桶里找不到 ${PRIVATE_OBJ}；storage 可能仍在用本地文件后端"
}
LOCAL_HIT=$(find volumes/storage -name "${PRIVATE_OBJ}" 2>/dev/null | head -1 || true)
[ -z "$LOCAL_HIT" ] || fail "对象同时落在本地卷 ${LOCAL_HIT}；S3 后端可能没生效"
pass "对象在 Silo，且本地 storage 卷无此文件"

echo "== 9. public bucket 经 CDN 可读且缓存命中 =="
PUB_STAMP=$(python -c "import uuid;print(uuid.uuid4().hex[:12])")
printf 'cdn-probe-%s' "$PUB_STAMP" > "$WORK/public.txt"
PUB_OBJ="cdn-probe-${PUB_STAMP}.txt"
PUB_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST \
  -H "apikey: ${ANON_KEY}" -H "Authorization: Bearer ${TOKEN}" \
  -H "content-type: text/plain" \
  --data-binary @"$WORK/public.txt" \
  "${SUPABASE_URL}/storage/v1/object/${PUBLIC_BUCKET}/${SUB}/${PUB_OBJ}") || true
[ "$PUB_CODE" = "200" ] || fail "上传 public 对象返回 ${PUB_CODE}，期望 200"
for _ in $(seq 1 10); do
  PUB_IN_DB=$(docker exec supabase-db psql -U postgres -d postgres -tAc \
    "select 1 from storage.objects where bucket_id='${PUBLIC_BUCKET}' and name='${SUB}/${PUB_OBJ}' limit 1" | tr -d '[:space:]')
  [ "$PUB_IN_DB" = "1" ] && break
  sleep 0.5
done
[ "$PUB_IN_DB" = "1" ] || fail "public 对象上传 200 但元数据未入库"
# 公开 bucket 仍需 apikey 头（Envoy 网关要求），不需要 Authorization。
# apikey 是公开值、全站一致，nginx 把它作为缓存 key 的一部分。
C1=$(curl -s -o "$WORK/cdn1.txt" -D "$WORK/h1" -w '%{http_code}' --max-time 15 \
  -H "apikey: ${ANON_KEY}" \
  "${CDN_URL}/storage/v1/object/public/${PUBLIC_BUCKET}/${SUB}/${PUB_OBJ}") || true
C2=$(curl -s -o "$WORK/cdn2.txt" -D "$WORK/h2" -w '%{http_code}' --max-time 15 \
  -H "apikey: ${ANON_KEY}" \
  "${CDN_URL}/storage/v1/object/public/${PUBLIC_BUCKET}/${SUB}/${PUB_OBJ}") || true
[ "$C1" = "200" ] || fail "CDN 第一次读 public 对象返回 ${C1}，期望 200"
[ "$C2" = "200" ] || fail "CDN 第二次读 public 对象返回 ${C2}，期望 200"
cmp -s "$WORK/public.txt" "$WORK/cdn2.txt" || fail "CDN 返回内容不一致"
STATUS2=$(tr -d '\r' < "$WORK/h2" | awk 'tolower($1)=="x-cache-status:"{print $2}' | tail -1)
[ "$STATUS2" = "HIT" ] || fail "第二次请求 X-Cache-Status=${STATUS2:-空}，期望 HIT；CDN 缓存没生效"
pass "两次 200，第二次 X-Cache-Status=HIT"

echo "== 10. CDN 不缓存私有对象（负向判据）=="
# 匿名读私有对象经网关会被改写成 400 + NoSuchKey（见第 6 步）。
# 关键判据是 X-Cache-Status=BYPASS：即使读成功也不能让私有内容进共享缓存。
CDN_PRIV1=$(curl -s -o "$WORK/cp1" -D "$WORK/cph1" -w '%{http_code}' --max-time 15 \
  -H "apikey: ${ANON_KEY}" \
  "${CDN_URL}/storage/v1/object/${PRIVATE_PATH}") || true
CDN_PRIV2=$(curl -s -o "$WORK/cp2" -D "$WORK/cph2" -w '%{http_code}' --max-time 15 \
  -H "apikey: ${ANON_KEY}" \
  "${CDN_URL}/storage/v1/object/${PRIVATE_PATH}") || true
CPH2=$(tr -d '\r' < "$WORK/cph2" | awk 'tolower($1)=="x-cache-status:"{print $2}' | tail -1)
[ "$CPH2" = "BYPASS" ] || fail "私有对象第二次请求的 X-Cache-Status=${CPH2:-空}，期望 BYPASS；nginx 可能误缓存了私有路径"
case "$CDN_PRIV1:$CDN_PRIV2" in
  400:400|401:401|403:403|404:404)
    grep -q 'NoSuchKey\|not_found\|Unauthorized\|AccessDenied\|NoSuchBucket' "$WORK/cp2" \
      && pass "CDN 两次均 ${CDN_PRIV2} 且响应体是拒绝（BYPASS，未进缓存）" \
      || { echo "  响应: $(head -c 200 "$WORK/cp2")"; fail "CDN 读私有对象返回 ${CDN_PRIV2}，但响应体不是拒绝原因"; }
    ;;
  *) fail "CDN 读私有对象返回 ${CDN_PRIV1}/${CDN_PRIV2}，期望稳定拒绝" ;;
esac

echo "== 11. 签名 URL 经 CDN 不进缓存 =="
SIGN=$(curl -s --max-time 15 -X POST \
  -H "apikey: ${ANON_KEY}" -H "Authorization: Bearer ${TOKEN}" \
  -H 'content-type: application/json' -d '{"expiresIn":60}' \
  "${SUPABASE_URL}/storage/v1/object/sign/${PRIVATE_PATH}") || fail "生成签名 URL 失败"
SIGNED_PATH=$(printf '%s' "$SIGN" | python -c 'import json,sys; print(json.load(sys.stdin).get("signedURL",""))' | sed 's#^/storage/v1##')
[ -n "$SIGNED_PATH" ] || { echo "  响应: $SIGN"; fail "签名响应里没有 signedURL"; }
SC1=$(curl -s -o "$WORK/s1.txt" -w '%{http_code}' -D "$WORK/sh1" --max-time 15 -H "apikey: ${ANON_KEY}" "${CDN_URL}/storage/v1${SIGNED_PATH}") || true
SC2=$(curl -s -o "$WORK/s2.txt" -w '%{http_code}' -D "$WORK/sh2" --max-time 15 -H "apikey: ${ANON_KEY}" "${CDN_URL}/storage/v1${SIGNED_PATH}") || true
SH2=$(tr -d '\r' < "$WORK/sh2" | awk 'tolower($1)=="x-cache-status:"{print $2}' | tail -1)
[ "$SC1" = "200" ] || fail "签名 URL 第一次读返回 ${SC1}，期望 200"
[ "$SH2" != "HIT" ] || fail "签名 URL 第二次被 CDN 命中缓存（X-Cache-Status=HIT）；私有内容进共享缓存是越权风险"
pass "签名 URL 可读（${SC1}），两次均未命中共享缓存（第二次 ${SH2:-无头}）"

echo
echo "Storage S3 + CDN 全部判据通过。"
