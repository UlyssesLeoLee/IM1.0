# ============================================================================
# stop_im_gateway.ps1
# Purpose: Stop the im-gateway process started by start_im_gateway_mock.ps1
#          (or any cargo-launched im-gateway instance on this host).
# Scope:   Windows PowerShell 5.1+ / PowerShell 7+
# Does NOT: kill unrelated processes; only im-gateway by image name.
# Author:  Mavis 接手 agent per DEC-008 (2026-08-31)
# ============================================================================

[CmdletBinding()]
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$procs = Get-Process -Name "im-gateway" -ErrorAction SilentlyContinue
if (-not $procs) {
    Write-Host "[stop_im_gateway] no im-gateway process found"
    exit 0
}

foreach ($p in $procs) {
    Write-Host "[stop_im_gateway] stopping pid=$($p.Id)"
    if ($Force) {
        Stop-Process -Id $p.Id -Force
    } else {
        Stop-Process -Id $p.Id
    }
}

# 等被停进程**实际**监听的端口释放(最好情况, 5s 内)。
#
# 2026-10-21 订正: 此前这里是 `@(18080, 18081, 19001)` —— 但 **18081 / 19001
# 上什么都没有**, 等它们是**白等**:
#   - `crates/im-gateway/src/main.rs:360` 是全仓**唯一**的
#     `.bind(("0.0.0.0", http_port))` -> 只有一个监听端口;
#   - 全 `crates/**/*.rs` 里 `Server::builder` / `.serve(` / `tonic::transport`
#     **0 命中** -> 没有 gRPC listener。
# 等一个永远不会监听的端口, 除了平白多花等待时间, 还掩盖了更坏的事实:
# 有人以为 19001 上有 gRPC, 只会得到连接被拒。
#
# 端口不写死: 网关的 HTTP 端口由 `IM_HTTP_PORT` 决定(`AppConfig::http_port`),
# 故这里读同一个变量, 缺省 18080 —— 与 `start_im_gateway_mock.ps1` 同源。
$httpPort = if ($env:IM_HTTP_PORT) { [int]$env:IM_HTTP_PORT } else { 18080 }
$ports = @($httpPort)
$deadline = (Get-Date).AddSeconds(5)
while ((Get-Date) -lt $deadline) {
    $busy = $ports | Where-Object {
        Test-NetConnection -ComputerName 127.0.0.1 -Port $_ -InformationLevel Quiet -WarningAction SilentlyContinue
    }
    if (-not $busy) { break }
    Start-Sleep -Milliseconds 500
}

Write-Host "[stop_im_gateway] DONE"
