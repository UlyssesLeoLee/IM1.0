# ============================================================================
# run_all_tests.ps1 — ST 编排 (回归测试总入口)
#
# 目的: 编排 UT → IT → ST 三层, 形成完整回归测试。
#       ST (System Test) 层: 起 im-gateway 跑 wscat/curl smoke, 验证协议面。
#
# 用法:
#   pwsh tests/scripts/run_all_tests.ps1                       # 完整回归
#   pwsh tests/scripts/run_all_tests.ps1 -SkipIt              # 不跑集成
#   pwsh tests/scripts/run_all_tests.ps1 -SkipSt              # 不跑系统层
#   pwsh tests/scripts/run_all_tests.ps1 -SkipBuild           # 假定已 build
#   pwsh tests/scripts/run_all_tests.ps1 -KeepDb              # 保留 test db
#
# 退出码:
#   0 = 全部通过
#   1 = 任一层失败
#
# 范围: Windows PowerShell 5.1+ / PowerShell 7+
# 作者: Mavis 接手 agent per DEC-008 (2026-09-20)
# 升级: 把原来的 setup → cargo test → gateway smoke 单阶段流程
#       拆成 UT/IT/ST 三层编排, 每层独立日志 + 独立退出码,
#       最终汇总生成 tests/logs/regression-<stamp>.md 报告
# ============================================================================

[CmdletBinding()]
param(
    [switch]$SkipUt,
    [switch]$SkipIt,
    [switch]$SkipSt,
    [switch]$SkipBuild,
    [switch]$KeepDb,
    [switch]$SkipGatewaySmoke,
    [string]$DatabaseUrl = $env:IM_TEST_DATABASE_URL,
    [string]$RepoRoot    = (Resolve-Path (Join-Path $PSScriptRoot ".." "..")).Path,
    [string]$LogDir      = (Join-Path $PSScriptRoot ".." "logs"),
    [string]$ReportDir   = (Join-Path $PSScriptRoot ".." "reports")
)

$ErrorActionPreference = 'Stop'

if (-not $DatabaseUrl) {
    $DatabaseUrl = "postgres://leo19@127.0.0.1:5544/postgres"
}

# ----------------------------------------------------------------------------
# 0. Setup
# ----------------------------------------------------------------------------
New-Item -ItemType Directory -Force -Path $LogDir    | Out-Null
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$masterLog     = Join-Path $LogDir    "regression-$stamp.log"
$reportMdPath  = Join-Path $ReportDir "regression-$stamp.md"
$reportJson    = Join-Path $ReportDir "regression-$stamp.json"

function Log($msg) {
    $line = "[$(Get-Date -Format o)] $msg"
    Write-Host $line
    Add-Content -Path $masterLog -Value $line
}

# result table: layer / status / exit / build_sec / test_sec / log / summary
$results = @()
function Add-Result($layer, $status, $exit, $sec, $log, $summary) {
    $r = [PSCustomObject]@{
        layer    = $layer
        status   = $status
        exit     = $exit
        duration_s= $sec
        log      = $log
        summary  = $summary
    }
    $script:results += $r
}

Log "=== run_all_tests (regression orchestrator) START ==="
Log "  repo       = $RepoRoot"
Log "  db         = $DatabaseUrl"
Log "  skip_flags = ut=$SkipUt it=$SkipIt st=$SkipSt build=$SkipBuild"
Log "  master log = $masterLog"

