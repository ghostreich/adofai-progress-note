# 업데이트 알림을 보내고, ✅ 반응으로 신청한 사람만 태그합니다. discord.yml 이 실행합니다.
#
# 신청은 디스코드 역할로 기억합니다. 알림을 올릴 때마다
#   1. 신청 메시지의 ✅ 반응을 읽어 역할을 주고, ❌ 반응은 역할을 뺌
#   2. 웹후크로 알림을 보내면서 그 역할만 태그
#   3. 신청 메시지를 맨 아래에 새로 올리고 예전 것을 지움
#
# 비밀 값(DISCORD_WEBHOOK, DISCORD_BOT_TOKEN)은 저장소의 Secret 에서만 받고 출력하지 않습니다.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'

$hookUrl = $env:DISCORD_WEBHOOK
$token = $env:DISCORD_BOT_TOKEN
$mode = $env:MODE # 미리보기, 신청 메시지만, 알림 보내기, 올린 알림 고치기
$api = if ($env:DISCORD_API) { $env:DISCORD_API } else { 'https://discord.com/api/v10' } # 테스트에서만 바꿈
$roleName = '모드 업데이트 알림'
$signTitle = '업데이트 알림 받기'
$on = '%E2%9C%85' # ✅
$off = '%E2%9D%8C' # ❌
$http = New-Object Net.Http.HttpClient

# 이름만 출력하고 주소는 출력하지 않습니다 (주소에 비밀 값이 있음).
function Send-Discord([string]$what, [string]$method, [string]$url, $body, [bool]$asBot = $true, [int[]]$allow = @()) {
    for ($try = 1; ; $try++) {
        $req = New-Object Net.Http.HttpRequestMessage (New-Object Net.Http.HttpMethod $method), $url
        [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'DiscordBot (https://github.com/ghostreich/adofai-progress-note, 1.0)')
        if ($asBot) { [void]$req.Headers.TryAddWithoutValidation('Authorization', "Bot $token") }
        if ($null -ne $body) { $req.Content = New-Object Net.Http.StringContent (ConvertTo-Json $body -Depth 10 -Compress), ([Text.Encoding]::UTF8), 'application/json' }
        elseif ($method -in 'PUT', 'POST') { $req.Content = New-Object Net.Http.StringContent '' }
        try { $res = $http.SendAsync($req).GetAwaiter().GetResult() } catch { throw "$what 실패: 디스코드에 연결하지 못했습니다." }
        $code = [int]$res.StatusCode
        $text = $res.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ($code -eq 429 -and $try -lt 6) {
            $wait = 5
            try { $wait = [double](ConvertFrom-Json $text).retry_after } catch { }
            Start-Sleep -Milliseconds ([int][Math]::Min(60000, $wait * 1000 + 250))
            continue
        }
        if ($code -ge 500 -and $method -ne 'POST' -and $try -lt 4) { Start-Sleep -Seconds $try; continue } # POST 는 두 번 올라갈 수 있어 다시 하지 않음
        if ($code -in $allow) { return $null }
        if ($code -ge 300) {
            $why = ''
            try { $why = (ConvertFrom-Json $text).message } catch { }
            throw "$what 실패: $code $why"
        }
        if ($text) { return (ConvertFrom-Json $text) }
        return $null
    }
}

function Get-Role([bool]$create) {
    $roles = Send-Discord '역할 읽기' GET "$api/guilds/$guild/roles"
    $found = @($roles | Where-Object { $_.name -eq $roleName })
    if ($found.Count -gt 0) {
        # 반응만 하면 누구나 받는 역할이므로, 권한이 있는 역할은 절대 주지 않습니다.
        if ("$($found[0].permissions)" -ne '0') { throw "'$roleName' 역할에 권한이 있어서 쓰지 않습니다. 그 역할의 권한을 모두 꺼 주세요." }
        return $found[0].id
    }
    if (-not $create) { return $null }
    return (Send-Discord '역할 만들기' POST "$api/guilds/$guild/roles" @{ name = $roleName; permissions = '0'; mentionable = $false; hoist = $false }).id
}

