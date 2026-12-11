#Requires -Version 5.1
<#
  红果网页版启动器（替代 open.bat 的桌面入口）
  职责：
    1. 弹出日志窗口，显示更新检查与服务启动日志
    2. 先调用 hongguo-update.ps1 -NoStart -BestEffort 完成更新
    3. 启动 Node 服务并捕获 stdout/stderr 到日志窗口和文件
    4. 服务就绪后自动隐藏日志窗口，常驻系统托盘
    5. 双击托盘图标 → 用默认浏览器打开播放地址；右键菜单：
       打开地址 / 查看日志 / 检查更新 / 退出

  设计要点（2026-12-01 重做）：
    不再分配/操控控制台窗口。Windows 11 的默认终端可能是 Windows Terminal，
    AllocConsole() 创建的是 Terminal 的顶层窗口，GetConsoleWindow() 拿到的句柄
    隐藏不了它，导致"日志窗口收不进托盘"。
    改为自建 WinForms 日志窗口，显示/隐藏完全由本进程控制，不依赖任何
    控制台句柄，也不受系统默认终端影响。
  不依赖 .bat，不依赖第三方模块。
#>
param(
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
# PowerShell 5.1 默认用系统 ANSI/OEM 编码读取子进程 stdout，
# 而 node / 更新脚本输出 UTF-8，不设置这里就会出现中文乱码。
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Root = Split-Path -Parent $PSScriptRoot
$UpdateScript = Join-Path $PSScriptRoot 'hongguo-update.ps1'
$IconPath = Join-Path $Root 'web\hongguo.ico'
$Entry = Join-Path $Root 'server\src\main.js'
$ConfigPath = Join-Path $Root 'server\config\config.json'
$LogPath = Join-Path $Root 'logs\launcher.log'

if (-not (Test-Path -LiteralPath (Split-Path -Parent $LogPath))) {
    New-Item -ItemType Directory -Path (Split-Path -Parent $LogPath) -Force | Out-Null
}
$global:HG_LOG = $LogPath

# ---- 自建日志窗口（黑色终端风格） ----
$script:logForm = New-Object System.Windows.Forms.Form
$script:logForm.Text = '红果网页版 - 启动日志'
$script:logForm.Size = New-Object System.Drawing.Size(920, 560)
$script:logForm.StartPosition = 'CenterScreen'
$script:logForm.BackColor = [System.Drawing.Color]::FromArgb(12, 12, 12)
# 日志窗口永远不在任务栏留图标：无论启动时显示、隐藏、还是服务异常弹回，
# 任务栏都不会出现"命令行窗口"。唤回入口统一走系统托盘。
$script:logForm.ShowInTaskbar = $false
$script:logForm.MinimizeBox = $true
$script:logForm.MaximizeBox = $true

$script:logBox = New-Object System.Windows.Forms.RichTextBox
$script:logBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$script:logBox.ReadOnly = $true
$script:logBox.BorderStyle = [System.Windows.Forms.BorderStyle]::None
$script:logBox.BackColor = [System.Drawing.Color]::FromArgb(12, 12, 12)
$script:logBox.ForeColor = [System.Drawing.Color]::FromArgb(225, 225, 225)
$script:logBox.Font = New-Object System.Drawing.Font('Consolas', 10)
$script:logBox.WordWrap = $false
$script:logBox.ScrollBars = [System.Windows.Forms.RichTextBoxScrollBars]::Vertical
$script:logForm.Controls.Add($script:logBox)
$global:HG_LOGBOX = $script:logBox

# 点 X 只收起窗口，不退出应用（托盘里还能唤回）
# 必须用 param 显式接收事件参数；直接用自动变量 $EventArgs 在部分
# PowerShell 5.1 环境下不是 FormClosingEventArgs，访问 .Cancel 会抛
# "找不到属性 Cancel" 的 .NET 未处理异常。这里再做一次属性存在性判断兜底。
$script:logForm.Add_FormClosing({
    param($sender, $e)
    if ($script:stopping) { return }
    if ($null -ne $e) {
        try {
            if ($null -ne $e.PSObject.Properties['Cancel']) { $e.Cancel = $true }
        } catch {}
    }
    $script:wantVisible = $false
    try { $script:logForm.Hide() } catch {}
})

$script:consoleShown = $false
$script:wantVisible = $false
$script:stopping = $false
$script:appProc = $null
$script:appGoneReported = $false
$script:startupOk = $false

# 播放地址：托盘「双击 / 打开地址」使用。
# - 端口取 api.port（默认 8000）；
# - api.host 为 0.0.0.0 / :: 等通配监听地址时浏览器无法访问，回落 127.0.0.1；
# - IPv6 字面地址补上方括号。
# 注意：$host 是 PowerShell 只读自动变量，这里必须用别的名字。
# 本函数不依赖其他自定义函数，SelfTest 阶段即可安全调用。
function Get-PlayUrl {
    $bindHost = '127.0.0.1'
    $bindPort = 8000
    try {
        if (Test-Path -LiteralPath $ConfigPath) {
            $text = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
            $cfg = $text | ConvertFrom-Json
            if ($cfg.PSObject.Properties.Name -contains 'api') {
                if ($cfg.api.PSObject.Properties.Name -contains 'port') { $bindPort = [int]$cfg.api.port }
                if ($cfg.api.PSObject.Properties.Name -contains 'host') {
                    $h = [string]$cfg.api.host
                    if (-not [string]::IsNullOrWhiteSpace($h)) {
                        if ($h -eq '0.0.0.0' -or $h -eq '::' -or $h -eq '[::]' -or $h -eq '*') {
                            $bindHost = '127.0.0.1'
                        } else {
                            $bindHost = $h
                        }
                    }
                }
            }
        }
    } catch {}
    if ($bindHost -match ':' -and $bindHost -notmatch '^\[') {
        $bindHost = '[' + $bindHost + ']'
    }
    return ('http://{0}:{1}/' -f $bindHost, $bindPort)
}

if ($SelfTest) {
    $ico = New-Object System.Drawing.Icon($IconPath)
    $url = Get-PlayUrl
    $ok = ($null -ne $global:HG_LOGBOX) -and ($ico.Width -gt 0) -and
          ($url -match '^http://') -and ($url -match ':\d+/$')
    $ico.Dispose()
    Write-Host ('SELFTEST ' + $(if ($ok) { 'OK' } else { 'FAIL' }) + ' URL=' + $url)
    if ($ok) { exit 0 } else { exit 1 }
}

function Log([string]$msg, [string]$level = 'INFO') {
    $line = ('[{0:HH:mm:ss}] [{1}] {2}' -f (Get-Date), $level, $msg)
    try {
        $box = $global:HG_LOGBOX
        if ($null -ne $box) {
            $box.AppendText($line + [Environment]::NewLine)
            $box.SelectionStart = $box.TextLength
            $box.ScrollToCaret()
            [System.Windows.Forms.Application]::DoEvents()
        }
    } catch {}
    try { Add-Content -LiteralPath $global:HG_LOG -Value $line -Encoding UTF8 } catch {}
}

# 双击托盘图标 / 右键「打开地址」→ 用系统默认浏览器打开播放页。
function Open-PlayUrl {
    $url = Get-PlayUrl
    try {
        Start-Process -FilePath $url
        Log ('已打开播放地址：' + $url) 'OPEN'
    } catch {
        Log ('打开浏览器失败：' + $_.Exception.Message) 'ERROR'
        try {
            $icon.ShowBalloonTip(4000, '红果网页版',
                ('打开浏览器失败：' + $_.Exception.Message),
                [System.Windows.Forms.ToolTipIcon]::Error)
        } catch {}
        return
    }
    if (-not $script:startupOk) {
        try {
            $icon.ShowBalloonTip(4000, '红果网页版',
                '服务尚未就绪，页面可能无法打开；可点「查看日志」排查。',
                [System.Windows.Forms.ToolTipIcon]::Warning)
        } catch {}
    }
}

function Show-Console {
    $script:wantVisible = $true
    try {
        if (-not $script:logForm.IsHandleCreated) { [void]$script:logForm.Handle }
        $script:logForm.WindowState = [System.Windows.Forms.FormWindowState]::Normal
        $script:logForm.Show()
        $script:logForm.BringToFront()
        $script:logForm.Activate()
        [System.Windows.Forms.Application]::DoEvents()
    } catch {}
    $script:consoleShown = $true
}

function Hide-Console {
    $script:wantVisible = $false
    try {
        [System.Windows.Forms.Application]::DoEvents()
        $script:logForm.Hide()
        [System.Windows.Forms.Application]::DoEvents()
    } catch {}
    $script:consoleShown = $false
}

# ---- 隐藏承载本进程的宿主终端窗口 ----
# Windows 11 把 PowerShell 交给 Windows Terminal 托管时，快捷方式里的
# -WindowStyle Hidden 只对经典 conhost 有效，Terminal 仍会创建顶层窗口，
# 标题继承快捷方式名「红果网页版」，最小化后依然占任务栏。
# 这里在启动早期主动枚举并隐藏它；日志展示完全由自建 WinForms 窗口负责，
# 不依赖这个终端窗口，隐藏后托盘功能不受影响。
Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class HgHostConsole {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder s, int max);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder s, int max);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
'@
# 启动后 90 秒内持续兜底，覆盖 Terminal 延迟建窗或被事件重新显示的情况
$script:hideHostUntil = (Get-Date).AddSeconds(90)
function Hide-HostConsole {
    if ((Get-Date) -gt $script:hideHostUntil) { return }
    $hits = New-Object System.Collections.Generic.List[string]
    $cb = [HgHostConsole+EnumProc]{
        param($h, $l)
        try {
            if ([HgHostConsole]::IsWindowVisible($h)) {
                $t = New-Object System.Text.StringBuilder 512
                [void][HgHostConsole]::GetWindowText($h, $t, $t.Capacity)
                $c = New-Object System.Text.StringBuilder 256
                [void][HgHostConsole]::GetClassName($h, $c, $c.Capacity)
                $cls = $c.ToString()
                if ((($cls -eq 'CASCADIA_HOSTING_WINDOW_CLASS') -or ($cls -eq 'ConsoleWindowClass')) -and
                    ($t.ToString() -match '红果网页版')) {
                    [void][HgHostConsole]::ShowWindow($h, 0)
                    $hits.Add(($cls + '/' + $t.ToString()))
                }
            }
        } catch {}
        return $true
    }
    [void][HgHostConsole]::EnumWindows($cb, [IntPtr]::Zero)
    if ($hits.Count -gt 0) { Log ('已隐藏宿主终端窗口：' + ($hits -join '; ')) }
}

