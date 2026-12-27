# 中国联通校园网自动连接（开机自启 + 后台认证）

面向 Windows 10/11：**开机登录后自动连上中国联通校园网 Wi-Fi（默认 `YOUR_CAMPUS_SSID`），
在后台直接完成门户认证，全程不打开浏览器。**

本项目的分工是：
> Windows 负责“连上无线”，脚本负责“在后台提交门户认证”。

> **关于本仓库里的占位值**
> 为便于公开发布，原开发环境中的校园网 SSID、认证门户地址、认证账号与密码等
> 设备 / 网络 / 账户信息已全部替换为占位值：
>
> | 占位值 | 含义 | 在仓库里的位置 |
> |---|---|---|
> | `YOUR_CAMPUS_SSID` | 校园网无线名称（SSID） | 已写入 `config.example.json`，替换成你的 |
> | `YOUR_PORTAL_IP` | 认证门户地址（内网 IP / 域名） | 只在注释里作示例，`portalUrl` 默认留空 |
> | `YOUR_ACCOUNT` | 认证账号 | 模板里默认留空，填你自己的 |
> | `YOUR_PASSWORD` | 认证密码 | 模板里默认留空，填你自己的 |
>
> 脚本会把带 `YOUR_` 前缀的账号/密码识别为“未填写”，直接跳过自动认证并写一条警告日志，
> 不会拿占位值去提交。
>
> 仓库里**不含**任何运行产物：没有 `config/config.json`（改为从 `config.example.json` 复制），
> 也没有 `logs/`（首次运行时自动创建）。

```mermaid
flowchart TD
    A[登录 Windows] --> B[计划任务 / 启动项触发]
    B --> C[等待无线网卡就绪]
    C --> D{是否已连上 YOUR_CAMPUS_SSID ?}
    D -- 否 --> E[netsh wlan connect 连接目标 SSID]
    D -- 是 --> F
    E --> F[HTTP 探测: 是否已联网]
    F -- 已联网 --> G[记录日志, 退出 0]
    F -- 未联网/被劫持 --> H{后台认证已启用?}
    H -- 是 --> I[抓取门户登录页 / 子框架 / 隐藏令牌]
    I --> J[后台 POST 账号密码]
    J --> K{复检是否真的联网?}
    K -- 是 --> G
    K -- 否, 未到上限 --> I
    K -- 否, 到上限 --> L[停止提交, 继续检查网络]
    H -- 否 --> M{浏览器兜底已启用?}
    M -- 是 --> N[打开默认浏览器到认证页]
    M -- 否 --> L
    L --> O{超时?}
    O -- 否 --> F
    O -- 是 --> P[退出 1, 写日志]
```

---

## 当前配置

下表列的是默认状态；标注「待补充」的项需要按你的校园网环境填写。
首次使用先复制配置模板，再改里面的占位值：

```powershell
Copy-Item .\config\config.example.json .\config\config.json
```

| 项目 | 值 |
|---|---|
| 目标 Wi-Fi | `YOUR_CAMPUS_SSID`（待补充） |
| 运营商 | 中国联通 |
| 认证账号 | `YOUR_ACCOUNT`（待补充） |
| 认证密码 | `YOUR_PASSWORD`（待补充，只写在你自己新建的 `config/config.json`，该文件已在 `.gitignore` 中排除） |
| 默认认证方式 | **后台认证** `autoLogin.mode = eportal`（锐捷 ePortal），不打开浏览器 |
| 浏览器兜底 | 关闭（`browser.enabled = false`） |
| 计划任务名 | `Unicom-AutoConnect`（执行 `scripts/install.ps1` 后注册） |

