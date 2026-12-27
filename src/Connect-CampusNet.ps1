#Requires -Version 5.1
<#
    Connect-CampusNet.ps1
    开机 / 登录后自动连接中国联通校园网（YOUR_CAMPUS_SSID），
    默认直接在后台完成门户认证（portal-form 模式），不打开浏览器。

    用法：
        powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Connect-CampusNet.ps1
        ... -ProbeOnly            只探测，不做任何改动
        ... -NoBrowser            即使配置里启用了浏览器兜底，也不打开浏览器
        ... -Force                忽略“重复打开门户”冷却
        ... -TimeoutMinutes 20    本轮总超时（默认取配置）
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$ProbeOnly,
    [switch]$NoBrowser,
    [switch]$Force,
    [int]$TimeoutMinutes = 0
)

$ErrorActionPreference = 'Continue'

# 自启动时窗口是隐藏的：一旦有未捕获异常，进程会静默消失，日志里什么都看不到。
# 这里兜底记录，下次出问题可以直接从日志定位。
trap {
    $detail = $_.Exception.Message
    try { $detail = $detail + ' @ ' + ([string]$_.InvocationInfo.PositionMessage -replace '\s+', ' ') } catch { }
    try { Write-CampusLog -Message "未捕获异常，本轮中止：$detail" -Level ERROR -LogFile $script:logFile } catch { }
    exit 1
}

# 控制台收到 Ctrl+C / 被强行中断时进程会以 0xC000013A 退出，认证做到一半就没了。
# 把 Ctrl+C 吞掉，让这一轮认证跑完（要停就关掉计划任务里的进程）。
try {
    $script:cancelHandler = [ConsoleCancelEventHandler] {
        param($sender, $e)
        $e.Cancel = $true
    }
    [Console]::add_CancelKeyPress($script:cancelHandler)
} catch { }

# 计划任务与“启动”文件夹快捷方式可能在登录时同时触发本脚本（双保险安装方式），
# 这里用命名互斥锁保证同一时刻只有一个实例在跑：后启动的实例直接退出，
# 认证由先启动的实例完成，避免两个进程同时向门户提交登录。
$script:singleMutex = $null
$mutexCreatedNew = $false
try {
    $script:singleMutex = New-Object System.Threading.Mutex($true, 'Local\Unicom-AutoConnect-Single', [ref]$mutexCreatedNew)
} catch { }
if ($script:singleMutex -and -not $mutexCreatedNew) {
    Write-Host '[Unicom-AutoConnect] 另一个实例正在运行，本次跳过。'
    exit 0
}

$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'CampusNet.psm1') -Force

if (-not $ConfigPath) {
    $ConfigPath = Join-Path $root 'config\config.json'
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        $ConfigPath = Join-Path $root 'config\config.example.json'
    }
}

$config = Get-CampusConfig -Path $ConfigPath
$logFile = Get-CampusLogFile -Config $config
$script:logFile = $logFile

if ($ProbeOnly) {
    Show-CampusDiagnostics -Config $config -LogFile $logFile
    $probe = Invoke-CampusConnectivityCheck -Config $config
    if ($probe.Online) { exit 0 } else { exit 1 }
}

Write-CampusLog -Message '------------------------------------------------------------' -Level DEBUG -LogFile $logFile
Write-CampusLog -Message "校园网自动连接启动（配置：$ConfigPath）" -LogFile $logFile
if ($config.autoLogin.enabled) {
    Write-CampusLog -Message ("认证方式：后台门户表单（{0}），账号 {1}" -f $config.autoLogin.mode, $config.autoLogin.username) -LogFile $logFile
} elseif ($config.browser.enabled) {
    Write-CampusLog -Message '认证方式：打开系统默认浏览器（未启用后台认证）' -Level WARN -LogFile $logFile
} else {
    Write-CampusLog -Message '后台认证和浏览器兜底都未启用，只会自动连接 Wi-Fi。' -Level WARN -LogFile $logFile
}

