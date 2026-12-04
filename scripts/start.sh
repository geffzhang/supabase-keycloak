#!/usr/bin/env bash
# 一键启动：Keycloak 先行（要拿 JWKS），再起 Supabase。
#
#   ./scripts/start.sh              # 方案 B（默认，Storage 用本地文件后端）
#   ./scripts/start.sh --plan-a     # 方案 A（GoTrue 换发 token）
#   ./scripts/start.sh --with-mcp   # 额外起 MCP 服务（http://localhost:5001/mcp）
#   ./scripts/start.sh --with-silo  # Storage 改用 pgsty/silo S3 后端 + CDN
#   ./scripts/start.sh --studio-public  # Studio 独立端口 3001（带 Basic Auth）
#   ./scripts/start.sh --with-logs  # 启用 Logflare + Vector，Studio Logs 菜单可用
#
# 顺序是硬依赖，不能并行：
#   1. Keycloak 必须健康，否则拿不到 JWKS
#   2. sync-jwks.sh 必须先把 JWKS 写进 .env，rest/storage/realtime 启动时才读到
#   3. 三个服务必须 --force-recreate，restart 不重读环境变量
set -euo pipefail

cd "$(dirname "$0")/.."

MODE="b"
WITH_MCP="false"
WITH_SILO="false"
WITH_STUDIO_PUBLIC="false"
WITH_LOGS="false"
ARGS=("$@")
for arg in "${ARGS[@]}"; do
  case "$arg" in
    --plan-a|plan-a|a) MODE="a" ;;
    --plan-b|plan-b|b) MODE="b" ;;
    --with-mcp) WITH_MCP="true" ;;
    --with-silo) WITH_SILO="true" ;;
    --studio-public) WITH_STUDIO_PUBLIC="true" ;;
    --with-logs) WITH_LOGS="true" ;;
    *) echo "未知参数: $arg（可用 --plan-a / --plan-b / --with-mcp / --with-silo / --studio-public / --with-logs）" >&2; exit 2 ;;
  esac
done

# Silo 是方案 B 的 Storage 后端扩展；方案 A 下 storage 不验 Keycloak token，
# Logic bucket 的 RLS 语义会不一致，这里直接拒绝组合，避免半残状态。
if [ "$WITH_SILO" = "true" ] && [ "$MODE" = "a" ]; then
  echo "--with-silo 依赖方案 B（Storage 验 Keycloak JWT），不能与 --plan-a 同用" >&2
  exit 2
fi

FILES=(-f docker-compose.yml)
if [ "$MODE" = "a" ]; then
  # 方案 A：只给 auth 加 Keycloak provider，不动 rest/storage/realtime
  FILES+=(-f docker-compose.supabase-auth.yml)
else
  # 方案 B：给三个验签方注入 JWKS
  FILES+=(-f docker-compose.supabase-thirdparty.yml)
fi
FILES+=(-f docker-compose.keycloak.yml)
if [ "$WITH_MCP" = "true" ]; then
  # MCP 服务不是核心依赖，默认不起；要起就显式加 --with-mcp
  FILES+=(-f docker-compose.mcp.yml)
fi
if [ "$WITH_SILO" = "true" ]; then
  # S3 后端 + CDN。必须在 thirdparty override 之后叠加：
  # 它只覆盖 STORAGE_BACKEND 相关变量，不碰 JWT_JWKS。
  FILES+=(-f docker-compose.silo.yml)
fi
if [ "$WITH_LOGS" = "true" ]; then
  # 官方 logs overlay：analytics(Logflare) + vector，并打开 Studio 的 Logs 菜单。
  # 与方案 A/B 无关，但 studio 的 depends_on 会等 analytics healthy。
  FILES+=(-f docker-compose.logs.yml)
fi
if [ "$WITH_STUDIO_PUBLIC" = "true" ]; then
  # Studio 独立端口，带 Basic Auth（htpasswd 由 init-env.sh 生成）
  [ -f studio/htpasswd ] || die "缺 studio/htpasswd，重跑 ./scripts/init-env.sh --force 生成（注意会作废现有数据）"
  FILES+=(-f docker-compose.studio.yml)
fi

step() { printf '\n\033[1m==> %s\033[0m\n' "$1"; }
die()  { printf '\033[31m%s\033[0m\n' "$1" >&2; exit 1; }

