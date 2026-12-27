#Requires -Version 5.1
<#
    CampusNet.psm1
    中国联通校园网（China Unicom）自动连接核心模块。
    职责：配置加载 / 日志 / 无线状态与连接 / 联网与强制门户探测 /
          后台门户表单自动登录 / 可选浏览器打开门户 / 运行状态记录。
#>

try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
try { [Net.ServicePointManager]::Expect100Continue = $false } catch { }

# 校园网认证必须直连门户。本机若装了代理 / 加速器（Watt Toolkit、Clash 等），
# 它会把系统代理写进 IE 设置（127.0.0.1:端口），而 HttpWebRequest / Invoke-WebRequest
# 默认跟随系统代理。开机阶段代理进程往往还没起来，于是所有探测请求立刻失败，
# 门户永远探测不到 —— 表现就是“自启动时连不上校园网”。
# 这里在模块加载时把默认代理置为空（直连），单个请求里也会再强制一次。
try { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy } catch { }

# 门户通常按浏览器 UA 返回不同的页面，后台认证必须尽量伪装成普通浏览器，
# 否则可能只拿到“请使用浏览器打开”的提示页。
$script:CampusUserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'

function Get-CampusProjectRoot {
    if ($PSScriptRoot) { return (Split-Path -Parent $PSScriptRoot) }
    return (Get-Location).Path
}

# ---------------------------------------------------------------- 配置

function ConvertTo-CampusHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in @($InputObject.Keys)) { $h[$k] = ConvertTo-CampusHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-CampusHashtable $p.Value }
        return $h
    }
    if (($InputObject -is [System.Collections.IEnumerable]) -and -not ($InputObject -is [string])) {
        $list = @()
        foreach ($item in $InputObject) { $list += , (ConvertTo-CampusHashtable $item) }
        return , $list
    }
    return $InputObject
}

function Merge-CampusConfig {
    param($Defaults, $Override)
    $result = @{}
    foreach ($k in @($Defaults.Keys)) { $result[$k] = $Defaults[$k] }
    if ($Override) {
        foreach ($k in @($Override.Keys)) {
            if ($result.ContainsKey($k) -and ($result[$k] -is [hashtable]) -and ($Override[$k] -is [hashtable])) {
                $result[$k] = Merge-CampusConfig -Defaults $result[$k] -Override $Override[$k]
            } else {
                $result[$k] = $Override[$k]
            }
        }
    }
    return $result
}

function Get-CampusDefaultConfig {
    return @{
        ssid                  = @('YOUR_CAMPUS_SSID')
        profileName           = ''
        interfaceName         = ''
        connectTimeoutSeconds = 45
        overallTimeoutMinutes = 15
        retryIntervalSeconds  = 10
        browser               = @{
            enabled               = $false
            url                   = ''
            fallbackUrl           = 'http://www.msftconnecttest.com/connecttest.txt'
            reopenCooldownMinutes = 10
            openDelaySeconds      = 2
            waitAfterOpenSeconds  = 40
        }
        probes                = @(
            @{ url = 'http://www.msftconnecttest.com/connecttest.txt'; expect = 'Microsoft Connect Test'; expectStatus = 0 },
            @{ url = 'http://connectivitycheck.gstatic.com/generate_204'; expect = ''; expectStatus = 204 }
        )
        autoLogin             = @{
            enabled        = $true
            mode           = 'eportal'
            eportalService = ''
            portalUrl      = ''
            submitUrl      = ''
            username       = ''
            password       = ''
            usernameField  = ''
            passwordField  = ''
            extraFields    = @{}
            useReferer     = $true
            loginUrl       = ''
            maxAttempts    = 3
            method         = 'POST'
            contentType    = 'application/x-www-form-urlencoded'
            preRequestUrl  = ''
            form           = @{}
            extraHeaders   = @{}
            timeoutSeconds = 20
        }
        logging               = @{
            directory = ''
            keepDays  = 14
        }
    }
}

function Get-CampusConfig {
    param([string]$Path = '')

    $config = Get-CampusDefaultConfig
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
            if ($raw -and $raw.Trim()) {
                $override = ConvertTo-CampusHashtable ($raw | ConvertFrom-Json)
                $config = Merge-CampusConfig -Defaults $config -Override $override
            }
        } catch {
            Write-Warning "配置文件解析失败（$Path）：$($_.Exception.Message)，改用默认配置。"
        }
    }

    if ($config.ssid -is [string]) { $config.ssid = @($config.ssid) }
    $config.ssid = @($config.ssid | Where-Object { $_ -and ([string]$_).Trim() })
    if (-not $config.ssid -or $config.ssid.Count -eq 0) { $config.ssid = @('YOUR_CAMPUS_SSID') }
    if (-not $config.profileName) { $config.profileName = [string]$config.ssid[0] }
    if (-not $config.logging.directory) { $config.logging.directory = Join-Path (Get-CampusProjectRoot) 'logs' }
    return $config
}

# ---------------------------------------------------------------- 配置写回

function Get-CampusConfigFilePath {
    param([string]$Root = '')
    if (-not $Root) { $Root = Get-CampusProjectRoot }
    return (Join-Path $Root 'config\config.json')
}

function Initialize-CampusConfigFile {
    <#
        确保配置文件存在：config.json 缺失时自动从 config.example.json 复制一份。
        返回配置文件的绝对路径。
    #>
    param([string]$Path = '')
    if (-not $Path) { $Path = Get-CampusConfigFilePath }
    if (-not (Test-Path -LiteralPath $Path)) {
        $example = Join-Path (Split-Path -Parent $Path) 'config.example.json'
        if (-not (Test-Path -LiteralPath $example)) {
            $example = Join-Path (Get-CampusProjectRoot) 'config\config.example.json'
        }
        if (-not (Test-Path -LiteralPath $example)) { throw "找不到配置模板：$example" }
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        Copy-Item -LiteralPath $example -Destination $Path -Force
    }
    return $Path
}

function Set-CampusJsonProperty {
    param($Object, [string]$Name, $Value)
    if ($null -eq $Object) { return }
    if ($Object.PSObject.Properties.Name -contains $Name) { $Object.$Name = $Value }
    else { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force }
}

function Set-CampusConfigFile {
    <#
        把指定字段写回 config.json：按字段名覆盖，保留 "_说明" 等其余全部内容。
        只写显式传入的字段，没传的字段一律不动；文件不存在时先从模板生成。
    #>
    [CmdletBinding()]
    param(
        [string]$Path = '',
        [string]$Username,
        [string]$Password,
        [string[]]$Ssid,
        [string]$ProfileName,
        [switch]$EnableAutoLogin,
        [switch]$DisableAutoLogin
    )
    $Path = Initialize-CampusConfigFile -Path $Path
    $obj = $null
    try { $obj = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $obj = $null }
    if ($null -eq $obj) { $obj = [pscustomobject]@{} }

    $auto = $null
    if ($obj.PSObject.Properties.Name -contains 'autoLogin') { $auto = $obj.autoLogin }
    if ($null -eq $auto) {
        $auto = [pscustomobject]@{}
        Set-CampusJsonProperty -Object $obj -Name 'autoLogin' -Value $auto
    }

    if ($PSBoundParameters.ContainsKey('Username')) { Set-CampusJsonProperty -Object $auto -Name 'username' -Value ([string]$Username) }
    if ($PSBoundParameters.ContainsKey('Password')) { Set-CampusJsonProperty -Object $auto -Name 'password' -Value ([string]$Password) }
    if ($EnableAutoLogin) { Set-CampusJsonProperty -Object $auto -Name 'enabled' -Value $true }
    if ($DisableAutoLogin) { Set-CampusJsonProperty -Object $auto -Name 'enabled' -Value $false }
    if ($PSBoundParameters.ContainsKey('Ssid')) {
        $list = @($Ssid | Where-Object { $_ -and ([string]$_).Trim() })
        if (-not $list -or $list.Count -eq 0) {
            $list = @('YOUR_CAMPUS_SSID')
            # 列表回退成占位值时，profileName 也同步回退，避免指向一个不在列表里的旧 SSID
            if (-not $PSBoundParameters.ContainsKey('ProfileName')) {
                Set-CampusJsonProperty -Object $obj -Name 'profileName' -Value ([string]($list[0]))
            }
        }
        Set-CampusJsonProperty -Object $obj -Name 'ssid' -Value $list
    }
    if ($PSBoundParameters.ContainsKey('ProfileName')) { Set-CampusJsonProperty -Object $obj -Name 'profileName' -Value ([string]$ProfileName) }

    [IO.File]::WriteAllText($Path, ($obj | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
    return $Path
}

# ---------------------------------------------------------------- 日志 / 状态

function Write-CampusLog {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'DEBUG')][string]$Level = 'INFO',
        [string]$LogFile = ''
    )
    $line = "[{0}][{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $color = switch ($Level) {
        'OK' { 'Green' }
        'WARN' { 'Yellow' }
        'ERROR' { 'Red' }
        'DEBUG' { 'DarkGray' }
        default { 'Gray' }
    }
    try { Write-Host $line -ForegroundColor $color } catch { }
    if ($LogFile) {
        try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
    }
}