# 1. 等待无线网卡就绪（开机阶段驱动加载需要时间）
if (-not (Wait-CampusWlanReady -TimeoutSeconds 90)) {
    Write-CampusLog -Message '未检测到可用的无线网卡，退出。' -Level ERROR -LogFile $logFile
    exit 2
}

$timeoutMinutes = $TimeoutMinutes
if ($timeoutMinutes -le 0) { $timeoutMinutes = [int]$config.overallTimeoutMinutes }
if ($timeoutMinutes -le 0) { $timeoutMinutes = 15 }
$deadline = (Get-Date).AddMinutes($timeoutMinutes)

$retry = [int]$config.retryIntervalSeconds
if ($retry -le 0) { $retry = 10 }

# 安全阀：后台认证最多尝试几次。学校门户通常在连续失败若干次后锁定账号，
# 而主循环默认每 10 秒重试一次、总时长 15 分钟 —— 不设上限就是几十次失败登录。
$loginAttempts = 0
$maxLoginAttempts = 3
try { $maxLoginAttempts = [int]$config.autoLogin.maxAttempts } catch { $maxLoginAttempts = 3 }
if ($maxLoginAttempts -le 0) { $maxLoginAttempts = 3 }
$maxAttemptsLogged = $false

# 2. 先连上目标无线网络
Connect-CampusWifi -Config $config -LogFile $logFile | Out-Null

# 刚关联上时 DHCP 往往还要十几秒，先等有效地址（不然前几轮全是必然失败的探测）
$wl0 = Get-WlanStatus
if ($wl0.Connected) {
    if (-not (Wait-CampusIPv4Ready -TimeoutSeconds 25)) {
        Write-CampusLog -Message '无线已连接，但还没拿到有效 IP / 默认网关（DHCP 未完成），进入重试循环继续等。' -Level WARN -LogFile $logFile
    }
}