function Find-Node {
    $bundled = Join-Path $Root 'node\node.exe'
    if (Test-Path -LiteralPath $bundled) { return $bundled }
    if ($env:NODE_HOME) {
        $c = Join-Path $env:NODE_HOME 'node.exe'
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $c = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($null -ne $c -and $c.Source) { return $c.Source }
    return $null
}

function Get-ApiPort {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return 8000 }
    try {
        $text = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
        $cfg = $text | ConvertFrom-Json
        if ($cfg.PSObject.Properties.Name -contains 'api' -and $cfg.api.PSObject.Properties.Name -contains 'port') {
            return [int]$cfg.api.port
        }
    } catch {}
    return 8000
}

$script:apiPort = Get-ApiPort

function Stop-Existing {
    $node = Find-Node
    if (-not $node) { return }
    try {
        & $node $Entry --stop 2>&1 | ForEach-Object { Log ([string]$_) 'STOP' }
    } catch {
        Log ('清理旧实例失败：' + $_.Exception.Message) 'WARN'
    }
}

function Wait-Ready([int]$port, [int]$seconds, $proc) {
    for ($i = 0; $i -lt $seconds * 4; $i++) {
        if ($null -ne $proc -and $proc.HasExited) { return $false }
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(250, $false)) {
                $c.EndConnect($iar)
                return $true
            }
        } catch {
        } finally {
            $c.Close()
        }
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Run-Updater {
    Log '开始检查更新...'
    if (-not (Test-Path -LiteralPath $UpdateScript)) {
        Log '更新脚本不存在，跳过更新检查。' 'WARN'
        return
    }
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $UpdateScript -NoStart -BestEffort 2>&1 |
            ForEach-Object { Log ([string]$_) 'UPDATE' }
    } catch {
        Log ('更新检查失败：' + $_.Exception.Message) 'ERROR'
    }
    Log '更新检查结束。'
}