> 原开发环境的门户是锐捷 ePortal：`http://YOUR_PORTAL_IP/eportal/index.jsp?...`（门户地址待补充）。
> 登录不是提交页面上的可见表单，而是由页面 JS（`AuthInterFace.js` 的 `doauthen`）把
> `userId / password / service / queryString` 双重 URL 编码后 POST 到
> `InterFace.do?method=login`。项目的 `eportal` 模式完整复现了这个流程，所以能纯后台认证。
>
> 其他学校的联通门户如果是普通表单，也可以把 `autoLogin.mode` 改成 `portal-form`；
> 如果是验证码 / JS 加密 / 其他专用协议，见文末「适配说明」。

## 目录结构

```text
Unicom-AutoConnect/
├── src/
│   ├── CampusNet.psm1           核心模块：无线连接 / 联网探测 / 门户发现 / ePortal 与表单后台认证 / 可选浏览器
│   └── Connect-CampusNet.ps1    主入口（计划任务实际执行的就是它）
├── config/
│   └── config.example.json      带说明的配置模板（复制为 config.json 再改，config.json 不进仓库）
├── scripts/
│   ├── install.ps1              安装开机自启（默认计划任务 + 启动文件夹双保险）
│   ├── uninstall.ps1            卸载
│   ├── status.ps1               一键诊断 + 配置向导（自动填 SSID、交互填账号密码）
│   ├── prepare-wifi.ps1         无线配置检查 / 导入 / 自动连接设置
│   ├── capture-portal.ps1       抓包助手：解析门户登录表单，生成 autoLogin 配置
│   ├── run-now.cmd              双击即手动跑一次
│   ├── capture-portal.cmd       双击即运行抓包助手
│   └── status.cmd               双击即看诊断
├── tests/
│   └── Test-CampusNet.ps1       离线自检（本地模拟门户，不联网不改系统）
├── extension/                   可选：Chromium 扩展，浏览器兜底时自动填表
├── tools/
│   └── Normalize-Encoding.ps1   开发用：统一源码编码（.ps1 加 UTF-8 BOM）+ 语法检查
└── (logs/)                      运行时自动生成：日志与状态，已 gitignore，仓库里没有
```

## 三分钟上手

0. **先确认 Windows 里已经有这个 Wi-Fi 的配置文件**（本项目只负责“连接”，不负责“首次输入 Wi-Fi 密码”）：

```powershell
netsh wlan show profiles
```

   能看到 `YOUR_CAMPUS_SSID` 就行。没有的话，先手动点一次任务栏 Wi-Fi 连上它；或者从别的电脑导出 XML 再导入：

```powershell
netsh wlan export profile name="YOUR_CAMPUS_SSID" folder=.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\prepare-wifi.ps1 -Ssid "YOUR_CAMPUS_SSID" -ImportXml ".\Wi-Fi-YOUR_CAMPUS_SSID.xml"
```

1. **先跑一次诊断**（双击）→ `scripts\status.cmd`
   脚本会自动把“本机当前已连接的 Wi-Fi（SSID）”填进配置文件；如果配置里的账号 / 密码
   还是空的（或 `YOUR_` 占位值），会在控制台里问你，直接输入回车保存即可（密码输入时不回显）。
   然后确认：无线网卡可用、目标 SSID 正确、配置文件存在、后台认证已启用、当前是否已联网。

2. **手动跑一次完整后台认证**（双击）→ `scripts\run-now.cmd`
   如果当前没联网，脚本应该会：连 Wi-Fi → 发现门户 → 后台 POST 账号密码 → 复检联网成功。
   全程不需要浏览器，也不会弹认证页。

3. **装开机自启**（PowerShell 里执行）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1
```

   想先看看会做什么、不动系统：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -DryRun
```

   默认同时装「计划任务」和「启动文件夹快捷方式」两套自启动（主脚本带互斥锁，两者同时触发
   也不会重复认证）。不需要管理员权限时只用启动项：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Mode StartupFolder
```

   卸载：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\uninstall.ps1
```

