#!/usr/bin/env bash
# ============================================================================
# run_all_tests.sh — ST 编排 (回归测试总入口, POSIX 等价物)
#
# 目的: 编排 UT → IT → ST 三层, 形成完整回归测试 (POSIX 等价 run_all_tests.ps1)。
#
# 用法:
#   bash tests/scripts/run_all_tests.sh
#   bash tests/scripts/run_all_tests.sh --skip-it
#   bash tests/scripts/run_all_tests.sh --skip-st
#   bash tests/scripts/run_all_tests.sh --skip-build --keep-db
#
# 返回: 0 = 全部通过; 非 0 = 任一层失败
# 范围: Git Bash / WSL / macOS / Linux
# 作者: Mavis 接手 agent per DEC-008 (2026-09-20)
# ============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LOGS_DIR="${REPO_ROOT}/tests/logs"
REPORTS_DIR="${REPO_ROOT}/tests/reports"
DATABASE_URL="${IM_TEST_DATABASE_URL:-postgres://leo19@127.0.0.1:5544/postgres}"

SKIP_UT="0"; SKIP_IT="0"; SKIP_ST="0"
SKIP_BUILD="0"; KEEP_DB="0"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-ut)     SKIP_UT="1"; shift ;;
        --skip-it)     SKIP_IT="1"; shift ;;
        --skip-st)     SKIP_ST="1"; shift ;;
        --skip-build)  SKIP_BUILD="1"; shift ;;
        --keep-db)     KEEP_DB="1"; shift ;;
        --database-url) DATABASE_URL="$2"; shift 2 ;;
        -h|--help)
            grep -E '^# 用途|^# 用法' "${BASH_SOURCE[0]}" | head -10
            exit 0
            ;;
        *) echo "unknown arg: $1" >&2; exit 64 ;;
    esac
done

mkdir -p "$LOGS_DIR" "$REPORTS_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
MASTER_LOG="${LOGS_DIR}/regression-${STAMP}.log"
REPORT_MD="${REPORTS_DIR}/regression-${STAMP}.md"
REPORT_JSON="${REPORTS_DIR}/regression-${STAMP}.json"

log() { printf '[%s] %s\n' "$(date -Iseconds)" "$*" | tee -a "$MASTER_LOG" >&2 ; }

log "=== run_all_tests (regression orchestrator) START ==="
log "  repo       = $REPO_ROOT"
log "  db         = $DATABASE_URL"
log "  skip_flags = ut=$SKIP_UT it=$SKIP_IT st=$SKIP_ST build=$SKIP_BUILD"

# results store: layer|status|duration_s|log_path
RESULTS=()
UT_STATUS=""; IT_STATUS=""; ST_STATUS=""
UT_EXIT=0;    IT_EXIT=0;    ST_EXIT=0
UT_DUR=0;     IT_DUR=0;     ST_DUR=0

# --- Layer 1: UT ---
if [[ "$SKIP_UT" != "1" ]]; then
    log ""
    log "=========================================="
    log " Layer 1 / 3 : UT  (Unit Tests)"
    log "=========================================="
    UT_START=$(date +%s)
    UT_ARGS=()
    [[ "$SKIP_BUILD" == "1" ]] && UT_ARGS+=("--skip-build")
    set +e
    bash "${REPO_ROOT}/tests/scripts/run_ut.sh" "${UT_ARGS[@]}"
    UT_EXIT=$?
    set -e
    UT_DUR=$(( $(date +%s) - UT_START ))
    UT_STATUS=$([[ $UT_EXIT -eq 0 ]] && echo PASS || echo FAIL)
    UT_LOG=$(ls -t "${LOGS_DIR}"/ut-summary-*.txt 2>/dev/null | head -1 || echo "")
    RESULTS+=("UT|${UT_STATUS}|${UT_EXIT}|${UT_DUR}|${UT_LOG}")
    [[ $UT_EXIT -ne 0 ]] && log "[UT] FAILED exit=$UT_EXIT"
else
    log "[Layer 1] UT -- SKIPPED"
fi

