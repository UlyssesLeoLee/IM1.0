param(
    [string] $RepoRoot,
    [string] $OverlayRelPath = 'deploy/k3s/dev',
    [string] $KubectlPath = 'kubectl'
)

# ============================================================================
# check-deploy-secrets.ps1
# 用途: 门禁 —— K3s dev overlay 的 Secret 引用必须**全部**解析得到。
#
# ## WHY THIS EXISTS
#
#   deploy/k3s/dev/ 这个 kustomize overlay **从 Day 1 起就构建不出来**。
#   postgres.yaml 与 secrets-template.yaml 各定义了一份 Secret/postgres-credentials,
#   两者的 resource id 都是 Secret.v1/[noGrp]/postgres-credentials.im1-dev,
#   kustomize 直接拒绝:
#
#     error: accumulating resources: accumulation err='merging resources from
#     'secrets-template.yaml': may not add resource with an already registered
#     id: Secret.v1.[noGrp]/postgres-credentials.im1-dev'
#
#   于是 .github/workflows/deploy-dev.yml 的 `kubectl apply -k deploy/k3s/dev/`
#   必然失败 —— **dev 部署整条链路是坏的**。而 CI 里**没有任何一步**会构建这个
#   overlay (5 个 job: lint / test-unit / test-integration / sast / dist-linux,
#   都不碰 deploy/), 所以它坏了 nobody 知道, 直到有人真去部署。
#
#   同一类缺陷还有第二个面: 清单里某个 secretKeyRef 指向一个不存在的键。
#   它的表现是 Pod 卡在 CreateContainerConfigError —— 部署要等到人肉
#   kubectl describe 才发现, 而不是被任何门禁挡住。
#
# ## WHAT IS CHECKED
#
#   检查对象是**构建产物**(`kubectl kustomize` 的输出), 不是源文件 ——
#   落地到集群里的是构建产物, 门禁就该检查它。
#
#   A. `kubectl kustomize <overlay>` 必须成功。这一条同时挡住「同一 resource id
#      定义了两次」这一整类缺陷。
#   B. 构建产物里**每一个** secretKeyRef 的 (name, key) 组合, 都必须能在**同一次
#      构建产物**里找到那个 name 的 Secret, 且该 Secret 的 stringData / data 里
#      确有那个 key。
#
# ## WHAT IS DELIBERATELY NOT CHECKED
#
#   - Secret 的**值**。真实值由 sealed-secrets / external-secrets-operator 注入,
#     仓内只放 REPLACE_ME 占位符; 门禁去判断"什么算真凭据"是另一件事, 且必然
#     误报。
#   - 没有消费方的 Secret。im-env-production 目前**没有任何**清单引用它 ——
#     这不是缺陷(它是为将来按 env_id 取 server_secret 预留的), 所以不判失败,
#     只在输出里点名, 免得后来人以为它漏配了。
#
# ## EXIT CODES
#
#   0 = 全部解析得到
#   1 = 发现缺陷 (构建失败 / 悬空引用)
#   2 = 门禁自身跑不起来 (kubectl 缺失 / 输出解析退化) —— fail closed,
#       **绝不**在没检查到东西时假装通过。
#
# 用法: pwsh -NoProfile -File scripts/check-deploy-secrets.ps1 [-RepoRoot <path>]
# 参数 -RepoRoot / -KubectlPath 仅供 scripts/test-check-deploy-secrets.ps1 的
# 变异测试使用, 正常使用不要传。
# ============================================================================

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) {
    $RepoRoot = Split-Path -Parent $PSScriptRoot
}
$RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
$overlayDir = Join-Path $RepoRoot $OverlayRelPath

Write-Host '=== dev overlay Secret 引用门禁 (构建产物 -> secretKeyRef -> Secret 键) ==='
Write-Host ("overlay: " + $overlayDir)
Write-Host ''

# ---------------------------------------------------------------------------
# 0. 前置条件: overlay 目录存在 + kubectl 可用
# ---------------------------------------------------------------------------
if (-not (Test-Path $overlayDir)) {
    Write-Host ("[FAIL] 找不到 overlay 目录: " + $overlayDir) -ForegroundColor Red
    Write-Host '       本门禁判 INCONCLUSIVE (exit 2), 不假装通过。' -ForegroundColor Red
    exit 2
}

