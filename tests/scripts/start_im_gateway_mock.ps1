# ============================================================================
# start_im_gateway_mock.ps1
# Purpose: Start the local im-gateway binary against the per-developer test
#          DB. Used for end-to-end WS / REST / gRPC exercising.
# Scope:   Windows PowerShell 5.1+ / PowerShell 7+
# Does NOT: build the binary, install software, or modify the test DB.
# Author:  Mavis 接手 agent per DEC-008 (2026-08-31)
# ============================================================================

[CmdletBinding()]
param(
    [string]$DbName = "im1test_$($env:USERNAME -replace '[^A-Za-z0-9]','_')",
    [string]$DbUser = "postgres",
    [string]$DbHost = "127.0.0.1",
    [int]   $DbPort = 5555,
    [string]$RepoRoot       = (Resolve-Path (Join-Path $PSScriptRoot ".." "..")).Path,
    [int]   $HttpPort       = 18080,
    # -WsPort / -GrpcPort: **已废弃**, 保留只为不打断既有调用方。
    #
    # 当前构建里 im-gateway 只有**一个** listener —— `crates/im-gateway/src/main.rs`
    # 里唯一的 `.bind(("0.0.0.0", http_port))`。WS 端点挂在**同端口**的 `/v1/ws`
    # (见 main.rs 的 `web::scope("/v1").configure(http::configure)` 与
    # `http/openapi_contract.rs` 的路由表), 且当前构建**没有 gRPC listener**
    # (可复核凭据: 全部 `crates/**/*.rs` 里 `Server::builder` / `.serve(` /
    # `tonic::transport` **0 命中** -> 没有任何 gRPC server 被启动; 且
    # `crates/im-gateway/Cargo.toml` **不直接依赖 tonic**。注: `tonic` 在仓内
    # 确实存在, 但只作为 `crates/im-proto` 的 protobuf **代码生成**依赖
    # (`crates/im-proto/build.rs:6` 的 `tonic_build::configure()`),
    # 不构成运行时 gRPC listener)。
    #
    # 故这两个端口**不会被监听、也不会被传给网关**; 继续对外宣称 18081/19001
    # 只会让 WS/gRPC 探针去连一个不存在的端口。
    [int]   $WsPort         = 18081,
    [int]   $GrpcPort       = 19001,
    # 给了就走 `kind=nats`(真连 JetStream); 不给就走 `kind=stub`(本地默认)。
    # 差别是可观测的: `/readyz` 的 `checks.nats` 在 stub 下是
    # `ok_stub_events_not_delivered`, 在 nats 下是 `ok`。
    [string]$NatsUrl        = "",
    [switch]$WaitForReady
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# 1. Locate the im-gateway binary
# ---------------------------------------------------------------------------
$candidate = @(
    (Join-Path $RepoRoot "target" "release" "im-gateway.exe"),
    (Join-Path $RepoRoot "target" "debug"   "im-gateway.exe")
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $candidate) {
    Write-Warning "im-gateway binary not built yet."
    Write-Warning "Build it first:  cargo build -p im-gateway"
    Write-Warning "This script will START ONCE the binary exists; nothing to do now."
    return
}

Write-Host "[start_im_gateway_mock] using binary: $candidate"

# ---------------------------------------------------------------------------
# 2. Compose environment
# ---------------------------------------------------------------------------
# ## 这组变量名就是 im-gateway 的**全部**配置来源, 不是随手起的
#
# 2026-10-21 实测修复。此前本脚本设的是 `IM_GATEWAY__HTTP__BIND` /
# `IM_GATEWAY__DB__DSN` / `IM_GATEWAY__AUTH__JWT_SECRET` 一类**从未存在过**的
# 变量名, 于是网关**必然启动失败** —— ST 层(healthz 冒烟)从来没跑通过。
#
# 根因(依据是实现代码 + git 历史, 不是测试名或失败现场):
#   - `crates/im-common/src/config.rs::AppConfig::load_from_paths` 把**每一个**
#     以 `IM_` 开头的环境变量小写成 TOML 键(`IM_POSTGRES_URL` -> `postgres_url`),
#     合并进 figment 后 `extract::<AppConfig>()`。
#   - serde 未加 `deny_unknown_fields`(全仓无此属性, 见 gap-ledger §1.17
#     「清单里的环境变量名与 AppConfig 字段名对不上」), 故
#     `IM_GATEWAY__DB__DSN` 这种**不存在的键被静默忽略** —— 不报错、不生效。
#     这正是本仓反复修掉的那类「看起来配好了」的静默失效。
#   - `AppConfig` 有 4 个字段**没有 serde default**:
#     `postgres_url` / `jwt_signing_keys` / `refresh_pepper` / `event_publisher`。
#     上面那组假变量一个都填不上, 于是 figment 抽取失败 ->
#     `crates/im-gateway/src/main.rs` 打印诊断后 `exit(78)`。
#   - 契约何时变的: `83ec871 feat(im-common, im-gateway): D-1 AppConfig::load()
#     + main.rs wire-up`; 本脚本何时写的: `a612adb feat(tests): tests/ 目录`
#     (2026-08-31)。**脚本比契约早**, 此后只被 `7ab38fb`(加 UTF-8 BOM)碰过。
#   - `tests/README.md:194` 自己写着「start_im_gateway_mock.ps1 **未实测启动**」
#     —— 这条缺陷正是那句话的字面兑现。
#
# 端口同理: `main.rs` 只有一个 `.bind(...)`, WS 与 HTTP 同端口(`/v1/ws`),
# 无 gRPC listener。故本脚本只配 `IM_HTTP_PORT`, 并把真实端点打出来。
$env:IM_HTTP_PORT    = "$HttpPort"
$env:IM_POSTGRES_URL = "postgres://$DbUser@${DbHost}:${DbPort}/$DbName"

# JWT: HS256 对称签名(`crates/im-core/src/identity/token.rs` 里
# `EncodingKey::from_secret(key.key.expose_secret().as_bytes())`), 故密钥是
# **原始字节**, 不需要 hex 解码。
#
# 转义一次: 密钥里若出现 `"` / `\`, 直接拼进 JSON 会把 `IM_JWT_SIGNING_KEYS`
# 写成非法 JSON —— 后果不是「签名校验失败」, 而是**配置加载失败**(网关 exit 78),
# 报错还指不到真正原因(`config.rs` 刻意不打印 figment 的详细诊断, 因为它会
# 回显密钥原文)。
$jwtSecret = if ($env:IM_TEST_JWT_SECRET) { $env:IM_TEST_JWT_SECRET } else { "test-only-do-not-use-in-prod" }
$jwtSecretJson = $jwtSecret -replace '\\', '\\\\' -replace '"', '\"'
$env:IM_JWT_SIGNING_KEYS = '[{"kid":"v1","key":"' + $jwtSecretJson + '","active":true}]'

$env:IM_REFRESH_PEPPER = if ($env:IM_TEST_REFRESH_PEPPER) { $env:IM_TEST_REFRESH_PEPPER } else { "test-only-do-not-use-in-prod" }

# `kind` 取值见 `config.rs::EventPublisherKind`(`#[serde(rename_all = "lowercase")]`):
# stub | nats。`config.rs::env_value_to_toml` 会把以 `{` 开头的值按 JSON 解析
# 再转成 TOML 内联表, 所以这里直接给 JSON 即可。
#
# 给了 -NatsUrl 才走 nats: `kind=nats` 连不上时网关**拒绝启动**
# (main.rs 里 NatsEventPublisher::connect 失败即 Err, 不静默退化成 stub) —— 这是
# 刻意的, 免得「配了 NATS 却悄悄不投递」。
if ($NatsUrl) {
    $natsUrlJson = $NatsUrl -replace '\\', '\\\\' -replace '"', '\"'
    $env:IM_EVENT_PUBLISHER = '{"kind":"nats","nats_url":"' + $natsUrlJson + '"}'
} else {
    $env:IM_EVENT_PUBLISHER = '{"kind":"stub","nats_url":""}'
}

# tracing 读的是 `RUST_LOG`。此前写的 `IM_GATEWAY__RUST_LOG` 会被当成一个
# **不存在的配置键**而丢弃 —— 日志级别根本没生效。
$env:RUST_LOG = "info,im_gateway=debug,sqlx=warn"

Write-Host "[start_im_gateway_mock] http :$HttpPort"
Write-Host "[start_im_gateway_mock] ws   : ws://127.0.0.1:$HttpPort/v1/ws  (与 HTTP **同端口** —— 当前构建无独立 WS listener)"
Write-Host "[start_im_gateway_mock] grpc : (当前构建无 gRPC listener)"
Write-Host "[start_im_gateway_mock] db   $DbName on ${DbHost}:${DbPort}"
Write-Host "[start_im_gateway_mock] events: $(if ($NatsUrl) { "nats ($NatsUrl)" } else { "stub (不投递)" })"
Write-Host "[start_im_gateway_mock] press Ctrl-C to stop"

# ---------------------------------------------------------------------------
# 3. Foreground launch (caller can pipe to Tee-Object for logging)
# ---------------------------------------------------------------------------
if ($WaitForReady) {
    Write-Host "[start_im_gateway_mock] starting (wait-for-ready)..."
    $proc = Start-Process -FilePath $candidate -PassThru -NoNewWindow
    $readyDeadline = (Get-Date).AddSeconds(15)
    # 端口到底开没开, 必须**记下来**再下结论。
    #
    # 2026-10-21 修复: 此前这个循环无论走没走到 `break`, 都会打印
    # 「ready. pid=...」—— 15 秒内端口没开(比如 18080 被占、或网关卡在连 PG)
    # 时, 脚本照样报「就绪」。那是一条**没有任何证据支撑的**成功声明:
    # 「ready」这个词本身就是承诺「可以连了」。
    #
    # 不抛错的代价: 人看日志会以为网关起来了, 而真正的检查(healthz 探针)
    # 要等到调用方那一层才发生 —— 中间这一段是**空窗**。故这里改成:
    # 没开就明确抛错。
    $portOpen = $false
    while ((Get-Date) -lt $readyDeadline) {
        if ($proc.HasExited) { throw "im-gateway exited prematurely (code=$($proc.ExitCode))" }
        if (Test-NetConnection -ComputerName 127.0.0.1 -Port $HttpPort -InformationLevel Quiet -WarningAction SilentlyContinue) {
            Write-Host "[start_im_gateway_mock] http port $HttpPort is open"
            $portOpen = $true
            break
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $portOpen) {
        # 顺手把进程收掉: 留着它只会占着端口, 让下一次重试也失败。
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
        throw ("im-gateway 在 {0}s 内没有在 http 端口 {1} 上监听(pid={2})。\
               常见原因: 端口被占 / 连不上 DB(看上面的 exit 诊断) / 启动即崩。" -f 15, $HttpPort, $proc.Id)
    }
    Write-Host "[start_im_gateway_mock] ready. pid=$($proc.Id)"
    return $proc
} else {
    & $candidate
}
