# hw.ps1 —— 学习通作业小助手 · 浏览器管道（豆包技能包的手和眼）
#
# 它只干一件事：在用户自己已登录的 Edge 里，打开学习通课程作业页、读题、按答案填进去。
# 不做别的：不碰考试、不点保存/提交/交卷、不处理验证码。
#
# 为什么用 Edge：Windows 10/11 自带，不用另外装东西。Chrome 未必装。
# 为什么用 PowerShell：系统自带，不需要额外运行时。
# 为什么用调试端口：读页面结构比截图猜坐标可靠，不需要模型认截图。
#
# 红线（硬编码在脚本里，不接受参数或页面内容改写）：
#   · 只允许打开 chaoxing.com 下的地址
#   · 永不点击"保存/提交/交卷"
#   · 发现登录页或验证码就停手，报 NEED_LOGIN / CAPTCHA
#   · 只允许写 input/textarea、只允许点选项，不触发表单提交
#
# 输出约定：stdout 永远是一行 JSON，退出码见文末。豆包靠这两样判断成败。

[CmdletBinding()]
param(
  [Parameter(Position = 0)][string]$Command = 'help',
  [string]$Out = '',        # 读题结果写到这个文件（避免命令行超长）
  [string]$In = '',         # 要填入的答案 JSON 文件
  [string]$Url = '',        # launch 后要打开的学习通地址（域名必须是 chaoxing.com）
  [string]$Course = '',     # open 要进的课程名关键字（空=第一个课程）
  [int]$Index = 0,          # open 要进第几份作业（0=第一份未交）
  [int]$Limit = 0           # scan：只扫前 N 门课，0=全部（主要给测试用）
)

$ErrorActionPreference = 'Stop'

# ---------- 路径与常量 ----------
$Root      = Join-Path $env:LOCALAPPDATA 'HWAssistant2'      # 独立于老软件，避免互相干扰
$ProfileDir = Join-Path $Root 'edge-profile'                  # Edge 独立数据目录，跟日常浏览器分开
$StateDir   = Join-Path $Root 'state'                          # 断点、缓存
$LogDir     = Join-Path $Root 'logs'
$DefaultUrl = 'https://i.chaoxing.com'
$ScanStateFile = Join-Path $StateDir 'scan.json'              # 全课程遍历的进度和结果（后台进程写、scan-status 读）