$kubectlCmd = Get-Command $KubectlPath -ErrorAction SilentlyContinue
if (-not $kubectlCmd) {
    Write-Host ("[ERROR] 找不到可执行文件: " + $KubectlPath) -ForegroundColor Red
    Write-Host '        没有 kubectl 就无法构建 overlay, 本门禁判 INCONCLUSIVE (exit 2)。' -ForegroundColor Red
    Write-Host '        (ubuntu-latest runner 自带 kubectl; 本机请确认它在 PATH 里)' -ForegroundColor Red
    exit 2
}

# ---------------------------------------------------------------------------
# A. 构建 overlay —— stderr 与 stdout 分开, 免得 kustomize 的告警混进待解析文本
# ---------------------------------------------------------------------------
$errFile = [System.IO.Path]::GetTempFileName()
try {
    $buildOutput = & $KubectlPath kustomize $overlayDir 2> $errFile
    $buildExit = $LASTEXITCODE
    $errText = ''
    if (Test-Path $errFile) {
        $errText = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
    }
} finally {
    Remove-Item $errFile -Force -ErrorAction SilentlyContinue
}

if ($buildExit -ne 0) {
    Write-Host ("[FAIL] " + $KubectlPath + " kustomize " + $OverlayRelPath + " 失败 (exit " + $buildExit + ")") -ForegroundColor Red
    Write-Host '       kustomize 原始输出:' -ForegroundColor Red
    foreach ($l in @($errText, $buildOutput)) {
        foreach ($line in ($l -split "`r?`n")) {
            if ($line.Trim().Length -gt 0) { Write-Host ('         ' + $line) -ForegroundColor Red }
        }
    }
    Write-Host '' -ForegroundColor Red
    Write-Host '       典型成因: 同一 resource id 在两个文件里各定义了一次' -ForegroundColor Red
    Write-Host '       (Secret.v1/[noGrp]/<name>.<namespace>)。' -ForegroundColor Red
    exit 1
}

$lines = @(($buildOutput -join "`n") -split "`n")

# ---------------------------------------------------------------------------
# 解析构建产物
# ---------------------------------------------------------------------------
# 切成文档 (kustomize 用 '---' 分隔)
$docs = New-Object System.Collections.Generic.List[object]
$cur = New-Object System.Collections.Generic.List[string]
foreach ($line in $lines) {
    if ($line.TrimEnd() -eq '---') {
        $docs.Add($cur.ToArray()) | Out-Null
        $cur = New-Object System.Collections.Generic.List[string]
        continue
    }
    $cur.Add($line) | Out-Null
}
$docs.Add($cur.ToArray()) | Out-Null

# --- Secret 定义: name -> 键集合 ---
$secretKeys = @{}
$secretOrder = New-Object System.Collections.Generic.List[string]
$secretDocs = 0

foreach ($doc in $docs) {
    # 两层扫描: 顶层键(缩进 0) 与次层键(缩进 2)。kustomize 的输出是规范化的
    # (键按字母序, 固定 2 空格缩进), 所以两层就够 —— 但**必须**靠顶层键来
    # 区分 metadata.name 与 stringData 里恰好叫 name 的键。
    $top = ''
    $secretName = $null
    $keys = New-Object System.Collections.Generic.List[string]

    foreach ($line in $doc) {
        if ($line -match '^([A-Za-z0-9_.\/-]+):(.*)$') {
            $top = $Matches[1]
            continue
        }
        if ($line -notmatch '^  ([A-Za-z0-9_.\/-]+):(.*)$') { continue }
        $sub = $Matches[1]
        if ($top -eq 'metadata' -and $sub -eq 'name') {
            $secretName = $Matches[2].Trim()
        } elseif ($top -eq 'stringData' -or $top -eq 'data') {
            $keys.Add($sub) | Out-Null
        }
    }

    if ($top -eq '' ) { continue }
    # 该文档是不是 Secret? 顶层出现过 kind: Secret 就算
    $isSecret = $false
    foreach ($line in $doc) {
        if ($line -match '^kind:\s*Secret\s*$') { $isSecret = $true; break }
    }
    if (-not $isSecret) { continue }

    $secretDocs++
    if (-not $secretName) {
        Write-Host '[FAIL] 构建产物里有一个 Secret 没有 metadata.name —— 解析退化, 无法核对引用。' -ForegroundColor Red
        exit 2
    }
    if (-not $secretKeys.ContainsKey($secretName)) {
        $secretKeys[$secretName] = @{}
        $secretOrder.Add($secretName) | Out-Null
    }
    foreach ($k in $keys) { $secretKeys[$secretName][$k] = $true }
}

