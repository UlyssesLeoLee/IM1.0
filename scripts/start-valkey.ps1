# scripts/start-valkey.ps1
#
# WBS D-4: 为本地开发与 D-4 集成测试启动 Valkey。
#
# 启动优先级(per 子任务描述步骤 3):
#   1. Docker Desktop: `docker run -d -p 6379:6379 valkey/valkey`
#   2. Docker 不可用: WSL Ubuntu 内 `sudo apt install -y valkey` 后 `valkey-server --daemonize yes`,
#      或从 GitHub(valkey-io/valkey) 源码编译后启动。
#
# 成功后在控制台打印可直接复制的环境变量:
#   $env:IM_VALKEY_URL="redis://127.0.0.1:6379/0"   (PowerShell)
#   export IM_VALKEY_URL=redis://127.0.0.1:6379/0   (git-bash/WSL)
#
# D-4 集成测试开关(本脚本不自动设, 由调用方按需设置):
#   $env:IM_REQUIRE_VALKEY="1"   连不上 Valkey 时测试直接 fail(不静默 skip)

$ErrorActionPreference = "Stop"

$VALKEY_PORT = 6379
$VALKEY_IMAGE = "valkey/valkey"

function Write-HostPrefix($msg) { Write-Host "[start-valkey] $msg" }

function Test-DockerDaemon {
    $proc = Start-Process -FilePath "docker" -ArgumentList "version" -NoNewWindow -PassThru -RedirectStandardOutput $null -RedirectStandardError $null
    $proc.WaitForExit(5000)
    return $proc.ExitCode -eq 0
}

function Start-Via-Docker {
    Write-HostPrefix "检测到 Docker Desktop daemon, 拉起 $VALKEY_IMAGE ..."

    # 若已有同名容器在运行, 直接复用
    $existing = docker ps --filter "name=im-valkey-d4" --format "{{.Names}}" 2>$null
    if ($existing) {
        Write-HostPrefix "容器 im-valkey-d4 已在运行, 复用"
        return $true
    }

    # 先尝试复用已创建但停止的容器
    $stopped = docker ps -a --filter "name=im-valkey-d4" --filter "status=exited" --format "{{.Names}}" 2>$null
    if ($stopped) {
        docker start im-valkey-d4 >$null 2>&1
        Write-HostPrefix "已启动已存在的容器 im-valkey-d4"
    } else {
        docker run -d --name im-valkey-d4 -p ${VALKEY_PORT}:6379 $VALKEY_IMAGE >$null 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-HostPrefix "docker run 失败(见上方错误), 请检查 Docker Desktop 与网络(Docker Hub 拉取 valkey/valkey)"
            return $false
        }
        Write-HostPrefix "容器 im-valkey-d4 已拉起"
    }

    # 等待就绪(最多 15 秒)
    for ($i = 0; $i -lt 30; $i++) {
        $r = docker exec im-valkey-d4 valkey-cli ping 2>$null
        if ($r -eq "PONG") { break }
        Start-Sleep -Milliseconds 500
    }

    $r = docker exec im-valkey-d4 valkey-cli ping 2>$null
    if ($r -ne "PONG") {
        Write-HostPrefix "Valkey 启动超时(未在 15s 内返回 PONG)"
        return $false
    }

    Write-HostPrefix "Valkey 就绪于 127.0.0.1:${VALKEY_PORT}"
    Write-Host ""
    Write-Host "  $env:IM_VALKEY_URL = 'redis://127.0.0.1:${VALKEY_PORT}/0'   (PowerShell)"
    Write-Host "  export IM_VALKEY_URL=redis://127.0.0.1:${VALKEY_PORT}/0   (git-bash/WSL)"
    Write-Host ""
    Write-Host "跑 D-4 集成测试(不静默 skip):"
    Write-Host "  $env:IM_REQUIRE_VALKEY='1'"
    Write-Host "  cargo test -p im-gateway --test rate_limit_valkey_integration"  # 兼容写法见下文
    return $true
}

function Show-WslFallback {
    Write-HostPrefix "Docker Desktop daemon 未运行(npipe 不存在), 改用 WSL Ubuntu 内 Valkey:"
    Write-Host "  wsl -d Ubuntu sudo apt install -y valkey"
    Write-Host "  wsl -d Ubuntu valkey-server --daemonize yes"
    Write-Host ""
    Write-Host "注意: WSL 内 Valkey 监听的是 WSL 地址, Windows 主机需通过 WSL IP 访问,"
    Write-Host "  例如 IM_VALKEY_URL=redis://<WSL-IP>:6379/0 (`wsl hostname -I` 查 IP)。"
    Write-Host ""
    Write-Host "或从 GitHub(valkey-io/valkey) 源码编译, 启动方式写入本脚本以保持可复现。"
}

Write-HostPrefix "启动 Valkey(D-4 令牌桶限流后端) ..."

if (Test-DockerDaemon) {
    $ok = Start-Via-Docker
    if (-not $ok) { Show-WslFallback }
    exit if ($ok) { 0 } else { 1 }
} else {
    Show-WslFallback
    exit 1
}