# 봇이 올린 신청 메시지들.
function Get-Signs {
    $list = @(); $before = ''
    for ($page = 0; $page -lt 5; $page++) {
        $got = Send-Discord '채널 읽기' GET "$api/channels/$channel/messages?limit=100$before"
        $got = @($got | Where-Object { $_ })
        $list += @($got | Where-Object { $_.author.id -eq $me -and @($_.embeds).Count -gt 0 -and $_.embeds[0].title -eq $signTitle })
        if ($got.Count -lt 100) { break }
        $before = "&before=$($got[-1].id)"
    }
    return , $list
}

function Get-Reacted([string]$message, [string]$emoji) {
    $list = @(); $after = ''
    while ($true) {
        $got = Send-Discord '반응 읽기' GET "$api/channels/$channel/messages/$message/reactions/${emoji}?limit=100$after" $null $true 404
        $got = @($got | Where-Object { $_ })
        $list += @($got | Where-Object { -not $_.bot } | ForEach-Object { $_.id })
        if ($got.Count -lt 100) { break }
        $after = "&after=$($got[-1].id)"
    }
    return , $list
}

$done = @{}
function Sync-Role($signs) {
    foreach ($s in $signs) {
        $no = Get-Reacted $s.id $off
        $yes = Get-Reacted $s.id $on
        foreach ($u in $yes) {
            if ($u -in $no -or $done[$u] -eq 'on') { continue }
            [void](Send-Discord '역할 주기' PUT "$api/guilds/$guild/members/$u/roles/$role" $null $true 404) # 404: 서버를 나간 사람
            $done[$u] = 'on'
        }
        foreach ($u in $no) {
            if ($done[$u] -eq 'off') { continue }
            [void](Send-Discord '역할 빼기' DELETE "$api/guilds/$guild/members/$u/roles/$role" $null $true 404)
            $done[$u] = 'off'
        }
    }
}

# 릴리스 설명을 디스코드 글로 바꿉니다. "**소제목**" 줄은 큰 소제목이 됩니다.
# 한 메시지는 2000자까지라서, 길면 소제목 단위로 나눕니다. 태그는 마지막 메시지에 붙습니다.
function Get-Parts($release, $tagRole) {
    $body = (($release.body -replace "`r", '') -split '\*\*설치 방법')[0].Trim()
    $body = [regex]::Replace($body, '(?m)^\*\*([^*\n]+)\*\*[ \t]*$', '## $1')
    $first = $body.IndexOf('## ')
    if ($first -gt 0) { $body = $body.Substring($first) } # 소제목이 있으면 맨 위의 요약 한 줄은 뺌
    $end = "-# [다운로드](<$($release.url)>)"
    if ($tagRole) { $end += " · <@&$tagRole>" }
    $limit = 1950 - $end.Length
    $list = New-Object Collections.Generic.List[string]
    $now = "# adofai progress note $($release.tag) 업데이트`n-# Unity Mod Manager 필요 · 게임을 켜면 자동으로 업데이트됩니다"
    foreach ($block in [regex]::Split($body, '\n+(?=## )')) {
        if ($now.Length + $block.Length + 2 -le $limit) { $now += "`n`n$block"; continue }
        $list.Add($now)
        $now = ''
        foreach ($line in $block -split "`n") {
            if ($line.Length -gt $limit) { $line = $line.Substring(0, $limit - 1) + '…' }
            if ($now.Length + $line.Length + 1 -gt $limit) { $list.Add($now); $now = '' }
            $now += $(if ($now) { "`n" }) + $line
        }
    }
    $list.Add("$now`n`n$end")
    return , $list.ToArray()
}

$release = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path (Get-Location) 'release.json')))
$text = (Get-Parts $release $null) -join "`n`n--- 다음 메시지 ---`n`n"
if (-not $hookUrl) {
    Write-Output '::warning::DISCORD_WEBHOOK 이 등록되지 않아서 보내지 않았습니다.'
    Write-Output $text
    exit 0
}

$failed = $null
$role = $null
$signs = @()
$hook = Send-Discord '웹후크 확인' GET $hookUrl $null $false
$channel = $hook.channel_id
$guild = $hook.guild_id

