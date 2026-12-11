#Requires -Version 5.1
<#
  hongguo-web 增量更新引擎（Windows PowerShell 5.1+ / PowerShell 7）
  放置位置：安装目录的 scripts\ 下（与 start.bat、stop.bat 同级）。

  调用方式：
    powershell -ExecutionPolicy Bypass -File scripts\hongguo-update.ps1 [-Check] [-To x.y.z] [-Force] [-NoRestart] [-NoStart] [-BestEffort]

  由 hongguo-update.bat 双击调用；open.bat 启动时用 -NoStart -BestEffort 调用：
    -NoStart    停服、备份、替换文件，但不负责拉起（由 open.bat 接着 start.bat）
    -BestEffort 网络/检查失败时只警告并以 0 退出，保证启动流程不被更新卡住

  关键改进（v2）：
    1. 所有联网下载在服务仍在运行时完成，停服窗口只剩本地文件搬运
    2. 不再经过带 pause 的 stop.bat / start.bat，直接调用 node --stop
    3. 更新后以独立窗口启动服务，并短暂探测端口就绪，不阻塞本脚本
    4. 切换失败自动从备份回滚，当前运行实例不会被留在半更新状态

  自动更新默认追踪上游仓库 sunnysky123/hongguo-web，本 fork 专属文件
  （launcher.ps1 / hongguo-update* / hongguo-web-autoupdate* / hongguo.ico 等）
  永远不会从上游覆盖；本地配置、密钥、node\ 运行时同样不被触碰。

  只下载两个版本之间实际变化的文件，node\ 运行时与本地配置不被触碰。
  安装根目录默认取本脚本所在目录的上一级；也可用 -Root 显式指定。
#>
param(
    [string]$Root = '',
    [string]$Repo = 'sunnysky123/hongguo-web',
    [string]$To = '',
    [switch]$Check,
    [switch]$Force,
    [switch]$NoRestart,
    [switch]$NoStart,
    [switch]$BestEffort
)

# ---- 控制台编码（避免中文乱码）----
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

$ErrorActionPreference = 'Stop'
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

function Say([string]$msg, [string]$color = 'Gray') { Write-Host $msg -ForegroundColor $color }
function Ok([string]$msg)   { Say $msg 'Green' }
function Warn([string]$msg) { Say $msg 'Yellow' }
function Err([string]$msg)  { Say $msg 'Red' }

function Fail([string]$msg, [int]$code = 1) {
    Err $msg
    exit $code
}

# 启动联动模式：网络失败不算致命，但绝不改动本地文件
function SoftFail([string]$msg) {
    if ($BestEffort) { Warn ("[跳过更新] " + $msg); exit 0 }
    Fail $msg
}

# ---- 版本比较：逐段数字，返回 -1 / 0 / 1 ----
function Compare-Version([string]$a, [string]$b) {
    $pa = ($a.TrimStart('v')) -split '\.'
    $pb = ($b.TrimStart('v')) -split '\.'
    $n = [Math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $na = 0; $nb = 0
        if ($i -lt $pa.Count) { [void][int]::TryParse($pa[$i], [ref]$na) }
        if ($i -lt $pb.Count) { [void][int]::TryParse($pb[$i], [ref]$nb) }
        if ($na -lt $nb) { return -1 }
        if ($na -gt $nb) { return 1 }
    }
    return 0
}