> **注意**：如果本机之前装过其他版本的校园网自启任务（例如已经有一个 `Unicom-AutoConnect`
> 或 `CUCC-AutoConnect`），请先卸载 / 禁用旧的，只保留一个认证脚本，避免两个脚本同时提交登录。
> 本项目的 `install.ps1` 只会覆盖同名的 `Unicom-AutoConnect`，不会动其他名字的任务。

## 后台认证是怎么做的

### `eportal` 模式（默认，锐捷 ePortal）

1. 用微软 NCSI / 谷歌 204 探测是否已经联网；
2. 没联网时，从 302 `Location`、`meta refresh`、JS 跳转（含 `top.self.location.href=...` 这种写法）
   或当前劫持页正文里拿到门户地址
   （例如 `http://YOUR_PORTAL_IP/eportal/index.jsp?wlanuserip=...&wlanacname=...&mac=...`）；
3. GET 门户页，保留会话 Cookie，并取出地址栏 `?` 之后的整段 `queryString`；
4. **按门户服务器定位接口地址**：取私网地址、带 `/eportal` 路径的那个，拼成
   `http://YOUR_PORTAL_IP/eportal/InterFace.do?method=login`。
   屏蔽 `123.123.123.123` 这类运营商占位地址——踩过坑，见下面「常见问题」；
5. 按页面 `doauthen` 的规则，把 `userId`、`password`、`service`、`queryString`
   各做**两次** `encodeURIComponent`（PowerShell 里是两次 `EscapeDataString`）；
   若页面把 `passwordEncrypt` 置为 `true`，先按页面公钥做 RSA（明文整体反转后再加密，输出十六进制）；
6. POST 到 `InterFace.do?method=login`，请求体形如：
   `userId=...&password=...&service=...&queryString=...&operatorPwd=&operatorUserId=&validcode=&passwordEncrypt=false`；
7. 解析接口返回的 JSON：`result=success` 或 `wait` 都继续；
8. **最终以联网探测为准**：能重新打开网页才算认证成功，避免门户返回“假成功”。

### `portal-form` 模式（通用表单门户）

1. GET 门户首页；如果首屏是 `frameset` / `iframe`，跟进子框架，挑“最像登录表单”的那个；
2. 解析表单：提交地址、提交方法、所有 `input` / `select` 字段；账号框和密码框自动识别；
3. 如果 `<form action="">` 是空的，扫门户引用的 JS，找出 `forms[0].action = "/..."` 这类真实提交地址；
4. 隐藏字段（含一次性令牌）原样带回，填上账号密码，按 `application/x-www-form-urlencoded` POST；
5. 请求带上 `Referer`、浏览器 UA、Cookie 会话；同样以联网复检结果为准。

登录接口有时会“收下请求但不回响应”，客户端会超时；这种情况不会直接判失败，而是交给复检联网状态判断。

## 三种认证方式

| 方式 | 配置 | 效果 | 当前状态 |
|---|---|---|---|
| A. 后台认证（默认） | `autoLogin.enabled = true` | 后台直接提交账号密码（默认走 ePortal 协议），**完全不弹浏览器** | **已启用** |
| B. 浏览器兜底 | `browser.enabled = true` | 后台认证失败后打开默认浏览器到门户，手动点登录 | 关闭 |
| C. 浏览器扩展自动填表 | 装 `extension/` + 填账号 | 浏览器兜底时自动填账号密码并提交 | 可选，未启用 |

默认只走 A。A 连续失败 `autoLogin.maxAttempts` 次后会停止提交，避免学校门户锁账号；如果 B 没开，脚本会继续检查网络直到总超时。

### 启用浏览器兜底

只在后台认证搞不定（验证码、复杂 JS 加密等）时再用：

```json
"browser": {
  "enabled": true
}
```

然后把 `extension/` 加载到 Chromium 浏览器，扩展会在门户页自动填表。
不装扩展也可以，只是需要手动点一下登录。

## 配置说明（`config/config.json`，由 `config.example.json` 复制而来）