# ----------------------------------------------------------------------------
# 三层 + 报告生成 整体包进顶层 try / catch / finally
# ----------------------------------------------------------------------------
#
# ## 为什么要包
#
# 2026-10-21 实测: 此前只有 Layer 3 (ST) 内部有 try/finally, Layer 1 (UT) 与
# Layer 2 (IT) **裸奔**。而 `run_ut.ps1` / `run_it.ps1` 是用 `Start-Process` 起的
# 子进程 —— 子脚本自己抛异常时, 异常变成它的退出码, 不会冒到本脚本; **但本脚本
# 自己的**终止性错误会: 例如 `Start-Process` 找不到 `pwsh`、重定向文件路径不
# 可写、`Add-Result` 失败等。
#
# 那种情况下脚本在 Layer 1/2 就**整个中断**, 直接跳到脚本末尾 `exit` 之前 ——
# 第 234+ 行那份 `tests/logs/regression-<stamp>.md` 与 `.json` **永远不生成**。
#
# 而「报告没落盘」恰恰是**最需要报告的时刻**(出事了却没记录), 这是最坏的失败模式。
#
# ## 退出码语义(不变 + 补一条)
#
# - 0: 三层全过
# - 1: 某一层 FAIL
# - 2: **编排器自身**抛了未捕获的终止性错误(报告**仍会落盘**, 且各层状态为 ERROR)
#
# 2 与 1 分开, 是为了让读退出码的人能分清「某层没过」与「编排器自己炸了」——
# 这两者的处置完全不同(前者看层日志, 后者看脚本本身)。
$scriptError = $null
try {
# ----------------------------------------------------------------------------
# Layer 1: UT (Unit Tests, no PG required)
# ----------------------------------------------------------------------------
if (-not $SkipUt) {
    Log ""
    Log "=========================================="
    Log " Layer 1 / 3 : UT  (Unit Tests)"
    Log "=========================================="
    $utStart = Get-Date
        $utScript = Join-Path $PSScriptRoot "run_ut.ps1"
        $utArgs = @()
            if ($SkipBuild) { $utArgs += "-SkipBuild" }
            # Default: include non-PG integration tests in UT layer (mock_server + migration_smoke)
            $utArgs += "-IncludeNoPgIntegration"
            # Forward CARGO_TARGET_DIR to child so it shares our build cache
            if ($env:CARGO_TARGET_DIR) { $utArgs += @("-TargetDir", $env:CARGO_TARGET_DIR) }
            Log ("  [UT] args: " + ($utArgs -join " | "))
            # Use Start-Process to invoke child script (avoids PowerShell & + @splat named-binding quirk in some versions)
        $proc = Start-Process -FilePath "pwsh" -ArgumentList (@("-NoProfile", "-File", $utScript) + $utArgs) -Wait -PassThru -NoNewWindow `
            -RedirectStandardOutput (Join-Path $LogDir "ut-out-$stamp.txt") `
            -RedirectStandardError  (Join-Path $LogDir "ut-err-$stamp.txt")
        $utExit = $proc.ExitCode
    $utElapsed = (Get-Date) - $utStart
        $utStatus = if ($utExit -eq 0) { "PASS" } else { "FAIL" }
        # Find latest ut-summary file (FullName, not the FileInfo object — Join-Path treats FileInfo as relative path)
        $utSummary = Get-ChildItem -Path $LogDir -Filter "ut-summary-*.txt" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $utSummaryPath = if ($utSummary) { $utSummary.FullName } else { "(none)" }
        Add-Result "UT" $utStatus $utExit $utElapsed.TotalSeconds $utSummaryPath "see ut-summary"
        if ($utExit -ne 0) { Log "[UT] FAILED exit=$utExit" }
    } else {
        Log "[Layer 1] UT -- SKIPPED"
    }

# ----------------------------------------------------------------------------
# Layer 2: IT (Integration Tests, requires PG)
# ----------------------------------------------------------------------------
if (-not $SkipIt) {
    Log ""
    Log "=========================================="
    Log " Layer 2 / 3 : IT  (Integration Tests)"
    Log "=========================================="
    $itStart = Get-Date
        $itScript = Join-Path $PSScriptRoot "run_it.ps1"
        $itArgs = @()
        if ($SkipBuild) { $itArgs += "-SkipBuild" }
        if ($KeepDb)    { $itArgs += "-KeepDb" }
        if ($env:CARGO_TARGET_DIR) { $itArgs += @("-TargetDir", $env:CARGO_TARGET_DIR) }
        $env:IM_TEST_DATABASE_URL = $DatabaseUrl
        Log ("  [IT] args: " + ($itArgs -join " | "))
        Log ("  [IT] CARGO_TARGET_DIR=" + $env:CARGO_TARGET_DIR)
        $proc = Start-Process -FilePath "pwsh" -ArgumentList (@("-NoProfile", "-File", $itScript) + $itArgs) -Wait -PassThru -NoNewWindow `
            -RedirectStandardOutput (Join-Path $LogDir "it-out-$stamp.txt") `
            -RedirectStandardError  (Join-Path $LogDir "it-err-$stamp.txt")
        $itExit = $proc.ExitCode
    $itElapsed = (Get-Date) - $itStart
        $itStatus = if ($itExit -eq 0) { "PASS" } else { "FAIL" }
        $itSummary = Get-ChildItem -Path $LogDir -Filter "it-summary-*.txt" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $itSummaryPath = if ($itSummary) { $itSummary.FullName } else { "(none)" }
        Add-Result "IT" $itStatus $itExit $itElapsed.TotalSeconds $itSummaryPath "see it-summary"
        if ($itExit -ne 0) { Log "[IT] FAILED exit=$itExit" }
    } else {
        Log "[Layer 2] IT -- SKIPPED"
    }

# ----------------------------------------------------------------------------
# Layer 3: ST (System Test — start im-gateway + smoke)
# ----------------------------------------------------------------------------
if (-not $SkipSt) {
    Log ""
    Log "=========================================="
    Log " Layer 3 / 3 : ST  (System Test — gateway smoke)"
    Log "=========================================="
    $stStart = Get-Date

    $candidate = @(
        (Join-Path $RepoRoot "target" "release" "im-gateway.exe"),
        (Join-Path $RepoRoot "target" "debug"   "im-gateway.exe"),
        (Join-Path "E:/DevCache/cargo/target/im1.0/debug" "im-gateway.exe"),
        (Join-Path "E:/DevCache/cargo/target/im1.0/release" "im-gateway.exe")
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1

    $stExit = 0
        $stLogFile = Join-Path $LogDir "st-$stamp.log"
        if (-not $candidate) {
            Log "[ST] im-gateway binary not found."
            Log "[ST] Build first:  cargo build -p im-gateway  (or via run_ut.ps1 / run_it.ps1 which build the workspace)"
            Log "[ST] Skipping smoke - Layer 3 marked INCONCLUSIVE"
            Add-Result "ST" "INCONCLUSIVE" 0 0 $stLogFile "no im-gateway binary found"
            $stExit = 0  # do not fail regression on missing binary
        } else {
            Log "[ST] im-gateway binary = $candidate"
            # 把编排器自己的 `$DatabaseUrl` 拆成 ST 脚本要的四个分量。
            #
            # 2026-10-21 实测: 此前这里调 `start_im_gateway_mock.ps1 -WaitForReady`
            # **不传任何 DB 参数**, 于是网关用的是那个脚本自己的默认值
            # (`postgres@127.0.0.1:5555/im1test_<user>`) —— 与本编排器 IT 层
            # 实际用的库(`$DatabaseUrl`, 默认
            # `postgres://leo19@127.0.0.1:5544/postgres`)**不是同一个**。
            # ST 层于是在对着一个不存在的库起网关: 修好 env 变量接线之后, 它会从
            # 「exit(78) 配置加载失败」变成「连不上库而启动失败」—— 两种失败都让
            # ST 层无意义, 但根因不同, 所以不能靠「上一个错没了」来判断修好了。
            $dbUri = [System.Uri]$DatabaseUrl
            $stDbArgs = @{
                DbHost = $dbUri.Host
                DbPort = $dbUri.Port
                DbName = $dbUri.AbsolutePath.TrimStart('/')
                DbUser = if ($dbUri.UserInfo) { ($dbUri.UserInfo -split ':')[0] } else { "postgres" }
            }
            Log ("  st db        = {0}@{1}:{2}/{3}" -f $stDbArgs.DbUser, $stDbArgs.DbHost, $stDbArgs.DbPort, $stDbArgs.DbName)
            try {
                & (Join-Path $PSScriptRoot "start_im_gateway_mock.ps1") -WaitForReady @stDbArgs 2>&1 | Tee-Object -FilePath $stLogFile | Out-Null
                # health check
                try {
                    $health = Invoke-WebRequest -Uri "http://127.0.0.1:18080/healthz" -UseBasicParsing -TimeoutSec 5
                    Log ("  healthz status: {0}" -f $health.StatusCode)
                    Log ("  healthz body  : {0}" -f $health.Content)
                    $stExit = 0
                } catch {
                    Log ("  healthz FAILED: {0}" -f $_.Exception.Message)
                    $stExit = 1
                }
                # readyz —— 它**真的去探 PG**(`health.rs` 里 liveness 刻意不碰任何
                # 依赖, 只有 readiness 才探), 所以它才是「网关确实连上了 IT 层
                # 那个库」的证据。只探 healthz 的话, 一个连不上库的网关照样
                # 「活着」, ST 层会报 PASS 而什么也没证明。
                #
                # 事件发布器那一项: `kind=stub` 时 `is_ready()` 为 true
                # (`PublisherReadiness::StubByConfiguration`), 故 stub 部署下
                # readyz 仍是 200, `checks.nats` 报 `ok_stub_events_not_delivered`。
                try {
                    $ready = Invoke-WebRequest -Uri "http://127.0.0.1:18080/readyz" -UseBasicParsing -TimeoutSec 5
                    Log ("  readyz status: {0}" -f $ready.StatusCode)
                    Log ("  readyz body  : {0}" -f $ready.Content)
                    if ($stExit -eq 0 -and $ready.StatusCode -ne 200) { $stExit = 1 }
                } catch {
                    Log ("  readyz FAILED: {0}" -f $_.Exception.Message)
                    $stExit = 1
                }
                $stStatusLocal = if ($stExit -eq 0) { "PASS" } else { "FAIL" }
                $stDur = (Get-Date) - $stStart
                Add-Result "ST" $stStatusLocal $stExit $stDur.TotalSeconds $stLogFile "healthz + readyz check"
            } finally {
                Log "[ST] stopping im-gateway"
                & (Join-Path $PSScriptRoot "stop_im_gateway.ps1") -Force 2>&1 | Tee-Object -FilePath $stLogFile -Append | Out-Null
            }
        }
        $stElapsed = (Get-Date) - $stStart
} else {
    Log "[Layer 3] ST -- SKIPPED"
}

} catch {
    # 未捕获的终止性错误: **不中断**, 让流程落到 finally 里的报告生成。
    $scriptError = $_
    try {
        Log ("[FATAL] 未捕获的终止性错误: " + $_.Exception.Message)
        Log ("[FATAL] 位置: " + $_.InvocationInfo.PositionMessage)
        # 记成一层的 ERROR, 这样报告里能看到「哪一层炸了」, 而不是空表
        Add-Result "FATAL" "ERROR" 1 0 $masterLog ("ERROR: " + $_.Exception.Message)
    } catch {
        # 连「记录错误」都失败了(例如日志目录不可写) -> 至少往控制台打一行,
        # 别让这次失败**完全**没有痕迹。
        Write-Host ("[FATAL] (记录失败: " + $_.Exception.Message + ")")
    }
} finally {
    # ----------------------------------------------------------------------------
    # Regression report
    # ----------------------------------------------------------------------------
    Log ""
    Log "=========================================="
    Log " Regression summary"
    Log "=========================================="
    $overallPass = $true
    foreach ($r in $results) {
        $layerStr = $r.layer
        $statusStr = $r.status
        $exitStr = $r.exit
        $durStr = "{0,7:N1}s" -f $r.duration_s
        Log ("  " + $layerStr + " " + $statusStr + " " + ("exit=" + $exitStr) + " duration=" + $durStr)
        # `ERROR` 也算不通过 —— 它是**编排器自己炸了**那一层(status=ERROR),
        # 不是「某层没测过」。只把 FAIL 算成不通过的话, 报告里会出现
        # 「**整体**: PASS」而上面明明有一行 FATAL ERROR —— 那正是本仓最恨的
        # 「绿灯在撒谎」。
        if ($r.status -eq "FAIL" -or $r.status -eq "ERROR") { $overallPass = $false }
    }

    # markdown report
    $md = @()
    $md += "# IM1.0 回归测试报告"
    $md += ""
    $md += "- **stamp**: $stamp"
    $md += "- **repo**: $RepoRoot"
    $md += "- **db**: $DatabaseUrl"
    $md += "- **skip**: ut=$SkipUt it=$SkipIt st=$SkipSt build=$SkipBuild keep_db=$KeepDb"
    $md += "- **master_log**: $masterLog"
    if ($scriptError) {
        $md += "- **fatal**: ERROR: $($scriptError.Exception.Message)"
        $md += "- **fatal_position**: $($scriptError.InvocationInfo.PositionMessage)"
    }
    $md += ""
    $md += "## 结果汇总"
    $md += ""
    $md += "| Layer | Status | Exit | Duration(s) | Log |"
    $md += "|---|---|---|---|---|"
    foreach ($r in $results) {
        $relLog = if ($r.log -and (Test-Path $r.log)) { $r.log.Substring($RepoRoot.Length + 1) } else { "(none)" }
        $md += ("| {0} | {1} | {2} | {3} | `{4}` |" -f $r.layer, $r.status, $r.exit, $r.duration_s, $relLog)
    }
    $md += ""
    $overallText = if ($overallPass) { "PASS" } else { "FAIL" }
    $md += ("**整体**: " + $overallText)
    $md += ""
    $md += "## 各层细节"
    foreach ($r in $results) {
        $md += ""
        $md += "### $($r.layer)"
        $md += ""
        $md += "- status: $($r.status)"
        $md += "- exit:   $($r.exit)"
        $md += "- duration_s: $($r.duration_s)"
        if ($r.summary -and (Test-Path $r.summary)) {
            $md += "- summary:"
            $md += ""
            $md += '```'
            Get-Content $r.summary | ForEach-Object { $md += $_ }
            $md += '```'
        } elseif ($r.log -and (Test-Path $r.log)) {
            $md += "- last 30 lines of log:"
            $md += ""
            $md += '```'
            Get-Content $r.log -Tail 30 | ForEach-Object { $md += $_ }
            $md += '```'
        }
    }
    $md += ""
    $md += "---"
    $md += ""
    # 2026-10-21 订正: 此前这一行是
    #     $md += "_Generated by `tests/scripts/run_all_tests.ps1` at $stamp_"
    # 而 PowerShell 双引号里 `` ` `` 是**转义符**, 于是同一个字符串里出了两个错:
    #
    #  1. `` `t `` 被解释成 **TAB**(9) -> markdown 的代码段反引号变成 TAB,
    #     渲染出来是 "_Generated by <TAB>ests/scripts/run_all_tests.ps1"
    #  2. `$stamp_` 是**另一个变量** —— PowerShell 的变量名可以含下划线,
    #     所以 `$stamp_` 不是「$stamp 后面跟一个下划线」, 而是一个未定义的
    #     变量, 取值为空 -> 报告里「这份报告是什么时候生成的」整个消失。
    #
    # 对一份**回归报告**来说, 时间戳没了是实质缺陷: 多份报告无法排序、无法对账。
    # 修法: 反引号写成 **双反引号**(`` `` `` = 字面反引号), 变量边界用 `${stamp}`
    # 显式界定, 后面的 `_` 才是字面下划线。
    $md += "_Generated by ``tests/scripts/run_all_tests.ps1`` at ${stamp}_"
    $md | Out-File -FilePath $reportMdPath -Encoding UTF8

    # json report
    $resultsJson = $results | ForEach-Object {
        [PSCustomObject]@{
            layer     = $_.layer
            status    = $_.status
            exit      = $_.exit
            duration_s= $_.duration_s
            log       = $_.log
            summary   = $_.summary
        }
    } | ConvertTo-Json -Depth 3
    $overallStatus = if ($overallPass) { "PASS" } else { "FAIL" }
    $fatalMessage = if ($scriptError) { "ERROR: " + $scriptError.Exception.Message } else { $null }
    $reportJsonBody = @{
        stamp      = $stamp
        repo       = $RepoRoot
        db         = $DatabaseUrl
        # 2026-10-21 订正: `[switch]` 参数直接丢给 `ConvertTo-Json` 会被序列化成
        # `{"IsPresent": true}` 这种**对象** —— 一个「是不是跳过」的**标量**字段,
        # 长成了一棵子树。消费方(CI / 其它脚本)要的是 true/false,
        # 拿到对象就得写 `$j.skip_ut.IsPresent`, 极易写错成 `$j.skip_ut` 直接当布尔用。
        # 显式转成布尔: `[bool]` 对 SwitchParameter 取的是 IsPresent 本身。
        skip_ut    = [bool]$SkipUt
        skip_it    = [bool]$SkipIt
        skip_st    = [bool]$SkipSt
        skip_build = [bool]$SkipBuild
        keep_db    = [bool]$KeepDb
        overall    = $overallStatus
        fatal      = $fatalMessage
        layers     = @($results | ForEach-Object { @{ layer=$_.layer; status=$_.status; exit=$_.exit; duration_s=$_.duration_s; log=$_.log } })
    } | ConvertTo-Json -Depth 5
    $reportJsonBody | Out-File -FilePath $reportJson -Encoding UTF8

    Log "  report (md)  = $reportMdPath"
    Log "  report (json)= $reportJson"
    Log "=== run_all_tests END ==="

    # 退出码: 2 = 编排器自身抛了未捕获错误(报告**仍然落盘**); 1 = 某层 FAIL; 0 = 全过
    if ($scriptError) {
        Log ("[FATAL] 编排器异常退出(exit=2): " + $scriptError.Exception.Message)
        exit 2
    }
    if (-not $overallPass) {
        exit 1
    }
exit 0
}
