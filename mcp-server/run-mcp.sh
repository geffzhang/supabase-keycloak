#!/usr/bin/env bash
# 本地直跑 MCP server（不走 docker），自动读取仓库根目录的 .env。
#
#   ./mcp-server/run-mcp.sh
#
# 密钥只从 .env 读进进程环境变量，不回显、不落盘到别处。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# 仓库根目录（.env 所在处），可用 SUPABASE_REPO 覆盖
SUPABASE_REPO="${SUPABASE_REPO:-$(cd "$HERE/.." && pwd)}"

[ -f "$SUPABASE_REPO/.env" ] || { echo "找不到 $SUPABASE_REPO/.env" >&2; exit 1; }

# 只取需要的两个键，别把整份 .env 灌进环境
while IFS='=' read -r k v; do
  case "$k" in
    ANON_KEY|SERVICE_ROLE_KEY) export "$k=$v" ;;
  esac
done < "$SUPABASE_REPO/.env"

[ -n "${ANON_KEY:-}" ] || { echo ".env 里没有 ANON_KEY" >&2; exit 1; }

export Supabase__Url="${SUPABASE_URL:-http://localhost:8000}"
export Supabase__AnonKey="$ANON_KEY"
export Supabase__ServiceRoleKey="${SERVICE_ROLE_KEY:-}"

export Keycloak__Issuer="${KEYCLOAK_ISSUER:-http://localhost:8081/realms/supabase}"
export Keycloak__MetadataAddress="${KEYCLOAK_METADATA_ADDRESS:-http://localhost:8081/realms/supabase}"
export Keycloak__RequireHttpsMetadata=false

# 自动取 token：解决 accessTokenLifespan=300s、MCP 客户端静态 header 必然过期的问题
export Keycloak__AutoToken="${KEYCLOAK_AUTO_TOKEN:-true}"
export Keycloak__ClientId="${KEYCLOAK_AUTO_CLIENT_ID:-supabase-verify}"
export Keycloak__ClientSecret="${KEYCLOAK_AUTO_CLIENT_SECRET:-}"
export Keycloak__Username="${KEYCLOAK_AUTO_USERNAME:-demo}"
export Keycloak__Password="${KEYCLOAK_AUTO_PASSWORD:-demo-password-change-me}"

export ASPNETCORE_URLS="${ASPNETCORE_URLS:-http://127.0.0.1:5001}"

echo "MCP 端点: ${ASPNETCORE_URLS}/mcp  (AutoToken=${Keycloak__AutoToken})"
# 切到 mcp-server 目录：global.json（仓库根）靠 CWD 向上查找才能命中，
# 这样无论从哪儿调用都用同一套 .NET 10 SDK，不会被本机更高版本的 SDK 接管。
cd "$HERE"
exec dotnet run -c Release --project "$HERE/SupabaseMcpServer.csproj"
