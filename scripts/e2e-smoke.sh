#!/usr/bin/env bash
# ============================================================================
# e2e-smoke.sh — E-3 (ULYS-376) 端到端冒烟:把 C 系列已合入能力串成一条链。
#
# 链路:两个用户注册(guest)→ 建 DM → 双端 WS auth → A 发消息 B 收
#       message_new → B 回复 A 收 message_new → 星标/取消星标双端同步
#       → A 编辑 B 收 message_edited → B 撤回 A 收 message_recalled。
#
# 用法(Git Bash / WSL / macOS / Linux;不要用在 PowerShell):
#   bash scripts/e2e-smoke.sh                          # 打本机 18080
#   bash scripts/e2e-smoke.sh --base-url http://127.0.0.1:18080
#   bash scripts/e2e-smoke.sh --setup-db --database-url postgres://leo19@127.0.0.1:5544/im_e3_smoke
#   bash scripts/e2e-smoke.sh --require-star-ws        # 星标 WS 推送缺失记 FAIL 而非 SKIP
#
# 参数化(切换 K3s 只改 --base-url / --env-id,不改脚本):
#   --base-url URL      REST 基址,默认 http://127.0.0.1:18080;WS 自动推导 /v1/ws
#   --env-id UUID       环境 id,默认 7c9e6679-7425-40de-944b-e07fc1f90ae7
#                       (与 tests/data/sql/tenant_fixture.sql 一致)
#   --database-url DSN  配合 --setup-db:psql 连接串(库须已存在)
#   --setup-db          重建 public schema 后按序应用 migrations Up 段 + tenant_fixture.sql
#                       (面向专用冒烟库,可重复跑;会清空该库 public schema)
#   --require-star-ws   星标 WS 推送探针超时记 FAIL(默认记 SKIP+GAP,见下)
#
# 前置(脚本不自动安装):curl、jq、Node ≥ 22(内置 WebSocket,零 npm 依赖)、
#   运行中的 im-gateway;--setup-db 另需 psql。
#
# 已知缺口(2026-12 dev 现状,探针会如实报告而不是假绿):
#   1. 星标变更目前只有 REST;后端不广播 conversation_star_changed WS 帧
#      (前端 controller.ts 已留 handler,等 C-13 WS 接线)。默认探针超时记
#      SKIP+GAP;双端同步改经 REST 验证(同一用户两个 device token 的星标列表)。
#   2. NATS 事件链(D-3)未合入 dev:本冒烟验证的是网关内 WS 投递(WsHub
#      直发,不依赖 NATS)。跨进程事件流验证待 D-3 合入后另行扩展。
#
# 退出码:0=全部通过(SKIP 不算失败);1=任一步失败(输出含步骤名+请求/帧
#   摘要,可定位);64=参数/前置错误。
# ============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

BASE_URL="http://127.0.0.1:18080"
ENV_ID="7c9e6679-7425-40de-944b-e07fc1f90ae7"
DATABASE_URL=""
SETUP_DB=0
REQUIRE_STAR_WS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-url)        BASE_URL="${2%/}"; shift 2 ;;
    --env-id)          ENV_ID="$2"; shift 2 ;;
    --database-url)    DATABASE_URL="$2"; shift 2 ;;
    --setup-db)        SETUP_DB=1; shift ;;
    --require-star-ws) REQUIRE_STAR_WS=1; shift ;;
    -h|--help)         grep -E '^# (用法|参数|前置|退出码)' "$0" | head -20; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

WS_URL="${BASE_URL/#http:/ws:}"
WS_URL="${WS_URL/#https:/wss:}/v1/ws"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG_DIR="tests/logs/e3-smoke-${STAMP}"
mkdir -p "$LOG_DIR"

FAILURES=0
RESULTS=()

pass() { RESULTS+=("PASS  $1"); echo "[smoke] PASS  $1"; }
fail() { RESULTS+=("FAIL  $1"); echo "[smoke] FAIL  $1" >&2; FAILURES=$((FAILURES+1)); }
skip() { RESULTS+=("SKIP  $1"); echo "[smoke] SKIP  $1"; }
uuid() { node -e 'console.log(crypto.randomUUID())'; }

# rest METHOD PATH TOKEN BODY -> HTTP_CODE / RESP(文件 $LOG_DIR/resp.json)
# 每步打印请求与响应摘要;失败时调用方负责打印 RESP 全文。
rest() {
  local method="$1" path="$2" token="${3:-}" body="${4:-}"
  local args=(-sS --max-time 20 -o "$LOG_DIR/resp.json" -w '%{http_code}' -X "$method" "$BASE_URL$path")
  [[ -n "$token" ]] && args+=(-H "Authorization: Bearer $token")
  if [[ -n "$body" ]]; then
    args+=(-H 'Content-Type: application/json' -d "$body")
  fi
  HTTP_CODE="$(curl "${args[@]}")" || HTTP_CODE="000"
  RESP="$(cat "$LOG_DIR/resp.json" 2>/dev/null || true)"
  echo "[smoke] $method $path → HTTP $HTTP_CODE $(echo "$RESP" | head -c 200)"
}