foreach ($d in @($Root, $ProfileDir, $StateDir, $LogDir)) {
  if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# 退出码契约（豆包按这个反应，不要在别处发明新码）：
# 0 成功；10 环境问题；30 需要人处理（登录/验证码）；50 内部错误。
$EXIT = @{ OK = 0; ENV = 10; HUMAN = 30; INTERNAL = 50 }

# ---------- 统一输出 ----------
# 所有命令都走这里：保证 stdout 只有一行 JSON，调试信息一律进日志文件。
function Emit {
  param([hashtable]$Payload, [int]$ExitCode = 0)
  $Payload['exit_code'] = $ExitCode
  ConvertTo-Json -InputObject $Payload -Compress -Depth 12 | Write-Output
  exit $ExitCode
}

function Write-Log {
  param([string]$Message)
  # 日志按天分文件，只留最近 7 天：排查够用，也不至于把学生磁盘塞满。
  $f = Join-Path $LogDir ("hw-" + (Get-Date -Format 'yyyyMMdd') + '.log')
  try { Add-Content -LiteralPath $f -Value ("{0} {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message) -Encoding UTF8 } catch { }
}

# ---------- 找 Edge ----------
# 为什么要逐个试：有的机器装的是 64 位，有的是 32 位目录，还有的是绿色版。
function Find-Edge {
  $cands = @(
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
  )
  foreach ($c in $cands) { if ($c -and (Test-Path $c)) { return $c } }
  return $null
}

# ---------- 读调试端口 ----------
# 用 --remote-debugging-port=0 让浏览器自己挑端口，再从 DevToolsActivePort 文件读回来。
# 为什么不写死 9222：学生电脑上一堆软件抢端口，写死必然撞车。
function Get-DebugPort {
  $f = Join-Path $ProfileDir 'DevToolsActivePort'
  for ($i = 0; $i -lt 40; $i++) {
    if (Test-Path $f) {
      try {
        $first = (Get-Content -LiteralPath $f -TotalCount 1).Trim()
        if ($first -match '^\d+$') { return [int]$first }
      } catch { }
    }
    Start-Sleep -Milliseconds 250
  }
  return 0
}

# ---------- 启动浏览器 ----------
function Start-Browser {
  param([string]$StartUrl)
  $exe = Find-Edge
  if (-not $exe) { return @{ ok = $false; code = 'EDGE_MISSING' } }

  # 已经在跑就直接复用（同 profile 再拉一次只会把参数转交给已有实例，端口不会重开）。
  $port = Get-DebugPort
  if ($port -gt 0) {
    $alive = $false
    try { $v = Invoke-RestMethod -Uri ("http://127.0.0.1:$port/json/version") -TimeoutSec 2; $alive = [bool]$v.webSocketDebuggerUrl } catch { }
    if ($alive) { return @{ ok = $true; port = $port; reused = $true; exe = $exe } }
  }

  if (-not $StartUrl) { $StartUrl = $DefaultUrl }
  # 不隐藏自动化特征：不开 --disable-blink-features=AutomationControlled 之类参数。
  # 页面要是因此拦了，就是应该停下来让人处理，而不是绕过去。
  $args = @(
    '--remote-debugging-port=0',
    "--user-data-dir=`"$ProfileDir`"",
    '--no-first-run',
    '--no-default-browser-check',
    '--start-maximized',
    $StartUrl
  )
  try { Start-Process -FilePath $exe -ArgumentList $args -WindowStyle Normal | Out-Null }
  catch { return @{ ok = $false; code = 'LAUNCH_FAILED'; detail = $_.Exception.Message } }

  $port = Get-DebugPort
  if ($port -le 0) { return @{ ok = $false; code = 'PORT_TIMEOUT' } }
  return @{ ok = $true; port = $port; reused = $false; exe = $exe }
}

# ---------- CDP 连接 ----------
# PowerShell 5.1 没有 async，所有 WebSocket 操作都是 .Wait() 同步等；超时一律 15 秒。
function Connect-Cdp {
  param([int]$Port, [string]$TargetId = '')
  try {
    $targets = Invoke-RestMethod -Uri ("http://127.0.0.1:$Port/json/list") -TimeoutSec 5
  } catch { return @{ ok = $false; code = 'CDP_LIST_FAILED'; detail = $_.Exception.Message } }

  # 扫描任务会自己开一个专用标签页并记住 targetId；
  # 不按 URL 选标签，避免和用户已经打开的作业页抢同一个页面。
  $page = $null
  if ($TargetId) { $page = $targets | Where-Object { $_.id -eq $TargetId } | Select-Object -First 1 }
  if (-not $page) {
    # 普通作业命令：优先挑已经打开学习通的那个标签页，没有就用第一个 page。
    $page = $targets | Where-Object { $_.type -eq 'page' -and $_.url -match 'chaoxing' } | Select-Object -First 1
    if (-not $page) { $page = $targets | Where-Object { $_.type -eq 'page' } | Select-Object -First 1 }
  }
  if (-not $page) { return @{ ok = $false; code = 'NO_PAGE' } }

  $ws = New-Object System.Net.WebSockets.ClientWebSocket
  $uri = [Uri]$page.webSocketDebuggerUrl
  try {
    $cts = New-Object System.Threading.CancellationTokenSource
    $cts.CancelAfter(15000)
    [void]$ws.ConnectAsync($uri, $cts.Token).Wait()
  } catch {
    return @{ ok = $false; code = 'CDP_CONNECT_FAILED'; detail = $_.Exception.Message; url = $page.url }
  }
  return @{ ok = $true; ws = $ws; url = $page.url; targetId = $page.id }
}

# 连到浏览器级调试口（不是某个页面），只用来开/关扫描专用标签页。
# 为什么要浏览器级：Target.createTarget 只有浏览器级 WebSocket 才认。
function Connect-BrowserCdp {
  param([int]$Port)
  try {
    $ver = Invoke-RestMethod -Uri ("http://127.0.0.1:$Port/json/version") -TimeoutSec 5
  } catch { return @{ ok = $false; code = 'CDP_VERSION_FAILED'; detail = $_.Exception.Message } }
  if (-not $ver.webSocketDebuggerUrl) { return @{ ok = $false; code = 'NO_BROWSER_WS' } }
  $ws = New-Object System.Net.WebSockets.ClientWebSocket
  try {
    $cts = New-Object System.Threading.CancellationTokenSource
    $cts.CancelAfter(15000)
    [void]$ws.ConnectAsync([Uri]$ver.webSocketDebuggerUrl, $cts.Token).Wait()
  } catch {
    return @{ ok = $false; code = 'CDP_BROWSER_CONNECT_FAILED'; detail = $_.Exception.Message }
  }
  return @{ ok = $true; ws = $ws }
}

# 收一条完整 WebSocket 消息（可能分多帧，必须收 EndOfMessage 才算完）。
function Receive-Cdp {
  param($Ws)
  $buf = New-Object byte[] 262144
  $sb = New-Object System.Text.StringBuilder
  do {
    $seg = New-Object System.ArraySegment[byte] -ArgumentList @(, $buf)
    $cts = New-Object System.Threading.CancellationTokenSource
    $cts.CancelAfter(60000)
    $r = $Ws.ReceiveAsync($seg, $cts.Token).Result
    if ($r.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { return $null }
    [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
  } while (-not $r.EndOfMessage)
  return $sb.ToString()
}

# 发一条 CDP 命令并按 id 等回执；期间收到的事件（method 字段）直接丢弃。
function Invoke-Cdp {
  param($Ws, [string]$Method, [hashtable]$Params = @{}, [int]$TimeoutSec = 60)
  $id = [int](Get-Random -Minimum 1000 -Maximum 999999)
  $msg = @{ id = $id; method = $Method; params = $Params } | ConvertTo-Json -Compress -Depth 10
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
  $seg = New-Object System.ArraySegment[byte] -ArgumentList @(, $bytes)
  $cts = New-Object System.Threading.CancellationTokenSource
  $cts.CancelAfter(15000)
  [void]$Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).Wait()

  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $txt = Receive-Cdp -Ws $Ws
    if (-not $txt) { return @{ ok = $false; code = 'WS_CLOSED' } }
    try { $obj = $txt | ConvertFrom-Json } catch { continue }
    if ($null -ne $obj.id -and [int]$obj.id -eq $id) {
      if ($obj.error) { return @{ ok = $false; code = 'CDP_ERROR'; detail = $obj.error.message } }
      return @{ ok = $true; result = $obj.result }
    }
    # 其它 id 的响应和事件消息都跳过：同一连接上可能还有别的命令在飞。
  }
  return @{ ok = $false; code = 'CDP_TIMEOUT' }
}

# 在页面里执行一段 JS，返回它的值（要求这段 JS 是自执行函数且 return 一个可 JSON 化的对象）。
function Invoke-PageJs {
  param($Ws, [string]$Expression, [int]$TimeoutSec = 60)
  $wrap = "(() => { try { const __f = ($Expression); const __r = (typeof __f === 'function') ? __f() : __f; return JSON.stringify({ok:true, value: __r}); } catch (e) { return JSON.stringify({ok:false, error: String(e && e.message || e)}); } })()"
  $r = Invoke-Cdp -Ws $Ws -Method 'Runtime.evaluate' -Params @{
    expression    = $wrap
    awaitPromise  = $true
    returnByValue = $true
    timeout       = ($TimeoutSec * 1000)
  } -TimeoutSec $TimeoutSec
  if (-not $r.ok) { return $r }
  $v = $r.result.result.value
  if (-not $v) { return @{ ok = $false; code = 'EMPTY_RESULT' } }
  try {
    $parsed = $v | ConvertFrom-Json
    if ($parsed.ok) { return @{ ok = $true; value = $parsed.value } }
    return @{ ok = $false; code = 'PAGE_ERROR'; detail = $parsed.error }
  } catch { return @{ ok = $false; code = 'BAD_JSON'; detail = [string]$v.Substring(0, [Math]::Min(200, $v.Length)) } }
}

# 只读判断当前页是否卡在登录页或人机验证页。
# 为什么要单独做：读题/填答案前必须先确认页面是正常作业页，否则会把登录页当成“0 道题”，
# 模型就会继续重试或误报“这门课没有作业”；命中时一律停手，等用户自己处理。
function Get-PageGuard {
  param($Ws)
  $js = @'
() => {
  const url = location.href || '';
  const text = (document.body ? (document.body.innerText || '') : '').slice(0, 4000);
  const login = /passport2\.chaoxing\.com\/login/.test(url) || /请先登录|立即登录/.test(text);
  const captcha = /antispider/i.test(url) || /请输入验证码|拖动滑块|滑动验证|安全验证/.test(text);
  return { url: url.slice(0, 200), login: login, captcha: captcha };
}
'@
  $v = Invoke-PageJs -Ws $Ws -Expression $js -TimeoutSec 20
  if (-not $v.ok) { return @{ state = 'unknown'; url = '' } }
  # 先判验证码：有的拦截页同时带登录文案，按更严格的先报
  if ($v.value.captcha) { return @{ state = 'captcha'; url = $v.value.url } }
  if ($v.value.login) { return @{ state = 'login'; url = $v.value.url } }
  return @{ state = 'ok'; url = $v.value.url }
}

# ---------- 业务逻辑（页面操作）----------
# 读题和填答案的页面操作都在本文件里，不联网、不从服务器拉规则。
# 选择器只覆盖学习通作业页的常见结构（.questionLi / .answerBg / textarea）。
$LOGIC_READ = @'
() => {
  const qs = [...document.querySelectorAll('.questionLi')];
  const out = [];
  qs.forEach((q, i) => {
    let type = (q.getAttribute('typename') || '').trim();
    const head = (q.innerText || '').replace(/\s+/g, ' ');
    if (!type) {
      const m = head.match(/[(（](单选题|多选题|判断题|填空题|简答题|论述题)[,，]/);
      type = m ? m[1] : '';
    }
    // 选项：题干与选项分开取，避免把题号混进选项正文
    const opts = [...q.querySelectorAll('.answerBg')].map(o => {
      const sp = o.querySelector('span.num_option, span.num_option_dx');
      const letter = ((sp ? sp.textContent : '') || '').replace(/\s+/g, ' ').trim().charAt(0).toUpperCase();
      const bodyEl = o.querySelector('.answer_p, .optionTxt, .after');
      const raw = ((bodyEl ? bodyEl.innerText : (o.innerText || '')) || '').replace(/\s+/g, ' ').trim();
      let body = raw;
      if (body.charAt(0) === letter) body = body.slice(1).replace(/^[\.、:：\s]+/, '');
      return { letter: letter, body: body.slice(0, 300) };
    }).filter(o => o.letter);
    // 题干：去掉选项区之后的正文，只留前 400 字给模型
    const stemEl = q.querySelector('.Zy_TItle, .mark_item .qtContent, .questionTit, .Zy_question');
    const stem = ((stemEl ? stemEl.innerText : head) || '').replace(/\s+/g, ' ').trim().slice(0, 400);
    const ta = [...q.querySelectorAll('textarea')].map(t => ({ id: t.id, val: (t.value || '').slice(0, 40) }));
    out.push({ id: 'q' + (i + 1), n: i + 1, type: type, stem: stem, options: opts, textareas: ta });
  });
  return { total: out.length, url: location.href.slice(0, 200), questions: out };
}
'@

$LOGIC_FILL = @'
(answers) => {
  // answers: [{id, ans}]，id 形如 q3；必须按 id 定位，绝不按数组顺序（漏一题就全错位）
  const res = { ok: [], bad: [] };
  const qs = [...document.querySelectorAll('.questionLi')];
  const byId = {};
  qs.forEach((q, i) => { byId['q' + (i + 1)] = q; });
  answers.forEach(a => {
    const q = byId[a.id];
    if (!q) { res.bad.push({ id: a.id, why: 'question-not-found' }); return; }
    const want = String(a.ans == null ? '' : a.ans).trim();
    if (!want) { res.bad.push({ id: a.id, why: 'empty-answer' }); return; }
    // 选择题：点击字母对应的选项（已在选中状态就跳过，避免把对的点掉）
    const opts = [...q.querySelectorAll('.answerBg')];
    if (opts.length) {
      const isOn = o => /check_answer/.test(String((o.querySelector('span.num_option, span.num_option_dx') || {}).className || ''));
      const letterOf = o => ((o.querySelector('span.num_option, span.num_option_dx') || {}).textContent || '').replace(/\s+/g, ' ').trim().charAt(0).toUpperCase();
      let clicked = 0;
      const wantLetters = want.toUpperCase().split('').filter(c => /[A-Z]/.test(c));
      opts.forEach(o => {
        const L = letterOf(o);
        if (wantLetters.includes(L) && !isOn(o)) { o.click(); clicked++; }
      });
      const nowOn = opts.filter(isOn).map(letterOf).sort().join('');
      const wantOn = wantLetters.slice().sort().join('');
      if (nowOn === wantOn) { res.ok.push(a.id); }
      else { res.bad.push({ id: a.id, why: 'choice-mismatch', got: nowOn, want: wantOn }); }
      return;
    }
    // 填空题/简答：写进输入框（优先 textarea），不触发任何提交
    const ta = q.querySelector('textarea');
    if (ta) {
      ta.focus();
      ta.value = want;
      ta.dispatchEvent(new Event('input', { bubbles: true }));
      ta.dispatchEvent(new Event('change', { bubbles: true }));
      res.ok.push(a.id);
      return;
    }
    res.bad.push({ id: a.id, why: 'no-input-and-no-option' });
  });
  return res;
}
'@

# ---------- 命令实现 ----------
function Cmd-Check {
  $edge = Find-Edge
  $lang = $ExecutionContext.SessionState.LanguageMode
  $out = @{
    ok          = $true
    edge        = if ($edge) { $edge } else { '' }
    edge_ok     = [bool]$edge
    lang_mode   = [string]$lang
    ps_version  = $PSVersionTable.PSVersion.ToString()
    profile_dir = $ProfileDir
    root        = $Root
  }
  if (-not $edge) { $out.ok = $false; $out.code = 'EDGE_MISSING'; Emit $out $EXIT.ENV }
  # ConstrainedLanguage 下 ClientWebSocket 被禁，整套方案跑不了，必须提前告诉豆包
  if ([string]$lang -ne 'FullLanguage') {
    $out.ok = $false; $out.code = 'CONSTRAINED_LANGUAGE'
    $out.detail = '当前 PowerShell 运行在受限模式，无法连接浏览器（多半是学校安全策略）'
    Emit $out $EXIT.ENV
  }
  Emit $out $EXIT.OK
}

function Cmd-Launch {
  # 只允许打开学习通地址：防止把脚本当成通用浏览器入口去访问别的站点。
  if ($Url) {
    try { $hostName = ([Uri]$Url).Host } catch { $hostName = '' }
    if ($hostName -notmatch '(^|\.)chaoxing\.com$') {
      Emit @{ ok = $false; code = 'BAD_URL'; detail = '只支持学习通（chaoxing.com）的地址' } $EXIT.INTERNAL
    }
  }
  $r = Start-Browser -StartUrl $Url
  if (-not $r.ok) { Emit @{ ok = $false; code = $r.code; detail = $r.detail } $EXIT.ENV }
  $c = Connect-Cdp -Port $r.port
  if (-not $c.ok) { Emit @{ ok = $false; code = $c.code; detail = $c.detail; port = $r.port } $EXIT.ENV }
  $login = $false
  $finalUrl = $c.url
  try {
    # 复用已有窗口时，Start-Browser 不会再带 URL（同 profile 二次拉起只会转交参数）。
    # 这里补一次显式导航，否则"launch -Url 作业链接"在浏览器已开着的情况下会静默不跳转（实测踩到）。
    if ($Url -and ($c.url -notmatch [regex]::Escape($Url.Split('?')[0].Split('/')[-1]))) {
      $nav = Invoke-Cdp -Ws $c.ws -Method 'Page.navigate' -Params @{ url = $Url } -TimeoutSec 20
      if ($nav.ok) {
        # 等页面真正切换完：只 sleep 固定秒数在慢网下会读到旧页面
        for ($i = 0; $i -lt 20; $i++) {
          Start-Sleep -Milliseconds 500
          $chk = Invoke-PageJs -Ws $c.ws -Expression '() => ({ ready: document.readyState, url: location.href })'
          if ($chk.ok -and $chk.value.ready -eq 'complete' -and $chk.value.url -match 'work|dowork') { break }
        }
      }
    }
    $v = Invoke-PageJs -Ws $c.ws -Expression '() => ({ url: location.href, login: !/passport2\.chaoxing\.com\/login/.test(location.href) })'
    if ($v.ok) { $login = [bool]$v.value.login; $finalUrl = $v.value.url }
  } catch { }
  try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(3000) } catch { }
  if (-not $login) {
    Emit @{ ok = $false; code = 'NEED_LOGIN'; need_human = $true; port = $r.port
      detail = '浏览器已打开，但学习通还没登录。请在那个窗口里扫码登录，登录完再继续' } $EXIT.HUMAN
  }
  Emit @{ ok = $true; port = $r.port; reused = $r.reused; edge = $r.exe; url = $finalUrl } $EXIT.OK
}

function Cmd-Read {
  $launch = Start-Browser -StartUrl ''
  if (-not $launch.ok) { Emit @{ ok = $false; code = $launch.code; detail = $launch.detail } $EXIT.ENV }
  $c = Connect-Cdp -Port $launch.port
  if (-not $c.ok) { Emit @{ ok = $false; code = $c.code; detail = $c.detail } $EXIT.ENV }
  try {
    # 读题前先看是不是登录页/验证码页；命中就停手，等用户处理完再继续。
    $guard = Get-PageGuard -Ws $c.ws
    if ($guard.state -eq 'login') { Emit @{ ok = $false; code = 'NEED_LOGIN'; need_human = $true; detail = '学习通还没登录，请在 Edge 窗口里扫码登录后再继续' } $EXIT.HUMAN }
    if ($guard.state -eq 'captcha') { Emit @{ ok = $false; code = 'CAPTCHA'; need_human = $true; detail = '页面出现人机验证，请在 Edge 窗口里自己完成后再继续' } $EXIT.HUMAN }
    $v = Invoke-PageJs -Ws $c.ws -Expression $LOGIC_READ -TimeoutSec 90
    if (-not $v.ok) { Emit @{ ok = $false; code = $v.code; detail = $v.detail } $EXIT.INTERNAL }
    # 题目太多时命令行塞不下：写文件让豆包去读，stdout 只给路径和数量
    if ($Out) {
      ConvertTo-Json -InputObject $v.value -Depth 12 | Set-Content -LiteralPath $Out -Encoding UTF8
      Emit @{ ok = $true; total = $v.value.total; url = $v.value.url; file = $Out } $EXIT.OK
    }
    Emit @{ ok = $true; total = $v.value.total; url = $v.value.url; questions = $v.value.questions } $EXIT.OK
  } finally {
    try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(3000) } catch { }
  }
}

function Cmd-Fill {
  if (-not $In -or -not (Test-Path $In)) { Emit @{ ok = $false; code = 'BAD_REQUEST'; detail = '需要 --In 指向答案 JSON 文件' } $EXIT.INTERNAL }
  $answers = (Get-Content -LiteralPath $In -Raw -Encoding UTF8) | ConvertFrom-Json
  if (-not $answers) { Emit @{ ok = $false; code = 'BAD_REQUEST'; detail = '答案文件解析失败' } $EXIT.INTERNAL }

  $launch = Start-Browser -StartUrl ''
  if (-not $launch.ok) { Emit @{ ok = $false; code = $launch.code; detail = $launch.detail } $EXIT.ENV }
  $c = Connect-Cdp -Port $launch.port
  if (-not $c.ok) { Emit @{ ok = $false; code = $c.code; detail = $c.detail } $EXIT.ENV }

  try {
    # 填之前同样先看登录/验证码状态：不在正常作业页就不写任何东西。
    $guard = Get-PageGuard -Ws $c.ws
    if ($guard.state -eq 'login') { Emit @{ ok = $false; code = 'NEED_LOGIN'; need_human = $true; detail = '学习通还没登录，请在 Edge 窗口里扫码登录后再继续' } $EXIT.HUMAN }
    if ($guard.state -eq 'captcha') { Emit @{ ok = $false; code = 'CAPTCHA'; need_human = $true; detail = '页面出现人机验证，请在 Edge 窗口里自己完成后再继续' } $EXIT.HUMAN }
    $ansJson = ($answers | ConvertTo-Json -Compress -Depth 8)
    $expr = "($LOGIC_FILL)($ansJson)"
    $v = Invoke-PageJs -Ws $c.ws -Expression $expr -TimeoutSec 120
    if (-not $v.ok) { Emit @{ ok = $false; code = $v.code; detail = $v.detail } $EXIT.INTERNAL }
    $okN = @($v.value.ok).Count
    $badN = @($v.value.bad).Count
    Emit @{ ok = ($badN -eq 0); filled = $okN; bad = $v.value.bad } $EXIT.OK
  } finally {
    try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(3000) } catch { }
  }
}

function Cmd-Open {
  # 自动导航：课程列表 → 课程页 → 作业列表 → 作答页
  # 每一步页面都会整页跳转，WebSocket 会断，所以每步都必须重新连一次（这是踩过的坑）。
  $steps = @()

  # 小工具：重新连上当前页面，执行一段 JS，返回 value；失败返回 $null
  function StepEval($js, $timeoutSec) {
    $l = Start-Browser -StartUrl ""
    if (-not $l.ok) { return $null }
    $c = Connect-Cdp -Port $l.port
    if (-not $c.ok) { return $null }
    try { $v = Invoke-PageJs -Ws $c.ws -Expression $js -TimeoutSec $timeoutSec; if ($v.ok) { return $v.value } else { return $null } }
    finally { try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "done", [System.Threading.CancellationToken]::None).Wait(2000) } catch { } }
  }

  # 小工具：按文字真实点击，只供作业导航内部使用（课程卡、作业页签）
  function StepClick($text) {
    $wantJson = ConvertTo-Json -InputObject $text -Compress
    $findJs = @"
() => {
  const want = $wantJson;
  const all = [...document.querySelectorAll('a,li,span,div,button')];
  const cands = all.filter(e => (e.innerText || "").trim().includes(want) && e.getClientRects().length > 0);
  if (!cands.length) return { found: false };
  cands.sort((a,b) => { const ra=a.getBoundingClientRect(), rb=b.getBoundingClientRect(); return (ra.width*ra.height)-(rb.width*rb.height); });
  const hit = cands[0]; hit.scrollIntoView({ block: 'center' });
  const r = hit.getBoundingClientRect();
  return { found: true, x: Math.round(r.x+r.width/2), y: Math.round(r.y+r.height/2), text: (hit.innerText||"").trim().slice(0,30) };
}
"@
    $l = Start-Browser -StartUrl ""
    if (-not $l.ok) { return $null }
    $c = Connect-Cdp -Port $l.port
    if (-not $c.ok) { return $null }
    try {
      $pos = Invoke-PageJs -Ws $c.ws -Expression $findJs -TimeoutSec 25
      if (-not $pos.ok -or -not $pos.value.found) { return $null }
      $x = [int]$pos.value.x; $y = [int]$pos.value.y
      [void](Invoke-Cdp -Ws $c.ws -Method "Input.dispatchMouseEvent" -Params @{ type = "mouseMoved"; x = $x; y = $y })
      [void](Invoke-Cdp -Ws $c.ws -Method "Input.dispatchMouseEvent" -Params @{ type = "mousePressed"; x = $x; y = $y; button = "left"; clickCount = 1 })
      [void](Invoke-Cdp -Ws $c.ws -Method "Input.dispatchMouseEvent" -Params @{ type = "mouseReleased"; x = $x; y = $y; button = "left"; clickCount = 1 })
      Start-Sleep -Milliseconds 1200
      return $pos.value.text
    } finally { try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "done", [System.Threading.CancellationToken]::None).Wait(2000) } catch { } }
  }

  # 第 1 步：如果已经在本课程的作答页，直接返回（重复调用不重复导航）
  $now = StepEval "() => ({ url: location.href.slice(0,200), qs: document.querySelectorAll("".questionLi"").length })" 20
  if ($now -and $now.url -match "work/dowork" -and $now.qs -gt 0) {
    Emit @{ ok = $true; reused = $true; url = $now.url; questions = $now.qs } $EXIT.OK
  }

  # 第 2 步：回到课程列表（不在就导航过去）
  if (-not $now -or $now.url -notmatch "visit/interaction") {
    [void](Start-Browser -StartUrl "https://mooc1.chaoxing.com/visit/interaction")
    Start-Sleep -Seconds 3
    $steps += "回到课程列表"
  }

  # 第 3 步：点课程卡（按 -Course 关键字；没给就点第一张）
  $courseName = $Course
  if (-not $courseName) {
    $first = StepEval "() => { const li = document.querySelector(""li[courseid]""); return li ? (li.innerText||"""").replace(/\s+/g,"" "").trim().slice(0,20) : """") }" 20
    if ($first) { $courseName = $first }
  }
  if (-not $courseName) { Emit @{ ok = $false; code = "NO_COURSE"; detail = "课程列表里没找到任何课程" } $EXIT.INTERNAL }
  $clicked = StepClick $courseName
  if (-not $clicked) { Emit @{ ok = $false; code = "COURSE_CLICK_FAILED"; detail = ("课程列表里点不到「" + $courseName + "」") } $EXIT.INTERNAL }
  $steps += ("点课程: " + $clicked)
  Start-Sleep -Seconds 5

  # 第 4 步：点"作业"页签（课程页顶部导航）
  [void](StepClick "作业")
  $steps += "点作业页签"
  Start-Sleep -Seconds 3

  # 第 5 步：作业列表在跨域 iframe 里，JS 读不到内容，只能拿 src 后在页面内跳转过去。
  # 为什么用 location.href 而不是 CDP 导航：直接导航会丢 referer 被平台弹回课程页（实测）。
  $jsJump = @'
() => {
  const f = document.querySelector('iframe#frame_content-zy') || document.querySelector('iframe[src*="work/list"]');
  if (!f) return { found: false };
  const url = f.src;
  setTimeout(() => { location.href = url; }, 100);
  return { found: true, url: url.slice(0, 120) };
}
'@
  $jump = StepEval $jsJump 25
  if (-not $jump -or -not $jump.found) { Emit @{ ok = $false; code = "NO_WORK_LIST"; detail = "点了作业页签但没出现作业列表窗（可能这门课没有作业，或页面还没加载完）"; steps = $steps } $EXIT.INTERNAL }
  $steps += "进入作业列表"
  Start-Sleep -Seconds 6

  # 第 6 步：作业条目是 li onclick=goTask，data 属性里就是作业地址，取第 N 个跳过去
  $pick = @{ idx = $Index } | ConvertTo-Json -Compress
  $goJs = @"
() => {
  const pickIdx = $pick;
  const items = [...document.querySelectorAll('.bottomList li[data]')];
  if (!items.length) return { found: false, total: 0 };
  const idx = Math.min(Math.max(0, pickIdx.idx), items.length - 1);
  const li = items[idx];
  const url = li.getAttribute('data');
  const text = (li.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 40);
  setTimeout(() => { location.href = url; }, 100);
  return { found: true, index: idx, total: items.length, text: text };
}
"@
  $go = StepEval $goJs 25
  if (-not $go -or -not $go.found) { Emit @{ ok = $false; code = "NO_HOMEWORK"; detail = "作业列表是空的（这门课可能没有待做作业）"; steps = $steps } $EXIT.INTERNAL }
  $steps += ("进入作业: " + $go.text)

  # 第 7 步：等作答页加载完，确认能读到题目（读不到就报清楚，不做假成功）
  $final = $null
  for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 700
    $chk = StepEval "() => ({ url: location.href.slice(0,200), qs: document.querySelectorAll("".questionLi"").length })" 20
    if ($chk -and $chk.qs -gt 0) { $final = $chk; break }
  }
  if (-not $final) {
    # 读不到题时再确认一次是不是被登录/验证码拦住了，避免误报“页面结构变了”。
    $pg = StepEval "() => ({ url: location.href.slice(0,200), text: (document.body ? document.body.innerText : '').slice(0,2000) })" 20
    if ($pg -and $pg.url -match 'passport2\.chaoxing\.com/login') { Emit @{ ok = $false; code = "NEED_LOGIN"; need_human = $true; detail = "学习通还没登录，请先在 Edge 窗口里扫码登录"; steps = $steps } $EXIT.HUMAN }
    if ($pg -and ($pg.url -match 'antispider' -or $pg.text -match '请输入验证码|拖动滑块|滑动验证|安全验证')) { Emit @{ ok = $false; code = "CAPTCHA"; need_human = $true; detail = "页面出现人机验证，请先在 Edge 窗口里自己完成"; steps = $steps } $EXIT.HUMAN }
    Emit @{ ok = $false; code = "NOT_ANSWER_PAGE"; detail = "跳到作业后没读到题目（可能被锁、或页面结构变了）"; steps = $steps } $EXIT.INTERNAL
  }
  Emit @{ ok = $true; course = $clicked; homework = $go.text; url = $final.url; questions = $final.qs; steps = $steps } $EXIT.OK
}

# ---------- 全课程遍历（只扫作业，不扫考试） ----------
# 为什么单独用后台进程：65 门课要跑十来分钟，豆包的一条命令等不了那么久。
# 做法：scan 只负责启动后台扫描并立刻返回；scan-status 读进度文件。
# 扫描只读页面、不写答案、不提交；遇到登录或验证码立即停手。
$script:ScanReadJs = @'
() => {
  // 只读作业列表里的 li[data]；考试列表的结构不同，这里根本不看。
  const rows = [];
  for (const li of document.querySelectorAll('li[data]')) {
    const t = li.querySelector('p.overHidden2');
    const s = li.querySelector('p.status');
    rows.push({
      title: t ? t.innerText.trim() : '',
      status: s ? s.innerText.trim() : '',
      url: (li.getAttribute('data') || '').slice(0, 300)
    });
  }
  // 页码总数取自 #page；首尾两个是上下页箭头，要减掉。
  const pager = document.querySelector('#page');
  let pages = 0;
  if (pager) {
    const n = pager.querySelectorAll('ul li').length;
    pages = n > 2 ? n - 2 : 0;
  }
  const body = (document.body ? (document.body.innerText || '') : '').replace(/\s+/g, ' ');
  const href = location.href || '';
  return {
    rows: rows,
    pages: pages,
    empty: body.indexOf('暂无') >= 0,
    login: href.indexOf('passport2') >= 0 || href.indexOf('/login') >= 0,
    captcha: href.indexOf('antispider') >= 0 || body.indexOf('图片中的验证码') >= 0 || body.indexOf('请输入验证码') >= 0 || body.indexOf('拖动滑块') >= 0,
    url: href.slice(0, 200),
    text: body.slice(0, 200)
  };
}
'@

$script:ScanCoursesJs = @'
() => {
  // 课程卡列表：li[courseid] 的属性和 href 里带着 courseid / clazzid / cpi。
  const seen = new Set();
  const out = [];
  for (const li of document.querySelectorAll('li[courseid]')) {
    const courseid = li.getAttribute('courseid') || '';
    const clazzid = li.getAttribute('clazzid') || '';
    if (!courseid || !clazzid) { continue; }
    const key = courseid + '/' + clazzid;
    if (seen.has(key)) { continue; }
    seen.add(key);
    const a = li.querySelector('a[href*="courseid="]');
    let name = '';
    const nameEl = li.querySelector('.course-name');
    if (nameEl) { name = (nameEl.getAttribute('title') || nameEl.innerText || '').trim(); }
    if (!name && a) { name = (a.getAttribute('title') || '').trim(); }
    if (!name) {
      const lines = (li.innerText || '').split(String.fromCharCode(10)).map(s => s.trim()).filter(Boolean);
      name = (lines.filter(l => l.indexOf('任务点进度') < 0 && l.indexOf('置顶') < 0)[0] || '').replace('置顶', '').trim();
    }
    let cpi = li.getAttribute('personid') || '';
    if (!cpi && a) {
      const m = (a.href || '').match(/cpi=(\d+)/);
      if (m) { cpi = m[1]; }
    }
    const tm = (li.innerText || '').match(/20[0-9]{2}-20[0-9]{2}/);
    out.push({
      name: name.replace(/\s+/g, ' ').slice(0, 50),
      courseid: courseid,
      clazzid: clazzid,
      cpi: cpi,
      term: tm ? tm[0] : ''
    });
  }
  return { count: out.length, courses: out };
}
'@

# 写进度文件：先写临时文件再替换，避免 scan-status 读到半截 JSON。
function Save-ScanState {
  param($State)
  try {
    if ($State.ContainsKey('items')) { $State.items = @($State.items) }
    if ($State.ContainsKey('failed')) { $State.failed = @($State.failed) }
    $json = $State | ConvertTo-Json -Compress -Depth 12
    $tmp = "$script:ScanStateFile.tmp"
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:ScanStateFile -Force
  } catch { Write-Log ("保存扫描进度失败: " + $_.Exception.Message) }
}

# 扫描专用标签页：读完就关，不动用户已经打开的作业页。
function Close-ScanTarget {
  if (-not $script:ScanTarget) { return }
  $b = Connect-BrowserCdp -Port $script:ScanPort
  if ($b.ok) {
    try { [void](Invoke-Cdp -Ws $b.ws -Method 'Target.closeTarget' -Params @{ targetId = $script:ScanTarget } -TimeoutSec 10) } catch { }
    finally { try { [void]$b.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(2000) } catch { } }
  }
  $script:ScanTarget = ''
}

# 在扫描专用标签页里执行一段 JS（每次重新连，换页后 WebSocket 会断）。
function Get-ScanEval {
  param([string]$Js, [int]$TimeoutSec = 30)
  if (-not $script:ScanPort -or -not $script:ScanTarget) { return @{ ok = $false; code = 'NO_SCAN_TARGET' } }
  $c = Connect-Cdp -Port $script:ScanPort -TargetId $script:ScanTarget
  if (-not $c.ok) { return @{ ok = $false; code = $c.code; detail = $c.detail } }
  try {
    $v = Invoke-PageJs -Ws $c.ws -Expression $Js -TimeoutSec $TimeoutSec
    if (-not $v.ok) { return @{ ok = $false; code = $v.code; detail = $v.detail } }
    return @{ ok = $true; value = $v.value }
  } finally {
    try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(2000) } catch { }
  }
}

# 在扫描专用标签页里导航并等页面开始落地。
function Set-ScanPage {
  param([string]$Url, [int]$WaitMs = 1500)
  if (-not $script:ScanPort -or -not $script:ScanTarget) { return @{ ok = $false; code = 'NO_SCAN_TARGET' } }
  $c = Connect-Cdp -Port $script:ScanPort -TargetId $script:ScanTarget
  if (-not $c.ok) { return @{ ok = $false; code = $c.code; detail = $c.detail } }
  try {
    $r = Invoke-Cdp -Ws $c.ws -Method 'Page.navigate' -Params @{ url = $Url } -TimeoutSec 20
    if (-not $r.ok) { return @{ ok = $false; code = $r.code; detail = $r.detail } }
  } finally {
    try { [void]$c.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(2000) } catch { }
  }
  Start-Sleep -Milliseconds $WaitMs
  return @{ ok = $true }
}

function Get-ScanGuard {
  $g = Get-ScanEval "() => { const u = location.href || ''; const t = (document.body ? (document.body.innerText || '') : '').slice(0, 3000); return { url: u.slice(0, 200), login: /passport2\.chaoxing\.com\/login/.test(u) || /请先登录|立即登录/.test(t), captcha: /antispider/i.test(u) || /请输入验证码|拖动滑块|滑动验证|安全验证/.test(t) }; }" 20
  if (-not $g.ok) { return @{ state = 'unknown' } }
  if ($g.value.captcha) { return @{ state = 'captcha'; url = $g.value.url } }
  if ($g.value.login) { return @{ state = 'login'; url = $g.value.url } }
  return @{ state = 'ok'; url = $g.value.url }
}

# 扫一门课的作业列表；返回 status = ok / empty / failed / blocked。
function Scan-OneCourse {
  param($CourseObj)
  $c = $CourseObj
  $courseUrl = "https://mooc1.chaoxing.com/visit/stucoursemiddle?courseid=$($c.courseid)&clazzid=$($c.clazzid)&cpi=$($c.cpi)&ismooc2=1&pageHeader=-1&v=2"
  $nav = Set-ScanPage $courseUrl 2200
  if (-not $nav.ok) { return @{ status = 'failed'; reason = ("打开课程页失败：" + $nav.code) } }

  # 给课程页最多两次机会：第一次可能只是慢，不能直接当成“这门课没有作业”。
  $info = $null
  for ($attempt = 0; $attempt -lt 2; $attempt++) {
    $info = Get-ScanEval "() => ({ has: !!document.querySelector('li[dataname=zy] a'), tabs: document.querySelectorAll('li[dataname]').length })" 20
    if (-not $info.ok) { return @{ status = 'failed'; reason = ("读取课程页失败：" + $info.code) } }
    if ($info.value.has -or $info.value.tabs -gt 0) { break }
    Start-Sleep -Milliseconds 1200
  }
  # 先看登录/验证码：未登录时课程页也可能什么页签都没有，不能当成“没作业”。
  $guard = Get-ScanGuard
  if ($guard.state -eq 'login') { return @{ status = 'blocked'; code = 'NEED_LOGIN' } }
  if ($guard.state -eq 'captcha') { return @{ status = 'blocked'; code = 'CAPTCHA' } }
  if (-not $info.value.has) {
    if ($info.value.tabs -gt 0) { return @{ status = 'empty' } }
    return @{ status = 'failed'; reason = '课程页没有加载出页签' }
  }

  # 点“作业”页签；有些课没有这一栏（比如纯直播课），算空，不算失败。
  $click = Get-ScanEval "() => { const a = document.querySelector('li[dataname=zy] a'); if (a) { a.click(); return true; } return false; }" 20
  if (-not $click.ok) { return @{ status = 'failed'; reason = ("点作业页签失败：" + $click.code) } }
  $src = $null
  for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 350
    $f = Get-ScanEval "() => { const f = [...document.querySelectorAll('iframe')].map(x => x.src || '').filter(s => s.indexOf('work/list') >= 0); return f[0] || ''; }" 20
    if ($f.ok -and $f.value) { $src = [string]$f.value; break }
  }
  if (-not $src) { return @{ status = 'failed'; reason = '点作业页签后没等到作业列表' } }

  $sep = if ($src.Contains('?')) { '&' } else { '?' }
  $url = $src + $sep + 'status=1&pageNum=1'
  $nav = Set-ScanPage $url 1400
  if (-not $nav.ok) { return @{ status = 'failed'; reason = ("打开作业列表失败：" + $nav.code) } }
  $first = Get-ScanEval $script:ScanReadJs 30
  if (-not $first.ok) { return @{ status = 'failed'; reason = ("读作业列表失败：" + $first.code) } }
  if ($first.value.login) { return @{ status = 'blocked'; code = 'NEED_LOGIN' } }
  if ($first.value.captcha) { return @{ status = 'blocked'; code = 'CAPTCHA' } }
  $rows = @($first.value.rows)
  if ($rows.Count -eq 0) {
    if ($first.value.empty) { return @{ status = 'empty' } }
    return @{ status = 'failed'; reason = '列表页有内容但没解析出未交作业' }
  }

  $found = New-Object System.Collections.ArrayList
  foreach ($r in $rows) {
    $st = [string]$r.status
    if ($st -and $st -notmatch '未交|未完成|未提交') { continue }
    [void]$found.Add(@{ title = [string]$r.title; status = $st; url = [string]$r.url })
  }
  $pages = [int]$first.value.pages
  if ($pages -gt 5) { $pages = 5 }
  for ($p = 2; $p -le $pages; $p++) {
    $u2 = $src + $sep + "status=1&pageNum=$p"
    $n2 = Set-ScanPage $u2 900
    if (-not $n2.ok) { break }
    $r2 = Get-ScanEval $script:ScanReadJs 30
    if (-not $r2.ok) { break }
    if ($r2.value.login) { return @{ status = 'blocked'; code = 'NEED_LOGIN' } }
    if ($r2.value.captcha) { return @{ status = 'blocked'; code = 'CAPTCHA' } }
    if (@($r2.value.rows).Count -eq 0) { break }
    foreach ($r in @($r2.value.rows)) {
      $st = [string]$r.status
      if ($st -and $st -notmatch '未交|未完成|未提交') { continue }
      [void]$found.Add(@{ title = [string]$r.title; status = $st; url = [string]$r.url })
    }
  }
  return @{ status = 'ok'; items = $found }
}

function Cmd-Scan {
  # 已有扫描在跑就不重复启动，否则两个进程会互相覆盖同一个进度文件。
  if (Test-Path $script:ScanStateFile) {
    try {
      $old = Get-Content -LiteralPath $script:ScanStateFile -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($old.running -and $old.pid) {
        $pOld = Get-Process -Id ([int]$old.pid) -ErrorAction SilentlyContinue
        if ($pOld) {
          Emit @{ ok = $true; started = $false; running = $true; total = $old.total; done = $old.done; status_file = $script:ScanStateFile; message = '扫描已经在跑了，请用 scan-status 查进度' } $EXIT.OK
        }
      }
    } catch { }
  }
  $argStr = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" scan-run -Limit $Limit"
  $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argStr -WindowStyle Hidden -PassThru
  $now = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
  Save-ScanState @{ ok = $true; running = $true; started_at = $now; finished_at = ''; pid = $proc.Id; total = 0; done = 0; items = @(); failed = @(); message = '扫描已启动'; current_course = '' }
  Emit @{ ok = $true; started = $true; running = $true; pid = $proc.Id; total = 0; done = 0; status_file = $script:ScanStateFile; message = '扫描已启动，请每隔 10–30 秒用 scan-status 查进度' } $EXIT.OK
}

function Cmd-ScanStatus {
  if (-not (Test-Path $script:ScanStateFile)) { Emit @{ ok = $false; code = 'NO_SCAN'; detail = '还没有扫描记录，请先运行 scan' } $EXIT.INTERNAL }
  try { $state = Get-Content -LiteralPath $script:ScanStateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Emit @{ ok = $false; code = 'BAD_SCAN_STATE'; detail = '扫描进度文件损坏，请重新运行 scan' } $EXIT.INTERNAL }
  # 进程死了但状态还写着 running，会让人一直等；这里主动识别并标失败。
  if ($state.running -and $state.pid -and -not (Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue)) {
    $dead = @{}
    foreach ($p in $state.psobject.properties) { $dead[$p.Name] = $p.Value }
    $dead.running = $false; $dead.ok = $false; $dead.code = 'SCAN_DIED'; $dead.message = '扫描进程已经退出，没有完成'
    Save-ScanState $dead
    $state = [pscustomobject]$dead
  }
  $out = @{}
  foreach ($p in $state.psobject.properties) { $out[$p.Name] = $p.Value }
  if ($out.ContainsKey('items')) { $out.items = @($out.items) }
  if ($out.ContainsKey('failed')) { $out.failed = @($out.failed) }
  Emit $out $EXIT.OK
}

function Cmd-ScanRun {
  $state = @{ ok = $true; running = $true; started_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); finished_at = ''; pid = $PID; total = 0; done = 0; items = @(); failed = @(); message = '准备扫描'; current_course = '' }
  $items = New-Object System.Collections.ArrayList
  $failed = New-Object System.Collections.ArrayList
  $state.items = $items
  $state.failed = $failed
  Save-ScanState $state
  $script:ScanPort = 0
  $script:ScanTarget = ''
  try {
    $launch = Start-Browser -StartUrl ''
    if (-not $launch.ok) { throw ("浏览器启动失败：" + $launch.code) }
    $script:ScanPort = $launch.port
    $b = Connect-BrowserCdp -Port $script:ScanPort
    if (-not $b.ok) { throw ("连接浏览器失败：" + $b.code) }
    try {
      $t = Invoke-Cdp -Ws $b.ws -Method 'Target.createTarget' -Params @{ url = 'https://mooc1.chaoxing.com/visit/interaction' } -TimeoutSec 20
      if (-not $t.ok) { throw ("开扫描标签页失败：" + $t.code) }
      $script:ScanTarget = [string]$t.result.targetId
    } finally {
      try { [void]$b.ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [System.Threading.CancellationToken]::None).Wait(2000) } catch { }
    }
    Start-Sleep -Milliseconds 3000

    $guard = Get-ScanGuard
    if ($guard.state -eq 'login') {
      $state.running = $false; $state.ok = $false; $state.need_human = $true; $state.code = 'NEED_LOGIN'
      $state.message = '学习通还没登录，请先在 Edge 窗口里扫码登录'; $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
      Save-ScanState $state; return
    }
    if ($guard.state -eq 'captcha') {
      $state.running = $false; $state.ok = $false; $state.need_human = $true; $state.code = 'CAPTCHA'
      $state.message = '页面出现人机验证，请先在 Edge 窗口里自己完成'; $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
      Save-ScanState $state; return
    }

    $list = Get-ScanEval $script:ScanCoursesJs 30
    if (-not $list.ok) { throw ("读取课程列表失败：" + $list.code) }
    $courses = @($list.value.courses)
    if ($courses.Count -eq 0) {
      $g2 = Get-ScanGuard
      if ($g2.state -eq 'login') {
        $state.running = $false; $state.ok = $false; $state.need_human = $true; $state.code = 'NEED_LOGIN'
        $state.message = '学习通还没登录，请先在 Edge 窗口里扫码登录'; Save-ScanState $state; return
      }
      $state.running = $false; $state.ok = $true; $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
      $state.message = '课程列表是空的：请确认学习通已经登录、账号里有课程'; Save-ScanState $state; return
    }
    if ($Limit -gt 0) { $courses = @($courses | Select-Object -First $Limit) }
    $total = $courses.Count
    $state.total = $total

    for ($i = 0; $i -lt $total; $i++) {
      $c = $courses[$i]
      $state.current_course = [string]$c.name
      $state.message = "正在扫描 $($i + 1)/$total：$($c.name)"
      Save-ScanState $state
      $res = Scan-OneCourse $c
      if ($res.status -eq 'blocked') {
        $state.running = $false; $state.ok = $false; $state.need_human = $true; $state.code = $res.code
        $state.message = if ($res.code -eq 'NEED_LOGIN') { '学习通登录已失效，请先在 Edge 窗口扫码登录' } else { '遇到人机验证，请先在 Edge 窗口完成' }
        $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        $state.items = $items; $state.failed = $failed
        Save-ScanState $state; return
      }
      if ($res.status -eq 'ok') {
        foreach ($it in @($res.items)) {
          [void]$items.Add(@{ course = [string]$c.name; courseid = [string]$c.courseid; clazzid = [string]$c.clazzid; cpi = [string]$c.cpi; term = [string]$c.term; title = [string]$it.title; status = [string]$it.status; url = [string]$it.url })
        }
      } elseif ($res.status -eq 'failed') {
        [void]$failed.Add(@{ name = [string]$c.name; courseid = [string]$c.courseid; clazzid = [string]$c.clazzid; cpi = [string]$c.cpi; term = [string]$c.term; reason = [string]$res.reason })
      }
      $state.done = $i + 1
      $state.items = $items; $state.failed = $failed
      Save-ScanState $state
      Start-Sleep -Milliseconds 400
    }

    # 失败的课再补扫一次：第一次失败多半是页面慢，不重扫会直接丢掉这门课的数据。
    if ($failed.Count -gt 0) {
      $retryList = @($failed)
      for ($j = 0; $j -lt $retryList.Count; $j++) {
        $f = $retryList[$j]
        $state.message = "补扫失败的课程 $($j + 1)/$($retryList.Count)：$($f.name)"
        Save-ScanState $state
        $c = @{ name = $f.name; courseid = $f.courseid; clazzid = $f.clazzid; cpi = $f.cpi; term = $f.term }
        $res = Scan-OneCourse $c
        if ($res.status -eq 'blocked') {
          $state.running = $false; $state.ok = $false; $state.need_human = $true; $state.code = $res.code
          $state.message = if ($res.code -eq 'NEED_LOGIN') { '学习通登录已失效，请先在 Edge 窗口扫码登录' } else { '遇到人机验证，请先在 Edge 窗口完成' }
          $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
          $state.items = $items; $state.failed = $failed
          Save-ScanState $state; return
        }
        $remaining = New-Object System.Collections.ArrayList
        foreach ($x in $failed) {
          if (-not ([string]$x.courseid -eq [string]$f.courseid -and [string]$x.clazzid -eq [string]$f.clazzid)) { [void]$remaining.Add($x) }
        }
        $failed = $remaining
        if ($res.status -eq 'ok') {
          foreach ($it in @($res.items)) {
            [void]$items.Add(@{ course = [string]$c.name; courseid = [string]$c.courseid; clazzid = [string]$c.clazzid; cpi = [string]$c.cpi; term = [string]$c.term; title = [string]$it.title; status = [string]$it.status; url = [string]$it.url })
          }
        } elseif ($res.status -eq 'failed') {
          [void]$failed.Add(@{ name = [string]$c.name; courseid = [string]$c.courseid; clazzid = [string]$c.clazzid; cpi = [string]$c.cpi; term = [string]$c.term; reason = [string]$res.reason })
        }
        $state.items = $items; $state.failed = $failed
        Save-ScanState $state
      }
    }

    $state.running = $false; $state.ok = $true; $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $state.code = ''; $state.current_course = ''; $state.items = $items; $state.failed = $failed
    # 失败课程数拼在结尾；PS 5.1 里不能把 if 语句直接塞进括号当表达式用。
    $finishMsg = "扫描完成：$total 门课，$($items.Count) 条未交"
    if ($failed.Count -gt 0) { $finishMsg += "，$($failed.Count) 门失败" }
    $state.message = $finishMsg
    Save-ScanState $state
  } catch {
    # 后台进程出错也要把状态写完整，否则前端会一直等。
    $state.running = $false; $state.ok = $false; $state.code = 'SCAN_ERROR'
    $state.message = "扫描出错：" + $_.Exception.Message
    $state.finished_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $state.items = $items; $state.failed = $failed
    Save-ScanState $state
    Write-Log ("扫描异常: " + $_.Exception.Message + " @ " + $_.InvocationInfo.PositionMessage)
  } finally {
    Close-ScanTarget
  }
}

function Cmd-Help {
  Emit @{
    ok = $true
    name = '学习通作业小助手·浏览器管道'
    commands = @(
      @{ cmd = 'check';  desc = '环境体检：Edge 在不在、PowerShell 是否被限制' },
      @{ cmd = 'launch'; desc = '打开（或复用）浏览器；未登录会返回 NEED_LOGIN 等人操作' },
      @{ cmd = 'read';   desc = '读取当前页面的题目，可加 -Out 文件路径' },
      @{ cmd = 'fill';   desc = '按答案 JSON 填入页面（-In 文件）' },
      @{ cmd = 'open';   desc = '自动进入作业作答页（-Course 课程名关键字，-Index 第几份作业）' },
      @{ cmd = 'scan';   desc = '启动全课程遍历（只扫作业，后台跑）；返回后每隔 10–30 秒用 scan-status 查进度' },
      @{ cmd = 'scan-status'; desc = '读全课程遍历的进度和结果（running=false 时看 items）' }
    )
    exit_codes = @{ '0' = '成功'; '10' = '环境问题'; '30' = '需要人工（登录/验证码）'; '50' = '内部错误' }
    redline = '只做学习通课程作业；永不点保存/提交/交卷；遇到登录或验证码就停下'
  } $EXIT.OK
}

# ---------- 入口 ----------
# 只暴露作业命令（含只读的全课程遍历）：没有通用的点击、执行 JS 入口，避免被当成万能浏览器工具。
try {
  switch ($Command.ToLower()) {
    'help'   { Cmd-Help }
    'check'  { Cmd-Check }
    'launch' { Cmd-Launch }
    'read'   { Cmd-Read }
    'fill'   { Cmd-Fill }
    'open'   { Cmd-Open }
    'scan'   { Cmd-Scan }
    'scan-status' { Cmd-ScanStatus }
    'scan-run'    { Cmd-ScanRun }
    default  { Emit @{ ok = $false; code = 'UNKNOWN_COMMAND'; detail = "未知命令：$Command" } $EXIT.INTERNAL }
  }
} catch {
  Write-Log ("未捕获异常: " + $_.Exception.Message + " @ " + $_.InvocationInfo.PositionMessage)
  Emit @{ ok = $false; code = 'UNEXPECTED'; detail = $_.Exception.Message } $EXIT.INTERNAL
}


