#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri] $HomeAssistantUrl
)

$ErrorActionPreference = 'Stop'
if ($HomeAssistantUrl.Scheme -notin 'http', 'https' -or $HomeAssistantUrl.UserInfo) {
    throw 'Home Assistant の HTTP または HTTPS のベース URL を指定してください。'
}

$token = [Environment]::GetEnvironmentVariable('HOME_ASSISTANT_TOKEN', 'User')
if (-not $token) { $token = $env:HOME_ASSISTANT_TOKEN }
if (-not $token) { throw 'HOME_ASSISTANT_TOKEN が設定されていません。' }

$builder = [UriBuilder]::new($HomeAssistantUrl)
$builder.Scheme = if ($builder.Scheme -eq 'https') { 'wss' } else { 'ws' }
$builder.Path = '/api/websocket'
$socket = [Net.WebSockets.ClientWebSocket]::new()
$timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(30))

function Send-Message($Message) {
    $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Message -Depth 20 -Compress))
    $null = $socket.SendAsync([ArraySegment[byte]]::new($bytes), 'Text', $true, $timeout.Token).GetAwaiter().GetResult()
}

function Receive-Message {
    $buffer = [byte[]]::new(8192)
    $stream = [IO.MemoryStream]::new()
    try {
        do {
            $part = $socket.ReceiveAsync([ArraySegment[byte]]::new($buffer), $timeout.Token).GetAwaiter().GetResult()
            if ($part.MessageType -ne 'Text') { throw 'WebSocket が切断されました。' }
            $stream.Write($buffer, 0, $part.Count)
        } until ($part.EndOfMessage)
        ConvertFrom-Json -AsHashtable -InputObject ([Text.Encoding]::UTF8.GetString($stream.ToArray()))
    } finally {
        $stream.Dispose()
    }
}

function Invoke-CommandMessage([hashtable] $Message) {
    $script:messageId++
    $Message.id = $script:messageId
    Send-Message $Message
    do {
        $reply = Receive-Message
    } until ($reply.id -eq $Message.id)
    $reply
}

function Assert-Success($Reply, [string] $Action) {
    if (-not $Reply.success) { throw "$Action に失敗しました ($($Reply.error.code))。" }
}

$content = @'
{% set titles = {'claude': 'Claude', 'gemini': 'Gemini', 'codex': 'Codex', 'opencode': 'OpenCode Go'} %}
{% set labels = {'5h': '5時間', '1d': '1日', '7d': '7日', '30d': '30日', 'Weekly': '週', 'Monthly': '月'} %}
{% set errors = {'auth_required': 'ログインが必要です', 'rate_limited': '取得先が一時的に制限しています', 'unknown': 'Windowsからの更新待ち', 'unavailable': '更新待ち', 'no_quota': '利用枠データなし'} %}
{% for provider, title in titles.items() %}
{% set entity = 'sensor.ai_quota_' ~ provider %}
{% set status = states(entity) %}
{% set observed = as_timestamp(state_attr(entity, 'observed_at'), default=0) %}
### {{ title }}
{% if provider == 'gemini' and status != 'available' %}
自動取得未接続。Antigravityの場合は、アプリの設定で残量を確認できます。
{% elif observed and as_timestamp(now()) - observed > 1800 %}
更新が止まっています。最終取得 {{ observed | timestamp_custom('%m/%d %H:%M') }}
{% elif status != 'available' %}
{{ errors.get(status, '利用枠を取得できませんでした') }}
{% else %}
| 利用枠 | 残り | リセット |
| :-- | --: | :-- |
{% for window in state_attr(entity, 'windows') | default([], true) -%}
| {{ labels.get(window.label, window.label) }} | **{{ window.remaining_percent }}%** | {{ as_timestamp(window.resets_at) | timestamp_custom('%m/%d %H:%M') if window.resets_at else '—' }} |
{% endfor %}
最終取得 {{ observed | timestamp_custom('%m/%d %H:%M') }}
{% endif %}

{% endfor %}
'@

$urlPath = 'ai-quota'
$messageId = 0
try {
    $null = $socket.ConnectAsync($builder.Uri, $timeout.Token).GetAwaiter().GetResult()
    if ((Receive-Message).type -ne 'auth_required') { throw 'HA WebSocket の認証要求がありません。' }
    Send-Message @{ type = 'auth'; access_token = $token }
    if ((Receive-Message).type -ne 'auth_ok') { throw 'HA WebSocket の認証に失敗しました。' }

    # 実データでテンプレートが評価できてからダッシュボードを作成する。
    $headers = @{ Authorization = "Bearer $token" }
    $rendered = Invoke-RestMethod -Method Post -Uri ([uri]::new($HomeAssistantUrl, '/api/template')) `
        -Headers $headers -MaximumRedirection 0 -TimeoutSec 10 -ContentType 'application/json; charset=utf-8' `
        -Body (ConvertTo-Json -Compress -InputObject @{ template = $content })
    Write-Output $rendered

    $dashboards = Invoke-CommandMessage @{ type = 'lovelace/dashboards/list' }
    Assert-Success $dashboards 'ダッシュボード一覧の取得'
    $existing = $dashboards.result | Where-Object url_path -EQ $urlPath
    if ($existing) {
        if ($existing.title -ne 'AI利用枠' -or $existing.mode -ne 'storage') {
            throw "$urlPath は既存ダッシュボードで使われています。"
        }
        $config = Invoke-CommandMessage @{ type = 'lovelace/config'; url_path = $urlPath }
        if ($config.success) {
            Write-Output "既存の AI利用枠 ダッシュボードを確認しました。"
            return
        }
        if ($config.error.code -ne 'config_not_found') { Assert-Success $config 'ダッシュボードの取得' }
    } else {
        $created = Invoke-CommandMessage @{
            type = 'lovelace/dashboards/create'
            title = 'AI利用枠'
            url_path = $urlPath
            icon = 'mdi:gauge'
            show_in_sidebar = $true
            require_admin = $true
        }
        Assert-Success $created 'ダッシュボードの作成'
    }

    $saved = Invoke-CommandMessage @{
        type = 'lovelace/config/save'
        url_path = $urlPath
        config = @{ views = @(@{
            title = 'AI利用枠'
            path = 'overview'
            cards = @(@{ type = 'markdown'; content = $content })
        }) }
    }
    Assert-Success $saved 'ダッシュボードの保存'
    $readback = Invoke-CommandMessage @{ type = 'lovelace/config'; url_path = $urlPath }
    Assert-Success $readback '保存したダッシュボードの読み戻し'
    if ($readback.result.views[0].cards[0].content -cne $content) {
        throw '読み戻したダッシュボードが保存内容と一致しません。'
    }
    Write-Output "ダッシュボードを作成しました。 /$urlPath/overview"
} finally {
    $socket.Dispose()
    $timeout.Dispose()
}