| 字段 | 含义 | 当前值 / 备注 |
|---|---|---|
| `ssid` | 目标无线名，按优先级排列 | `["YOUR_CAMPUS_SSID"]` |
| `profileName` | Windows 无线配置文件名 | 留空 = 取 `ssid` 第一项 |
| `interfaceName` | 无线网卡名（如 `WLAN`） | 留空让 netsh 自动选 |
| `connectTimeoutSeconds` | 单次连接 SSID 的超时 | 45 |
| `overallTimeoutMinutes` | 整轮重试总时长 | 15 |
| `retryIntervalSeconds` | 每轮间隔 | 10 |
| `autoLogin.enabled` | 是否启用后台认证 | `true` |
| `autoLogin.mode` | `eportal` / `portal-form` / `static` | `eportal`（锐捷 ePortal） |
| `autoLogin.eportalService` | ePortal 的可选 `service` 参数 | 留空即可，学校要求选服务时再填 |
| `autoLogin.portalUrl` | 手工指定门户地址 | 留空 = 自动探测（推荐） |
| `autoLogin.submitUrl` | 真实提交地址，可写相对路径 | 留空 = 用表单 action（含 JS 动态 action） |
| `autoLogin.username` | 认证账号 | 待补充（模板中留空 = 跳过认证） |
| `autoLogin.password` | 认证密码 | 待补充（模板中留空 = 跳过认证） |
| `autoLogin.usernameField` | 账号字段名 | 留空自动识别；识别不准时手工填 |
| `autoLogin.passwordField` | 密码字段名 | 留空自动识别；识别不准时手工填 |
| `autoLogin.extraFields` | 额外固定提交字段 | 如 `{ "serviceType": "301" }` |
| `autoLogin.maxAttempts` | 一轮最多尝试几次 | 3（防止锁账号） |
| `autoLogin.timeoutSeconds` | 单次请求超时 | 20 |
| `browser.enabled` | 浏览器兜底 | `false`（纯后台） |
| `browser.url` | 手工指定门户地址 | 留空自动探测 |
| `browser.fallbackUrl` | 探测不到门户时的兜底地址 | 打开它会触发运营商跳转 |
| `probes` | 联网判定规则 | 默认微软 NCSI + 谷歌 204 |
| `logging.keepDays` | 日志保留天数 | 14 |

`static` 模式只适合提交地址和字段都固定的门户；带一次性令牌的门户必须用 `portal-form`，否则第二次就失效。
锐捷 ePortal 不要用 `portal-form`：页面上的可见表单只是摆设，真正的登录接口是 `InterFace.do?method=login`，必须用 `eportal` 模式。

## 适配说明：不同学校的联通门户

先在不认证的状态下双击 `scripts\capture-portal.cmd`（或运行 `capture-portal.ps1`）。
它会自动找门户、跟进框架页、解析所有字段，并把结果留档到 `logs\capture-last.txt`。
如果识别到锐捷 ePortal（URL 含 `/eportal/`，或页面里有 `InterFace.do?method=login` / `AuthInterFace`），
它会自动建议 `mode = eportal`；否则建议 `portal-form`。
如果当前已经能上网，门户不会返回登录表单，可以手动指定地址：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\capture-portal.ps1 -Url http://10.0.0.1/portal -Write
```

抓包结果可以直接写回 `config.json`（`-Write` 会保留已填的账号密码）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\capture-portal.ps1 -Write
```

常见调整：

- **确认是锐捷 ePortal**：`autoLogin.mode` 保持 `eportal`，不要填字段名 / 提交地址；
- **普通表单门户**：`autoLogin.mode` 改成 `portal-form`；
- **字段名识别不准**：把 `autoLogin.usernameField` / `passwordField` 改成抓到的 `name`；
- **提交地址不是表单 `action`**：把 `autoLogin.submitUrl` 改成抓到的地址（相对路径也行）；
- **需要额外固定字段**：填 `autoLogin.extraFields`；ePortal 的服务名填 `eportalService`；
- **门户地址固定**：填 `autoLogin.portalUrl`，跳过自动发现；
- **门户要求先访问某个页面拿 Cookie**：static 模式下可配 `preRequestUrl`。

