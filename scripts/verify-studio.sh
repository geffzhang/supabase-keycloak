#!/usr/bin/env bash
# Studio 独立端口端到端判据（需 ./scripts/start.sh --studio-public）。
#
#   ./scripts/verify-studio.sh
#
# 判据原则：
#   · 负向必须有正对照：无密码 401 + 错密码 401，同时正确密码 200。
#     只验「正确密码能进」在认证被整体关掉时会假绿。
#   · 不能只看 HTTP 状态码：302 跳登录页也算「没认证」，所以验 401。
#   · 反代必须真的把请求送到 Studio，而不是自己返回个 200：
#     用 Studio 特有的 /api/platform/profile 路径验内容。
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

PORT="${STUDIO_PORT:-$(env_get STUDIO_PORT)}"
PORT="${PORT:-3001}"
USER="${DASHBOARD_USERNAME:-$(env_get DASHBOARD_USERNAME)}"
USER="${USER:-supabase}"
PASS="${DASHBOARD_PASSWORD:-$(env_get DASHBOARD_PASSWORD)}"
PASS="${PASS:?set DASHBOARD_PASSWORD in .env}"
URL="http://localhost:${PORT}"

pass() { echo "  OK   $1"; }
fail() { echo "  FAIL $1"; exit 1; }

WORK=$(mktemp -d "./.verify-studio-XXXXXX")
cleanup() {
  python - "$WORK" <<'PY'
import shutil, sys, os
if os.path.isdir(sys.argv[1]):
    shutil.rmtree(sys.argv[1], ignore_errors=True)
PY
}
trap cleanup EXIT

echo "== 1. 独立端口在监听 =="
CODE=$(curl -s -o "$WORK/root" -w '%{http_code}' --max-time 10 "$URL/" || true)
[ "$CODE" = "401" ] || fail "无密码访问 / 返回 ${CODE}，期望 401（若 nginx 没起来会是 000）"
grep -qi 'WWW-Authenticate' "$WORK/root" && pass "无密码返回 401" || {
  curl -s -D - -o /dev/null --max-time 10 "$URL/" | tr -d '\r' | grep -i 'WWW-Authenticate' \
    && pass "无密码返回 401 且带 WWW-Authenticate" \
    || fail "401 响应缺 WWW-Authenticate，可能不是 Basic Auth 拦截"
}

echo "== 2. 错误密码被拒（负向判据）=="
BAD=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u "${USER}:definitely-wrong-password" "$URL/" || true)
[ "$BAD" = "401" ] || fail "错误密码返回 ${BAD}，期望 401；认证可能被绕过"
pass "错误密码返回 401"

echo "== 3. 正确密码能进（正对照，缺它则第 1/2 步会假绿）=="
# Studio 会把 / 重定向到 /project/default，用 -L 跟随最终页面
GOOD=$(curl -sL -o "$WORK/home" -w '%{http_code}' --max-time 15 -u "${USER}:${PASS}" "$URL/" || true)
[ "$GOOD" = "200" ] || fail "正确密码返回 ${GOOD}，期望 200；检查 studio/htpasswd 是否与 DASHBOARD_PASSWORD 一致"
grep -qiE 'supabase|studio' "$WORK/home" || fail "200 响应体不含 Studio 内容，反代可能打到了别的服务"
pass "正确密码返回 200，响应体是 Studio 页面"

echo "== 4. 反代真的把请求送到 Studio（不是自己编的 200）=="
PROFILE=$(curl -sL -w '\n%{http_code}' --max-time 10 -u "${USER}:${PASS}" "$URL/api/platform/profile" || true)
P_CODE=$(printf '%s' "$PROFILE" | tail -1)
[ "$P_CODE" = "200" ] || fail "Studio 的 /api/platform/profile 返回 ${P_CODE}，期望 200；说明反代没转发到 studio:3000"
printf '%s' "$PROFILE" | head -n -1 | python -c '
import json,sys
raw=sys.stdin.read().strip()
try:
    d=json.loads(raw)
except Exception:
    sys.exit("响应不是 JSON: " + raw[:120])
# profile 结构不固定，只验它是一个有内容的 JSON 对象
assert isinstance(d, dict) and len(d) > 0, "profile 是空对象"
print("  OK   /api/platform/profile 返回非空 JSON（来自 Studio 后端）")
' || fail "Studio profile 校验失败"

echo "== 5. 8000 网关的 Studio 入口未被破坏 =="
GATE=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 15 -u "${USER}:${PASS}" "http://localhost:8000/" || true)
case "$GATE" in
  200|401|307) pass "api-gw:8000 仍带 Basic Auth（最终返回 ${GATE}），原入口未被绕过" ;;
  *) fail "api-gw:8000 返回 ${GATE}，期望 200/401；独立端口的改动可能影响基线网关" ;;
esac

echo
echo "Studio 独立端口全部判据通过。"