env_get() {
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

[ -f .env ] || die "找不到 .env，先跑 ./scripts/init-env.sh"
[ -f docker-compose.yml ] || die "找不到 docker-compose.yml（官方基线副本）"

step "1/6 校验 .env"
DUP=$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' .env | sort | uniq -d || true)
if [ -n "$DUP" ]; then
  die "存在重复键（后者覆盖前者，可能让密钥变空）：$(echo $DUP | tr '\n' ' ')"
fi
KC_HOST=$(env_get KEYCLOAK_HOST)
[ -n "$KC_HOST" ] || die "KEYCLOAK_HOST 为空"
echo "  KEYCLOAK_HOST=$KC_HOST  MODE=方案 ${MODE^^}"

step "2/6 启动 Keycloak"
docker compose "${FILES[@]}" up -d keycloak-db keycloak

step "3/6 等待 Keycloak 就绪"
# /health/ready 在管理口 9000，不在 8080 —— 探 8080 永远 404
MGMT=$(env_get KEYCLOAK_MGMT_PORT); MGMT="${MGMT:-9000}"
./scripts/wait-keycloak.sh "http://localhost:${MGMT}/health/ready" 240 \
  || die "Keycloak 未能在 240 秒内就绪，查看: docker logs keycloak --tail 80"

if [ "$MODE" = "b" ]; then
  step "4/6 合并 JWKS 到 .env"
  ./scripts/sync-jwks.sh

  # compose 层用的是 ${KEYCLOAK_JWKS:-}（空默认值），因为 :? 会在解析阶段
  # 就报错，导致"先起 Keycloak 再取 JWKS"死锁。所以这道门必须在这里守着。
  JWKS_LEN=$(env_get KEYCLOAK_JWKS | wc -c)
  [ "$JWKS_LEN" -gt 50 ] || die "KEYCLOAK_JWKS 为空或过短（${JWKS_LEN} 字符），sync-jwks.sh 可能失败"
  echo "  KEYCLOAK_JWKS 长度 ${JWKS_LEN}，非空校验通过"
else
  step "4/6 方案 A：跳过 JWKS 合并（由 GoTrue 自行处理）"
fi

step "5/6 启动 Supabase"
# db 必须先单独起来并等健康：官方 healthcheck 是 5s×10（约 50 秒），
# 而首次初始化要跑几十个 init-script，实测 30 秒以上，慢机器会超时。
# 如果直接 `up -d` 全量，compose 会因为 depends_on 卡在 db unhealthy 上失败。
docker compose "${FILES[@]}" up -d db
printf '  waiting db '
# ⚠️ 不能一遇 unhealthy 就放弃。Postgres 首次初始化期间（跑几十个 init-script）
# healthcheck 会连续失败累积 FailingStreak，此时状态是 unhealthy，
# 但初始化完成后会自动转 healthy —— 实测这个窗口有 10~30 秒。
# 只有在"持续 unhealthy 且超过宽限"时才判定真失败。
db_ready=0; unhealthy_streak=0
for _ in $(seq 1 150); do
  cid=$(docker compose "${FILES[@]}" ps -q db 2>/dev/null | head -1)
  if [ -n "$cid" ]; then
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo none)
    case "$st" in
      healthy) echo " healthy"; db_ready=1; break ;;
      unhealthy)
        unhealthy_streak=$((unhealthy_streak+1))
        # 连续 40 次（约 80 秒）仍 unhealthy 才算真失败
        if [ "$unhealthy_streak" -ge 40 ]; then
          echo " 持续 unhealthy（${unhealthy_streak} 次）"
          die "  docker logs $cid --tail 60"
        fi
        printf '!' ;;
      *) unhealthy_streak=0; printf '.' ;;
    esac
  else
    printf '.'
  fi
  sleep 2
done
[ "$db_ready" = "1" ] || die " db 在 300 秒内未就绪"
docker compose "${FILES[@]}" up -d

step "6/6 等待关键服务健康"
for svc in rest storage realtime; do
  printf '  %-10s' "$svc"
  ok=0; streak=0
  for _ in $(seq 1 120); do
    cid=$(docker compose "${FILES[@]}" ps -q "$svc" 2>/dev/null | head -1)
    if [ -z "$cid" ]; then printf '.'; sleep 2; continue; fi
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo none)
    case "$st" in
      healthy) echo " healthy"; ok=1; break ;;
      running) echo " running"; ok=1; break ;;
      unhealthy)
        streak=$((streak+1))
        # 同上：启动期内 unhealthy 是正常的，连续 40 次（约 80 秒）才判失败
        if [ "$streak" -ge 40 ]; then
          echo " 持续 unhealthy"
          die "  docker logs $cid --tail 60"
        fi
        printf '!' ;;
      *) streak=0; printf '.' ;;
    esac
    sleep 2
  done
  [ "$ok" = "1" ] || die " $svc 在 240 秒内未就绪"
done

if [ "$WITH_SILO" = "true" ]; then
  step "应用 Storage RLS 迁移"
  # 逻辑 bucket（documents / assets）与策略必须落库，否则 public bucket
  # 读不到、private bucket 的 owner_id 判据形同虚设。SQL 本身幂等，
  # 重复执行只会 drop + create 同名 policy，不会产生重复策略。
  # 用 stdin 管道而不是 docker cp：Git Bash 的 MSYS 会把 /tmp/xxx
  # 改写成 Windows 临时路径，导致容器内 psql 找不到文件。
  docker exec -i supabase-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
    < sql/storage-silo-rls.sql >/dev/null \
    || die "RLS 迁移失败，查看上面的 psql 报错"

  # 自检：归属列必须是 text。若官方升级把它改成 uuid，策略会失效，
  # 这里直接挡住，避免带着假绿继续。
  OWNER_TYPE=$(docker exec supabase-db psql -U postgres -d postgres -tAc \
    "select data_type from information_schema.columns where table_schema='storage' and table_name='objects' and column_name='owner_id'" | tr -d '[:space:]')
  [ "$OWNER_TYPE" = "text" ] || die "storage.objects.owner_id 类型是 ${OWNER_TYPE:-不存在}，期望 text；核对 storage-api 版本"
  echo "  owner_id 列类型 text，RLS 判据可用"

  step "等待 Silo 与 CDN 就绪"
  for svc in silo cdn; do
    printf '  %-10s' "$svc"
    ok=0
    for _ in $(seq 1 90); do
      cid=$(docker compose "${FILES[@]}" ps -q "$svc" 2>/dev/null | head -1)
      if [ -z "$cid" ]; then printf '.'; sleep 2; continue; fi
      st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo none)
      case "$st" in
        healthy|running) echo " $st"; ok=1; break ;;
        *) printf '.' ;;
      esac
      sleep 2
    done
    [ "$ok" = "1" ] || die " $svc 在 180 秒内未就绪，查看: docker logs $cid --tail 80"
  done
