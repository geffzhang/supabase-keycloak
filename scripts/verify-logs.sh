#!/usr/bin/env bash
# 日志 overlay 端到端判据（需 ./scripts/start.sh --with-logs）。
#
#   ./scripts/verify-logs.sh
#
# 判据原则：
#   · 「容器在跑」不等于「日志能查」。必须查到 Logflare 里真实落库的事件，
#     否则只验容器健康会在 Vector→Logflare 链路断掉时假绿。
#   · 负向判据：先制造一条带唯一标记的日志，再按标记查；
#     查不到就红。这比「查任意日志非空」更能咬住采集链路。
#   · Studio 的 Logs 开关必须同时验（ENABLED_FEATURES_LOGS_ALL=true），
#     只验后端不验 UI 开关会漏掉「菜单不显示」的半残状态。
set -euo pipefail

cd "$(dirname "$0")/.."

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

USER="${DASHBOARD_USERNAME:-$(env_get DASHBOARD_USERNAME)}"
USER="${USER:-supabase}"
PASS="${DASHBOARD_PASSWORD:-$(env_get DASHBOARD_PASSWORD)}"
PASS="${PASS:?set DASHBOARD_PASSWORD in .env}"
PUB_TOKEN="${LOGFLARE_PUBLIC_ACCESS_TOKEN:-$(env_get LOGFLARE_PUBLIC_ACCESS_TOKEN)}"
PRIV_TOKEN="${LOGFLARE_PRIVATE_ACCESS_TOKEN:-$(env_get LOGFLARE_PRIVATE_ACCESS_TOKEN)}"

pass() { echo "  OK   $1"; }
fail() { echo "  FAIL $1"; exit 1; }

WORK=$(mktemp -d "./.verify-logs-XXXXXX")
cleanup() {
  python - "$WORK" <<'PY'
import shutil, sys, os
if os.path.isdir(sys.argv[1]):
    shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
}
trap cleanup EXIT

echo "== 1. Logflare 与 Vector 健康 =="
for svc in supabase-analytics supabase-vector; do
  st=$(docker inspect -f '{{.State.Health.Status}}' "$svc" 2>/dev/null || echo missing)
  [ "$st" = "healthy" ] || fail "$svc 状态 ${st}，期望 healthy；查看 docker logs $svc --tail 60"
  pass "$svc healthy"
done

echo "== 2. Studio 的 Logs 开关已打开 =="
FLAG=$(docker exec supabase-studio printenv ENABLED_FEATURES_LOGS_ALL 2>/dev/null | tr -d '\r')
[ "$FLAG" = "true" ] || fail "Studio ENABLED_FEATURES_LOGS_ALL=${FLAG:-空}，期望 true；检查 compose 叠加顺序"
LOGFLARE_URL=$(docker exec supabase-studio printenv LOGFLARE_URL 2>/dev/null | tr -d '\r')
[ "$LOGFLARE_URL" = "http://analytics:4000" ] || fail "Studio LOGFLARE_URL=${LOGFLARE_URL:-空}，期望 http://analytics:4000"
pass "Logs 菜单开启，LOGFLARE_URL 指向 analytics"

echo "== 3. Logflare 后端连通（健康检查）=="
HEALTH=$(docker exec supabase-analytics sh -c 'curl -sSfL -o /dev/null -w "%{http_code}" http://localhost:4000/health' 2>/dev/null || echo 000)
[ "$HEALTH" = "200" ] || fail "analytics /health 返回 ${HEALTH}，期望 200"
pass "analytics /health 200"

echo "== 4. 制造带唯一标记的日志事件 =="
MARK="silo-log-probe-$(python -c 'import uuid;print(uuid.uuid4().hex[:12])')"
# 通过 rest 打一个必然 404 的探针请求，Envoy/PostgREST 会记一条日志
curl -s -o /dev/null --max-time 10 -H "apikey: $(env_get ANON_KEY)" \
  "http://localhost:8000/rest/v1/${MARK}" || true
echo "  标记: ${MARK}"
# Vector 收集 + Logflare 入库有延迟，轮询等待
sleep 3

echo "== 5. 在 Logflare 后端查到该标记（采集链路的硬判据）=="
# 直接查 Postgres 的 _analytics.log_events_* 表，而不是走 Logflare 的 HTTP API：
#   · API 需要 token + source 名，路径随版本变（1.50.15 用 /api/logs 会返回
#     HTML 登录页），判据会脆弱
#   · 直接查后端表是独立实现，能真正证明 Vector→Logflare→Postgres 链路通
#   · 用新标记而不是「任意日志非空」，避免旧日志让判据假绿
FOUND=0
for _ in $(seq 1 30); do
  HITS=$(docker exec -e MARK="$MARK" supabase-db psql -U postgres -d _supabase -tAc "
    select count(*) from (
      select table_name from information_schema.tables
      where table_schema='_analytics' and table_name like 'log_events_%'
    ) t, lateral (
      select 1 from _analytics.\"\" || t.table_name || \"\" where body::text like '%' || '$MARK' || '%' limit 1
    ) x
  " 2>/dev/null | tr -d '[:space:]' || echo 0)
  # 简化：先取表名列表，再拼 SQL（sh 里直接做）
  TABLES=$(docker exec supabase-db psql -U postgres -d _supabase -tAc \
    "select table_name from information_schema.tables where table_schema='_analytics' and table_name like 'log_events_%'" | tr '\n' ' ')
  SQL="select coalesce(sum(n),0) from (" 
  FIRST=1
  for t in $TABLES; do
    if [ "$FIRST" = "1" ]; then SQL="$SQL select count(*) as n from _analytics.\"$t\" where body::text like '%$MARK%'"; FIRST=0
    else SQL="$SQL union all select count(*) from _analytics.\"$t\" where body::text like '%$MARK%'"; fi
  done
  SQL="$SQL) x"
  HITS=$(docker exec supabase-db psql -U postgres -d _supabase -tAc "$SQL" 2>/dev/null | tr -d '[:space:]' || echo 0)
  [ -n "$HITS" ] && [ "$HITS" -gt 0 ] 2>/dev/null && { FOUND=1; break; }
  sleep 2
done
if [ "$FOUND" != "1" ]; then
  echo "  Vector 日志尾部:"; docker logs supabase-vector --tail 10 2>&1 | tail -10
  fail "在 _analytics 后端表里查不到标记 ${MARK}；Vector→Logflare→Postgres 链路可能断了"
fi
pass "Logflare 后端表查到标记 ${MARK}，采集链路通"

echo
echo "日志 overlay 全部判据通过。"