# --- Layer 2: IT ---
if [[ "$SKIP_IT" != "1" ]]; then
    log ""
    log "=========================================="
    log " Layer 2 / 3 : IT  (Integration Tests)"
    log "=========================================="
    IT_START=$(date +%s)
    IT_ARGS=()
    [[ "$SKIP_BUILD" == "1" ]] && IT_ARGS+=("--skip-build")
    [[ "$KEEP_DB" == "1" ]]    && IT_ARGS+=("--keep-db")
    set +e
    export IM_TEST_DATABASE_URL="$DATABASE_URL"
    bash "${REPO_ROOT}/tests/scripts/run_it.sh" "${IT_ARGS[@]}"
    IT_EXIT=$?
    set -e
    IT_DUR=$(( $(date +%s) - IT_START ))
    IT_STATUS=$([[ $IT_EXIT -eq 0 ]] && echo PASS || echo FAIL)
    IT_LOG=$(ls -t "${LOGS_DIR}"/it-summary-*.txt 2>/dev/null | head -1 || echo "")
    RESULTS+=("IT|${IT_STATUS}|${IT_EXIT}|${IT_DUR}|${IT_LOG}")
    [[ $IT_EXIT -ne 0 ]] && log "[IT] FAILED exit=$IT_EXIT"
else
    log "[Layer 2] IT -- SKIPPED"
fi