function Get-CampusLogFile {
    param([Parameter(Mandatory = $true)]$Config)
    $dir = [string]$Config.logging.directory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $keep = 0
    try { $keep = [int]$Config.logging.keepDays } catch { $keep = 0 }
    if ($keep -gt 0) {
        Get-ChildItem -LiteralPath $dir -Filter 'connect-*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$keep) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
    return (Join-Path $dir ('connect-{0}.log' -f (Get-Date -Format 'yyyyMMdd')))
}

function Get-CampusStateFile {
    $dir = Join-Path (Get-CampusProjectRoot) 'logs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir 'state.json')
}

function Get-CampusState {
    $file = Get-CampusStateFile
    if (-not (Test-Path -LiteralPath $file)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $file -Raw -Encoding UTF8
        if (-not $raw -or -not $raw.Trim()) { return @{} }
        return (ConvertTo-CampusHashtable ($raw | ConvertFrom-Json))
    } catch { return @{} }
}

function Save-CampusState {
    param([Parameter(Mandatory = $true)]$State)
    try {
        ($State | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Get-CampusStateFile) -Encoding UTF8
    } catch { }
}

function Get-CampusBootId {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        return ([datetime]$os.LastBootUpTime).ToString('o')
    } catch { return '' }
}

# ---------------------------------------------------------------- 无线

function Test-CampusWlanAvailable {
    $raw = ''
    try { $raw = (& netsh wlan show interfaces 2>$null | Out-String) } catch { return $false }
    if (-not $raw -or -not $raw.Trim()) { return $false }
    if ($raw -match '没有无线接口' -or $raw -match 'There is no wireless interface') { return $false }
    return $true
}

function Wait-CampusWlanReady {
    param([int]$TimeoutSeconds = 60)
    $deadline = (Get-Date).AddSeconds([math]::Max(5, $TimeoutSeconds))
    while ((Get-Date) -lt $deadline) {
        if (Test-CampusWlanAvailable) { return $true }
        Start-Sleep -Seconds 3
    }
    return (Test-CampusWlanAvailable)
}

function Get-WlanStatus {
    $result = [ordered]@{
        Available = $false
        Ssid      = ''
        Connected = $false
        Raw       = ''
    }
    $raw = ''
    try { $raw = (& netsh wlan show interfaces 2>$null | Out-String) } catch { return [pscustomobject]$result }
    if (-not $raw) { return [pscustomobject]$result }
    $result.Raw = $raw
    $result.Available = -not ($raw -match '没有无线接口' -or $raw -match 'There is no wireless interface')
    foreach ($line in ($raw -split "\r?\n")) {
        if ($line -match '^\s*SSID\s*:\s*(.+?)\s*$') {
            $ssid = $Matches[1].Trim()
            if ($ssid) { $result.Ssid = $ssid }
        }
    }
    $result.Connected = [bool]$result.Ssid
    return [pscustomobject]$result
}

function Get-CampusIPv4Status {
    <#
        开机阶段最坑的一步：netsh 显示“已连接”，但 DHCP 还没跑完，
        网卡上只有 169.254.x.x 链路本地地址、没有默认网关。
        这时任何 HTTP 探测都必然失败，脚本却会把它当成“没有门户”白白空转。
        本函数用来判断“现在到底能不能发网络请求”。
    #>
    $result = [ordered]@{
        Ready   = $false
        Address = ''
        Gateway = ''
        Name    = ''
        Detail  = ''
    }
    try {
        $nics = [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()
    } catch {
        $result.Detail = $_.Exception.Message
        return [pscustomobject]$result
    }

    $fallback = $null
    foreach ($nic in $nics) {
        try {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            $type = $nic.NetworkInterfaceType
            if ($type -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211 -and
                $type -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Ethernet) { continue }

            $props = $nic.GetIPProperties()
            $addr = ''
            foreach ($a in $props.UnicastAddresses) {
                if ($a.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $ip = $a.Address.ToString()
                if (-not $ip -or $ip -like '169.254.*' -or $ip -eq '0.0.0.0') { continue }
                $addr = $ip
                break
            }
            $gw = ''
            foreach ($g in $props.GatewayAddresses) {
                if ($g.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $s = $g.Address.ToString()
                if (-not $s -or $s -eq '0.0.0.0') { continue }
                $gw = $s
                break
            }

            if ($addr -and $gw) {
                # 无线优先：有线口插着但没网关时不要抢戏
                if ($type -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211) {
                    $result.Ready = $true
                    $result.Address = $addr
                    $result.Gateway = $gw
                    $result.Name = $nic.Name
                    $result.Detail = "$($nic.Name) $addr 网关 $gw"
                    return [pscustomobject]$result
                }
                if (-not $fallback) {
                    $fallback = [pscustomobject]@{ Address = $addr; Gateway = $gw; Name = $nic.Name }
                }
            } elseif (-not $result.Detail) {
                if ($addr) { $result.Detail = "$($nic.Name) 有 IP $addr 但没有默认网关" }
                else { $result.Detail = "$($nic.Name) 还没有有效 IPv4（DHCP 可能还没完成）" }
            }
        } catch { }
    }

    if ($fallback) {
        $result.Ready = $true
        $result.Address = $fallback.Address
        $result.Gateway = $fallback.Gateway
        $result.Name = $fallback.Name
        $result.Detail = "$($fallback.Name) $($fallback.Address) 网关 $($fallback.Gateway)"
    }
    return [pscustomobject]$result
}

function Wait-CampusIPv4Ready {
    param([int]$TimeoutSeconds = 60)
    $deadline = (Get-Date).AddSeconds([math]::Max(5, $TimeoutSeconds))
    while ((Get-Date) -lt $deadline) {
        if ((Get-CampusIPv4Status).Ready) { return $true }
        Start-Sleep -Seconds 3
    }
    return ((Get-CampusIPv4Status).Ready)
}

function Test-CampusLoopbackUrl {
    param([string]$Url)
    if (-not $Url) { return $false }
    try {
        $h = ([System.Uri]$Url).Host
        return ($h -eq '127.0.0.1' -or $h -eq 'localhost' -or $h -eq '::1')
    } catch { return $false }
}

function Get-CampusWlanProfiles {
    $names = @()
    try {
        $raw = (& netsh wlan show profiles 2>$null | Out-String)
        foreach ($line in ($raw -split "\r?\n")) {
            if ($line -match ':\s*(.+?)\s*$') {
                $name = $Matches[1].Trim()
                if ($name -and $name -ne '<无>') { $names += $name }
            }
        }
    } catch { }
    return $names
}

function Connect-CampusWifi {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogFile = ''
    )

    $targets = @($Config.ssid)
    $current = Get-WlanStatus
    foreach ($t in $targets) {
        if ($current.Connected -and ($current.Ssid -ieq $t)) {
            Write-CampusLog -Message "无线已连接目标网络 $($current.Ssid)" -Level OK -LogFile $LogFile
            return $true
        }
    }

    $profiles = @(Get-CampusWlanProfiles)
    foreach ($ssid in $targets) {
        $profile = [string]$Config.profileName
        if (-not $profile) { $profile = [string]$ssid }
        if ($targets.Count -gt 1) { $profile = [string]$ssid }

        if (-not ($profiles -contains $profile) -and -not ($profiles -contains $ssid)) {
            Write-CampusLog -Message "未找到无线配置文件 [$profile]，跳过该网络（可用 scripts\prepare-wifi.ps1 导入）" -Level WARN -LogFile $LogFile
            continue
        }

        $netshArgs = @('wlan', 'connect', "name=$profile", "ssid=$ssid")
        if ($Config.interfaceName) { $netshArgs += "interface=$($Config.interfaceName)" }

        Write-CampusLog -Message "正在连接无线网络 $ssid ..." -LogFile $LogFile
        try { & netsh @netshArgs 2>&1 | Out-Null } catch { }

        $deadline = (Get-Date).AddSeconds([math]::Max(10, [int]$Config.connectTimeoutSeconds))
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            $st = Get-WlanStatus
            if ($st.Connected -and (($st.Ssid -ieq $ssid) -or ($st.Ssid -ieq $profile))) {
                Write-CampusLog -Message "已连接到 $($st.Ssid)" -Level OK -LogFile $LogFile
                return $true
            }
        }
        Write-CampusLog -Message "连接 $ssid 超时（可能不在信号范围内）" -Level WARN -LogFile $LogFile
    }
    return $false
}

# ---------------------------------------------------------------- HTTP 探测

function Resolve-CampusUrl {
    param([string]$Base, [string]$Relative)
    if (-not $Relative) { return $Base }
    $r = $Relative.Trim()
    if ($r -match '^(?i)https?://') { return $r }
    try { return ([System.Uri]::new([System.Uri]$Base, $r)).AbsoluteUri } catch { return $r }
}

function Invoke-CampusHttp {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [int]$TimeoutMs = 8000,
        [switch]$AllowRedirect,
        $WebSession = $null
    )
    $out = [ordered]@{
        Url = $Url; Status = 0; Location = ''; Body = ''; FinalUrl = $Url; Error = ''
    }
    $resp = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.AllowAutoRedirect = [bool]$AllowRedirect
        $req.UserAgent = $script:CampusUserAgent
        $req.Accept = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
        $req.Headers['Accept-Language'] = 'zh-CN,zh;q=0.9,en;q=0.8'
        $req.Method = 'GET'
        # 强制直连：门户认证流量绝不能走本机代理（开机阶段代理往往还没起来）
        try { $req.Proxy = $null } catch { }
        if ($WebSession -and $WebSession.Cookies) { $req.CookieContainer = $WebSession.Cookies }
        try {
            $resp = $req.GetResponse()
        } catch [System.Net.WebException] {
            # 超时 / DNS 失败 / 连接被拒时 Response 是空的，这里只记录错误、绝不向外抛，
            # 否则一次网络抖动就会让整个认证脚本静默退出。
            $resp = $_.Exception.Response
            if (-not $resp) { $out.Error = $_.Exception.Message }
        }
        if ($resp) {
            $out.Status = [int]$resp.StatusCode
            try { $out.FinalUrl = $resp.ResponseUri.AbsoluteUri } catch { }
            try { $out.Location = [string]$resp.Headers['Location'] } catch { }
            if ($out.Status -eq 200) {
                $enc = $null
                try { if ($resp.CharacterSet) { $enc = [System.Text.Encoding]::GetEncoding($resp.CharacterSet) } } catch { }
                if (-not $enc) { $enc = [System.Text.Encoding]::Default }
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), $enc)
                $out.Body = $sr.ReadToEnd()
                $sr.Dispose()
            }
        }
    } catch {
        $out.Error = $_.Exception.Message
    } finally {
        if ($resp) { try { $resp.Close() } catch { } }
    }
    return [pscustomobject]$out
}