# --- secretKeyRef 引用 ---
$refs = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt $lines.Count; $i++) {
    $m = [regex]::Match($lines[$i], '^(\s*)secretKeyRef:\s*$')
    if (-not $m.Success) { continue }
    $baseIndent = $m.Groups[1].Length
    $rName = $null
    $rKey = $null
    for ($j = $i + 1; $j -lt $lines.Count; $j++) {
        $mm = [regex]::Match($lines[$j], '^(\s*)([A-Za-z0-9_.\/-]+):\s*(.*)$')
        if (-not $mm.Success) { break }
        if ($mm.Groups[1].Length -le $baseIndent) { break }
        $field = $mm.Groups[2].Value
        if ($field -eq 'name') { $rName = $mm.Groups[3].Value.Trim() }
        elseif ($field -eq 'key') { $rKey = $mm.Groups[3].Value.Trim() }
    }
    if (-not $rName -or -not $rKey) {
        Write-Host ('[FAIL] 构建产物里有一处 secretKeyRef 缺 name 或 key (第 ' + ($i + 1) + ' 行) —— 解析退化。') -ForegroundColor Red
        exit 2
    }
    $refs.Add([pscustomobject]@{ Name = $rName; Key = $rKey }) | Out-Null
}

# ---------------------------------------------------------------------------
# C. 解析退化守卫 —— 绝不在"什么都没检查到"时假装通过
# ---------------------------------------------------------------------------
if ($refs.Count -eq 0) {
    Write-Host '[FAIL] 构建产物里解析出 0 个 secretKeyRef。' -ForegroundColor Red
    Write-Host '       这既可能是清单真的没有引用, 也可能是**本脚本的正则失配**。' -ForegroundColor Red
    Write-Host '       两者无法区分 -> 本门禁判 INCONCLUSIVE (exit 2), 而不是当成通过。' -ForegroundColor Red
    exit 2
}
if ($secretKeys.Count -eq 0) {
    Write-Host '[FAIL] 构建产物里解析出 0 个 Secret。' -ForegroundColor Red
    Write-Host '       同上: 无法区分"清单里没有 Secret"与"解析失配" -> exit 2。' -ForegroundColor Red
    exit 2
}

# ---------------------------------------------------------------------------
# B. 逐条核对
# ---------------------------------------------------------------------------
Write-Host ("Secret 定义 " + $secretKeys.Count + " 个: " + ($secretOrder -join ', '))
Write-Host ("secretKeyRef 引用 " + $refs.Count + " 处")
Write-Host ''

$problems = New-Object System.Collections.Generic.List[string]
$usedSecrets = @{}

foreach ($ref in $refs) {
    if (-not $secretKeys.ContainsKey($ref.Name)) {
        Write-Host ("  [FAIL] " + $ref.Name + "/" + $ref.Key + "  -> Secret '" + $ref.Name + "' 在构建产物里**不存在**") -ForegroundColor Red
        $problems.Add("secretKeyRef 指向不存在的 Secret '$($ref.Name)' (key=$($ref.Key))") | Out-Null
        continue
    }
    if (-not $secretKeys[$ref.Name].ContainsKey($ref.Key)) {
        Write-Host ("  [FAIL] " + $ref.Name + "/" + $ref.Key + "  -> Secret '" + $ref.Name + "' 里没有这个键 (现有: " + (($secretKeys[$ref.Name].Keys | Sort-Object) -join ', ') + ")") -ForegroundColor Red
        $problems.Add("Secret '$($ref.Name)' 里没有键 '$($ref.Key)' (secretKeyRef 悬空)") | Out-Null
        continue
    }
    $usedSecrets[$ref.Name] = $true
    Write-Host ("  [ OK ] " + $ref.Name + "/" + $ref.Key + "  -> Secret '" + $ref.Name + "' 确有该键") -ForegroundColor DarkGray
}

# 没有消费方的 Secret: 只点名, 不判失败 (im-env-production 目前就没有消费方)
foreach ($s in $secretOrder) {
    if (-not $usedSecrets.ContainsKey($s)) {
        Write-Host ("  [note] Secret '" + $s + "' 目前没有消费方引用它 (不是缺陷, 仅提示)") -ForegroundColor DarkGray
    }
}

Write-Host ''

if ($problems.Count -gt 0) {
    Write-Host ("[FAIL] " + $problems.Count + " 处 secretKeyRef 解析不到") -ForegroundColor Red
    foreach ($p in $problems) { Write-Host ('       - ' + $p) -ForegroundColor Red }
    exit 1
}

Write-Host ('[OK] ' + $refs.Count + ' 处 secretKeyRef 全部解析得到; ' + $secretKeys.Count + ' 个 Secret 定义')
exit 0
