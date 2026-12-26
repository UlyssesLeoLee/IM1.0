#!/usr/bin/env bash
# C-13/C-14 真端到端: 构建真网关 → 迁移 → 种演示 env → 起网关 → 3 条 WS 连接断言。
# 在 git-bash 里跑: bash scripts/e2e-star-demo.sh
# 前置: WSL PG 已起(scripts/restart-pg18-b1-all.sh), cargo 在 PATH。
set -euo pipefail
cd "$(dirname "$0")/.."

export PATH="/e/DevCache/cargo/bin:$PATH"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-E:/DevCache/cargo/target}"
export CARGO_BUILD_JOBS=2
DSN="${IM_POSTGRES_URL:-postgres://leo19@172.28.176.169:5544/postgres}"
export IM_POSTGRES_URL="$DSN"

echo "== build im-gateway + im-migrate =="
cargo build -p im-gateway -p im-migrate

echo "== migrate =="
"$CARGO_TARGET_DIR/debug/im-migrate.exe" --database-url "$DSN"

echo "== seed demo environment (WSL 内 psql) =="
REPO_WIN="$(cygpath -m "$(pwd)")"
REPO_WSL="/mnt/c/${REPO_WIN#C:/}"
wsl -d Ubuntu -- bash "$REPO_WSL/scripts/seed-demo-env.sh" "postgres://leo19@127.0.0.1:5544/postgres"

echo "== start gateway =="
export IM_JWT_SIGNING_KEYS='[{"kid":"e2e-v1","key":"e2e-signing-key-0123456789abcdef0123456789abcdef","active":true}]'
export IM_REFRESH_PEPPER='e2e-refresh-pepper'
export IM_EVENT_PUBLISHER='{"kind":"stub","nats_url":""}'
export IM_HTTP_PORT="${IM_HTTP_PORT:-8080}"
GW_LOG="${TMPDIR:-.}/e2e-gateway.log"
"$CARGO_TARGET_DIR/debug/im-gateway.exe" > "$GW_LOG" 2>&1 &
GW_PID=$!
trap 'kill "$GW_PID" 2>/dev/null || true' EXIT

for i in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:$IM_HTTP_PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 1
done
curl -sf "http://127.0.0.1:$IM_HTTP_PORT/healthz" >/dev/null || { echo "gateway 未就绪, 日志: $GW_LOG"; tail -20 "$GW_LOG"; exit 1; }

echo "== e2e assertions =="
node frontend/scripts/e2e-star.mjs