function Find-CampusPortalUrl {
    param([string]$Html, [string]$Base)
    if (-not $Html) { return '' }
    $patterns = @(
        # 门户劫持页里最直接的线索：整条 ePortal 地址（通常带 wlanuserip 等参数）
        '(?is)(https?://[^\s"''<>]+/eportal/[^\s"''<>]*)',
        '(?is)<meta[^>]+http-equiv\s*=\s*["'']?refresh["'']?[^>]*content\s*=\s*["''][^"'']*url\s*=\s*([^"'';\s>]+)',
        '(?is)location\.(?:href|replace)\s*[=(]\s*["'']([^"'']+)["'']',
        '(?is)window\.open\s*\(\s*["'']([^"'']+)["'']',
        '(?is)<iframe[^>]+src\s*=\s*["'']([^"'']+)["'']',
        '(?is)<form[^>]+action\s*=\s*["'']([^"'']+)["'']'
    )
    foreach ($p in $patterns) {
        $m = [regex]::Match($Html, $p)
        if ($m.Success) {
            $candidate = ($m.Groups[1].Value -replace '&amp;', '&').Trim()
            if ($candidate -and $candidate -notmatch '^(?i)(javascript|about|#)') {
                return (Resolve-CampusUrl -Base $Base -Relative $candidate)
            }
        }
    }
    return ''
}

function Invoke-CampusConnectivityCheck {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogFile = ''
    )
    $result = [ordered]@{
        Online     = $false
        PortalUrl  = ''
        Detail     = ''
        CheckedUrl = ''
    }

    # 0) 网络是否真的能发包：只有 169.254 链路本地地址 / 没有默认网关时，
    #    探测必然失败，直接给出准确原因，别浪费一轮 8 秒超时，也别误判成“没有门户”。
    $remoteProbe = $false
    foreach ($p in @($Config.probes)) {
        if ($p.url -and -not (Test-CampusLoopbackUrl ([string]$p.url))) { $remoteProbe = $true; break }
    }
    if ($remoteProbe) {
        $ipStatus = Get-CampusIPv4Status
        if (-not $ipStatus.Ready) {
            $why = $ipStatus.Detail
            if (-not $why) { $why = '无线网卡暂无有效 IPv4 / 默认网关' }
            $result.Detail = "网络尚未就绪：$why（DHCP 可能还没完成），本轮不探测门户"
            return [pscustomobject]$result
        }
    }

    foreach ($p in @($Config.probes)) {
        $url = [string]$p.url
        if (-not $url) { continue }
        $resp = Invoke-CampusHttp -Url $url -TimeoutMs 8000
        $result.CheckedUrl = $url

        $expectStatus = 0
        try { $expectStatus = [int]$p.expectStatus } catch { $expectStatus = 0 }
        $expect = [string]$p.expect

        if (($resp.Status -ge 300) -and ($resp.Status -lt 400) -and $resp.Location) {
            $result.PortalUrl = Resolve-CampusUrl -Base $url -Relative $resp.Location
            $result.Detail = "HTTP $($resp.Status) 重定向 -> $($result.PortalUrl)"
            return [pscustomobject]$result
        }

        if ($resp.Status -eq 200) {
            if ($expect -and $resp.Body -and $resp.Body.Contains($expect)) {
                $result.Online = $true
                $result.Detail = "$url 返回预期内容 ($expect)"
                return [pscustomobject]$result
            }
            if ((-not $expect) -and ($expectStatus -eq 200 -or $expectStatus -eq 0)) {
                $result.Online = $true
                $result.Detail = "$url 返回 HTTP 200"
                return [pscustomobject]$result
            }
            $portal = Find-CampusPortalUrl -Html $resp.Body -Base $resp.FinalUrl
            if (-not $portal) {
                # 有的 AC 只回一页 JS/文本，没有完整地址，但正文里带着 wlanuserip=... 那段参数
                $qm = [regex]::Match([string]$resp.Body, '(?i)wlanuserip=[^\s"''<>&]*(?:&(?:amp;)?[^\s"''<>]*)*')
                if ($qm.Success) {
                    $q = $qm.Value -replace '&amp;', '&'
                    $hostGuess = ''
                    try { $hostGuess = ([System.Uri]$Config.autoLogin.portalUrl).Authority } catch { }
                    if ($hostGuess) { $portal = "http://$hostGuess/eportal/index.jsp?$q" }
                }
            }
            if (-not $portal) { $portal = $resp.FinalUrl }
            $result.PortalUrl = $portal
            $snippet = [string]$resp.Body
            $snippet = ($snippet -replace '\s+', ' ').Trim()
            if ($snippet.Length -gt 120) { $snippet = $snippet.Substring(0, 120) + '…' }
            $result.Detail = "$url 返回 HTTP 200 但内容不符（疑似门户劫持）：$snippet"
            return [pscustomobject]$result
        }

        if ($expectStatus -gt 0 -and $resp.Status -eq $expectStatus) {
            $result.Online = $true
            $result.Detail = "$url 返回 HTTP $($resp.Status)（预期值）"
            return [pscustomobject]$result
        }

        if ($resp.Status -eq 0) {
            if ($resp.Error) { $result.Detail = "$url 请求失败：$($resp.Error)" }
        } else {
            $result.Detail = "$url 返回 HTTP $($resp.Status)"
        }
    }

    # 5) 外部探测全部失败（DNS 未就绪、外网被挡等），但门户本身可能直连可达。
    #    这时用配置里的门户地址兜底，避免“探测不到门户 → 永远不认证”的死循环。
    if ((-not $result.PortalUrl) -and (-not $result.Online)) {
        $fallback = [string]$Config.autoLogin.portalUrl
        if ($fallback) {
            $r2 = Invoke-CampusHttp -Url $fallback -TimeoutMs 5000
            if (($r2.Status -ge 200) -and ($r2.Status -lt 400)) {
                if (($r2.Status -ge 300) -and $r2.Location) {
                    $result.PortalUrl = Resolve-CampusUrl -Base $fallback -Relative $r2.Location
                    $result.Detail = "外网探测失败，但门户 $fallback 返回 HTTP $($r2.Status) 重定向 -> $($result.PortalUrl)"
                } else {
                    $result.PortalUrl = $fallback
                    $result.Detail = "外网探测失败，但门户 $fallback 可达（HTTP $($r2.Status)）"
                }
            } else {
                $extra = ''
                if ($r2.Error) { $extra = "（$($r2.Error)）" } else { $extra = "（HTTP $($r2.Status)）" }
                $result.Detail = "$($result.Detail)；门户地址 $fallback 也不可达$extra"
            }
        }
    }

    if (-not $result.Detail) { $result.Detail = '所有探测地址均不可达（可能尚未连上无线）' }
    return [pscustomobject]$result
}

