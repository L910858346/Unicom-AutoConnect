#Requires -Version 5.1
<#
    status.ps1 —— 一键诊断 + 交互式配置
    用法：powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\status.ps1
          ... -SkipSetup   只诊断，不自动填 SSID、不询问账号密码

    双击运行时会自动完成三件事（可分别用开关跳过）：
      1) config\config.json 不存在时自动从 config.example.json 生成；
      2) 自动把“本机当前已连接的 SSID”写进配置文件：
         占位值 / 空列表会被直接替换；已有目标且不是当前网络时，把当前 SSID 置顶为优先；
      3) 账号 / 密码为空或仍是 YOUR_* 占位值时，交互询问并在控制台里手动输入，
         写回 autoLogin.username / autoLogin.password（直接回车 = 保持现状不修改）。
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$SkipSetup
)

$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'src\CampusNet.psm1') -Force

function Test-CampusPlaceholder {
    param([string]$Value)
    if (-not $Value -or -not $Value.Trim()) { return $true }
    if ([string]$Value -like 'YOUR_*') { return $true }
    return $false
}

function Read-CampusSecret {
    <#
        掩码读取密码（输入不回显）；控制台输入被重定向（非交互）时返回空串。
    #>
    param([string]$Prompt)
    try {
        $sec = Read-Host -Prompt $Prompt -AsSecureString
        if (-not $sec -or $sec.Length -eq 0) { return '' }
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { return '' }
}

# 1. 配置文件：优先 config.json（不存在时自动从模板生成）
if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config\config.json' }
try {
    $ConfigPath = Initialize-CampusConfigFile -Path $ConfigPath
} catch {
    $ConfigPath = Join-Path $root 'config\config.example.json'
}
$config = Get-CampusConfig -Path $ConfigPath

if (-not $SkipSetup) {
    $changed = @()

    # 2. 自动把本机当前已连接的 SSID 写进配置
    try {
        $wl = Get-WlanStatus
        $current = [string]$wl.Ssid
        if ($current) {
            $cfgList = @($config.ssid | Where-Object { $_ -and ([string]$_).Trim() })
            $allPlaceholder = $true
            foreach ($s in $cfgList) { if (-not (Test-CampusPlaceholder -Value ([string]$s))) { $allPlaceholder = $false } }
            if ($cfgList.Count -eq 0 -or $allPlaceholder) {
                Set-CampusConfigFile -Path $ConfigPath -Ssid @($current) | Out-Null
                $changed += "SSID 已写入：$current（原为占位值 / 空）"
            } elseif (-not ($cfgList -contains $current)) {
                Set-CampusConfigFile -Path $ConfigPath -Ssid (@($current) + $cfgList) | Out-Null
                $changed += "SSID 已置顶：$current（原有列表保留在后）"
            }
            if (Test-CampusPlaceholder -Value ([string]$config.profileName)) {
                Set-CampusConfigFile -Path $ConfigPath -ProfileName $current | Out-Null
                $changed += "profileName 已写入：$current"
            }
        } else {
            Write-Host '[配置] 当前没有已连接的无线网络，跳过自动填写 SSID。' -ForegroundColor Yellow
        }
    } catch {
        Write-Warning "自动填写 SSID 失败：$($_.Exception.Message)"
    }

    # 3. 账号 / 密码为空或占位值时，交互询问并写回 username / password
    $user = [string]$config.autoLogin.username
    $pass = [string]$config.autoLogin.password
    $needUser = Test-CampusPlaceholder -Value $user
    $needPass = Test-CampusPlaceholder -Value $pass
    if ($needUser -or $needPass) {
        $stdinRedirected = $false
        try { $stdinRedirected = [Console]::IsInputRedirected } catch { }
        if ($stdinRedirected) {
            Write-Host ''
            Write-Host '检测到输入被重定向（非交互环境），跳过账号密码输入。' -ForegroundColor Yellow
            Write-Host '请在真实控制台里双击运行 scripts\status.cmd，或手工编辑 config\config.json 的 autoLogin.username / autoLogin.password。' -ForegroundColor Yellow
        } else {
            try {
                Write-Host ''
                Write-Host '------------ 填写认证账号 / 密码 ------------' -ForegroundColor Cyan
                Write-Host '（直接回车 = 保持现状不修改；只写进本机 config.json，密码输入时不会回显）'

                $promptUser = '认证账号 (username)'
                if ($needUser) { $promptUser += ' [必填]' }
                else { $promptUser += " [当前: $user，回车不变]" }
                $readUser = Read-Host -Prompt $promptUser
                $newUser = $null
                if ([string]$readUser -and ([string]$readUser).Trim()) { $newUser = ([string]$readUser).Trim() }

                $newPass = $null
                if ($newUser -or -not $needUser) {
                    $promptPass = '认证密码 (password)'
                    if ($needPass) { $promptPass += ' [必填]' }
                    else { $promptPass += ' [回车不变]' }
                    $readPass = Read-CampusSecret -Prompt $promptPass
                    if ($readPass) { $newPass = $readPass }
                }

                if ($newUser -or $newPass) {
                    $setArgs = @{ Path = $ConfigPath }
                    if ($newUser) { $setArgs['Username'] = $newUser }
                    if ($newPass) { $setArgs['Password'] = $newPass }
                    Set-CampusConfigFile @setArgs | Out-Null
                    $changed += '账号 / 密码已写入 config.json'
                } else {
                    Write-Host '（本次未输入新值，账号密码保持原样）' -ForegroundColor Yellow
                }
            } catch {
                Write-Warning "交互输入失败（非交互环境？）：$($_.Exception.Message)。账号密码保持原样。"
            }
        }
    }

    if ($changed.Count -gt 0) {
        Write-Host ''
        foreach ($c in $changed) { Write-Host ("[配置] {0}" -f $c) -ForegroundColor Green }
        Write-Host ("[配置] 已保存：{0}" -f $ConfigPath) -ForegroundColor DarkGray
    }

    # 重新加载配置，让下面的诊断显示最新值
    $config = Get-CampusConfig -Path $ConfigPath
}

$logFile = Get-CampusLogFile -Config $config

Show-CampusDiagnostics -Config $config -LogFile $logFile

Write-Host '------------ 开机自启动 ------------' -ForegroundColor Cyan
$task = Get-ScheduledTask -TaskName 'Unicom-AutoConnect' -ErrorAction SilentlyContinue
if ($task) {
    $info = Get-ScheduledTaskInfo -TaskName 'Unicom-AutoConnect' -ErrorAction SilentlyContinue
    Write-Host ("计划任务      : 已注册（状态 {0}）" -f $task.State)
    $taskArgs = ''
    if ($task.Actions) { $taskArgs = [string]$task.Actions[0].Arguments }
    $expectedScript = Join-Path $root 'src\Connect-CampusNet.ps1'
    if ($taskArgs -and ($taskArgs -match [regex]::Escape($expectedScript))) {
        Write-Host '任务脚本      : 指向本项目'
    } else {
        Write-Host ("任务脚本      : {0}" -f $(if ($taskArgs) { $taskArgs } else { '(未知)' })) -ForegroundColor Yellow
        if ($taskArgs) {
            Write-Host '警告：该计划任务不是本项目注册的（可能指向旧项目），安装前请先卸载 / 删除旧任务。' -ForegroundColor Yellow
        }
    }
    if ($info) {
        Write-Host ("上次运行      : {0}   结果 0x{1:X}" -f $info.LastRunTime, $info.LastTaskResult)
        Write-Host ("下次运行      : {0}" -f $info.NextRunTime)
    }
} else {
    Write-Host '计划任务      : 未注册（可运行 scripts\install.ps1）'
}
$shortcutPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'Unicom-AutoConnect.lnk'
Write-Host ("启动文件夹    : {0}" -f $(if (Test-Path -LiteralPath $shortcutPath) { '已安装快捷方式' } else { '未安装' }))
Write-Host ''

Write-Host '------------ 最近日志（15 行）------------' -ForegroundColor Cyan
$logDir = [string]$config.logging.directory
$latest = Get-ChildItem -LiteralPath $logDir -Filter 'connect-*.log' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($latest) {
    Get-Content -LiteralPath $latest.FullName -Tail 15 -Encoding UTF8
    Write-Host ("（文件：{0}）" -f $latest.FullName) -ForegroundColor DarkGray
} else {
    Write-Host '（还没有日志，先跑一次 run-now.cmd）'
}
Write-Host ''
