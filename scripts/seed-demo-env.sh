#!/usr/bin/env bash
# 种入前端演示(C-14)所需的 demo environment —— 幂等, 可重复跑。
#
# PG 跑在 WSL Ubuntu 里(scripts/restart-pg18-b1-all.sh), 所以本脚本也在 WSL 内执行:
#   wsl -d Ubuntu -- bash /mnt/c/<repo>/scripts/seed-demo-env.sh [DSN]
# 不传 DSN 时依次取 IM_POSTGRES_URL / 本机默认。
#
# 链: tenants → games → environments(0001 迁移的 FK 链)。
# environment name 受 CHECK 约束, 只能是 production/staging/test —— 演示用 test。
set -euo pipefail

DSN="${1:-${IM_POSTGRES_URL:-postgres://leo19@127.0.0.1:5544/postgres}}"
ENV_ID="${NEXT_PUBLIC_IM_ENVIRONMENT_ID:-11111111-1111-4111-8111-111111111111}"
TENANT_ID="00000000-0000-4000-8000-000000000001"
GAME_ID="00000000-0000-4000-8000-000000000002"

psql "$DSN" -v ON_ERROR_STOP=1 <<SQL
INSERT INTO tenants (id, name)
VALUES ('$TENANT_ID', 'demo-tenant')
ON CONFLICT (id) DO NOTHING;

INSERT INTO games (id, tenant_id, name)
VALUES ('$GAME_ID', '$TENANT_ID', 'demo-game')
ON CONFLICT (id) DO NOTHING;

INSERT INTO environments (id, game_id, name)
VALUES ('$ENV_ID', '$GAME_ID', 'test')
ON CONFLICT (id) DO NOTHING;
SQL

echo "seeded demo environment: $ENV_ID"