function Start-App {
    $node = Find-Node
    if (-not $node) {
        Log '未找到 Node 运行时，服务无法启动。' 'ERROR'
        return $false
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $node
    $psi.Arguments = '"' + $Entry + '"'
    $psi.WorkingDirectory = $Root
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    # 关键：node 输出 UTF-8，必须显式告知 .NET，否则中文乱码
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $script:appProc = $p

    Register-ObjectEvent -InputObject $p -EventName OutputDataReceived -Action {
        if ($EventArgs.Data) {
            try {
                $box = $global:HG_LOGBOX
                if ($null -ne $box) {
                    $box.AppendText([string]$EventArgs.Data + [Environment]::NewLine)
                    $box.SelectionStart = $box.TextLength
                    $box.ScrollToCaret()
                }
            } catch {}
            try { Add-Content -LiteralPath $global:HG_LOG -Value ([string]$EventArgs.Data) -Encoding UTF8 } catch {}
        }
    } | Out-Null
    Register-ObjectEvent -InputObject $p -EventName ErrorDataReceived -Action {
        if ($EventArgs.Data) {
            try {
                $box = $global:HG_LOGBOX
                if ($null -ne $box) {
                    $box.AppendText([string]$EventArgs.Data + [Environment]::NewLine)
                    $box.SelectionStart = $box.TextLength
                    $box.ScrollToCaret()
                }
            } catch {}
            try { Add-Content -LiteralPath $global:HG_LOG -Value ([string]$EventArgs.Data) -Encoding UTF8 } catch {}
        }
    } | Out-Null

    [void]$p.Start()
    $p.BeginOutputReadLine()
    $p.BeginErrorReadLine()
    Log ('服务已启动，PID ' + $p.Id)
    return $true
}

function Stop-App {
    $p = $script:appProc
    if ($null -eq $p) { return }
    if (-not $p.HasExited) {
        try {
            $node = Find-Node
            if ($node) {
                & $node $Entry --stop 2>&1 | ForEach-Object { Log ([string]$_) 'STOP' }
            }
            if (-not $p.WaitForExit(3000)) { $p.Kill() }
        } catch {
            try { $p.Kill() } catch {}
        }
    }
    Log '服务已停止。'
}

# ================= 主流程 =================
$icon = $null
$menu = $null
$timer = $null
$ctx = $null

try {
    Show-Console
    Log '红果网页版启动器已启动。'
    # 立刻隐藏承载本进程的 Terminal 窗口（Windows Terminal 接管 -WindowStyle Hidden）
    Hide-HostConsole

    Run-Updater

    # 先清掉遗留实例，避免 EADDRINUSE 让本次启动直接失败
    Stop-Existing

    $script:startupOk = $false
    if (-not (Start-App)) {
        Log '启动失败，详情见托盘日志。' 'ERROR'
    } else {
        if (Wait-Ready $script:apiPort 30 $script:appProc) {
            $script:startupOk = $true
            Log ('服务已就绪，端口 ' + $script:apiPort)
        } else {
            Log ('端口 ' + $script:apiPort + ' 未就绪或服务进程已退出，请查看日志。') 'WARN'
        }
    }

    # ---- 托盘 ----
    $icon = New-Object System.Windows.Forms.NotifyIcon
    $icon.Icon = New-Object System.Drawing.Icon($IconPath)
    $icon.Text = '红果网页版（双击打开播放页）'
    $icon.Visible = $false

    # 右键菜单：打开地址 / 查看日志 / 检查更新 / 退出
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $miOpen = $menu.Items.Add('打开地址')
    $miLog = $menu.Items.Add('查看日志')
    $miCheck = $menu.Items.Add('检查更新')
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    $miExit = $menu.Items.Add('退出')
    $icon.ContextMenuStrip = $menu

    # 左键双击托盘图标：直接打开浏览器播放地址
    $icon.Add_DoubleClick({ Open-PlayUrl })
    $miOpen.Add_Click({ Open-PlayUrl })
    $miLog.Add_Click({ Show-Console })

    $miCheck.Add_Click({
        Show-Console
        Run-Updater
        if ($null -ne $script:appProc -and $script:appProc.HasExited) {
            Log '更新后重新启动服务...'
            $script:appGoneReported = $false
            Start-App | Out-Null
            Wait-Ready $script:apiPort 30 $script:appProc | Out-Null
        }
        Start-Sleep -Seconds 2
        Hide-Console
    })

    $miExit.Add_Click({
        $script:stopping = $true
        Stop-App
        $icon.Visible = $false
        [System.Windows.Forms.Application]::ExitThread()
    })

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 700
    $timer.Add_Tick({
        # 兜底：只要处于"应收起"状态，就反复确保窗口不可见。
        # 任何 WinForms/终端事件把窗口重新显示出来，下一个 tick 都会再收起。
        if (-not $script:stopping -and -not $script:wantVisible -and $script:logForm.Visible) {
            try { $script:logForm.Hide() } catch {}
        }
        # 兜底隐藏宿主 Terminal 窗口：Windows Terminal 可能在启动后才建窗，
        # 或被某些事件重新显示，这里持续检查（90 秒后自动停止）。
        Hide-HostConsole
        if ($script:stopping -or $script:appGoneReported) { return }
        if ($null -ne $script:appProc -and $script:appProc.HasExited) {
            $script:appGoneReported = $true
            $script:startupOk = $false
            # 不再弹回日志窗口打断用户；改用托盘气泡提示，日志写文件。
            Log '服务进程已退出；可通过托盘「检查更新」重试，或「退出」关闭启动器。' 'WARN'
            try {
                $icon.ShowBalloonTip(4000, '红果网页版',
                    '服务已退出，可在托盘「检查更新」重试或「退出」。',
                    [System.Windows.Forms.ToolTipIcon]::Warning)
            } catch {}
        }
    })
    $timer.Start()

    $icon.Visible = $true
    if ($script:startupOk) {
        Log '日志窗口即将收进系统托盘；双击托盘图标可打开播放地址，右键菜单可查看日志 / 检查更新 / 退出。'
        Start-Sleep -Seconds 2
        Hide-Console
    } else {
        Log '服务未就绪，日志窗口保持打开；托盘菜单仍可使用。' 'WARN'
    }

    $ctx = New-Object System.Windows.Forms.ApplicationContext
    # 绑定主窗体：即使日志窗口隐藏，消息循环也持续运行，托盘图标常驻。
    # 日志窗口的 FormClosing 已被取消（点 X 只隐藏），不会误触发退出。
    $ctx.MainForm = $script:logForm
    [System.Windows.Forms.Application]::Run($ctx)
} catch {
    Log ('启动器出错：' + $_.Exception.Message) 'ERROR'
    Show-Console
} finally {
    if ($null -ne $timer) { $timer.Stop(); $timer.Dispose() }
    if ($null -ne $icon) { $icon.Visible = $false; $icon.Dispose() }
    if ($null -ne $menu) { $menu.Dispose() }
    if ($null -ne $script:appProc -and -not $script:appProc.HasExited) {
        try { $script:appProc.Kill() } catch {}
    }
    if ($null -ne $script:logForm) {
        try { $script:logForm.Close(); $script:logForm.Dispose() } catch {}
    }
}