# --- Layer 3: ST ---
if [[ "$SKIP_ST" != "1" ]]; then
    log ""
    log "=========================================="
    log " Layer 3 / 3 : ST  (System Test — gateway smoke)"
    log "=========================================="
    ST_START=$(date +%s)
    ST_LOG="${LOGS_DIR}/st-${STAMP}.log"

    GW_BIN=""
    # `.exe` 变体是**必须**的: 在 Windows 上(Git Bash / WSL 跑本脚本)cargo 产出
    # 的是 `im-gateway.exe`, 而 `[[ -x ".../im-gateway" ]]` 对不存在的文件恒为
    # 假 —— 于是 `GW_BIN` 永远是空, ST 层**恒**被判 INCONCLUSIVE, 一次都没真跑过。
    # (纯 Linux 上没有 `.exe`, 故两个变体都留着, 不影响原有行为。)
    for cand in \
        "${REPO_ROOT}/target/release/im-gateway" \
        "${REPO_ROOT}/target/release/im-gateway.exe" \
        "${REPO_ROOT}/target/debug/im-gateway" \
        "${REPO_ROOT}/target/debug/im-gateway.exe" \
        "/e/DevCache/cargo/target/im1.0/debug/im-gateway" \
        "/e/DevCache/cargo/target/im1.0/debug/im-gateway.exe" \
        "/e/DevCache/cargo/target/im1.0/release/im-gateway" \
        "/e/DevCache/cargo/target/im1.0/release/im-gateway.exe" ; do
        if [[ -x "$cand" ]]; then GW_BIN="$cand"; fi
    done

    if [[ -z "$GW_BIN" ]]; then
        log "[ST] im-gateway binary not found."
        log "[ST] Build first:  cargo build -p im-gateway"
        log "[ST] Skipping smoke — Layer 3 INCONCLUSIVE"
        ST_STATUS="INCONCLUSIVE"
        RESULTS+=("ST|${ST_STATUS}|0|0|${ST_LOG}")
    else
        log "[ST] im-gateway binary = $GW_BIN"
        # 这些变量名就是 im-gateway 的**全部**配置来源
        # (`crates/im-common/src/config.rs::AppConfig::load_from_paths` 把每个
        # `IM_` 前缀变量小写成 TOML 键再 `extract::<AppConfig>()`)。
        #
        # 2026-10-21 修复: 此前这里设的是 `IM_GATEWAY__HTTP__BIND` /
        # `IM_GATEWAY__DB__DSN` / `IM_GATEWAY__AUTH__JWT_SECRET` 一类**从未存在过**
        # 的名字。它们会被静默丢弃(serde 无 `deny_unknown_fields`), 而 4 个必填
        # 字段(`postgres_url` / `jwt_signing_keys` / `refresh_pepper` /
        # `event_publisher`)一个都填不上 -> 网关 `exit(78)` -> ST 永远 FAIL。
        # 契约来源: `83ec871` (D-1 AppConfig::load()); 本脚本写成于 `a612adb`
        # (2026-08-31), **比契约早**, 此后从未跟进。
        # 用本脚本自己的 `$DATABASE_URL`(第 23 行), 与 IT 层**同一个库**。
        # 此前这里硬编码 `postgres://postgres@127.0.0.1:5555/im1dev` —— 与 IT 层
        # 用的库不是同一个, 于是 ST 层在对着一个不存在的库起网关。
        # JWT 密钥: 与 `start_im_gateway_mock.ps1` 侧**语义对齐**(此前 .sh 侧
        # 两处都缺, 属同一类缺陷只修了一半):
        #   ① **读 `IM_TEST_JWT_SECRET`** —— 此前 .sh 侧把这个变量**完全忽略**,
        #      用户在 .sh 路径下设了它, 却静默不生效(与本仓反复修掉的
        #      「看起来配好了」的静默失效同型);
        #   ② **转义 `\` 与 `"`** —— 密钥里出现任一者, 拼出来的就不是合法 JSON,
        #      `config.rs::env_value_to_toml` 的 JSON 透传分支会解析失败 ->
        #      `AppConfig::load()` 失败 -> 网关 exit(78) -> ST 层 FAIL。
        #      bash 的参数展开替换是**从左到右**的, 故先 `\` 后 `"`。
        #
        # 注: `IM_REFRESH_PEPPER` / `IM_POSTGRES_URL` 是**普通字符串**, 不需要
        # shell 侧转义 —— `config.rs::env_value_to_toml` 走的是 TOML basic string
        # 分支, 由 Rust 侧负责转义 `\` 与 `"`。只有**以 `[` / `{` 开头**的值
        # (即 `IM_JWT_SIGNING_KEYS` 这种 JSON) 才必须在拼之前先转义成合法 JSON。
        jwt_secret="${IM_TEST_JWT_SECRET:-test-only-do-not-use-in-prod}"
        jwt_secret_escaped=${jwt_secret//\\/\\\\}
        jwt_secret_escaped=${jwt_secret_escaped//\"/\\\"}
        refresh_pepper="${IM_TEST_REFRESH_PEPPER:-test-only-do-not-use-in-prod}"
        IM_HTTP_PORT=18080 \
        IM_POSTGRES_URL="$DATABASE_URL" \
        IM_JWT_SIGNING_KEYS='[{"kid":"v1","key":"'"$jwt_secret_escaped"'","active":true}]' \
        IM_REFRESH_PEPPER="$refresh_pepper" \
        IM_EVENT_PUBLISHER='{"kind":"stub","nats_url":""}' \
        RUST_LOG="info,im_gateway=debug,sqlx=warn" \
        "$GW_BIN" >> "$ST_LOG" 2>&1 &
        GW_PID=$!
        # wait for /healthz, then probe /readyz as well
        ST_EXIT=1
        for i in {1..30}; do
            sleep 0.5
            if curl -fsS "http://127.0.0.1:18080/healthz" >/dev/null 2>&1; then
                log "  healthz OK"
                ST_EXIT=0
                break
            fi
            if ! kill -0 "$GW_PID" 2>/dev/null; then
                log "  im-gateway exited prematurely"
                break
            fi
        done
        # /readyz —— 它**真的去探 PG**(`health.rs`: liveness 刻意不碰任何依赖,
        # 只有 readiness 才探), 所以它才是「网关确实连上了本层用的那个库」的证据。
        # 只探 /healthz 的话, 一个连不上库的网关照样「活着」, ST 层会报 PASS 而
        # 什么也没证明 —— 2026-10-21 起两侧都探(与 `run_all_tests.ps1` 对齐)。
        #
        # `kind=stub` 时事件发布器**不**阻断 readiness
        # (`PublisherReadiness::StubByConfiguration` 的 `is_ready()` 恒 true),
        # 但 `checks.nats` 会报 `ok_stub_events_not_delivered` —— 不撒谎报 ok,
        # 也不滥罚 503。
        if [[ $ST_EXIT -eq 0 ]]; then
            if READY_BODY=$(curl -fsS "http://127.0.0.1:18080/readyz" 2>&1); then
                log "  readyz OK: $READY_BODY"
            else
                log "  readyz FAILED: $READY_BODY"
                ST_EXIT=1
            fi
        fi
        # stop
        kill "$GW_PID" 2>/dev/null || true
        wait "$GW_PID" 2>/dev/null || true
        ST_STATUS=$([[ $ST_EXIT -eq 0 ]] && echo PASS || echo FAIL)
        ST_DUR=$(( $(date +%s) - ST_START ))
        RESULTS+=("ST|${ST_STATUS}|${ST_EXIT}|${ST_DUR}|${ST_LOG}")
    fi
else
    log "[Layer 3] ST -- SKIPPED"
fi

# --- summary ---
log ""
log "=========================================="
log " Regression summary"
log "=========================================="
OVERALL="PASS"
for r in "${RESULTS[@]}"; do
    IFS='|' read -r LAYER STATUS EXIT DUR LOGPATH <<< "$r"
    log "  ${LAYER}  ${STATUS}  exit=${EXIT}  duration=${DUR}s"
    [[ "$STATUS" == "FAIL" ]] && OVERALL="FAIL"
done

# write markdown
{
    echo "# IM1.0 回归测试报告"
    echo ""
    echo "- **stamp**: ${STAMP}"
    echo "- **repo**: ${REPO_ROOT}"
    echo "- **db**: ${DATABASE_URL}"
    echo "- **skip**: ut=${SKIP_UT} it=${SKIP_IT} st=${SKIP_ST} build=${SKIP_BUILD} keep_db=${KEEP_DB}"
    echo "- **master_log**: ${MASTER_LOG}"
    echo ""
    echo "## 结果汇总"
    echo ""
    echo "| Layer | Status | Exit | Duration(s) | Log |"
    echo "|---|---|---|---|---|"
    for r in "${RESULTS[@]}"; do
        IFS='|' read -r LAYER STATUS EXIT DUR LOGPATH <<< "$r"
        RELLOG="${LOGPATH#${REPO_ROOT}/}"
        echo "| ${LAYER} | ${STATUS} | ${EXIT} | ${DUR} | \`${RELLOG}\` |"
    done
    echo ""
    echo "**整体**: $([[ "$OVERALL" == "PASS" ]] && echo "✅ PASS" || echo "❌ FAIL")"
} > "$REPORT_MD"

# write json (no jq dep — build manually)
{
    echo "{"
    echo "  \"stamp\": \"${STAMP}\","
    echo "  \"repo\": \"${REPO_ROOT}\","
    echo "  \"db\": \"${DATABASE_URL}\","
    echo "  \"skip_ut\": ${SKIP_UT},"
    echo "  \"skip_it\": ${SKIP_IT},"
    echo "  \"skip_st\": ${SKIP_ST},"
    echo "  \"skip_build\": ${SKIP_BUILD},"
    echo "  \"keep_db\": ${KEEP_DB},"
    echo "  \"overall\": \"${OVERALL}\","
    echo "  \"layers\": ["
    FIRST=1
    for r in "${RESULTS[@]}"; do
        IFS='|' read -r LAYER STATUS EXIT DUR LOGPATH <<< "$r"
        [[ $FIRST -eq 1 ]] || echo ","
        FIRST=0
        printf '    {"layer":"%s","status":"%s","exit":%s,"duration_s":%s,"log":"%s"}' \
            "$LAYER" "$STATUS" "$EXIT" "$DUR" "$LOGPATH"
    done
    echo ""
    echo "  ]"
    echo "}"
} > "$REPORT_JSON"

log "  report (md)   = ${REPORT_MD}"
log "  report (json) = ${REPORT_JSON}"
log "=== run_all_tests END ==="

[[ "$OVERALL" == "FAIL" ]] && exit 1
exit 0