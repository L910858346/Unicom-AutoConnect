#Requires -Version 5.1
<#
    install.ps1 —— 安装开机自启动（默认双保险：计划任务 + 启动文件夹快捷方式）

    两种机制：
      Task           计划任务，登录进桌面后立即运行（可用 -DelaySeconds 加延迟）
      StartupFolder  在“启动”文件夹放快捷方式（完全不需要管理员权限）
      Both           同时安装两者（默认；主脚本自带互斥锁，两者同时触发也不会重复认证）

    用法：
      powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1
      ... -Mode Task | StartupFolder | Both
       ... -DelaySeconds 30        可选：登录后延迟 30 秒再跑（默认 0 = 立即触发）
      ... -RepeatMinutes 3        可选：登录后每 3 分钟再查一次（默认 0 = 不重复，只跑一次）
      ... -RecoveryWindowMinutes 30   重复检查持续多久（配合 -RepeatMinutes 使用）
      ... -DryRun                  只打印将要执行的操作
      ... -Uninstall               卸载（计划任务与启动项一并删除）
#>
[CmdletBinding()]
param(
    [ValidateSet('Task', 'StartupFolder', 'Both')][string]$Mode = 'Both',
    [string]$ConfigPath = '',
    [int]$DelaySeconds = 0,
    [int]$RepeatMinutes = 0,
    [int]$RecoveryWindowMinutes = 30,
    [switch]$DryRun,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$mainScript = Join-Path $root 'src\Connect-CampusNet.ps1'
$taskName = 'Unicom-AutoConnect'
$shortcutName = 'Unicom-AutoConnect.lnk'

if (-not (Test-Path -LiteralPath $mainScript)) { throw "找不到主脚本：$mainScript" }

if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config\config.json' }
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    $example = Join-Path $root 'config\config.example.json'
    if (Test-Path -LiteralPath $example) {
        Copy-Item -LiteralPath $example -Destination $ConfigPath -Force
        Write-Host '[安装] 已由 config.example.json 生成 config\config.json' -ForegroundColor Yellow
    }
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$argumentLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ConfigPath "{1}"' -f $mainScript, $ConfigPath
$startupDir = [Environment]::GetFolderPath('Startup')
$shortcutPath = Join-Path $startupDir $shortcutName

$wantTask = ($Mode -ne 'StartupFolder')
$wantShortcut = ($Mode -ne 'Task')

function Remove-Existing {
    if ($wantTask) {
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task) {
            if ($DryRun) { Write-Host "[DryRun] 删除计划任务 $taskName" }
            else { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false; Write-Host "[安装] 已删除旧计划任务 $taskName" }
        }
    }
    if ($wantShortcut) {
        if (Test-Path -LiteralPath $shortcutPath) {
            if ($DryRun) { Write-Host "[DryRun] 删除启动项 $shortcutPath" }
            else { Remove-Item -LiteralPath $shortcutPath -Force; Write-Host '[安装] 已删除旧启动项' }
        }
    }
}

if ($Uninstall) {
    $wantTask = $true
    $wantShortcut = $true
    Remove-Existing
    Write-Host '[安装] 卸载完成。' -ForegroundColor Green
    exit 0
}

Remove-Existing

if ($DryRun) {
    Write-Host '[DryRun] 将要执行的安装操作：' -ForegroundColor Yellow
    if ($wantTask) {
        Write-Host "         [计划任务] 名称 : $taskName"
        Write-Host "                    执行 : $psExe"
        Write-Host "                    参数 : $argumentLine"
        Write-Host "                    触发 : $(if ($DelaySeconds -gt 0) { "登录时，延迟 $DelaySeconds 秒" } else { '登录进桌面后立即' })"
        Write-Host "                    重复 : $(if ($RepeatMinutes -gt 0) { "每 $RepeatMinutes 分钟（共 $RecoveryWindowMinutes 分钟）" } else { '无' })"
    }
    if ($wantShortcut) {
        Write-Host "         [启动项]   路径 : $shortcutPath"
        Write-Host "                    执行 : $psExe $argumentLine"
    }
    exit 0
}