dump_resp() { echo "[smoke]   response: $(head -c 600 "$LOG_DIR/resp.json" 2>/dev/null)"; }

echo "[smoke] E-3 end-to-end smoke @ $BASE_URL (env=$ENV_ID)"
echo "[smoke] logs: $LOG_DIR"

# ---- 0. 前置检查 -----------------------------------------------------------
for tool in curl jq node; do
  command -v "$tool" >/dev/null 2>&1 || { echo "[smoke] missing prerequisite: $tool" >&2; exit 64; }
done
NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
if [[ "$NODE_MAJOR" -lt 22 ]]; then
  echo "[smoke] Node >= 22 required (built-in WebSocket); got $(node --version)" >&2; exit 64
fi

rest GET /healthz
if [[ "$HTTP_CODE" != "200" ]]; then
  echo "[smoke] gateway not reachable at $BASE_URL/healthz — start it first" >&2
  dump_resp; exit 64
fi
pass "preflight: /healthz 200"

# ---- 1. 可选:建库 schema + 环境种子 ----------------------------------------
# --setup-db 面向专用冒烟库:先重建 public schema(可重复跑),再按序应用
# migrations 的 Up 段(跳过 `-- +migrate Down` 之后的回滚段,否则 0009 等
# 文件会把刚建的 conversation_stars 又删掉)+ tenant fixture。
if [[ "$SETUP_DB" == "1" ]]; then
  if [[ -z "$DATABASE_URL" ]] || ! command -v psql >/dev/null 2>&1; then
    echo "[smoke] --setup-db needs --database-url and psql on PATH" >&2; exit 64
  fi
  if ! psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q \
      -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;" >"$LOG_DIR/migrate.log" 2>&1; then
    echo "[smoke] schema reset failed" >&2; tail -5 "$LOG_DIR/migrate.log" >&2; exit 1
  fi
  for mig in $(ls migrations/*.sql | sort); do
    if ! sed '/^-- +migrate Down/,$d' "$mig" \
        | psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q >>"$LOG_DIR/migrate.log" 2>&1; then
      echo "[smoke] migration failed: $mig" >&2; tail -5 "$LOG_DIR/migrate.log" >&2; exit 1
    fi
  done
  if ! psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -f tests/data/sql/tenant_fixture.sql >>"$LOG_DIR/migrate.log" 2>&1; then
    echo "[smoke] tenant fixture failed" >&2; tail -5 "$LOG_DIR/migrate.log" >&2; exit 1
  fi
  pass "setup-db: migrations + tenant fixture applied"
fi

# ---- 2. 两个用户注册/登录(guest)-------------------------------------------
rest POST /v1/auth/guest "" "{\"environment_id\":\"$ENV_ID\"}"
if [[ "$HTTP_CODE" != "200" ]]; then
  fail "user A guest register (HTTP $HTTP_CODE; env 不存在?先 --setup-db 或换 --env-id)"; dump_resp
else
  TOKEN_A="$(echo "$RESP" | jq -r .access_token)"
  REFRESH_A="$(echo "$RESP" | jq -r .refresh_token)"
  USER_A="$(echo "$RESP" | jq -r .user_id)"
  pass "user A registered: $USER_A"
fi
rest POST /v1/auth/guest "" "{\"environment_id\":\"$ENV_ID\"}"
if [[ "$HTTP_CODE" != "200" ]]; then
  fail "user B guest register (HTTP $HTTP_CODE)"; dump_resp
else
  TOKEN_B="$(echo "$RESP" | jq -r .access_token)"
  USER_B="$(echo "$RESP" | jq -r .user_id)"
  pass "user B registered: $USER_B"
fi
[[ "$FAILURES" -gt 0 ]] && { echo "[smoke] abort: registration failed"; exit 1; }

# ---- 3. A 建 DM -------------------------------------------------------------
rest POST /v1/conversations "$TOKEN_A" "{\"kind\":\"dm\",\"member_user_ids\":[\"$USER_B\"]}"
if [[ "$HTTP_CODE" != "201" ]]; then
  fail "create DM (HTTP $HTTP_CODE)"; dump_resp; exit 1
fi
CONV="$(echo "$RESP" | jq -r .id)"
rest GET "/v1/conversations/$CONV/members" "$TOKEN_A"
MEMBERS_OK="$(echo "$RESP" | jq --arg a "$USER_A" --arg b "$USER_B" '[.members[].user_id] | (index($a)!=null and index($b)!=null)')"
if [[ "$MEMBERS_OK" == "true" ]]; then
  pass "DM created: $CONV (A/B 均为成员)"
else
  fail "DM membership incomplete"; dump_resp; exit 1
fi

# ---- 4. WS 消息链:auth / message_new×2 / message_edited / message_recalled --
# 注意:WS 成员索引在 auth 时从 PG 加载,故必须先建 DM 再连 WS。
echo "[smoke] --- WS phase (node helper) ---"
if node scripts/e2e-smoke-ws.mjs "$WS_URL" "$TOKEN_A" "$TOKEN_B" "$CONV" "$USER_A" "$USER_B" \
    2>&1 | tee "$LOG_DIR/ws-messages.log"; then
  pass "WS chain: auth_ok / A→B message_new / B→A message_new / message_edited / message_recalled"
else
  fail "WS chain (详见 $LOG_DIR/ws-messages.log 的 [ws][FAIL] step=…)"
fi

# ---- 5. 星标/取消星标:双端 REST 同步 + 用户隔离 ------------------------------
# 同一用户的第二个 device:用 A 的 refresh_token 换第二套 token(真实双端)。
rest POST /v1/auth/refresh "" "{\"refresh_token\":\"$REFRESH_A\"}"
if [[ "$HTTP_CODE" != "200" ]]; then
  fail "device2 token refresh (HTTP $HTTP_CODE)"; dump_resp
else
  TOKEN_A2="$(echo "$RESP" | jq -r .access_token)"
  pass "device2 token for user A (refresh)"
fi

star_list_contains() { # TOKEN -> "true"/"false"
  rest GET "/v1/conversations?starred=true&limit=50" "$1" >/dev/null
  if [[ "$HTTP_CODE" != "200" ]]; then echo "error"; return; fi
  echo "$RESP" | jq --arg c "$CONV" '[.conversations[].id] | index($c) != null'
}

rest POST "/v1/conversations/$CONV/star" "$TOKEN_A"
if [[ "$HTTP_CODE" == "200" && "$(echo "$RESP" | jq -r .starred)" == "true" ]]; then
  pass "star: A POST star → starred=true"
else
  fail "star POST (HTTP $HTTP_CODE)"; dump_resp
fi
D1="$(star_list_contains "$TOKEN_A")"
D2="$(star_list_contains "${TOKEN_A2:-$TOKEN_A}")"
OTHER="$(star_list_contains "$TOKEN_B")"
if [[ "$D1" == "true" && "$D2" == "true" ]]; then
  pass "star 双端同步(REST):device1/device2 星标列表均含 $CONV"
else
  fail "star 双端同步(REST):device1=$D1 device2=$D2"
fi
if [[ "$OTHER" == "false" ]]; then
  pass "star 用户隔离:B 的星标列表不含该会话"
else
  fail "star 用户隔离:B 列表含该会话(或查询出错: $OTHER)"
fi

rest DELETE "/v1/conversations/$CONV/star" "$TOKEN_A"
if [[ "$HTTP_CODE" == "200" && "$(echo "$RESP" | jq -r .starred)" == "false" ]]; then
  pass "unstar: A DELETE star → starred=false"
else
  fail "unstar DELETE (HTTP $HTTP_CODE)"; dump_resp
fi
D1="$(star_list_contains "$TOKEN_A")"
D2="$(star_list_contains "${TOKEN_A2:-$TOKEN_A}")"
if [[ "$D1" == "false" && "$D2" == "false" ]]; then
  pass "unstar 双端同步(REST):两端星标列表均已移除"
else
  fail "unstar 双端同步(REST):device1=$D1 device2=$D2"
fi

# ---- 6. 星标 WS 推送探针(已知缺口,默认 SKIP+GAP)---------------------------
echo "[smoke] --- star WS push probe ---"
node scripts/e2e-smoke-ws.mjs star-ws "$WS_URL" "$TOKEN_A" "$CONV" "$BASE_URL" \
  >"$LOG_DIR/ws-star.log" 2>&1
STAR_RC=$?
cat "$LOG_DIR/ws-star.log"
if [[ "$STAR_RC" == "0" ]]; then
  pass "star WS 推送:双端收到 star/unstar 帧"
elif [[ "$STAR_RC" == "2" ]]; then
  if [[ "$REQUIRE_STAR_WS" == "1" ]]; then
    fail "star WS 推送缺失(--require-star-ws;后端未广播 conversation_star_changed)"
  else
    skip "star WS 推送(GAP:dev 后端未实装星标 WS 帧,仅 REST;见脚本头注 1)"
  fi
else
  fail "star WS 探针异常(rc=$STAR_RC,详见 $LOG_DIR/ws-star.log)"
fi

# ---- 7. 汇总 -----------------------------------------------------------------
echo ""
echo "[smoke] ===== summary ====="
for r in "${RESULTS[@]}"; do echo "[smoke] $r"; done
echo "[smoke] logs: $LOG_DIR"
if [[ "$FAILURES" -gt 0 ]]; then
  echo "[smoke] RESULT: FAIL ($FAILURES 步失败)" >&2
  exit 1
fi
echo "[smoke] RESULT: PASS"
exit 0