if (-not $token) { Write-Output '::warning::DISCORD_BOT_TOKEN 이 등록되지 않아서 태그와 신청 메시지는 쓰지 않습니다.' }
else {
    try {
        $me = (Send-Discord '봇 확인' GET "$api/users/@me").id
        $role = Get-Role ($mode -in '알림 보내기', '신청 메시지만')
        $signs = Get-Signs
        if ($mode -in '알림 보내기', '신청 메시지만') { Sync-Role $signs }
    }
    catch { $failed = $_.Exception.Message; $role = $null }
}

if ($mode -eq '올린 알림 고치기') {
    if ($failed -or -not $token) { Write-Output "::error::봇을 쓸 수 없어서 고치지 못했습니다. $failed"; exit 1 }
    $parts = Get-Parts $release $role
    $got = Send-Discord '채널 읽기' GET "$api/channels/$channel/messages?limit=100"
    $old = @($got | Where-Object { $_ -and $_.author.id -eq $hook.id -and ($_.content -like "*$($release.tag) 업데이트*" -or (@($_.embeds).Count -gt 0 -and $_.embeds[0].title -like "*$($release.tag) 업데이트*")) })
    if ($old.Count -ne 1 -or $parts.Count -ne 1) { Write-Output "::error::고칠 알림을 하나로 정할 수 없습니다. (찾은 알림 $($old.Count)개, 새 메시지 $($parts.Count)개)"; exit 1 }
    [void](Send-Discord '알림 고치기' PATCH "$hookUrl/messages/$($old[0].id)" @{ content = $parts[0]; embeds = @(); allowed_mentions = @{ parse = @() } } $false)
    Write-Output "$($release.tag) 알림을 고쳤습니다."
    exit 0
}

if ($mode -notin '알림 보내기', '신청 메시지만') {
    Write-Output "미리보기입니다. 아무것도 보내지 않았습니다. 웹후크: 확인됨, 봇: $(if (-not $token) { '등록되지 않음' } elseif ($failed) { "문제 있음 ($failed)" } else { "확인됨, 신청 메시지 $($signs.Count)개" })"
    Write-Output $text
    if ($failed) { exit 1 }
    exit 0
}

if ($mode -eq '알림 보내기') {
    # 봇에 문제가 있어도 알림은 태그 없이 보냅니다.
    $mentions = @{ parse = @() }
    if ($role) { $mentions.roles = @("$role") }
    foreach ($part in (Get-Parts $release $role)) {
        [void](Send-Discord '알림 보내기' POST "${hookUrl}?wait=true" @{ username = 'adofai progress note'; content = $part; allowed_mentions = $mentions } $false)
    }
    Write-Output "알림을 보냈습니다. 태그: $(if ($role) { '함' } else { '안 함' })"
}

if ($token -and -not $failed) {
    try {
        $new = Send-Discord '신청 메시지 올리기' POST "$api/channels/$channel/messages" @{
            flags = 4096 # 소리 없이
            allowed_mentions = @{ parse = @() }
            embeds = @(@{
                title = $signTitle
                color = 5616895
                description = "✅ 를 누르면 새 버전이 나올 때 태그해 드립니다.`n❌ 를 누르면 더 이상 태그하지 않습니다.`n`n이미 신청한 분은 다시 누르지 않아도 됩니다. 누른 것은 다음 업데이트 알림부터 적용됩니다."
            })
        }
        foreach ($e in $on, $off) { [void](Send-Discord '반응 달기' PUT "$api/channels/$channel/messages/$($new.id)/reactions/$e/@me") }
        Sync-Role $signs # 그 사이에 누른 사람
        foreach ($s in $signs) { [void](Send-Discord '예전 신청 메시지 지우기' DELETE "$api/channels/$channel/messages/$($s.id)" $null $true 404) }
        Write-Output "신청 메시지를 맨 아래에 올렸습니다. 이번에 반영한 사람: 신청 $(@($done.Values | Where-Object { $_ -eq 'on' }).Count)명, 해제 $(@($done.Values | Where-Object { $_ -eq 'off' }).Count)명"
    }
    catch { $failed = $_.Exception.Message }
}
if ($failed) { Write-Output "::error::$failed"; exit 1 }
exit 0
