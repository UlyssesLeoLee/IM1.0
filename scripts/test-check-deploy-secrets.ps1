param(
    [string] $RepoRoot
)

# ============================================================================
# test-check-deploy-secrets.ps1
# 用途: scripts/check-deploy-secrets.ps1 的**变异测试** —— 证明这个门禁还能
#       抓出违规, 而不是恒绿。
#
# ## WHY THIS EXISTS
#
#   本仓有「恒绿门禁」的前科: 写了守卫, 但它从来没在真实输入上跑过, 于是
#   坏掉的清单在 CI 里一直是绿的。两个方向都要证:
#
#   - **正向**: 把清单改坏(重复 resource id / 悬空 secretKeyRef / 删掉 Secret
#     定义) -> 门禁**必须**变红, 且必须红在正确的理由上(不是"因为别的原因
#     失败")。
#   - **反向**: 把清单改坏成"解析不出任何东西"(删掉全部 secretKeyRef) ->
#     门禁**必须**判 INCONCLUSIVE(exit 2)而不是当成"没有违规"(exit 0)。
#     这一条最关键: 如果门禁在"一个引用都没解析出来"时报 OK, 那它就是一个
#     在任何输入下都绿的检查, 比没有检查更坏。
#   - **对照**: 完全不改动的清单 -> 门禁必须绿。少了这一条, 上面的"红"可能
#     只是"装置一直失败"。
#
# ## 不碰仓库
#
#   全部变异都发生在 $env:TEMP 下的临时副本里; 跑完校验仓库内被测文件
#   的 SHA256 未变。
#
# ## EXIT CODES
#
#   0 = 全部用例符合预期
#   1 = 有用例不符合预期
#   2 = 装置本身失效 (门禁脚本不在 / 临时目录建不出来)
#
# 用法: pwsh -NoProfile -File scripts/test-check-deploy-secrets.ps1
# ============================================================================

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}
$RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)

$gateScript = Join-Path $RepoRoot 'scripts/check-deploy-secrets.ps1'
if (-not (Test-Path $gateScript)) {
    Write-Host ("[ERROR] 找不到门禁脚本: " + $gateScript) -ForegroundColor Red
    exit 2
}

$srcOverlay = Join-Path $RepoRoot 'deploy/k3s/dev'
if (-not (Test-Path $srcOverlay)) {
    Write-Host ("[ERROR] 找不到被测 overlay: " + $srcOverlay) -ForegroundColor Red
    exit 2
}

# 仓库内被测文件的指纹: 跑完必须一致(本测试绝不许改仓库)
$watched = @('postgres.yaml', 'secrets-template.yaml', 'im-gateway.yaml', 'migrate-job.yaml')
function Get-WatchedHash {
    param([string] $Root)
    $h = @{}
    foreach ($f in $watched) {
        $p = Join-Path (Join-Path $Root 'deploy/k3s/dev') $f
        if (Test-Path $p) { $h[$f] = (Get-FileHash -Algorithm SHA256 $p).Hash }
    }
    return $h
}
$hashBefore = Get-WatchedHash -Root $RepoRoot

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('im10-deploy-gate-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null

$pass = 0
$fail = 0

function Reset-Overlay {
    $dst = Join-Path $tmpRoot 'deploy'
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    Copy-Item (Join-Path $RepoRoot 'deploy') -Destination $dst -Recurse -Force
}

function Get-OverlayFile {
    param([string] $Name)
    return (Join-Path (Join-Path $tmpRoot 'deploy/k3s/dev') $Name)
}

function Invoke-Gate {
    param([string] $KubectlPath = 'kubectl')
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & pwsh -NoProfile -File $gateScript -RepoRoot $tmpRoot -KubectlPath $KubectlPath 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Exit = $code; Output = $out }
}

function Assert-Case {
    param(
        [string] $Name,
        [int]    $ExpectExit,
        [string] $ExpectText = '',
        [string] $MustNotText = '',
        [string] $KubectlPath = 'kubectl'
    )
    $r = Invoke-Gate -KubectlPath $KubectlPath
    $ok = ($r.Exit -eq $ExpectExit)
    $why = ''
    if (-not $ok) {
        $why = "期望 exit $ExpectExit, 实际 exit $($r.Exit)"
    } elseif ($ExpectText -and ($r.Output -notlike ('*' + $ExpectText + '*'))) {
        $ok = $false
        $why = "输出里没有 '$ExpectText'"
    } elseif ($MustNotText -and ($r.Output -like ('*' + $MustNotText + '*'))) {
        $ok = $false
        $why = "输出里不该出现 '$MustNotText'"
    }
    if ($ok) {
        Write-Host ("  [ OK ] " + $Name + "  (exit " + $r.Exit + ")") -ForegroundColor Green
        $script:pass++
    } else {
        Write-Host ("  [FAIL] " + $Name + "  -> " + $why) -ForegroundColor Red
        Write-Host ('         ' + ($r.Output -replace "`r?`n", "`n         ")) -ForegroundColor DarkRed
        $script:fail++
    }
}

Write-Host '=== check-deploy-secrets 变异测试 ==='
Write-Host ("临时副本: " + $tmpRoot)
Write-Host ''