# ---------------------------------------------------------------- 默认浏览器

function Open-CampusPortal {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)]$Config,
        [switch]$Force,
        [string]$LogFile = ''
    )
    if (-not $Url) { return $false }

    $state = Get-CampusState
    $bootId = Get-CampusBootId
    $now = Get-Date

    if (-not $Force) {
        $lastTime = $null
        if ($state.lastPortalOpenTime) {
            try { $lastTime = [datetime]::Parse([string]$state.lastPortalOpenTime) } catch { $lastTime = $null }
        }
        $cooldown = [int]$Config.browser.reopenCooldownMinutes
        if ($lastTime -and ([string]$state.lastPortalOpenUrl -eq $Url) -and ([string]$state.lastPortalOpenBoot -eq $bootId)) {
            $elapsed = ($now - $lastTime).TotalMinutes
            if ($elapsed -lt $cooldown) {
                Write-CampusLog -Message ("同一门户 {0:N1} 分钟前已打开过，冷却 {1} 分钟内不重复打开" -f $elapsed, $cooldown) -LogFile $LogFile
                return $false
            }
        }
    }

    $delay = 0
    try { $delay = [int]$Config.browser.openDelaySeconds } catch { $delay = 0 }
    if ($delay -gt 0) { Start-Sleep -Seconds $delay }

    $opened = $false
    try {
        Start-Process -FilePath $Url -ErrorAction Stop
        $opened = $true
    } catch {
        try {
            Start-Process -FilePath 'explorer.exe' -ArgumentList $Url -ErrorAction Stop
            $opened = $true
        } catch {
            Write-CampusLog -Message "打开默认浏览器失败：$($_.Exception.Message)" -Level ERROR -LogFile $LogFile
        }
    }

    if ($opened) {
        Write-CampusLog -Message "已用系统默认浏览器打开门户页面：$Url" -Level OK -LogFile $LogFile
        $state.lastPortalOpenTime = $now.ToString('o')
        $state.lastPortalOpenUrl = $Url
        $state.lastPortalOpenBoot = $bootId
        Save-CampusState -State $state
    }
    return $opened
}

# ---------------------------------------------------------------- 门户自动登录


# ---------------------------------------------------------------- 门户表单自动登录（每次现抓现填）

function Invoke-CampusPortalFormLogin {
    <#
        适用：门户登录表单带一次性令牌（例如中国联通校园网门户常见的 token 等隐藏字段）。
        流程：GET 门户页（跟随 frameset / JS 跳转）-> 解析出全部字段、提交地址和提交方法
              -> 隐藏字段原样带回、账号密码填进去 -> POST -> 由调用方复检是否真的联网。
    #>
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogFile = '',
        [string]$PortalUrl = ''
    )

    $al = $Config.autoLogin
    $timeout = 20
    try { $timeout = [int]$al.timeoutSeconds } catch { $timeout = 20 }

    $username = [string]$al.username
    $password = [string]$al.password
    if (-not $username -or -not $password) {
        Write-CampusLog -Message 'autoLogin.mode=portal-form，但 username / password 是空的，跳过自动登录' -Level WARN -LogFile $LogFile
        return $false
    }

    # 门户地址优先用“本轮探测到的最新地址”，其次才是配置里写死的地址
    $entry = $PortalUrl
    if (-not $entry) { $entry = [string]$al.portalUrl }

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $snap = Get-CampusPortalSnapshot -Config $Config -Url $entry -LogFile $LogFile -WebSession $session

    $userField = [string]$al.usernameField
    if (-not $userField) { $userField = [string]$snap.Form.UsernameField }
    $passField = [string]$al.passwordField
    if (-not $passField) { $passField = [string]$snap.Form.PasswordField }

    if (-not $passField -or -not $userField) {
        Write-CampusLog -Message '没能从门户页解析出账号/密码字段，放弃自动登录（可手工在配置里指定 usernameField / passwordField）' -Level WARN -LogFile $LogFile
        return $false
    }

    # 隐藏字段（含一次性令牌）原样带回，顺序不影响服务端解析
    $fields = [ordered]@{}
    foreach ($f in $snap.Form.Fields) {
        if ($f.name -ieq $userField -or $f.name -ieq $passField) { continue }
        $fields[[string]$f.name] = [string]$f.value
    }
    if ($al.extraFields) { foreach ($k in @($al.extraFields.Keys)) { $fields[[string]$k] = [string]$al.extraFields[$k] } }
    $fields[$userField] = $username
    $fields[$passField] = $password

    # submitUrl 允许写相对路径（例如 /portalLogin），会按门户地址补全，
    # 这样门户域名变了也不用改配置；留空则用表单自己的 action（含 JS 动态写入的 action）。
    $submitUrl = [string]$al.submitUrl
    if ($submitUrl) {
        $submitUrl = Resolve-CampusUrl -Base $snap.FinalUrl -Relative $submitUrl
    } else {
        $submitUrl = [string]$snap.Form.Action
    }
    if (-not $submitUrl) { $submitUrl = [string]$snap.FinalUrl }

    $pairs = @()
    foreach ($k in @($fields.Keys)) {
        $pairs += ('{0}={1}' -f [System.Uri]::EscapeDataString([string]$k), [System.Uri]::EscapeDataString([string]$fields[$k]))
    }
    $body = $pairs -join '&'

    $headers = @{}
    if ($al.useReferer -and $snap.FinalUrl) { $headers['Referer'] = [string]$snap.FinalUrl }
    $headers['Accept'] = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
    $headers['Accept-Language'] = 'zh-CN,zh;q=0.9,en;q=0.8'
    if ($al.extraHeaders) { foreach ($k in @($al.extraHeaders.Keys)) { $headers[[string]$k] = [string]$al.extraHeaders[$k] } }

    $postParams = @{
        Uri                = $submitUrl
        Method             = [string]$al.method
        Body               = $body
        ContentType        = [string]$al.contentType
        WebSession         = $session
        UseBasicParsing    = $true
        TimeoutSec         = $timeout
        MaximumRedirection = 5
        UserAgent          = $script:CampusUserAgent
    }
    if ($headers.Count -gt 0) { $postParams['Headers'] = $headers }

    Write-CampusLog -Message ("门户表单模式：账号字段={0}，密码字段={1}，共带回 {2} 个字段（含隐藏令牌），提交到 {3}" -f $userField, $passField, $fields.Count, $submitUrl) -LogFile $LogFile
    try {
        $resp = Invoke-WebRequest @postParams
        Write-CampusLog -Message "登录请求已发送，HTTP $([int]$resp.StatusCode)，返回 $($resp.Content.Length) 字节" -LogFile $LogFile
        return $true
    } catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -match '超时|timed out|timeout') {
            # 实测：部分运营商门户的登录接口经常收下请求却不回响应，客户端超时，
            # 但账号其实已经认证成功了。所以这里不能当失败处理，交给调用方复检联网状态。
            Write-CampusLog -Message '门户登录提交超时（门户常见：已受理但不回响应），账号可能已认证成功，改为复检联网状态判断。' -Level WARN -LogFile $LogFile
            return $true
        }
        Write-CampusLog -Message "门户登录提交失败：$errMsg" -Level WARN -LogFile $LogFile
        return $false
    }
}

