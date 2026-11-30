# PowerShell 版启动脚本（等价于 run-mcp.sh）。
#
#   .\mcp-server\run-mcp.ps1
#
# 密钥只从 .env 读进进程环境变量，不回显、不写盘。
$ErrorActionPreference = 'Stop'

$Here = $PSScriptRoot
# 仓库根目录（.env 所在处），可用 SUPABASE_REPO 覆盖
$Repo = if ($env:SUPABASE_REPO) { $env:SUPABASE_REPO } else { Split-Path $Here -Parent }
$EnvFile = Join-Path $Repo '.env'

if (-not (Test-Path $EnvFile)) { throw "找不到 $EnvFile" }

$envMap = @{}
foreach ($line in Get-Content $EnvFile) {
  if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $envMap[$matches[1]] = $matches[2].Trim() }
}
if (-not $envMap['ANON_KEY']) { throw '.env 里没有 ANON_KEY' }

$env:Supabase__Url               = if ($env:SUPABASE_URL) { $env:SUPABASE_URL } else { 'http://localhost:8000' }
$env:Supabase__AnonKey           = $envMap['ANON_KEY']
$env:Supabase__ServiceRoleKey    = $envMap['SERVICE_ROLE_KEY']
$env:Keycloak__Issuer            = 'http://localhost:8081/realms/supabase'
$env:Keycloak__MetadataAddress   = 'http://localhost:8081/realms/supabase'
$env:Keycloak__RequireHttpsMetadata = 'false'
$env:Keycloak__AutoToken         = 'true'
$env:Keycloak__ClientId          = 'supabase-verify'
$env:Keycloak__Username          = 'demo'
$env:Keycloak__Password          = 'demo-password-change-me'
$env:ASPNETCORE_URLS             = 'http://127.0.0.1:5001'

Write-Host "MCP 端点: $env:ASPNETCORE_URLS/mcp  (AutoToken=on)"
Set-Location $Here
dotnet run -c Release --project (Join-Path $Here 'SupabaseMcpServer.csproj')