try {
    # -----------------------------------------------------------------------
    # 对照组: 完全不改动的清单必须绿。
    # 没有这一条, 后面那些"红"可能只是"装置一直失败"。
    # -----------------------------------------------------------------------
    Write-Host '--- 对照组 ---'
    Reset-Overlay
    Assert-Case -Name '未改动的清单 -> 绿 (exit 0)' -ExpectExit 0 -ExpectText '[OK]'

    # -----------------------------------------------------------------------
    # 正向: 改坏清单, 门禁必须红, 且必须红在正确的理由上。
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '--- 注入缺陷 (必须红) ---'

    # (1) 同一 resource id 定义两次 —— 这是本门禁要挡的**头号**缺陷
    #     (postgres.yaml 与 secrets-template.yaml 各定义一份 postgres-credentials)
    Reset-Overlay
    $dup = @"
---
apiVersion: v1
kind: Secret
metadata:
  name: postgres-credentials
  namespace: im1-dev
type: Opaque
stringData:
  username: im
  password: REPLACE_ME
  database: im1
"@
    Add-Content -Path (Get-OverlayFile 'postgres.yaml') -Value $dup -Encoding utf8NoBOM
    Assert-Case -Name '重复 resource id (Secret/postgres-credentials) -> 红' -ExpectExit 1 -ExpectText 'kustomize'

    # (2) secretKeyRef 指向一个 Secret 里没有的键
    Reset-Overlay
    $p = Get-OverlayFile 'im-gateway.yaml'
    $t = [System.IO.File]::ReadAllText($p)
    $t = $t.Replace('key: jwt-signing-keys', 'key: no-such-key')
    [System.IO.File]::WriteAllText($p, $t, [System.Text.UTF8Encoding]::new($false))
    Assert-Case -Name 'secretKeyRef 指向不存在的键 -> 红' -ExpectExit 1 -ExpectText 'no-such-key'

    # (3) secretKeyRef 指向一个不存在的 Secret
    Reset-Overlay
    $p = Get-OverlayFile 'im-gateway.yaml'
    $t = [System.IO.File]::ReadAllText($p)
    $rx = [regex]::new('name: im-core-env')
    $t = $rx.Replace($t, 'name: no-such-secret', 1)
    [System.IO.File]::WriteAllText($p, $t, [System.Text.UTF8Encoding]::new($false))
    Assert-Case -Name 'secretKeyRef 指向不存在的 Secret -> 红' -ExpectExit 1 -ExpectText 'no-such-secret'

    # (4) 删掉被引用的 Secret 定义(改名 = 等价于该 Secret 不存在)
    Reset-Overlay
    $p = Get-OverlayFile 'secrets-template.yaml'
    $t = [System.IO.File]::ReadAllText($p)
    $t = $t.Replace('  name: postgres-credentials', '  name: postgres-credentials-renamed')
    [System.IO.File]::WriteAllText($p, $t, [System.Text.UTF8Encoding]::new($false))
    Assert-Case -Name '被引用的 Secret 定义消失 -> 红' -ExpectExit 1 -ExpectText 'postgres-credentials'

    # -----------------------------------------------------------------------
    # 反向: 解析退化必须判 INCONCLUSIVE, 而不是当成"没有违规"放过去。
    # 这是"恒绿门禁"最容易复发的形态, 必须单独钉住。
    # -----------------------------------------------------------------------
    Write-Host ''
    Write-Host '--- 解析退化 (必须判 INCONCLUSIVE, 不能当通过) ---'

    # (5) 删掉全部 secretKeyRef -> 一个引用都解析不出来 -> 必须 exit 2
    Reset-Overlay
    foreach ($f in @('im-gateway.yaml', 'migrate-job.yaml', 'postgres.yaml')) {
        $p = Get-OverlayFile $f
        $t = [System.IO.File]::ReadAllText($p)
        $rx = [regex]::new('(?m)^[ \t]*secretKeyRef:\r?\n(?:[ \t]+[^\r\n]*\r?\n){2}')
        $t = $rx.Replace($t, '')
        [System.IO.File]::WriteAllText($p, $t, [System.Text.UTF8Encoding]::new($false))
    }
    Assert-Case -Name '一个 secretKeyRef 都解析不出来 -> INCONCLUSIVE (exit 2)' -ExpectExit 2 -ExpectText '0 个 secretKeyRef'

    # (6) kubectl 不存在 -> 门禁跑不起来 -> 必须 exit 2 (不能静默 PASS)
    Reset-Overlay
    Assert-Case -Name 'kubectl 缺失 -> INCONCLUSIVE (exit 2)' -ExpectExit 2 -ExpectText '找不到可执行文件' -KubectlPath 'no-such-kubectl-xyz'
}
finally {
    Remove-Item $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# 仓库必须没被这个测试碰过
# ---------------------------------------------------------------------------
Write-Host ''
$hashAfter = Get-WatchedHash -Root $RepoRoot
foreach ($f in $watched) {
    if ($hashBefore[$f] -ne $hashAfter[$f]) {
        Write-Host ("  [FAIL] 测试**改动了仓库内文件**: " + $f) -ForegroundColor Red
        $fail++
    }
}
if ($fail -eq 0) {
    Write-Host ("  [ OK ] 仓库内被测文件 SHA256 未变 (" + $watched.Count + " 个)") -ForegroundColor Green
    $pass++
}

Write-Host ''
Write-Host ("通过 " + $pass + " / 失败 " + $fail)
if ($fail -gt 0) {
    Write-Host '[FAIL] 变异测试有失败' -ForegroundColor Red
    exit 1
}
Write-Host '[OK] 变异测试全部通过: 门禁能抓出违规, 且在解析退化时判 INCONCLUSIVE 而不是恒绿' -ForegroundColor Green
exit 0