function ConvertTo-CampusDoubleEncoded {
    # 锐捷 ePortal 页面 JS（doauthen）对所有参数做两次 encodeURIComponent，这里保持完全一致
    param([string]$Value)
    return [System.Uri]::EscapeDataString([System.Uri]::EscapeDataString([string]$Value))
}

function Get-CampusWlanMac {
    param([string]$InterfaceName = '')
    try {
        $best = ''
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            $type = $nic.NetworkInterfaceType
            if ($type -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211 -and
                $type -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Ethernet) { continue }
            if ($InterfaceName -and $nic.Name -ne $InterfaceName) { continue }
            $mac = $nic.GetPhysicalAddress().ToString()
            if (-not $mac -or $mac.Length -ne 12) { continue }
            $mac = $mac.ToLower()
            if ($type -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211) { return $mac }
            if (-not $best) { $best = $mac }
        }
        return $best
    } catch { return '' }
}

function Get-CampusEportalBaseUrl {
    <#
        定位 ePortal 的接口基址（形如 http://YOUR_PORTAL_IP/eportal/）。

        为什么不能直接用页面的最终地址拼 ./InterFace.do：
        运营商把「未认证」请求劫持后，页面里常常带一个 123.123.123.123 这种占位/测试地址，
        一旦页面最终地址落到它身上，登录请求就发给了一个根本不存在的服务器
        （日志里的“基础连接已经关闭: 连接被意外关闭”就是这么来的）。
        这里按“私网地址优先、带 /eportal 路径优先”给候选地址打分，并直接排除已知的占位地址。
    #>
    param([string[]]$Candidates)

    $scored = @()
    foreach ($u in @($Candidates)) {
        if (-not $u) { continue }
        try { $uri = [System.Uri]$u } catch { continue }
        if (-not $uri.IsAbsoluteUri) { continue }
        if ($uri.Scheme -notmatch '^(?i)https?$') { continue }

        $h = $uri.Host
        # 运营商劫持页里的占位地址，绝不能用来提交账号密码
        if ($h -match '^(123\.123\.123\.123|0\.0\.0\.0|255\.255\.255\.255|localhost)$') { continue }

        $isPrivate = $false
        if ($h -match '^(10\.|127\.|192\.168\.)') { $isPrivate = $true }
        elseif ($h -match '^172\.(1[6-9]|2[0-9]|3[01])\.') { $isPrivate = $true }

        $path = $uri.AbsolutePath
        $base = ''
        if ($path -match '(?i)^(.*?/eportal)(/|$)') {
            $base = '{0}://{1}{2}/' -f $uri.Scheme, $uri.Authority, $Matches[1]
        } else {
            $base = '{0}://{1}/eportal/' -f $uri.Scheme, $uri.Authority
        }

        $score = 0
        if ($isPrivate) { $score += 10 }
        if ($path -match '(?i)/eportal') { $score += 5 }
        $scored += [pscustomobject]@{ Base = $base; Score = $score; Source = $u; Private = $isPrivate }
    }

    if ($scored.Count -eq 0) { return $null }
    return ($scored | Sort-Object -Property Score -Descending | Select-Object -First 1)
}

function Get-CampusHtmlFieldValue {
    # 取页面里 <input id="xxx" value="yyy"> 的 value（锐捷门户把开关藏在隐藏域里）
    param([string]$Html, [string]$Id)
    if (-not $Html -or -not $Id) { return '' }
    $m = [regex]::Match($Html, '(?is)<input[^>]*\bid\s*=\s*["'']' + [regex]::Escape($Id) + '["''][^>]*>')
    if (-not $m.Success) { return '' }
    $v = [regex]::Match($m.Value, '(?i)\bvalue\s*=\s*["'']([^"'']*)["'']')
    if ($v.Success) { return $v.Groups[1].Value }
    return ''
}

function ConvertFrom-CampusHexString {
    param([string]$Hex)
    if (-not $Hex) { return ([byte[]]@()) }
    $Hex = ($Hex -replace '[^0-9a-fA-F]', '')
    if ($Hex.Length % 2 -ne 0) { $Hex = '0' + $Hex }
    $bytes = New-Object byte[] ($Hex.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($Hex.Substring($i * 2, 2), 16)
    }
    return $bytes
}

function ConvertTo-CampusHexString {
    param([byte[]]$Bytes)
    if (-not $Bytes) { return '' }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $Bytes) { [void]$sb.Append($b.ToString('x2')) }
    return $sb.ToString()
}