$taskOk = $false
if ($wantTask) {
    Write-Host '[安装] 正在注册计划任务...' -ForegroundColor Cyan
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argumentLine -WorkingDirectory $root
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    # 默认 0 = 不设 Delay，Windows 登录进桌面后任务立即触发
    if ($DelaySeconds -gt 0) {
        try { $trigger.Delay = ('PT{0}S' -f $DelaySeconds) } catch { Write-Warning "无法设置延迟：$($_.Exception.Message)" }
    }

    if ($RepeatMinutes -gt 0) {
        try {
            # 默认关闭：脚本自己会在 -TimeoutMinutes（默认 15 分钟）内反复重试，
            # 单次运行就足够覆盖“开机 DHCP 没就绪 / 无线掉一次”的情况。
            # 打开重复检查后，每次到点都会新起一个窗口，联网状态下虽然秒退，但仍会闪一下，
            # 所以只有确实需要“掉线后自动重连”时才用 -RepeatMinutes N 显式开启。
            $repParams = @{
                Once               = $true
                At                 = (Get-Date)
                RepetitionInterval = (New-TimeSpan -Minutes $RepeatMinutes)
            }
            if ($RecoveryWindowMinutes -gt 0) {
                $repParams['RepetitionDuration'] = (New-TimeSpan -Minutes $RecoveryWindowMinutes)
            }
            $rep = (New-ScheduledTaskTrigger @repParams).Repetition
            $trigger.Repetition = $rep
        } catch { Write-Warning "无法设置重复间隔：$($_.Exception.Message)" }
    }

    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    try {
        # 注意：这里必须是 ISO8601 字符串。赋 TimeSpan 会被序列化成 00:01:00，
        # 会让 Register-ScheduledTask 报 task XML incorrectly formatted 的错误。
        $settings.RestartInterval = 'PT1M'
        $settings.RestartCount = 3
    } catch { }

    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

    try {
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description '开机自动连接中国联通校园网并后台认证（默认不打开浏览器）' -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Warning "计划任务注册失败：$($_.Exception.Message)"
    }

    # Register-ScheduledTask 有时只写非终止错误，必须回查确认是否真的注册上了
    $registered = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($registered) {
        $taskOk = $true
        $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
        Write-Host "[安装] 计划任务 $taskName 注册成功（$(if ($DelaySeconds -gt 0) { "登录后延迟 $DelaySeconds 秒" } else { '登录进桌面后立即' })自动运行，认证成功后即退出、不再重复运行）$(if ($RepeatMinutes -gt 0) { "；已开启定时复查：$RecoveryWindowMinutes 分钟内每 $RepeatMinutes 分钟一次" })。" -ForegroundColor Green
        if ($info) { Write-Host ("         下次运行时间：{0}" -f $info.NextRunTime) }
    } else {
        Write-Host '[安装] 计划任务未能注册。' -ForegroundColor Yellow
    }
}

if ($wantShortcut) {
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($shortcutPath)
    $sc.TargetPath = $psExe
    $sc.Arguments = $argumentLine
    $sc.WorkingDirectory = $root
    $sc.WindowStyle = 7
    $sc.Description = '校园网自动连接（中国联通 / 后台认证）'
    $sc.Save()
    Write-Host "[安装] 已创建启动项：$shortcutPath" -ForegroundColor Green
}

if ($wantTask -and -not $taskOk -and -not $wantShortcut) {
    Write-Host '[安装] 计划任务与启动项都未安装成功，自启动不可用。' -ForegroundColor Red
} elseif ($wantTask -and -not $taskOk -and $wantShortcut) {
    Write-Host '[安装] 计划任务未注册成功，但启动项已安装，自启动仍可工作。' -ForegroundColor Yellow
}

Write-Host ''
Write-Host '提示：现在可以手动跑一次验证：' -ForegroundColor Cyan
Write-Host ('      powershell -NoProfile -ExecutionPolicy Bypass -File "' + $mainScript + '" -ProbeOnly')
Write-Host ''