> **纯 HTTP 后台认证的边界**：如果门户使用图形验证码、短信验证码、动态口令，
> 或者密码在 JS 里做了新的加密 / 挑战应答（不同厂商、不同版本可能不一样），
> 单纯 POST 无法完成认证。这时只能：
> 1) 打开 `browser.enabled` 用浏览器兜底（可配合 `extension/` 自动填表）；或
> 2) 按抓包结果扩展 `src/CampusNet.psm1` 里对应的登录函数（ePortal 是 `Invoke-CampusEportalLogin`，普通表单是 `Invoke-CampusPortalFormLogin`）。
> 项目不会假装能绕过验证码或加密。

## 常见问题

**Q：日志里一直“反复尝试”，怎么都认证不上？**

先看日志里这几行：

- `ePortal 模式：提交到 http://.../InterFace.do?method=login` —— **这里的地址必须是门户自己的内网地址**
  （例如 `http://YOUR_PORTAL_IP/eportal/...`）。如果出现 `123.123.123.123`，说明拿错了接口地址：
  那是运营商劫持页里的占位地址，请求必然以“基础连接已经关闭: 连接被意外关闭”收场。
  现已修复——接口地址按“私网优先、带 `/eportal` 路径优先”挑选，并直接拉黑占位地址。
- `暂时没有发现认证门户` —— 说明还没拿到带 `wlanuserip` 的门户地址。
  部分 AC 在未认证时**不是 302 重定向，而是返回 HTTP 200 + 一段
  `<script>top.self.location.href='http://YOUR_PORTAL_IP/eportal/index.jsp?...'</script>`**。
  早期版本把这种 200 当成“已经联网”或“拿不到门户”，现在会解析正文里的完整门户地址。
- `ePortal 登录接口返回：{"result":"fail",...}` —— 看 `message` 字段，一般会直说
  “用户名或密码错误”“账号已欠费”之类。

**Q：为什么不能自己拼 `wlanuserip` 参数？**

有些 AC 会把 `wlanuserip` / `mac` / `nasip` 做加密（日志里是一串 32 位十六进制），
每次会话都不一样，只能从 AC 给的门户地址里原样取出来。代码里虽然留了“按本机信息拼装”的兜底，
但那只是最后的挣扎，正常路径一定是解析劫持页里的真实地址。

**Q：SSID 到底叫什么？**
任务栏点 Wi-Fi 图标看，或执行 `netsh wlan show interfaces`。本项目默认 `YOUR_CAMPUS_SSID`。

**Q：提示“未找到无线配置文件”**
说明这台电脑从没连过该 Wi-Fi，Windows 里没有它的凭据。先手动连一次（输一次 Wi-Fi 密码），之后 Windows 会记住；
或者从别的电脑导出 XML 再导入（见上面的命令）。

**Q：为什么完全不弹浏览器？**
这是默认设计：`config.json` 里 `browser.enabled = false`，只走后台认证。
如果只是想让浏览器打开认证页，把它改成 `true` 即可；`-NoBrowser` 参数可以临时强行禁止浏览器。

**Q：怎么看后台认证到底提交了什么？**
看 `logs\connect-YYYYMMDD.log`。ePortal 模式会记录：
门户地址、提交到 `InterFace.do?method=login` 的 queryString 长度、接口返回的 JSON、复检结果；
普通表单模式会记录：识别到的账号/密码字段、带回的字段数量、提交地址、HTTP 状态、复检结果。
`logs\capture-last.txt` 里还有门户表单的完整字段清单。