fi

if [ "$WITH_LOGS" = "true" ]; then
  step "等待日志服务就绪"
  for svc in analytics vector; do
    printf '  %-10s' "$svc"
    ok=0
    for _ in $(seq 1 120); do
      cid=$(docker compose "${FILES[@]}" ps -q "$svc" 2>/dev/null | head -1)
      if [ -z "$cid" ]; then printf '.'; sleep 2; continue; fi
      st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo none)
      case "$st" in
        healthy|running) echo " $st"; ok=1; break ;;
        *) printf '.' ;;
      esac
      sleep 2
    done
    [ "$ok" = "1" ] || die " $svc 在 240 秒内未就绪，查看: docker logs $cid --tail 80"
  done
fi

if [ "$WITH_STUDIO_PUBLIC" = "true" ]; then
  step "等待 Studio 独立端口就绪"
  printf '  %-10s' "studio-pub"
  ok=0
  for _ in $(seq 1 90); do
    cid=$(docker compose "${FILES[@]}" ps -q studio-public 2>/dev/null | head -1)
    if [ -z "$cid" ]; then printf '.'; sleep 2; continue; fi
    st=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo none)
    case "$st" in
      healthy|running) echo " $st"; ok=1; break ;;
      *) printf '.' ;;
    esac
    sleep 2
  done
  [ "$ok" = "1" ] || die " studio-public 在 180 秒内未就绪，查看: docker logs $cid --tail 80"
fi

if [ "$WITH_MCP" = "true" ]; then
  step "7/7 等待 MCP 就绪"
  printf '  %-10s' "mcp"
  ok=0
  for _ in $(seq 1 90); do
    if command -v curl >/dev/null 2>&1; then
      curl -fsS --max-time 2 http://127.0.0.1:5001/health >/dev/null 2>&1 && { echo " healthy"; ok=1; break; }
    else
      timeout 1 bash -c '</dev/tcp/127.0.0.1/5001' 2>/dev/null && { echo " running"; ok=1; break; }
    fi
    printf '.'; sleep 2
  done
  [ "$ok" = "1" ] || die " mcp 在 180 秒内未就绪，查看: docker logs supabase-mcp --tail 80"
fi

step "完成"
KC_URL="$(env_get KC_SCHEME)://${KC_HOST}"
cat <<EOF

  Supabase API   http://localhost:8000
  Studio         http://localhost:8000  (Basic Auth，密码见 .env 的 DASHBOARD_PASSWORD)
  Keycloak       ${KC_URL}
  realm          $(env_get KEYCLOAK_REALM)
EOF
if [ "$WITH_MCP" = "true" ]; then
  cat <<EOF
  MCP            http://localhost:5001/mcp  (Streamable HTTP)
EOF
fi
cat <<EOF

  端到端验证:
    ./scripts/verify.sh ${MODE}
EOF
if [ "$WITH_SILO" = "true" ]; then
  CDN_PORT_OUT=$(env_get CDN_PORT); CDN_PORT_OUT="${CDN_PORT_OUT:-8100}"
  cat <<EOF

  Storage S3   http://localhost:${CDN_PORT_OUT}   (CDN，只缓存 public bucket)
  Silo Console http://localhost:19001            (账号见 .env 的 SILO_ROOT_USER)
  Storage 专项 ./scripts/verify-storage.sh b
EOF
fi
if [ "$WITH_STUDIO_PUBLIC" = "true" ]; then
  STUDIO_PORT_OUT=$(env_get STUDIO_PORT); STUDIO_PORT_OUT="${STUDIO_PORT_OUT:-3001}"
  cat <<EOF

  Studio 独立   http://localhost:${STUDIO_PORT_OUT}  (Basic Auth，密码见 .env)
  Studio 专项   ./scripts/verify-studio.sh
EOF
fi
if [ "$WITH_LOGS" = "true" ]; then
  cat <<EOF

  Logs Explorer  Studio 左侧 Logs 菜单（Logflare + Vector 已启用）
  Logs 专项      ./scripts/verify-logs.sh
EOF
fi
cat <<EOF

  查看日志:
    docker compose ${FILES[*]} logs -f rest
EOF
