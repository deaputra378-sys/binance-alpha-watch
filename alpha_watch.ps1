# Alpha Airdrop Watcher  (Windows PowerShell 5.1, no dependencies)
# Polls the public Binance announcement API and pushes Alpha / airdrop notices to your phone.
# Read-only: no API key, no orders, no account access.
#
#   .\alpha_watch.ps1 -TestPush              # send a test push to every configured channel
#   .\alpha_watch.ps1 -Once                  # single scan
#   .\alpha_watch.ps1                        # loop forever
#   .\alpha_watch.ps1 -Reset                 # clear baseline
#   .\alpha_watch.ps1 -TestPush -Channel feishu -PushUrl http://127.0.0.1:8899/
#
# Configuration lives in alpha_config.json next to this script (see alpha_config.example.json).
# Environment variables override the file:
#   ALPHA_WEBHOOK_URL / ALPHA_WEBHOOK_CHANNEL

param(
    [switch]$Once,
    [switch]$Reset,
    [switch]$TestPush,
    [string]$Channel,
    [string]$PushUrl,
    [int]$Interval = 0,
    [int]$MaxAgeDays = 0
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$StateFile = Join-Path $ScriptDir 'alpha_seen.json'
$TokenStateFile = Join-Path $ScriptDir 'alpha_tokens.json'
$HitLog    = Join-Path $ScriptDir 'alpha_hits.csv'
$TokenApiUrl = 'https://www.binance.com/bapi/defi/v1/public/wallet-direct/buw/wallet/cex/alpha/all/token/list'
$AirApiUrl = 'https://www.binance.com/bapi/defi/v1/friendly/wallet-direct/buw/growth/query-alpha-airdrop'
$AirStateFile = Join-Path $ScriptDir 'alpha_airdrops.json'
$ConfigFile = Join-Path $ScriptDir 'alpha_config.json'
$ApiUrl    = 'https://www.binance.com/bapi/composite/v1/public/cms/article/list/query?type=1&pageNo=1&pageSize=20'
$UA        = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120 Safari/537.36'
$NL        = [Environment]::NewLine

function Get-CnNow { return (Get-Date).ToUniversalTime().AddHours(8) }

# ---------------------------------------------------------------- config

function Get-Config {
    $cfg = @{ interval = 120; maxAgeDays = 7; push = @{} }
    if (Test-Path $ConfigFile) {
        try {
            $raw = Get-Content $ConfigFile -Raw -Encoding UTF8
            $obj = ConvertFrom-Json $raw
            if ($obj.interval)   { $cfg.interval = [int]$obj.interval }
            if ($obj.maxAgeDays){ $cfg.maxAgeDays = [int]$obj.maxAgeDays }
            if ($obj.push)       { $cfg.push = $obj.push }
        } catch { Write-Warning "config parse failed: $_" }
    }
    if ($Interval -gt 0)   { $cfg.interval = $Interval }
    if ($MaxAgeDays -gt 0) { $cfg.maxAgeDays = $MaxAgeDays }
    return $cfg
}

# ---------------------------------------------------------------- push layer

function Get-ChannelKind($Url) {
    if (-not $Url) { return $null }
    $u = $Url.ToLower()
    if ($u -match 'open\.feishu\.cn|open\.larksuite\.com') { return 'feishu' }
    if ($u -match 'oapi\.dingtalk\.com')                  { return 'dingtalk' }
    if ($u -match 'qyapi\.weixin\.qq\.com')               { return 'wecom' }
    if ($u -match 'api\.day\.app')                        { return 'bark' }
    if ($u -match 'sctapi\.ftqq\.com|sc\.ftqq\.com')      { return 'serverchan' }
    if ($u -match 'pushplus')                             { return 'pushplus' }
    if ($u -match 'api\.telegram\.org')                   { return 'telegram' }
    if ($u -match 'sct\.ftqq')                            { return 'serverchan' }
    return 'dingtalk'
}

function Get-HmacBase64($Text, $Key) {
    # DingTalk style: key = secret, message = "{timestamp}\n{secret}"
    $h = New-Object System.Security.Cryptography.HMACSHA256
    $h.Key = [System.Text.Encoding]::UTF8.GetBytes($Key)
    $sig = $h.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    return [Convert]::ToBase64String($sig)
}

function Get-HmacBase64Empty($Key) {
    # Feishu style: key = "{timestamp}\n{secret}", message = empty
    $h = New-Object System.Security.Cryptography.HMACSHA256
    $h.Key = [System.Text.Encoding]::UTF8.GetBytes($Key)
    $sig = $h.ComputeHash([byte[]]@())
    return [Convert]::ToBase64String($sig)
}

function Build-PushRequest($Kind, $Url, $Text, $Secret, $Token, $ChatId) {
    $title = 'Binance Alpha'
    switch ($Kind) {
        'feishu' {
            $body = @{ msg_type = 'text'; content = @{ text = $Text } }
            $u = $Url
            if ($Secret) {
                $ts = [string][int64]([datetimeoffset]::UtcNow.ToUnixTimeSeconds())
                $sign = Get-HmacBase64Empty ($ts + $NL + $Secret)
                $body.timestamp = $ts
                $body.sign = $sign
            }
            return @{ Method = 'Post'; Uri = $u; ContentType = 'application/json'; Body = ($body | ConvertTo-Json -Depth 5 -Compress) }
        }
        'dingtalk' {
            $body = @{ msgtype = 'text'; text = @{ content = $Text } }
            $u = $Url
            if ($Secret) {
                $ts = [string][int64]([datetimeoffset]::UtcNow.ToUnixTimeMilliseconds())
                $sign = Get-HmacBase64 ($ts + $NL + $Secret) $Secret
                $sign = [uri]::EscapeDataString($sign)
                $sep = '?'
                if ($u.Contains('?')) { $sep = '&' }
                $u = $u + $sep + 'timestamp=' + $ts + '&sign=' + $sign
            }
            return @{ Method = 'Post'; Uri = $u; ContentType = 'application/json'; Body = ($body | ConvertTo-Json -Depth 5 -Compress) }
        }
        'wecom' {
            $body = @{ msgtype = 'text'; text = @{ content = $Text } }
            return @{ Method = 'Post'; Uri = $Url; ContentType = 'application/json'; Body = ($body | ConvertTo-Json -Depth 5 -Compress) }
        }
        'bark' {
            $base = $Url.TrimEnd('/')
            $eTitle = [uri]::EscapeDataString($title)
            $eBody  = [uri]::EscapeDataString($Text)
            return @{ Method = 'Get'; Uri = ($base + '/' + $eTitle + '/' + $eBody + '?group=Alpha'); ContentType = $null; Body = $null }
        }
        'serverchan' {
            $body = 'title=' + [uri]::EscapeDataString($title) + '&desp=' + [uri]::EscapeDataString($Text)
            return @{ Method = 'Post'; Uri = $Url; ContentType = 'application/x-www-form-urlencoded'; Body = $body }
        }
        'pushplus' {
            $body = @{ token = $Token; title = $title; content = $Text; template = 'txt' }
            return @{ Method = 'Post'; Uri = $Url; ContentType = 'application/json'; Body = ($body | ConvertTo-Json -Depth 5 -Compress) }
        }
        'telegram' {
            $body = @{ chat_id = $ChatId; text = $Text }
            return @{ Method = 'Post'; Uri = $Url; ContentType = 'application/json'; Body = ($body | ConvertTo-Json -Depth 5 -Compress) }
        }
        default { throw "unknown channel: $Kind" }
    }
}

function Get-PushTargets($Cfg) {
    $targets = @()

    # explicit single target via parameters (used for testing)
    if ($PushUrl) {
        $k = $Channel
        if (-not $k) { $k = Get-ChannelKind $PushUrl }
        $tok = $null; $chat = $null
        if ($Cfg.push.pushplus.token) { $tok = $Cfg.push.pushplus.token }
        if ($Cfg.push.telegram.chatId) { $chat = $Cfg.push.telegram.chatId }
        $targets += @{ Kind = $k; Url = $PushUrl; Secret = $null; Token = $tok; ChatId = $chat }
        return $targets
    }

    # env override
    if ($env:ALPHA_WEBHOOK_URL) {
        $k = $env:ALPHA_WEBHOOK_CHANNEL
        if (-not $k) { $k = Get-ChannelKind $env:ALPHA_WEBHOOK_URL }
        $targets += @{ Kind = $k; Url = $env:ALPHA_WEBHOOK_URL; Secret = $null; Token = $null; ChatId = $null }
    }

    $p = $Cfg.push
    if (-not $p) { return $targets }

    if ($p.feishu.webhook) {
        $targets += @{ Kind = 'feishu'; Url = $p.feishu.webhook; Secret = $p.feishu.secret; Token = $null; ChatId = $null }
    }
    if ($p.dingtalk.webhook) {
        $targets += @{ Kind = 'dingtalk'; Url = $p.dingtalk.webhook; Secret = $p.dingtalk.secret; Token = $null; ChatId = $null }
    }
    if ($p.wecom.webhook) {
        $targets += @{ Kind = 'wecom'; Url = $p.wecom.webhook; Secret = $null; Token = $null; ChatId = $null }
    }
    if ($p.bark.url) {
        $targets += @{ Kind = 'bark'; Url = $p.bark.url; Secret = $null; Token = $null; ChatId = $null }
    }
    if ($p.serverchan.sendKey) {
        $targets += @{ Kind = 'serverchan'; Url = ('https://sctapi.ftqq.com/' + $p.serverchan.sendKey + '.send'); Secret = $null; Token = $null; ChatId = $null }
    }
    $ppTokens = @()
    if ($p.pushplus.token)  { $ppTokens += [string]$p.pushplus.token }
    if ($p.pushplus.tokens) {
        foreach ($tk in @($p.pushplus.tokens)) { if ($tk) { $ppTokens += [string]$tk } }
    }
    if ($env:ALPHA_PUSHPLUS_TOKEN)  { $ppTokens += [string]$env:ALPHA_PUSHPLUS_TOKEN }
    if ($env:ALPHA_PUSHPLUS_TOKENS) {
        foreach ($tk in ($env:ALPHA_PUSHPLUS_TOKENS -split '[,;\s]+')) { if ($tk) { $ppTokens += [string]$tk } }
    }
    foreach ($tk in @($ppTokens | Select-Object -Unique)) {
        $targets += @{ Kind = 'pushplus'; Url = 'https://www.pushplus.plus/send'; Secret = $null; Token = $tk; ChatId = $null }
    }
    if ($p.telegram.token -and $p.telegram.chatId) {
        $u = 'https://api.telegram.org/bot' + $p.telegram.token + '/sendMessage'
        $targets += @{ Kind = 'telegram'; Url = $u; Secret = $null; Token = $null; ChatId = $p.telegram.chatId }
    }
    if ($p.email.user -and $p.email.pass -and $p.email.to) {
        $targets += @{ Kind = 'email'; Url = $null; Secret = $null; Token = $null; ChatId = $null; Mail = $p.email }
    }
    return $targets
}

function Send-MailPush($Mail, $Text) {
    $smtp = $Mail.smtp
    if (-not $smtp) {
        $domain = ($Mail.user -split '@')[-1]
        if ($domain -eq 'qq.com')  { $smtp = 'smtp.qq.com' }
        elseif ($domain -eq '163.com') { $smtp = 'smtp.163.com' }
        elseif ($domain -eq 'gmail.com') { $smtp = 'smtp.gmail.com' }
        else { $smtp = 'smtp.' + $domain }
    }
    $port = 465
    if ($Mail.port) { $port = [int]$Mail.port }

    $msg = New-Object System.Net.Mail.MailMessage
    $msg.From = New-Object System.Net.Mail.MailAddress($Mail.user)
    [void]$msg.To.Add($Mail.to)
    $msg.Subject = 'Binance Alpha Alert'
    $msg.SubjectEncoding = [System.Text.Encoding]::UTF8
    $msg.Body = $Text
    $msg.BodyEncoding = [System.Text.Encoding]::UTF8

    $client = New-Object System.Net.Mail.SmtpClient($smtp, $port)
    $client.EnableSsl = $true
    $client.Timeout = 25000
    $client.Credentials = New-Object System.Net.NetworkCredential($Mail.user, $Mail.pass)
    $client.Send($msg)
    $client.Dispose()
    $msg.Dispose()
}

function Test-PushResponse($Kind, $Body) {
    if (-not $Body) { return $false }
    switch ($Kind) {
        'pushplus'   { return ($Body -match '"code"\s*:\s*200') }
        'dingtalk'   { return ($Body -match '"errcode"\s*:\s*0') }
        'wecom'      { return ($Body -match '"errcode"\s*:\s*0') }
        'feishu'     { return (($Body -match '"code"\s*:\s*0') -or ($Body -match '"StatusCode"\s*:\s*0')) }
        'serverchan' { return ($Body -match '"code"\s*:\s*0') }
        'bark'       { return ($Body -match '"code"\s*:\s*200') }
        'telegram'   { return ($Body -match '"ok"\s*:\s*true') }
        default      { return $true }
    }
}

function Send-Push($Cfg, $Text) {
    $targets = @(Get-PushTargets $Cfg)
    if ($targets.Count -eq 0) {
        Write-Host '  (no push channel configured - console only)' -ForegroundColor DarkYellow
        return $false
    }
    $ok = 0
    foreach ($t in $targets) {
        try {
            if ($t.Kind -eq 'email') {
                Send-MailPush $t.Mail $Text
                Write-Host ('  [push ok] email -> ' + $t.Mail.to) -ForegroundColor Green
                $ok++
                continue
            }
            $req = Build-PushRequest $t.Kind $t.Url $Text $t.Secret $t.Token $t.ChatId
            if ($req.Method -eq 'Get') {
                $resp = Invoke-WebRequest -Uri $req.Uri -UseBasicParsing -TimeoutSec 20
            } else {
                $enc = [System.Text.Encoding]::UTF8.GetBytes($req.Body)
                $resp = Invoke-WebRequest -Uri $req.Uri -Method Post -Body $enc -UseBasicParsing -TimeoutSec 20 -ContentType $req.ContentType
            }
            $bodyText = ''
            try {
                $resp.RawContentStream.Position = 0
                $bodyText = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
            } catch {
                if ($resp.Content) { $bodyText = $resp.Content }
            }
            if (Test-PushResponse $t.Kind $bodyText) {
                Write-Host ('  [push ok] ' + $t.Kind + ' -> ' + $bodyText) -ForegroundColor Green
                $ok++
            } else {
                Write-Host ('  [push FAIL] ' + $t.Kind + ' -> ' + $bodyText) -ForegroundColor Red
            }
        } catch {
            Write-Host ('  [push FAIL] ' + $t.Kind + ' -> ' + $_.Exception.Message) -ForegroundColor Red
        }
    }
    return ($ok -gt 0)
}

# ---------------------------------------------------------------- feed layer

function Get-Json($Url) {
    $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 25 -Headers @{ 'User-Agent' = $UA; 'Accept' = 'application/json' }
    return ([System.Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json)
}

function Get-Articles {
    $data = Get-Json $ApiUrl
    $out = @()
    foreach ($cat in $data.data.catalogs) {
        foreach ($a in $cat.articles) {
            $out += [pscustomobject]@{ Catalog = $cat.catalogName; Code = $a.code; Title = $a.title; Date = $a.releaseDate }
        }
    }
    return $out
}

function Test-Interesting($Title, $ReleaseDate) {
    $ageDays = 999
    if ($ReleaseDate) {
        $ageDays = ((Get-Date).ToUniversalTime() - [datetimeoffset]::FromUnixTimeMilliseconds([int64]$ReleaseDate).UtcDateTime).TotalDays
    }
    if ($ageDays -gt $script:MaxAgeDaysValue) { return $false }
    foreach ($x in $script:ExcludeWords) { if ($Title -match [regex]::Escape($x)) { return $false } }
    foreach ($k in $script:Keywords) { if ($Title -match [regex]::Escape($k)) { return $true } }
    return $false
}

function Load-Seen {
    if (-not (Test-Path $StateFile)) { return @() }
    try {
        $raw = Get-Content $StateFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $obj = ConvertFrom-Json $raw
        if ($obj.codes) { return @($obj.codes) }
        if ($obj.value) { return @($obj.value) }
        return @($obj)
    } catch { return @() }
}

function Save-Seen($Seen) {
    try {
        $json = ConvertTo-Json -InputObject @{ codes = [string[]]@($Seen) } -Compress
        [System.IO.File]::WriteAllText($StateFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Warning "cannot write state: $_" }
}

function Invoke-Scan($Seen, [bool]$Bootstrap, $Cfg) {
    try { $articles = Get-Articles }
    catch {
        Write-Host ('[{0}] fetch failed: {1}' -f ((Get-CnNow).ToString('HH:mm:ss')), $_.Exception.Message) -ForegroundColor Red
        return $Seen
    }
    $stamp = (Get-CnNow).ToString('yyyy-MM-dd HH:mm:ss')
    $newHits = @()
    $newKeys = @()
    foreach ($a in $articles) {
        if (-not $a.Code) { continue }
        if ($Seen -contains $a.Code) { continue }
        $newKeys += $a.Code
        if (Test-Interesting $a.Title $a.Date) { $newHits += $a }
    }
    if ($Bootstrap) {
        $Seen += $newKeys
        Write-Host ('[{0}] baseline built: {1} notices tracked' -f $stamp, $Seen.Count) -ForegroundColor DarkGray
        return $Seen
    }
    if ($newHits.Count -gt 0) {
        $lines = @('【币安公告】' + $stamp)
        foreach ($h in $newHits) { $lines += ('● ' + $h.Title); $lines += ('   分类：' + $h.Catalog) }
        $msg = $lines -join $NL
        Write-Host $msg -ForegroundColor Yellow
        foreach ($h in $newHits) {
            $t = $h.Title -replace '"', '""'
            $c = $h.Catalog -replace '"', '""'
            Add-Content -Path $HitLog -Value ('"{0}","{1}","{2}"' -f $stamp, $t, $c) -Encoding UTF8
        }
        if (Send-Push $Cfg $msg) {
            $Seen += $newKeys
        } else {
            Write-Host '推送失败，内容保留，下一轮重试' -ForegroundColor Red
        }
    } else {
        $Seen += $newKeys
        Write-Host ('[{0}] no new notices ({1} tracked)' -f $stamp, $Seen.Count) -ForegroundColor DarkGray
    }
    return $Seen
}

# ---------------------------------------------------------------- alpha token watch
# The public announcement feed does NOT carry Binance Alpha airdrop / TGE notices.
# The reliable public signal is the Alpha token list itself: when a new token shows
# up there, an Alpha listing (usually with an airdrop) is happening.

function Get-AlphaTokens {
    $r = Invoke-WebRequest -Uri $TokenApiUrl -UseBasicParsing -TimeoutSec 40 -Headers @{ 'User-Agent' = $UA; 'Accept' = 'application/json' }
    $d = ([System.Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json)
    return @($d.data)
}

function Load-TokenSeen {
    if (-not (Test-Path $TokenStateFile)) { return @() }
    try {
        $raw = Get-Content $TokenStateFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $obj = ConvertFrom-Json $raw
        if ($obj.ids) { return @($obj.ids) }
        return @($obj)
    } catch { return @() }
}

function Save-TokenSeen($Ids) {
    try {
        $json = ConvertTo-Json -InputObject @{ ids = [string[]]@($Ids) } -Compress
        [System.IO.File]::WriteAllText($TokenStateFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Warning "cannot write token state: $_" }
}

function Invoke-TokenScan($Seen, [bool]$Bootstrap, $Cfg) {
    try { $tokens = Get-AlphaTokens }
    catch {
        Write-Host ('[' + ((Get-CnNow).ToString('HH:mm:ss')) + '] alpha token fetch failed: ' + $_.Exception.Message) -ForegroundColor Red
        return $Seen
    }
    $stamp = (Get-CnNow).ToString('yyyy-MM-dd HH:mm:ss')
    $newOnes = @()
    $newKeys = @()
    foreach ($t in $tokens) {
        if (-not $t.tokenId) { continue }
        if ($Seen -contains $t.tokenId) { continue }
        $newKeys += $t.tokenId
        $newOnes += $t
    }
    if ($Bootstrap) {
        $Seen += $newKeys
        Write-Host ('[' + $stamp + '] token baseline built: ' + $Seen.Count + ' alpha tokens tracked') -ForegroundColor DarkGray
        return $Seen
    }
    if ($newOnes.Count -gt 0) {
        $lines = @('【币安 Alpha 新币上线】' + $stamp)
        foreach ($t in $newOnes) {
            $lt = '未知'
            if ($t.listingTime) {
                try { $lt = [datetimeoffset]::FromUnixTimeMilliseconds([int64]$t.listingTime).UtcDateTime.AddHours(8).ToString('yyyy-MM-dd HH:mm') } catch { $lt = '未知' }
            }
            $air = '无'; if ($t.onlineAirdrop -eq $true) { $air = '有' }
            $tge = '无'; if ($t.onlineTge -eq $true) { $tge = '有' }
            $lines += ('● ' + $t.symbol + '（' + $t.name + '）')
            $lines += ('   上线时间：' + $lt)
            $lines += ('   空投标记：' + $air + '　｜　TGE 标记：' + $tge)
        }
        $lines += '（数据来源：币安官方 Alpha 代币列表）'
        $msg = $lines -join $NL
        Write-Host $msg -ForegroundColor Magenta
        if (Send-Push $Cfg $msg) {
            $Seen += $newKeys
        } else {
            Write-Host '推送失败，内容保留，下一轮重试' -ForegroundColor Red
        }
    } else {
        $Seen += $newKeys
        Write-Host ('[' + $stamp + '] no new alpha tokens (' + $Seen.Count + ' tracked)') -ForegroundColor DarkGray
    }
    return $Seen
}

# ---------------------------------------------------------------- airdrop watch
# Binance publishes no public API for Alpha airdrops / claim windows.
# alpha123.uk tracks them (token, type, claim date+time, point threshold) and
# exposes a JSON endpoint. This is the source that answers "can I claim now".

function Get-Airdrops {
    $body = [System.Text.Encoding]::UTF8.GetBytes('{"page":1,"rows":20}')
    $r = Invoke-WebRequest -Uri $AirApiUrl -Method Post -Body $body -ContentType 'application/json' -UseBasicParsing -TimeoutSec 30 -Headers @{
        'User-Agent' = $UA
        'Accept'     = 'application/json'
        'Referer'    = 'https://www.binance.com/'
        'Origin'     = 'https://www.binance.com'
    }
    $d = ([System.Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json)
    if (-not $d.success) { throw ('airdrop api error: ' + $d.message) }
    return @($d.data.configs)
}

function Get-AirdropKey($a) {
    $pts = ''
    if ($null -ne $a.pointsThreshold) { $pts = [string][math]::Round([double]$a.pointsThreshold) }
    return ((@($a.configId, $a.activityType, $a.tokenSymbol, $pts, $a.claimStartTime, $a.status) -join '|'))
}

function Load-AirSeen {
    if (-not (Test-Path $AirStateFile)) { return @() }
    try {
        $raw = Get-Content $AirStateFile -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $obj = ConvertFrom-Json $raw
        $keys = @()
        if ($obj.keys) { $keys = @($obj.keys) } else { $keys = @($obj) }
        # old alpha123.uk keys look like "TOKEN|type|..."; ignore them so the first
        # official-API run builds a fresh baseline instead of pushing history.
        $valid = @($keys | Where-Object { $_ -match '^[0-9a-f]{32}\|' })
        if ($keys.Count -gt 0 -and $valid.Count -eq 0) { return @() }
        return $valid
    } catch { return @() }
}

function Save-AirSeen($Keys) {
    try {
        $json = ConvertTo-Json -InputObject @{ keys = [string[]]@($Keys) } -Compress
        [System.IO.File]::WriteAllText($AirStateFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Warning "cannot write airdrop state: $_" }
}

function Invoke-AirdropScan($Seen, [bool]$Bootstrap, $Cfg) {
    try { $items = Get-Airdrops }
    catch {
        Write-Host ('[' + ((Get-CnNow).ToString('HH:mm:ss')) + '] airdrop fetch failed: ' + $_.Exception.Message) -ForegroundColor Red
        return $Seen
    }
    $stamp = (Get-CnNow).ToString('yyyy-MM-dd HH:mm:ss')
    $newOnes = @()
    $newKeys = @()
    foreach ($a in $items) {
        $k = Get-AirdropKey $a
        if ($Seen -contains $k) { continue }
        $newKeys += $k
        $newOnes += $a
    }
    if ($Bootstrap) {
        $Seen += $newKeys
        Write-Host ('[' + $stamp + '] airdrop baseline built: ' + $Seen.Count + ' entries') -ForegroundColor DarkGray
        return $Seen
    }
    if ($newOnes.Count -gt 0) {
        $lines = @('【币安 Alpha 空投】' + $stamp)
        foreach ($a in $newOnes) {
            $when = '待公布'
            if ($a.claimStartTime) {
                try { $when = [datetimeoffset]::FromUnixTimeMilliseconds([int64]$a.claimStartTime).UtcDateTime.AddHours(8).ToString('yyyy-MM-dd HH:mm') + '（北京时间）' } catch { $when = '待公布' }
            }
            $pts = '待公布'
            if ($null -ne $a.pointsThreshold) { $pts = [string][math]::Round([double]$a.pointsThreshold) + ' 分' }
            if ($null -ne $a.secondPointsThreshold -and [double]$a.secondPointsThreshold -gt 0) { $pts = $pts + '（二阶段 ' + [math]::Round([double]$a.secondPointsThreshold) + ' 分）' }
            $typeTxt = '空投'
            if ($a.activityType -eq 'tge') { $typeTxt = 'TGE' }
            elseif ($a.activityType -eq 'presale' -or $a.activityType -eq 'pretge') { $typeTxt = 'Pre-TGE' }
            $statTxt = [string]$a.status
            if ($statTxt -eq 'ended') { $statTxt = '已结束' }
            elseif ($statTxt -eq 'ongoing' -or $statTxt -eq 'claimable' -or $statTxt -eq 'live') { $statTxt = '可领取' }
            elseif ($statTxt -eq 'upcoming' -or $statTxt -eq 'announced') { $statTxt = '即将开始' }
            $lines += ('● ' + $a.tokenSymbol + '（' + $a.configName + '）')
            $lines += ('   类型：' + $typeTxt + '　｜　状态：' + $statTxt)
            $lines += ('   领取时间：' + $when)
            $lines += ('   门槛积分：' + $pts)
            if ($null -ne $a.airdropAmount) { $lines += ('   奖励数量：' + [math]::Round([double]$a.airdropAmount) + ' ' + $a.tokenSymbol) }
            if ($null -ne $a.deductPoints) { $lines += ('   消耗积分：' + [math]::Round([double]$a.deductPoints)) }
            $flags = @()
            if ($a.twoStageFlag -eq $true) { $flags += '两阶段' }
            if ($a.hasBonusChance -eq $true) { $flags += '额外加成' }
            if ($a.contractAddress) { $flags += ('合约 ' + $a.contractAddress) }
            if ($flags.Count -gt 0) { $lines += ('   标记：' + ($flags -join '、')) }
        }
        $lines += '（数据来源：币安 Alpha 活动官方接口）'
        $msg = $lines -join $NL
        Write-Host $msg -ForegroundColor Green
        if (Send-Push $Cfg $msg) {
            $Seen += $newKeys
        } else {
            Write-Host '推送失败，内容保留，下一轮重试' -ForegroundColor Red
        }
    } else {
        $Seen += $newKeys
        Write-Host ('[' + $stamp + '] no new airdrops (' + $Seen.Count + ' tracked)') -ForegroundColor DarkGray
    }
    return $Seen
}

# ---------------------------------------------------------------- main

$script:Keywords = @('Alpha','TGE','Launchpool','Airdrop','HODLer','Booster')
$script:ExcludeWords = @('Maintenance','Delisting','API Update','Network Upgrade','Contract Size','Will Remove','Endpoint')

$cfg = Get-Config
$script:MaxAgeDaysValue = $cfg.maxAgeDays

if ($TestPush) {
    Write-Host '--- push target test ---' -ForegroundColor Cyan
    $targets = @(Get-PushTargets $cfg)
    foreach ($t in $targets) { Write-Host ('  configured: ' + $t.Kind + '  ' + $t.Url) }
    $sample = '【币安 Alpha 推送测试】' + ((Get-CnNow).ToString('yyyy-MM-dd HH:mm:ss')) + $NL + '如果你在手机上看到这条，说明推送配置成功。'
    $res = Send-Push $cfg $sample
    if (-not $res) { Write-Host 'no channel succeeded' -ForegroundColor Red }
    return
}

if ($Reset -and (Test-Path $StateFile)) { Remove-Item $StateFile -Force; Write-Host 'baseline cleared' }

$seen = @(Load-Seen)
$bootstrap = ($seen.Count -eq 0)

$tokenSeen = @(Load-TokenSeen)
$tokenBootstrap = ($tokenSeen.Count -eq 0)
$airSeen = @(Load-AirSeen)
$airBootstrap = ($airSeen.Count -eq 0)

if ($Once) {
    $seen = Invoke-Scan $seen $bootstrap $cfg
    Save-Seen $seen
    $tokenSeen = Invoke-TokenScan $tokenSeen $tokenBootstrap $cfg
    Save-TokenSeen $tokenSeen
    $airSeen = Invoke-AirdropScan $airSeen $airBootstrap $cfg
    Save-AirSeen $airSeen
    return
}

Write-Host ('Watching every {0}s, maxAgeDays={1} (Ctrl+C to stop)' -f $cfg.interval, $cfg.maxAgeDays) -ForegroundColor Cyan
while ($true) {
    $seen = Invoke-Scan $seen $bootstrap $cfg
    $bootstrap = $false
    Save-Seen $seen
    $tokenSeen = Invoke-TokenScan $tokenSeen $tokenBootstrap $cfg
    $tokenBootstrap = $false
    Save-TokenSeen $tokenSeen
    $airSeen = Invoke-AirdropScan $airSeen $airBootstrap $cfg
    $airBootstrap = $false
    Save-AirSeen $airSeen
    Start-Sleep -Seconds $cfg.interval
}