**Q：后台认证失败，会不会把账号锁了？**
默认一轮最多尝试 3 次（`autoLogin.maxAttempts`），达到上限后停止提交，继续检查网络直到超时。
如果学校门户策略很严，可以把它改成 1 或 2。

**Q：怎么让它掉线后自动重连？**

默认**不做**定时复查：登录后跑一次，认证成功就退出，之后不会再启动任何窗口。
单次运行本身会在 `-TimeoutMinutes`（默认 15 分钟）内反复重试，足以覆盖“开机 DHCP 没跑完”“无线掉一次”的情况。

如果确实要“掉线后自动重连”，再显式打开定时复查：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -RepeatMinutes 5 -RecoveryWindowMinutes 60
```

代价是：复查期间每个间隔都会新起一次进程，**已联网时虽然秒退，但仍会闪一下窗口**。
`-RepeatMinutes 0`（默认）就是关掉复查、只保留登录时那一次。

**Q：日志里出现“网络尚未就绪：…… 本轮不探测门户”？**
这是正常的开机等待。`netsh` 显示“已连接”不代表能发包——DHCP 没跑完前网卡上只有 `169.254.x.x`，
没有默认网关，这时候发任何请求都必然失败。脚本会先等有效 IPv4 + 默认网关，再开始探测门户，
所以看到的应该是“第 N 次检查 → 网络尚未就绪 → 第 N+1 次检查 → 后台认证尝试 1/3”这样的顺序。
如果一直卡在“网络尚未就绪”，检查 Wi-Fi 是否需要先连一次、DHCP 是否正常。

**Q：开机后日志写到一半就没动静了，网络也没连上？**
这类“脚本像是死掉了”的情况，日志尾部通常会停在某一轮检查中间，计划任务的上次运行结果是
`3221225786`（`0xC000013A`，即进程被 Ctrl+C / 控制台中断）——说明进程是被外部打断的，不是脚本自己退出。
现在的处理是：脚本注册了 `Ctrl+C` 处理器并给每一轮检查加了 try/catch，任何单轮异常只影响那一轮；
另外计划任务配置了「失败自动重试 3 次、间隔 1 分钟」，只有脚本以非 0 退出（确实没连上）才会重跑，
认证成功后不会再有后续启动。

**Q：日志里出现“另一个实例正在运行，本次跳过”？**
这是正常的保护：`install.ps1` 默认同时安装「计划任务」和「启动文件夹快捷方式」两套自启动，
开机时两者可能同时触发。主脚本带互斥锁，同一时刻只有一个实例干活，后启动的那个直接退出，
不会重复提交登录。如果不想装两套，用 `-Mode Task` 或 `-Mode StartupFolder` 二选一。

**Q：装了加速器 / 代理软件（Watt Toolkit、Clash 等）后自启动就不认证了？**
这类软件会把系统代理写进 IE 设置（`127.0.0.1:端口`），而 Windows 的 HTTP 请求默认跟随系统代理。
开机阶段代理进程还没起来，探测请求会瞬间全部失败 → 探测不到门户 → 一轮轮空转。
脚本现在对所有探测和登录请求强制直连（`Proxy = $null`），不受系统代理影响。

**Q：怎么改延迟？**
默认**不延迟**：Windows 账户登录进桌面后任务立即触发。如果需要等无线服务 / DHCP 就绪再跑，
重新注册一遍即可（会覆盖旧的，`-DelaySeconds 0` 恢复为立即触发）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1 -DelaySeconds 60
```

**Q：怎么确认它真的能跑？**
手动触发一次计划任务：

```powershell
Start-ScheduledTask -TaskName Unicom-AutoConnect
```

或跑离线自检（本地模拟门户，不联网也不改系统）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-CampusNet.ps1
```

**Q：日志在哪？**
`logs\connect-YYYYMMDD.log`，状态另存于 `logs\state.json`。

**退出码**：0 = 已联网 / 认证成功；1 = 超时未认证；2 = 没有可用无线网卡。