function ConvertTo-CampusRsaHex {
    <#
        复刻门户页面 RSAUtils.encryptedString：
        明文先整体反转，再 RSA(PKCS#1 v1.5) 加密，结果输出小写十六进制。
    #>
    param([string]$Plain, [string]$ExponentHex, [string]$ModulusHex)
    $chars = $Plain.ToCharArray()
    [array]::Reverse($chars)
    $reversed = -join $chars

    $rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider
    $rsa.PersistKeyInCsp = $false
    $p = New-Object System.Security.Cryptography.RSAParameters
    $p.Modulus = (ConvertFrom-CampusHexString $ModulusHex)
    $p.Exponent = (ConvertFrom-CampusHexString $ExponentHex)
    $rsa.ImportParameters($p)
    $enc = $rsa.Encrypt([System.Text.Encoding]::UTF8.GetBytes($reversed), $false)
    $rsa.Clear()
    return (ConvertTo-CampusHexString $enc)
}

function Invoke-CampusEportalLogin {
    <#
        适用：锐捷 ePortal 门户（页面形如 /eportal/index.jsp?wlanuserip=...&wlanacname=...），
              例如中国联通校园网 http://YOUR_PORTAL_IP/eportal。这类门户可见表单并不直接提交，
              登录由页面 JS（AuthInterFace.js 的 doauthen）POST 到 InterFace.do?method=login：
              userId / password / service / queryString 全部做双重 URL 编码，
              queryString 就是门户地址栏 ? 之后的整段（wlanuserip、wlanacname、mac、nasip 等）。
        流程：GET 门户页（拿会话 Cookie 与地址栏 queryString）
              -> 按页面 JS 同样方式编码并 POST InterFace.do?method=login
              -> 解析返回 JSON（result=success / wait），最终由调用方复检是否真的联网。
    #>
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogFile = '',
        [string]$PortalUrl = ''
    )

    $al = $Config.autoLogin
    $timeout = 20
    try { $timeout = [int]$al.timeoutSeconds } catch { $timeout = 20 }

    $username = [string]$al.username
    $password = [string]$al.password
    if (-not $username -or -not $password) {
        Write-CampusLog -Message 'autoLogin.mode=eportal，但 username / password 是空的，跳过自动登录' -Level WARN -LogFile $LogFile
        return $false
    }

    # 门户地址优先用“本轮探测到的最新地址”（带 wlanuserip 等参数），其次才是配置里写死的地址
    $entry = $PortalUrl
    if (-not $entry) { $entry = [string]$al.portalUrl }

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $snap = Get-CampusPortalSnapshot -Config $Config -Url $entry -LogFile $LogFile -WebSession $session

    # 登录接口基址：优先“私网 + 带 /eportal 路径”的地址，并排除 123.123.123.123 这类运营商占位地址。
    # 之前直接拿页面最终地址拼 ./InterFace.do，页面一落到占位地址上，登录就发给了不存在的服务器。
    $baseInfo = Get-CampusEportalBaseUrl -Candidates @($entry, $snap.PortalUrl, [string]$al.portalUrl, $snap.FinalUrl)
    if (-not $baseInfo) {
        Write-CampusLog -Message '没有可用的 ePortal 接口地址（门户地址无法解析），本轮放弃。' -Level WARN -LogFile $LogFile
        return $false
    }
    if ($baseInfo.Source -and $baseInfo.Source -ne $snap.FinalUrl) {
        Write-CampusLog -Message "ePortal 接口基址按门户服务器定位为 $($baseInfo.Base)（来源 $($baseInfo.Source)）" -Level DEBUG -LogFile $LogFile
    }

    # 对应页面 JS 的 getQueryString()：document.location.search 去掉开头的 '?'
    $query = ''
    foreach ($u in @($snap.FinalUrl, $snap.PortalUrl, $entry)) {
        if ($query -or -not $u) { continue }
        try { $query = ([System.Uri]$u).Query.TrimStart('?') } catch { }
    }
    if (-not $query -and $snap.Body) {
        # 有些门户把参数写在页面里的 iframe / JS 里，而不是地址栏
        $m = [regex]::Match([string]$snap.Body, '(?i)wlanuserip=[^\s"''<>&]*(?:&(?:amp;)?[^\s"''<>]*)*')
        if ($m.Success) {
            $candidate = $m.Value -replace '&amp;', '&'
            if ($candidate -match '(?i)wlanuserip=') {
                $query = $candidate
                Write-CampusLog -Message '门户地址没有 queryString，改从门户页面内容里提取网络参数。' -Level WARN -LogFile $LogFile
            }
        }
    }

    # queryString 兜底：门户没给（例如探测到的是根地址 / 已经是重定向后的落地页）时，
    # 用本机网卡信息自己拼一条。锐捷 ePortal 只认 wlanuserip / mac / t 这几个关键参数，
    # 拼装的参数比“空着不提交”有机会成功得多。
    if (-not $query) {
        $ipStatus = Get-CampusIPv4Status
        if ($ipStatus.Address) {
            $mac = Get-CampusWlanMac -InterfaceName $ipStatus.Name
            if (-not $mac) { $mac = '111111111' }
            $nasip = ''
            try { $nasip = ([System.Uri]$baseInfo.Base).Host } catch { }
            $ts = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
            $query = 'wlanuserip={0}&wlanacname=&nasip={1}&mac={2}&t={3}&url=http://www.baidu.com' -f $ipStatus.Address, $nasip, $mac, $ts
            Write-CampusLog -Message "门户没有给出 queryString，按本机信息自行拼装（$($ipStatus.Address) / $mac）" -Level WARN -LogFile $LogFile
        } else {
            Write-CampusLog -Message '门户没有给出 queryString，本机也拿不到有效 IPv4（DHCP 未完成），本轮放弃。' -Level WARN -LogFile $LogFile
            return $false
        }
    }

    # 用户名前缀：部分运营商门户会在用户名前拼一段（页面变量 prefixValue / 隐藏域）
    $prefix = ''
    $pm = [regex]::Match([string]$snap.Body, '(?i)prefixValue\s*=\s*["'']([^"'']*)["'']')
    if ($pm.Success) { $prefix = $pm.Groups[1].Value }
    if ($prefix) { $username = $prefix + $username }

    # 密码加密：门户若把 passwordEncrypt 置为 true，就必须按页面公钥做 RSA，否则一定登录失败
    $macForPwd = '111111111'
    $mm = [regex]::Match($query, '(?i)(?:^|&)mac=([^&]*)')
    if ($mm.Success -and $mm.Groups[1].Value) { $macForPwd = $mm.Groups[1].Value }

    $passwordForSend = $password
    $passwordEncryptFlag = 'false'
    $encryptSwitch = Get-CampusHtmlFieldValue -Html $snap.Body -Id 'passwordEncrypt'
    if ($encryptSwitch -match '(?i)^true$') {
        $exponent = Get-CampusHtmlFieldValue -Html $snap.Body -Id 'publicKeyExponent'
        $modulus = Get-CampusHtmlFieldValue -Html $snap.Body -Id 'publicKeyModulus'
        if ($exponent -and $modulus) {
            try {
                $passwordForSend = ConvertTo-CampusRsaHex -Plain ($password + '>' + $macForPwd) -ExponentHex $exponent -ModulusHex $modulus
                $passwordEncryptFlag = 'true'
                Write-CampusLog -Message '门户启用了密码 RSA 加密，已按页面公钥加密后提交。' -Level DEBUG -LogFile $LogFile
            } catch {
                Write-CampusLog -Message "密码 RSA 加密失败，退回明文提交：$($_.Exception.Message)" -Level WARN -LogFile $LogFile
                $passwordForSend = $password
            }
        } else {
            Write-CampusLog -Message '门户要求密码加密，但页面上没取到公钥（多半没拿到真正的登录页），先按明文提交。' -Level WARN -LogFile $LogFile
        }
    }

    $serviceEnc = ''
    if ($al.eportalService) {
        $serviceEnc = ConvertTo-CampusDoubleEncoded ([string]$al.eportalService)
    } else {
        $serviceFromPage = Get-CampusHtmlFieldValue -Html $snap.Body -Id 'net_access_type'
        if ($serviceFromPage) { $serviceEnc = ConvertTo-CampusDoubleEncoded $serviceFromPage }
    }

    $body = 'userId={0}&password={1}&service={2}&queryString={3}&operatorPwd=&operatorUserId=&validcode=&passwordEncrypt={4}' -f `
        (ConvertTo-CampusDoubleEncoded $username),
        (ConvertTo-CampusDoubleEncoded $passwordForSend),
        $serviceEnc,
        (ConvertTo-CampusDoubleEncoded $query),
        $passwordEncryptFlag

    # 对应页面 JS 的 AuthInterFace.init("./")：接口就在门户服务器的 /eportal/ 目录下
    $loginUrl = $baseInfo.Base + 'InterFace.do?method=login'

    $headers = @{}
    if ($al.useReferer -and $snap.FinalUrl) { $headers['Referer'] = [string]$snap.FinalUrl }
    if ($al.extraHeaders) { foreach ($k in @($al.extraHeaders.Keys)) { $headers[[string]$k] = [string]$al.extraHeaders[$k] } }

    $postParams = @{
        Uri                = $loginUrl
        Method             = 'POST'
        Body               = $body
        ContentType        = 'application/x-www-form-urlencoded; charset=UTF-8'
        WebSession         = $session
        UseBasicParsing    = $true
        TimeoutSec         = $timeout
        MaximumRedirection = 5
        UserAgent          = $script:CampusUserAgent
    }
    if ($headers.Count -gt 0) { $postParams['Headers'] = $headers }

    Write-CampusLog -Message ("ePortal 模式：提交到 {0}（queryString 共 {1} 字符）" -f $loginUrl, $query.Length) -LogFile $LogFile
    try {
        $resp = Invoke-WebRequest @postParams
        $text = [string]$resp.Content
        $preview = $text
        if ($preview.Length -gt 300) { $preview = $preview.Substring(0, 300) }
        Write-CampusLog -Message "ePortal 登录接口返回：$preview" -LogFile $LogFile
        if ($text -match '"result"\s*:\s*"success"') {
            Write-CampusLog -Message 'ePortal 登录接口返回 success。' -Level OK -LogFile $LogFile
            return $true
        }
        if ($text -match '"result"\s*:\s*"wait"') {
            Write-CampusLog -Message 'ePortal 登录接口返回 wait，等待认证生效，交由联网复检判断。' -Level WARN -LogFile $LogFile
            return $true
        }
        Write-CampusLog -Message "ePortal 登录被拒：$preview" -Level WARN -LogFile $LogFile
        return $false
    } catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -match '超时|timed out|timeout') {
            # 门户设备经常收下请求却不回响应、但账号其实已认证成功，交给调用方复检联网状态
            Write-CampusLog -Message 'ePortal 登录提交超时（门户常见：已受理但不回响应），账号可能已认证成功，改为复检联网状态判断。' -Level WARN -LogFile $LogFile
            return $true
        }
        Write-CampusLog -Message "ePortal 登录请求失败：$errMsg" -Level WARN -LogFile $LogFile
        return $false
    }
}

function Invoke-CampusAutoLogin {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogFile = '',
        [string]$PortalUrl = ''
    )
    $al = $Config.autoLogin
    if (-not $al.enabled) { return $false }

    # 占位值保护：配置模板里的 YOUR_* 不是真实账号，直接跳过，避免拿占位值反复去门户提交
    $placeholderUser = ([string]$al.username).Trim()
    $placeholderPass = [string]$al.password
    if ($placeholderUser -like 'YOUR_*' -or $placeholderPass -like 'YOUR_*') {
        Write-CampusLog -Message 'autoLogin 里还是占位值（YOUR_ACCOUNT / YOUR_PASSWORD），跳过自动认证；请先在 config/config.json 填入真实账号密码' -Level WARN -LogFile $LogFile
        return $false
    }

    # eportal：锐捷 ePortal（/eportal/index.jsp，联通校园网常见），登录走 InterFace.do?method=login
    if ([string]$al.mode -ieq 'eportal') {
        return (Invoke-CampusEportalLogin -Config $Config -LogFile $LogFile -PortalUrl $PortalUrl)
    }

    # portal-form：每次现抓门户页（拿新的一次性令牌）再提交，适合联通校园网这类带隐藏令牌的门户
    if ([string]$al.mode -ieq 'portal-form') {
        return (Invoke-CampusPortalFormLogin -Config $Config -LogFile $LogFile -PortalUrl $PortalUrl)
    }

    if (-not $al.loginUrl) {
        Write-CampusLog -Message 'autoLogin 已启用但未配置 loginUrl，跳过' -Level WARN -LogFile $LogFile
        return $false
    }

    $timeout = 20
    try { $timeout = [int]$al.timeoutSeconds } catch { $timeout = 20 }

    try {
        $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
        if ($al.preRequestUrl) {
            Write-CampusLog -Message "预请求门户首页：$($al.preRequestUrl)" -LogFile $LogFile
            Invoke-WebRequest -Uri ([string]$al.preRequestUrl) -WebSession $session -UseBasicParsing -TimeoutSec $timeout -UserAgent $script:CampusUserAgent | Out-Null
        }

        $pairs = @()
        if ($al.form) {
            foreach ($k in @($al.form.Keys)) {
                $pairs += ('{0}={1}' -f [System.Uri]::EscapeDataString([string]$k), [System.Uri]::EscapeDataString([string]$al.form[$k]))
            }
        }
        $body = $pairs -join '&'

        $headers = @{}
        foreach ($k in @($al.extraHeaders.Keys)) { $headers[[string]$k] = [string]$al.extraHeaders[$k] }

        $postParams = @{
            Uri                = [string]$al.loginUrl
            Method             = [string]$al.method
            Body               = $body
            ContentType        = [string]$al.contentType
            WebSession         = $session
            UseBasicParsing    = $true
            TimeoutSec         = $timeout
            MaximumRedirection = 5
            UserAgent          = $script:CampusUserAgent
        }
        if ($headers.Count -gt 0) { $postParams['Headers'] = $headers }

        Write-CampusLog -Message "正在提交门户登录表单：$($al.loginUrl)" -LogFile $LogFile
        $resp = Invoke-WebRequest @postParams
        Write-CampusLog -Message "登录请求已发送，HTTP $([int]$resp.StatusCode)，返回 $($resp.Content.Length) 字节" -LogFile $LogFile
        return $true
    } catch {
        Write-CampusLog -Message "门户登录请求失败：$($_.Exception.Message)" -Level WARN -LogFile $LogFile
        return $false
    }
}

# ---------------------------------------------------------------- 诊断输出

function Show-CampusDiagnostics {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogFile = ''
    )
    Write-Host ''
    Write-Host '================ 校园网状态诊断 ================' -ForegroundColor Cyan
    $wl = Get-WlanStatus
    Write-Host ("无线网卡      : {0}" -f $(if ($wl.Available) { '可用' } else { '不可用 / 未安装' }))
    Write-Host ("当前 SSID     : {0}" -f $(if ($wl.Ssid) { $wl.Ssid } else { '(未连接)' }))
    Write-Host ("目标 SSID     : {0}" -f (@($Config.ssid) -join ' , '))
    Write-Host ("目标配置文件  : {0}" -f $Config.profileName)
    $profiles = @(Get-CampusWlanProfiles)
    $hasProfile = ($profiles -contains [string]$Config.profileName)
    Write-Host ("配置文件存在  : {0}" -f $(if ($hasProfile) { '是' } else { '否（需先导入，或修改 profileName）' }))
    $check = Invoke-CampusConnectivityCheck -Config $Config -LogFile $LogFile
    Write-Host ("联网状态      : {0}" -f $(if ($check.Online) { '已联网（无需认证）' } else { '未联网（可能需要门户认证）' }))
    Write-Host ("探测详情      : {0}" -f $check.Detail)
    Write-Host ("门户地址      : {0}" -f $(if ($check.PortalUrl) { $check.PortalUrl } else { '(未探测到，可在 config.autoLogin.portalUrl 手工指定)' }))
    $autoText = '未启用'
    if ($Config.autoLogin.enabled) {
        $autoText = ('已启用（{0}）' -f $Config.autoLogin.mode)
    }
    Write-Host ("后台认证      : {0}" -f $autoText)
    if ($Config.autoLogin.enabled) {
        Write-Host ("认证账号      : {0}" -f $(if (-not $Config.autoLogin.username) { '(未填写)' } elseif ([string]$Config.autoLogin.username -like 'YOUR_*') { '(占位值，待填写)' } else { $Config.autoLogin.username }))
    }
    Write-Host ("浏览器兜底    : {0}" -f $(if ($Config.browser.enabled) { '已启用' } else { '已禁用（纯后台认证）' }))
    $state = Get-CampusState
    if ($state.lastPortalOpenTime) {
        Write-Host ("上次打开门户  : {0}  {1}" -f $state.lastPortalOpenTime, $state.lastPortalOpenUrl)
    }
    Write-Host ("日志文件      : {0}" -f (Get-CampusLogFile -Config $Config))
    Write-Host '================================================' -ForegroundColor Cyan
    Write-Host ''
}

# ---------------------------------------------------------------- 门户表单解析（供抓包助手使用）

function Get-CampusPortalForm {
    param([string]$Html, [string]$Base)

    $fields = @()
    $action = ''
    $method = 'POST'

    if ($Html) {
        $mf = [regex]::Match($Html, '(?is)<form\b([^>]*)>')
        if ($mf.Success) {
            $attrs = $mf.Groups[1].Value
            $a = [regex]::Match($attrs, '(?i)action\s*=\s*["'']([^"'']*)["'']')
            if ($a.Success -and $a.Groups[1].Value.Trim()) {
                $action = Resolve-CampusUrl -Base $Base -Relative $a.Groups[1].Value.Trim()
            }
            $m = [regex]::Match($attrs, '(?i)(?:^|\s)method\s*=\s*["'']?([a-zA-Z]+)')
            if ($m.Success) { $method = $m.Groups[1].Value.ToUpper() }
        }

        foreach ($i in [regex]::Matches($Html, '(?is)<input\b([^>]*)>')) {
            $attrs = $i.Groups[1].Value
            $name = [regex]::Match($attrs, '(?i)\bname\s*=\s*["'']([^"'']*)["'']')
            if (-not $name.Success -or -not $name.Groups[1].Value) { continue }
            $type = [regex]::Match($attrs, '(?i)\btype\s*=\s*["'']?([a-zA-Z]+)')
            $val = [regex]::Match($attrs, '(?i)\bvalue\s*=\s*["'']([^"'']*)["'']')
            $fields += [pscustomobject]@{
                name  = $name.Groups[1].Value
                type  = $(if ($type.Success) { $type.Groups[1].Value.ToLower() } else { 'text' })
                value = $(if ($val.Success) { $val.Groups[1].Value } else { '' })
            }
        }

        foreach ($s in [regex]::Matches($Html, '(?is)<select\b([^>]*)>(.*?)</select>')) {
            $name = [regex]::Match($s.Groups[1].Value, '(?i)\bname\s*=\s*["'']([^"'']*)["'']')
            if (-not $name.Success -or -not $name.Groups[1].Value) { continue }
            $opts = @()
            foreach ($o in [regex]::Matches($s.Groups[2].Value, '(?is)<option\b([^>]*)>')) {
                $v = [regex]::Match($o.Groups[1].Value, '(?i)\bvalue\s*=\s*["'']([^"'']*)["'']')
                if ($v.Success) { $opts += $v.Groups[1].Value }
            }
            $fields += [pscustomobject]@{
                name  = $name.Groups[1].Value
                type  = 'select'
                value = $(if ($opts.Count -gt 0) { $opts[0] } else { '' })
            }
        }
    }

    $passwordField = ''
    $usernameField = ''
    foreach ($f in $fields) {
        if ((-not $passwordField) -and $f.type -eq 'password') { $passwordField = $f.name }
    }

    # 排除门户里的“基础设施”字段（运营商门户常见 wlanuserip / nasip / wlanacname 之类，很容易把 user 抢走）
    $blockedPattern = '(?i)^(wlanuserip|wlanusermac|wlanacip|wlanacname|nasip|nasid|basip|ssid|mac|ip|ipv4|url|uri|redirect|redirecturl|ticket|token|session|sessionid|device|terminal|switch|lang|time)'
    $strongPattern = '(?i)^(username|user_name|userid|user_id|useraccount|account|accountname|acct|loginname|login_name|loginuser|studentid|stu_id|stuid|phone|mobile|mobilephone|telephone|user|name)$'
    $weakPattern = '(?i)(user|account|acct|login|uid|phone|mobile|stu|name)'

    $candidates = @()
    foreach ($f in $fields) {
        if ($f.type -ne 'text' -and $f.type -ne 'select') { continue }
        if ($passwordField -and $f.name -ieq $passwordField) { continue }
        if ($f.name -match $blockedPattern) { continue }
        $candidates += $f
    }
    foreach ($f in $candidates) {
        if ($f.name -match $strongPattern) { $usernameField = $f.name; break }
    }
    if (-not $usernameField) {
        foreach ($f in $candidates) {
            if ($f.name -match $weakPattern) { $usernameField = $f.name; break }
        }
    }
    if (-not $usernameField -and $candidates.Count -gt 0) { $usernameField = $candidates[0].name }

    return [pscustomobject]@{
        Action        = $action
        Method        = $method
        Fields        = $fields
        UsernameField = $usernameField
        PasswordField = $passwordField
    }
}

function Get-CampusFormScore {
    param($Form)
    if (-not $Form) { return 0 }
    $score = [int]$Form.Fields.Count
    if ($Form.UsernameField) { $score += 50 }
    if ($Form.PasswordField) { $score += 100 }
    return $score
}

function Get-CampusFrameUrls {
    param([string]$Html, [string]$Base)
    $urls = @()
    if (-not $Html) { return $urls }
    foreach ($m in [regex]::Matches($Html, '(?is)<(?:frame|iframe)\b([^>]*)>')) {
        $src = [regex]::Match($m.Groups[1].Value, '(?i)\bsrc\s*=\s*["'']([^"'']+)["'']')
        if (-not $src.Success) { continue }
        $raw = $src.Groups[1].Value.Trim()
        if (-not $raw) { continue }
        if ($raw -match '(?i)^(about:|javascript:|#)') { continue }
        $full = Resolve-CampusUrl -Base $Base -Relative $raw
        if ($full) { $urls += $full }
    }
    return $urls
}

function Get-CampusFormActionFromScripts {
    <#
        门户表单常常 action="" ，真实提交地址写在 JS 里，例如：
            document.forms[0].action = "/portalLogin";
        本函数把登录页引用的 JS 抓下来扫一遍，找出这个地址。
    #>
    param(
        [string]$Html,
        [string]$Base,
        $WebSession = $null,
        [int]$MaxScripts = 5
    )
    if (-not $Html) { return '' }

    $srcs = @()
    foreach ($m in [regex]::Matches($Html, '(?is)<script\b([^>]*)>')) {
        $src = [regex]::Match($m.Groups[1].Value, '(?i)\bsrc\s*=\s*["'']([^"'']+)["'']')
        if ($src.Success -and $src.Groups[1].Value) {
            $srcs += (Resolve-CampusUrl -Base $Base -Relative $src.Groups[1].Value)
        }
    }

    $count = 0
    foreach ($s in $srcs) {
        if ($count -ge $MaxScripts) { break }
        $count++
        $r = Invoke-CampusHttp -Url $s -TimeoutMs 8000 -WebSession $WebSession
        if (-not $r.Body) { continue }
        foreach ($pattern in @('(?i)forms\[\d+\]\.action\s*=\s*["'']([^"'']+)["'']', '(?i)\.action\s*=\s*["''](/?[^"''\s]+)["'']')) {
            $m = [regex]::Match($r.Body, $pattern)
            if ($m.Success) {
                $candidate = $m.Groups[1].Value.Trim()
                if ($candidate) {
                    return (Resolve-CampusUrl -Base $Base -Relative $candidate)
                }
            }
        }
    }
    return ''
}

function Get-CampusPortalSnapshot {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [string]$Url = '',
        [string]$SaveHtmlDir = '',
        [string]$LogFile = '',
        [int]$Depth = 0,
        $WebSession = $null
    )

    $portalUrl = $Url
    if (-not $portalUrl) {
        $check = Invoke-CampusConnectivityCheck -Config $Config -LogFile $LogFile
        $portalUrl = [string]$check.PortalUrl
        if ($check.Online) {
            Write-CampusLog -Message '当前已经联网，运营商不会跳转到认证门户。' -Level WARN -LogFile $LogFile
        }
        if (-not $portalUrl) {
            $portalUrl = [string]$Config.browser.fallbackUrl
            Write-CampusLog -Message "未能探测到门户地址，改用兜底地址试探：$portalUrl" -Level WARN -LogFile $LogFile
        }
    }

    $resp = Invoke-CampusHttp -Url $portalUrl -TimeoutMs 15000 -AllowRedirect -WebSession $WebSession
    $htmlPath = ''
    if ($SaveHtmlDir -and $resp.Body) {
        if (-not (Test-Path -LiteralPath $SaveHtmlDir)) { New-Item -ItemType Directory -Path $SaveHtmlDir -Force | Out-Null }
        $htmlPath = Join-Path $SaveHtmlDir ('portal-{0}-d{1}.html' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'), $Depth)
        try { [IO.File]::WriteAllText($htmlPath, $resp.Body, (New-Object Text.UTF8Encoding $false)) } catch { $htmlPath = '' }
    }

    $form = Get-CampusPortalForm -Html $resp.Body -Base $resp.FinalUrl
    if (-not $form.Action) {
        # 有些门户的 <form action=""> 是空的，真实地址由 JS 在提交前写入；
        # 先把 JS 里能找到的地址填进来，避免后台认证 POST 到错误的页面地址。
        $fromJs = Get-CampusFormActionFromScripts -Html $resp.Body -Base $resp.FinalUrl -WebSession $WebSession
        if ($fromJs) {
            $form.Action = $fromJs
            Write-CampusLog -Message "从门户 JS 中发现真实提交地址：$fromJs" -Level DEBUG -LogFile $LogFile
        } else {
            $form.Action = $resp.FinalUrl
        }
    }

    $best = [pscustomobject]@{
        PortalUrl = $portalUrl
        FinalUrl  = $resp.FinalUrl
        Status    = $resp.Status
        HtmlPath  = $htmlPath
        Form      = $form
        Body      = $resp.Body
        Depth     = $Depth
    }

    # 很多运营商门户（例如联通校园网常见的框架式门户）首屏是 frameset，
    # 真正的账号密码表单藏在子框架里；这里跟进子框架，并挑“最像登录表单”的那个。
    if ($Depth -lt 2) {
        foreach ($frameUrl in (Get-CampusFrameUrls -Html $resp.Body -Base $resp.FinalUrl)) {
            if ($frameUrl -match '(?i)blank\.html$') { continue }
            if ($frameUrl -ieq $resp.FinalUrl) { continue }
            Write-CampusLog -Message "门户是框架页，跟进子框架：$frameUrl" -Level DEBUG -LogFile $LogFile
            $child = Get-CampusPortalSnapshot -Config $Config -Url $frameUrl -SaveHtmlDir $SaveHtmlDir -LogFile $LogFile -Depth ($Depth + 1) -WebSession $WebSession
            if ((Get-CampusFormScore -Form $child.Form) -gt (Get-CampusFormScore -Form $best.Form)) {
                $best = $child
                $best.PortalUrl = $portalUrl
            }
        }
    }

    return $best
}

Export-ModuleMember -Function *-Campus*, Get-WlanStatus, Connect-CampusWifi