function Invoke-GitHubJson([string]$url) {
    $resp = $null
    try {
        $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30 `
            -Headers @{ 'User-Agent' = 'hongguo-update'; 'Accept' = 'application/vnd.github+json' }
    } catch {
        throw "访问 GitHub 失败：$($_.Exception.Message)。请检查网络（GitHub 在部分网络下需要代理），稍后重试。"
    }
    return ($resp.Content | ConvertFrom-Json)
}

# ---- Read JSON file: force UTF-8 (Windows PowerShell 5.1 reads as system ANSI by default, breaking CJK JSON) ----
function Read-JsonFile([string]$path) {
    $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $text = $text.TrimStart([char]0xFEFF)
    return ($text | ConvertFrom-Json)
}

# ---- 下载单个文件：api.github.com 优先（国内可达），raw 源回退；先下到临时文件再替换 ----
function Get-RemoteFile([string]$relPath, [string]$rawUrl, [string]$dest) {
    $tmp = $dest + '.download'
    $enc = $relPath -replace ' ', '%20'
    $apiUrl = "https://api.github.com/repos/$Repo/contents/$enc`?ref=v$target"
    foreach ($u in @($apiUrl, $rawUrl)) {
        try {
            if ($u -eq $apiUrl) {
                $resp = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 30 `
                    -Headers @{ 'User-Agent' = 'hongguo-update'; 'Accept' = 'application/vnd.github+json' }
                $meta = $resp.Content | ConvertFrom-Json
                if (-not $meta.content -or $meta.encoding -ne 'base64') { continue }
                $bytes = [Convert]::FromBase64String(($meta.content -replace '\s', ''))
                [System.IO.File]::WriteAllBytes($tmp, $bytes)
            } else {
                Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 60 `
                    -Headers @{ 'User-Agent' = 'hongguo-update' } -OutFile $tmp
            }
            Move-Item -LiteralPath $tmp -Destination $dest -Force
            return
        } catch {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            if ($u -eq $rawUrl) { throw "下载失败（两种通道均不可用）：$relPath。$($_.Exception.Message)" }
        }
    }
}

# ---- 复用 start.bat 的 Node 查找顺序：随包 node\ > NODE_HOME > PATH ----
function Find-Node {
    $bundled = Join-Path $Root 'node\node.exe'
    if (Test-Path -LiteralPath $bundled) { return $bundled }
    if ($env:NODE_HOME) {
        $candidate = Join-Path $env:NODE_HOME 'node.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and $cmd.Source) { return $cmd.Source }
    return $null
}

# ---- 端口就绪探测（不依赖 curl / PowerShell 7）----
function Test-Port([int]$port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(300, $false)) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

# ================== 主流程 ==================
try {

# ---- 安装根目录：-Root 优先；否则取脚本所在目录（在 scripts\ 下则取上一级）----
if (-not $Root) {
    $here = $PSScriptRoot
    if (-not $here) { $here = (Get-Location).Path }
    if ((Split-Path -Leaf $here) -ieq 'scripts') { $here = Split-Path -Parent $here }
    $Root = $here
}
$resolved = Resolve-Path -LiteralPath $Root -ErrorAction SilentlyContinue
if ($null -eq $resolved) { Fail "目录不存在：$Root" }
$Root = $resolved.Path

$pkgPath = Join-Path $Root 'package.json'
if (-not (Test-Path -LiteralPath $pkgPath)) {
    Fail ("在 $Root 找不到 package.json。请把 hongguo-update.bat 和 hongguo-update.ps1 放进安装目录的 scripts\ 下（能看到 web\ server\ scripts\ 的目录里的 scripts\）再运行；" +
          "也可以用 -Root 手动指定安装目录。")
}
$pkg = Read-JsonFile $pkgPath
$local = [string]$pkg.version
Say "本地版本：$local    安装目录：$Root"

# ---- 目标版本 ----
try {
    $tags = Invoke-GitHubJson "https://api.github.com/repos/$Repo/tags?per_page=100"
} catch {
    SoftFail $_.Exception.Message
}
if ($tags -isnot [System.Array] -or $tags.Count -eq 0) { SoftFail "未获取到 $Repo 的版本标签。" }

if ($To -ne '') {
    $target = $To.TrimStart('v')
    $hit = $false
    foreach ($t in $tags) { if ($t.name -eq "v$target" -or $t.name -eq $target) { $hit = $true; break } }
    if (-not $hit) {
        $all = ($tags | ForEach-Object { $_.name }) -join ' '
        Fail "目标版本 $target 不存在。可用版本：$all"
    }
} else {
    $target = $null
    foreach ($t in $tags) {
        $v = $t.name.TrimStart('v')
        if ($null -eq $target -or (Compare-Version $v $target) -gt 0) { $target = $v }
    }
}

$cmpLocal = Compare-Version $local $target
if ($cmpLocal -eq 0) { Ok "已是最新版（$local），无需更新。"; exit 0 }
if ($cmpLocal -gt 0) { Warn "本地版本 $local 高于目标版本 $target，不执行降级。"; exit 0 }
Say "目标版本：$target（发现新版本）"

# ---- 差异对比 ----
Say "正在对比 $local -> $target 的文件差异..."
try {
    $cmp = Invoke-GitHubJson "https://api.github.com/repos/$Repo/compare/v$local...v$target"
} catch {
    SoftFail $_.Exception.Message
}
if ($cmp.PSObject.Properties.Name -notcontains 'files') {
    SoftFail "对比 v$local...v$target 失败（本地版本号没有对应标签？）。请改用发行包整体更新。"
}
$files = @($cmp.files)
if ($files.Count -eq 0) { Warn "对比结果为空。"; exit 0 }
if ($cmp.truncated) { Warn "注意：版本间隔较大，GitHub 只返回了部分差异文件，建议改用发行包整体更新。" }

# ---- 过滤：运行时 / 本地状态 / 用户配置 ----
$skipPatterns = @(
    '^node[/\\]',
    '^\.github[/\\]',
    '^screenshot[/\\]',
    '^scripts[/\\]pack\.sh',
    '^dist[/\\]',
    '^\.pack-cache[/\\]',
    '^server[/\\]config[/\\]apikeys\.json$',
    # 本 fork 特有的启动器 / 更新器 / 图标 / 属性文件：上游更新不得覆盖
    '^\.gitattributes$',
    '^\.gitignore$',
    '^scripts[/\\]launcher\.ps1$',
    '^scripts[/\\]hongguo-update\.(ps1|bat)$',
    '^scripts[/\\]open\.bat$',
    '^scripts[/\\]merge-upstream\.(sh|bat)$',
    '^scripts[/\\]hongguo-web-autoupdate',
    '^scripts[/\\]hongguo-web\.service$',
    '^web[/\\]hongguo\.ico$',
    # 播放器设置直接改在三份上游前端文件里，必须同样保护，否则上游发版会覆盖
    '^web[/\\](index\.html|styles\.css|app\.js)$'
)
$protected = @('server/config/config.json')

$plan = @()
foreach ($f in $files) {
    $name = $f.filename -replace '\\', '/'
    $skip = $false
    foreach ($p in $skipPatterns) { if ($name -match $p) { $skip = $true; break } }
    if ((-not $skip) -and ($protected -contains $name) -and (-not $Force)) {
        Warn "跳过本地配置（如需同步上游请加 -Force）：$name"
        $skip = $true
    }
    if ($skip) { continue }
    $oldName = ''
    if ($f.PSObject.Properties.Name -contains 'previous_filename' -and $f.previous_filename) {
        $oldName = $f.previous_filename -replace '\\', '/'
    }
    $plan += [PSCustomObject]@{
        Status = [string]$f.status
        File   = $name
        Old    = $oldName
        Url    = [string]$f.raw_url
    }
}

if ($plan.Count -eq 0) { Ok "没有需要更新的文件。"; exit 0 }

Say ''
Say "将要执行的变更："
foreach ($p in $plan) {
    $tag = '[修改]'
    if ($p.Status -eq 'added') { $tag = '[新增]' }
    elseif ($p.Status -eq 'removed') { $tag = '[删除]' }
    elseif ($p.Status -eq 'renamed') { $tag = '[改名]' }
    Say "  $tag $($p.File)" 'Cyan'
}
Say ''

if ($Check) { Ok "（-Check 模式）以上就是全部差异，未做任何改动。"; exit 0 }

# ---- 备份目录 + 下载暂存区 ----
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupDir = Join-Path $Root ("backup/update-" + $stamp)
$stageDir = Join-Path $backupDir 'staging'
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

# ---- 关键优化：服务保持运行，先把所有新文件下载到暂存区 ----
Say ''
Say "正在后台下载新文件（服务保持运行）..."
$dlFail = 0
foreach ($p in $plan) {
    if ($p.Status -eq 'removed') { continue }
    $stageFile = Join-Path $stageDir $p.File
    $dir = Split-Path -Parent $stageFile
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    try {
        Get-RemoteFile $p.File $p.Url $stageFile
        if ((Get-Item -LiteralPath $stageFile).Length -le 0) { throw '下载结果为空文件' }
        Ok "已下载：$($p.File)"
    } catch {
        $dlFail++
        Err "下载失败：$($p.File) —— $($_.Exception.Message)"
    }
}
if ($dlFail -gt 0) {
    SoftFail "有 $dlFail 个文件下载失败，未改动任何本地文件，当前服务继续运行。"
}
Ok "新文件已全部就绪，开始切换。"

# ---- 停服务：直接调用 node --stop，绕开带 pause 的 stop.bat ----
$node = Find-Node
$willStop = (-not $NoRestart)
$willStart = $willStop -and (-not $NoStart)
if ($willStop) {
    if ($null -ne $node) {
        Say "停止当前服务..."
        try { & $node (Join-Path $Root 'server\src\main.js') --stop | Out-Null } catch { Warn "停止时出错：$($_.Exception.Message)" }
    } else {
        Warn "未找到 Node 运行时，跳过停止；若服务正在运行，文件替换可能失败。"
    }
}

# ---- 备份原文件 ----
foreach ($p in $plan) {
    foreach ($rel in @($p.File, $p.Old)) {
        if (-not $rel) { continue }
        $localFile = Join-Path $Root $rel
        if (Test-Path -LiteralPath $localFile) {
            $dest = Join-Path $backupDir $rel
            $destDir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            Copy-Item -LiteralPath $localFile -Destination $dest -Force
        }
    }
}
Ok "已备份原文件到：$backupDir"

# ---- 从暂存区快速切换（纯本地操作，秒级完成）----
$applied = New-Object System.Collections.Generic.List[string]
try {
    foreach ($p in $plan) {
        $localFile = Join-Path $Root $p.File
        if ($p.Status -eq 'removed') {
            if (Test-Path -LiteralPath $localFile) {
                Remove-Item -LiteralPath $localFile -Force
                $applied.Add($p.File)
            }
            Warn "已删除：$($p.File)"
            continue
        }
        $stageFile = Join-Path $stageDir $p.File
        $dir = Split-Path -Parent $localFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Move-Item -LiteralPath $stageFile -Destination $localFile -Force
        $applied.Add($p.File)
        Ok "已更新：$($p.File)"
        if ($p.Old -and $p.Old -ne $p.File) {
            $oldFile = Join-Path $Root $p.Old
            if (Test-Path -LiteralPath $oldFile) {
                Remove-Item -LiteralPath $oldFile -Force
                $applied.Add($p.Old)
                Warn "已移除旧文件：$($p.Old)"
            }
        }
    }
} catch {
    Err "切换失败：$($_.Exception.Message)；正在回滚..."
    foreach ($rel in $applied) {
        $src = Join-Path $backupDir $rel
        $dst = Join-Path $Root $rel
        if (Test-Path -LiteralPath $src) {
            $d = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            Copy-Item -LiteralPath $src -Destination $dst -Force
        } elseif (Test-Path -LiteralPath $dst) {
            Remove-Item -LiteralPath $dst -Force
        }
    }
    Fail "已回滚到更新前状态，原文件仍在 $backupDir。"
}

try { Remove-Item -LiteralPath $stageDir -Recurse -Force } catch {}

# ---- 拉起服务：独立窗口 + 端口就绪探测，不阻塞更新脚本 ----
if ($willStart -and $null -ne $node) {
    $entry = Join-Path $Root 'server\src\main.js'
    Say "启动服务..."
    try {
        Start-Process -FilePath $node -ArgumentList @("`"$entry`"") -WorkingDirectory $Root -WindowStyle Normal | Out-Null
        $port = 8000
        $cfgPath = Join-Path $Root 'server\config\config.json'
        if (Test-Path -LiteralPath $cfgPath) {
            $cfg = Read-JsonFile $cfgPath
            if ($cfg.PSObject.Properties.Name -contains 'api' -and $cfg.api.PSObject.Properties.Name -contains 'port') {
                $port = [int]$cfg.api.port
            }
        }
        $ready = $false
        for ($i = 0; $i -lt 40; $i++) {
            if (Test-Port $port) { $ready = $true; break }
            Start-Sleep -Milliseconds 250
        }
        if ($ready) { Ok "服务已就绪（端口 $port）。" }
        else { Warn "服务已拉起，但端口 $port 尚未就绪，请查看新弹出的服务窗口。" }
    } catch {
        Warn "自动启动失败：$($_.Exception.Message)；请手动运行 scripts\start.bat。"
    }
}

$newVer = (Read-JsonFile $pkgPath).version
Say ''
Ok "更新完成：$local -> $newVer"
Warn "提示：server/config/config.json 为本地配置，默认不覆盖；如需与上游同步请加 -Force。"

} catch {
    Err ("运行出错：" + $_.Exception.Message)
    exit 1
}