$attempt = 0
while ((Get-Date) -lt $deadline) {
    $attempt++
    $left = [int](($deadline - (Get-Date)).TotalSeconds)
    Write-CampusLog -Message "第 $attempt 次检查（剩余 $left 秒）" -LogFile $logFile

    # 一轮里出任何岔子都只影响这一轮，绝不让整个脚本静默退出
    try {
        # 2.1 无线掉了就重连
        $wl = Get-WlanStatus
        $onTarget = $false
        foreach ($t in @($config.ssid)) { if ($wl.Ssid -ieq $t) { $onTarget = $true } }
        if ((-not $wl.Connected) -or (-not $onTarget)) {
            $shown = $wl.Ssid
            if (-not $shown) { $shown = '未连接' }
            Write-CampusLog -Message "当前无线：$shown，需要重新连接" -Level WARN -LogFile $logFile
            Connect-CampusWifi -Config $config -LogFile $logFile | Out-Null
            Start-Sleep -Seconds 2
            $wl = Get-WlanStatus
        }

        # 2.2 开机时 netsh 显示“已连接”并不等于能上网：DHCP 没跑完前只有 169.254.x.x，
        #     没有默认网关，任何探测都必然失败。先等地址就绪，再谈门户探测。
        $ipStatus = Get-CampusIPv4Status
        if (-not $ipStatus.Ready) {
            Write-CampusLog -Message "网络尚未就绪：$($ipStatus.Detail)，本轮不探测门户，等待下一轮。" -Level WARN -LogFile $logFile
        } else {
            # 2.3 是否已联网
            $check = Invoke-CampusConnectivityCheck -Config $config -LogFile $logFile
            if ($check.Online) {
                Write-CampusLog -Message "网络已可用：$($check.Detail)" -Level OK -LogFile $logFile
                $state = Get-CampusState
                $state.lastOnlineTime = (Get-Date).ToString('o')
                $state.lastSsid = $wl.Ssid
                Save-CampusState -State $state
                Write-CampusLog -Message '校园网连接完成，退出。' -Level OK -LogFile $logFile
                exit 0
            }

            # 2.4 默认：后台直接向门户提交账号密码（真正的零点击认证，不打开浏览器）
            if ($config.autoLogin.enabled) {
                # 门户型认证（eportal / portal-form）必须先拿到门户地址；
                # 探测不到时用配置里写死的门户地址兜底，避免“永远等不到门户”。
                $portalTarget = [string]$check.PortalUrl
                if (-not $portalTarget) { $portalTarget = [string]$config.autoLogin.portalUrl }
                $needsPortal = ([string]$config.autoLogin.mode -ieq 'eportal') -or ([string]$config.autoLogin.mode -ieq 'portal-form')

                if ($needsPortal -and -not $portalTarget) {
                    Write-CampusLog -Message "暂时没有发现认证门户（$($check.Detail)），本轮不提交账号密码，等待下一轮。" -Level WARN -LogFile $logFile
                } else {
                    if ($loginAttempts -lt $maxLoginAttempts) {
                        $loginAttempts++
                        Write-CampusLog -Message "后台认证尝试 $loginAttempts / $maxLoginAttempts（门户：$portalTarget）" -LogFile $logFile
                        Invoke-CampusAutoLogin -Config $config -LogFile $logFile -PortalUrl $portalTarget | Out-Null
                    } elseif (-not $maxAttemptsLogged) {
                        $maxAttemptsLogged = $true
                        Write-CampusLog -Message "后台认证已连续失败 $maxLoginAttempts 次，为避免账号被锁定，本轮不再提交；继续检查网络恢复情况。" -Level ERROR -LogFile $logFile
                    }

                    Start-Sleep -Seconds 3
                    $check2 = Invoke-CampusConnectivityCheck -Config $config -LogFile $logFile
                    if ($check2.Online) {
                        Write-CampusLog -Message "门户后台认证成功：$($check2.Detail)" -Level OK -LogFile $logFile
                        $state = Get-CampusState
                        $state.lastOnlineTime = (Get-Date).ToString('o')
                        $state.lastSsid = $wl.Ssid
                        Save-CampusState -State $state
                        exit 0
                    }
                    if ($loginAttempts -le $maxLoginAttempts) {
                        Write-CampusLog -Message "后台认证后仍未联网（$($check2.Detail)），等待下一轮重试。" -Level WARN -LogFile $logFile
                    }
                }
            }

            # 2.5 可选：浏览器兜底（默认关闭；只有 config.browser.enabled=true 才会执行）
            if ((-not $NoBrowser) -and $config.browser.enabled) {
                $url = [string]$config.browser.url
                if (-not $url) { $url = [string]$check.PortalUrl }
                if (-not $url) { $url = [string]$config.browser.fallbackUrl }
                Write-CampusLog -Message "浏览器兜底门户地址：$url （探测结果：$($check.Detail)）" -LogFile $logFile
                Open-CampusPortal -Url $url -Config $config -Force:$Force -LogFile $logFile | Out-Null

                $wait = 0
                try { $wait = [int]$config.browser.waitAfterOpenSeconds } catch { $wait = 0 }
                if ($wait -gt 0) {
                    $waitDeadline = (Get-Date).AddSeconds($wait)
                    while ((Get-Date) -lt $waitDeadline) {
                        Start-Sleep -Seconds 5
                        $c = Invoke-CampusConnectivityCheck -Config $config -LogFile $logFile
                        if ($c.Online) {
                            Write-CampusLog -Message "浏览器认证完成，网络已可用：$($c.Detail)" -Level OK -LogFile $logFile
                            $state = Get-CampusState
                            $state.lastOnlineTime = (Get-Date).ToString('o')
                            Save-CampusState -State $state
                            exit 0
                        }
                    }
                }
            }
        }
    } catch {
        Write-CampusLog -Message "本轮检查出现异常（不影响后续重试）：$($_.Exception.Message)" -Level ERROR -LogFile $logFile
    }

    if ((Get-Date).AddSeconds($retry) -ge $deadline) { break }
    Start-Sleep -Seconds $retry
}

Write-CampusLog -Message "在 $timeoutMinutes 分钟内未能完成认证，退出（可运行 scripts\capture-portal.cmd 或查看日志排查门户）。" -Level ERROR -LogFile $logFile
exit 1
