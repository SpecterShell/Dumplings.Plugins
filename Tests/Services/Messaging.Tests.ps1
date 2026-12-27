. (Join-Path $PSScriptRoot '..\Support\TestBootstrap.ps1')

# SPDX-License-Identifier: Apache-2.0

BeforeDiscovery {
  if (-not (Get-Module -Name Web)) {
    Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Network.Web\Libraries\Networking\Web.psm1') -Global -ErrorAction Stop
  }
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Content.Text\Libraries\Data\Text.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Content.Html\Libraries\Data\HTML.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Messaging.Core\Libraries\Messaging\Messaging.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Messaging.Telegram\Libraries\Messaging\Telegram.psm1') -Force
  Import-Module (Join-Path $Script:DumplingsModuleRoot 'Plugins\Messaging.Matrix\Libraries\Messaging\Matrix.psm1') -Force
}

Describe 'Shared message splitting' -Tag Unit {
  It 'packs complete lines before splitting an oversized line' {
    $Message = "alpha`nbeta`ngamma`n" + ('delta ' * 10)
    $Chunks = @(Split-MessageText -Message $Message -MaximumLength 20 -LengthMode UTF16 -Format PlainText)

    $Chunks.Count | Should -BeGreaterThan 2
    $Chunks[0] | Should -BeExactly "alpha`nbeta`ngamma`n"
    foreach ($Chunk in $Chunks) { $Chunk.Length | Should -BeLessOrEqual 20 }
  }

  It 'keeps emoji and combining sequences on grapheme boundaries' {
    $Message = ('😀' * 12) + ('e' + [char]0x0301) * 12
    $Chunks = @(Split-MessageText -Message $Message -MaximumLength 16 -LengthMode UTF16 -Format PlainText)

    ($Chunks -join '') | Should -BeExactly $Message
    foreach ($Chunk in $Chunks) {
      $Chunk.Length | Should -BeLessOrEqual 16
      $Chunk | Should -Not -Match "^$([char]0x0301)"
      $Chunk | Should -Not -Match "$([char]0xD83D)$"
    }
  }

  It 'closes and reopens fenced Markdown code blocks' {
    $Message = @'
before
```powershell
Write-Host one
Write-Host two
Write-Host three
Write-Host four
```
after
'@
    $Chunks = @(Split-MessageText -Message $Message -MaximumLength 48 -LengthMode UTF16 -Format MarkdownV2)

    $Chunks.Count | Should -BeGreaterThan 1
    foreach ($Chunk in $Chunks) {
      $Chunk.Length | Should -BeLessOrEqual 48
      ([regex]::Matches($Chunk, '```').Count % 2) | Should -Be 0
    }
    $Chunks[1] | Should -Match '^```powershell\n'
  }

  It 'sanitizes and emits balanced HTML chunks' {
    $Html = '<p>Hello <strong>world and a longer line</strong></p><p><a href="javascript:alert(1)">unsafe</a><script>bad()</script> 😀😀😀😀</p>'
    $Chunks = @(Split-HtmlMessage -Html $Html -MaximumLength 18 -LengthMode UTF16 -HtmlProfile Matrix)

    $Chunks.Count | Should -BeGreaterThan 1
    ($Chunks -join '') | Should -Not -Match 'script|javascript'
    foreach ($Chunk in $Chunks) {
      $Document = $Chunk | ConvertFrom-Html
      $Document.OuterHtml | Should -Not -BeNullOrEmpty
      $PlainText = $Document | Get-TextContent
      (Get-MessageTextLength -Text $PlainText -LengthMode UTF16) | Should -BeLessOrEqual 18
      ([regex]::Matches($Chunk, '<strong>').Count) | Should -Be ([regex]::Matches($Chunk, '</strong>').Count)
    }
  }
}

Describe 'Telegram messaging' -Tag Unit {
  InModuleScope Telegram {
    It 'preserves the complete text of a single Markdown chunk' {
      $script:WrittenMessage = $null
      Mock Invoke-TelegramMessageWrite {
        param($Message)
        $script:WrittenMessage = $Message
        [pscustomobject]@{
          Response    = [pscustomobject]@{ result = [pscustomobject]@{ message_id = 100 } }
          SentText    = $Message
          NotModified = $false
        }
      }

      $Message = "*Example\.Package*`n`n*Version:* 1\.2\.3"
      $null = Send-TelegramMessage -Message $Message -AsMarkdown -ChatID 'chat' -Token 'token'

      $script:WrittenMessage | Should -BeExactly $Message
    }

    It 'reconciles line-split chunks without changing the session type' {
      $script:NextMessageID = 100
      $script:Writes = [System.Collections.Generic.List[object]]::new()
      Mock Invoke-TelegramMessageWrite {
        param($Operation, $Message)
        $script:Writes.Add([pscustomobject]@{ Operation = $Operation; Message = $Message })
        [pscustomobject]@{
          Response    = [pscustomobject]@{ result = [pscustomobject]@{ message_id = $script:NextMessageID++ } }
          SentText    = $Message
          NotModified = $false
        }
      }
      Mock Remove-TelegramMessage { [pscustomobject]@{ ok = $true } }

      $Session = [System.Collections.Generic.List[System.Tuple[string, long]]]::new()
      $Result = Send-TelegramMessage -Message ((1..12 | ForEach-Object { "line-${_}" }) -join "`n") `
        -Session $Session -ChatID 'chat' -Token 'token' -MaximumMessageLength 24

      $Result.GetType() | Should -Be $Session.GetType()
      [object]::ReferenceEquals($Result, $Session) | Should -BeTrue
      $Session.Count | Should -BeGreaterThan 1
      foreach ($Write in $script:Writes) {
        $Write.Message.Length | Should -BeLessOrEqual 24
        $Write.Message | Should -Not -Match '^ne-'
      }
    }

    It 'ignores only the exact message-not-modified error' {
      Mock Update-TelegramMessage {
        throw (Get-TelegramApiException -ErrorCode 400 -Description 'Bad Request: message is not modified')
      }

      $Result = Invoke-TelegramMessageWrite -Operation Update -Message 'same' -MessageID 7 -ChatID 'chat' -Token 'token'
      $Result.NotModified | Should -BeTrue
      $Result.SentText | Should -BeExactly 'same'
    }

    It 'does not suppress unrelated HTTP 400 responses' {
      Mock Update-TelegramMessage {
        throw (Get-TelegramApiException -ErrorCode 400 -Description 'Bad Request: chat not found')
      }

      { Invoke-TelegramMessageWrite -Operation Update -Message 'text' -MessageID 7 -ChatID 'chat' -Token 'token' } |
        Should -Throw '*chat not found*'
    }

    It 'falls back from rejected MarkdownV2 to plain text once' {
      $script:UpdateAttempts = 0
      Mock Update-TelegramMessage {
        param($Message, $AsMarkdown)
        $script:UpdateAttempts++
        if ($AsMarkdown) { throw (Get-TelegramApiException -ErrorCode 400 -Description "Bad Request: can't parse entities") }
        [pscustomobject]@{ ok = $true; result = [pscustomobject]@{ message_id = 7 }; text = $Message }
      }

      $Result = Invoke-TelegramMessageWrite -Operation Update -Message '*bold* and escaped\.' -MessageID 7 `
        -AsMarkdown -ChatID 'chat' -Token 'token'

      $script:UpdateAttempts | Should -Be 2
      $Result.SentText | Should -BeExactly 'bold and escaped.'
    }

    It 'does not retry an ambiguous sendMessage transport failure and redacts the token' {
      Mock Invoke-RestMethod { throw 'request to https://api.telegram.org/botsecret-token/sendMessage failed' }

      try {
        $null = Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = 'chat'; text = 'test' } `
          -Token 'secret-token' -MaximumRetryCount 3
        throw 'Expected Invoke-TelegramApi to fail'
      } catch {
        $_.Exception.Message | Should -Not -Match 'secret-token'
        $_.Exception.Message | Should -Match '<redacted>'
      }
      Should -Invoke Invoke-RestMethod -Times 1 -Exactly
    }

    It 'rejects server retry delays beyond the configured bound' {
      Mock Invoke-RestMethod {
        [pscustomobject]@{
          ok          = $false
          error_code  = 429
          description = 'Too Many Requests'
          parameters  = [pscustomobject]@{ retry_after = 600 }
        }
      }
      Mock Start-Sleep

      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = 'chat'; text = 'test' } -Token 'token' -MaximumRetryDelaySeconds 30 } |
        Should -Throw '*exceeds the configured limit*'
      Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'delegates Telegram Retry-After delays to the shared target limiter' {
      $Context = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 30
        MaximumTotalRetryDelaySeconds = 60
        WaitCount                     = 0
        MarkCount                     = 0
        RetryDelays                   = [Collections.Generic.List[timespan]]::new()
      }
      $Context | Add-Member -MemberType ScriptMethod -Name Wait -Value { $this.WaitCount++ }
      $Context | Add-Member -MemberType ScriptMethod -Name MarkAttemptCompleted -Value { $this.MarkCount++ }
      $Context | Add-Member -MemberType ScriptMethod -Name SetRetryAfter -Value { param ($Delay) $this.RetryDelays.Add($Delay) }
      $script:Attempt = 0
      Mock Invoke-RestMethod {
        if ($script:Attempt++ -eq 0) {
          return [pscustomobject]@{
            ok = $false; error_code = 429; description = 'Too Many Requests'
            parameters = [pscustomobject]@{ retry_after = 7 }
          }
        }
        [pscustomobject]@{ ok = $true; result = [pscustomobject]@{ message_id = 1 } }
      }
      Mock Start-Sleep

      $null = Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = 'chat'; text = 'test' } -Token 'token' `
        -MaximumRetryCount 1 -RateLimitContext $Context

      $Context.WaitCount | Should -Be 2
      $Context.MarkCount | Should -Be 2
      $Context.RetryDelays.Count | Should -Be 1
      $Context.RetryDelays[0].TotalSeconds | Should -Be 7
      Should -Invoke Start-Sleep -Times 0 -Exactly
    }
  }
}

Describe 'Matrix messaging' -Tag Unit {
  InModuleScope Matrix {
    It 'preserves the complete text of a single Markdown chunk' {
      Mock Assert-MatrixPlaintextAllowed
      $script:WrittenMessage = $null
      Mock Invoke-MatrixMessageWrite {
        param($Message)
        $script:WrittenMessage = $Message
        [pscustomobject]@{ event_id = '$event' }
      }

      $Message = "**Example.Package**`n`n**Version:** 1.2.3"
      $null = Send-MatrixMessage -Message $Message -AsMarkdown -RoomID '!room:example.org' `
        -HomeServer 'https://example.org' -Token 'token'

      $script:WrittenMessage | Should -BeExactly $Message
    }

    It 'detects encrypted and unencrypted room state without hard-coded room identities' {
      Mock Invoke-MatrixApi { [pscustomobject]@{ algorithm = 'm.megolm.v1.aes-sha2' } }
      Test-MatrixRoomEncrypted -RoomID '!room:example.org' -HomeServer 'https://example.org' -Token 'token' | Should -BeTrue

      Mock Invoke-MatrixApi { [pscustomobject]@{ errcode = 'M_NOT_FOUND'; error = 'Not found' } }
      Test-MatrixRoomEncrypted -RoomID '!other:example.org' -HomeServer 'https://example.org' -Token 'token' | Should -BeFalse
    }

    It 'fails closed for encrypted rooms unless the explicit plaintext override is used' {
      Mock Test-MatrixRoomEncrypted { $true }

      { Assert-MatrixPlaintextAllowed -RoomID '!room:example.org' -HomeServer 'https://example.org' -Token 'token' } |
        Should -Throw '*refusing to send plaintext*'
      { Assert-MatrixPlaintextAllowed -RoomID '!room:example.org' -HomeServer 'https://example.org' -Token 'token' `
          -AllowUnencryptedInEncryptedRoom -WarningAction SilentlyContinue } | Should -Not -Throw
    }

    It 'creates spec-compatible replacement fallback content' {
      $Content = ConvertTo-MatrixMessageContent -Message "**bold**`nnext" -Format Markdown -EditEventID '$event'

      $Content.body | Should -BeExactly "* bold`nnext"
      $Content.'m.new_content'.body | Should -BeExactly "bold`nnext"
      $Content.formatted_body | Should -Match '^\* '
      $Content.'m.new_content'.formatted_body | Should -Not -Match '^\* '
      $Content.'m.relates_to'.rel_type | Should -BeExactly 'm.replace'
    }

    It 'reconciles a mutable multi-event session' {
      Mock Assert-MatrixPlaintextAllowed
      $script:NewEvent = 0
      Mock Invoke-MatrixMessageWrite {
        param($Operation)
        if ($Operation -eq 'New') { return [pscustomobject]@{ event_id = "`$new-$($script:NewEvent++)" } }
        [pscustomobject]@{ event_id = '$edit' }
      }
      Mock Remove-MatrixMessage { [pscustomobject]@{ event_id = '$redaction' } }

      $Session = [System.Collections.Generic.List[System.Tuple[string, string]]]::new()
      $Result = Send-MatrixMessage -Message ((1..12 | ForEach-Object { "line-${_}" }) -join "`n") `
        -Session $Session -RoomID '!room:example.org' -HomeServer 'https://example.org' -Token 'token' -MaximumMessageLength 24

      [object]::ReferenceEquals($Result, $Session) | Should -BeTrue
      $Session.Count | Should -BeGreaterThan 1
      $Session[0].Item2 | Should -BeLike '$new-*'
    }

    It 'returns scalar compatibility for a single event and arrays for split messages' {
      Mock Assert-MatrixPlaintextAllowed
      $script:NewEvent = 0
      Mock Invoke-MatrixMessageWrite {
        $EventNumber = $script:NewEvent
        $script:NewEvent++
        [pscustomobject]@{ event_id = "`$event-${EventNumber}" }
      }

      (Send-MatrixMessage -Message 'short' -RoomID '!room:example.org' -HomeServer 'https://example.org' -Token 'token') |
        Should -BeExactly '$event-0'
      $Result = Send-MatrixMessage -Message ('line' * 20) -RoomID '!room:example.org' `
        -HomeServer 'https://example.org' -Token 'token' -MaximumMessageLength 16
      $Result.GetType().FullName | Should -BeExactly 'System.String[]'
      $Result.Count | Should -BeGreaterThan 1
    }

    It 'reuses one GUID transaction ID across a transient retry' {
      $script:Uris = [System.Collections.Generic.List[string]]::new()
      $script:Attempt = 0
      Mock Invoke-RestMethod {
        param($Uri)
        $script:Uris.Add([string]$Uri)
        if ($script:Attempt++ -eq 0) { throw 'temporary network failure' }
        [pscustomobject]@{ event_id = '$event' }
      }
      Mock Start-Sleep

      $null = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/room/send/m.room.message' -Method Put `
        -Body @{ msgtype = 'm.text'; body = 'test' } -HomeServer 'https://example.org/' -Token 'token' -MaximumRetryCount 1

      $script:Uris.Count | Should -Be 2
      $script:Uris[0] | Should -BeExactly $script:Uris[1]
      $script:Uris[0] | Should -Match '/[0-9a-f]{32}$'
    }

    It 'URI-escapes room and event IDs before sending or redacting' {
      Mock Invoke-MatrixApi { [pscustomobject]@{ event_id = '$event' } }

      $null = Invoke-MatrixMessageWrite -Operation New -Message 'test' -Format PlainText `
        -RoomID '!room:example.org' -HomeServer 'https://example.org' -Token 'token'
      $null = Remove-MatrixMessage -EventID '$event:example.org' -RoomID '!room:example.org' `
        -HomeServer 'https://example.org' -Token 'token'

      Should -Invoke Invoke-MatrixApi -ParameterFilter { $EndPoint -match '%21room%3Aexample\.org' } -Times 2
      Should -Invoke Invoke-MatrixApi -ParameterFilter { $EndPoint -match '%24event%3Aexample\.org' } -Times 1
    }

    It 'delegates Matrix rate limits to the shared target limiter' {
      $Context = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 30
        MaximumTotalRetryDelaySeconds = 60
        WaitCount                     = 0
        MarkCount                     = 0
        RetryDelays                   = [Collections.Generic.List[timespan]]::new()
      }
      $Context | Add-Member -MemberType ScriptMethod -Name Wait -Value { $this.WaitCount++ }
      $Context | Add-Member -MemberType ScriptMethod -Name MarkAttemptCompleted -Value { $this.MarkCount++ }
      $Context | Add-Member -MemberType ScriptMethod -Name SetRetryAfter -Value { param ($Delay) $this.RetryDelays.Add($Delay) }
      $script:Attempt = 0
      Mock Invoke-RestMethod {
        if ($script:Attempt++ -eq 0) {
          return [pscustomobject]@{ errcode = 'M_LIMIT_EXCEEDED'; error = 'Slow down'; retry_after_ms = 2500 }
        }
        [pscustomobject]@{ event_id = '$event' }
      }
      Mock Start-Sleep

      $null = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/room/send/m.room.message' -Method Put `
        -Body @{ msgtype = 'm.text'; body = 'test' } -HomeServer 'https://example.org' -Token 'token' `
        -MaximumRetryCount 1 -RateLimitContext $Context

      $Context.WaitCount | Should -Be 2
      $Context.MarkCount | Should -Be 2
      $Context.RetryDelays.Count | Should -Be 1
      $Context.RetryDelays[0].TotalSeconds | Should -Be 3
      Should -Invoke Start-Sleep -Times 0 -Exactly
    }
  }

  Context 'Network.Http multi-bucket admission for Telegram and Matrix' {
    BeforeAll {
      Import-Module (Join-Path $PSScriptRoot '..\..\Plugins\Network.Http\Libraries\Networking\Http.psm1') -Force
      $null = Get-NetworkRateLimiter
    }

    It 'isolates throttled Telegram group from unrelated private chat, enforces 18/min group window, and shares cooldown across direct calls' {
      $FakeNow = [ref]0L
      $FakeUtc = [ref]([datetimeoffset]::Parse('2026-12-15T12:00:00Z'))
      $Waits = [Collections.Generic.List[double]]::new()
      $Clock = [Dumplings.Networking.DelegateNetworkClock]::new(
        [Func[long]]{ $FakeNow.Value },
        [Func[datetimeoffset]]{ $FakeUtc.Value },
        [Action[timespan, Threading.CancellationToken]]{
          param($Delay, $Token)
          $Waits.Add($Delay.TotalMilliseconds)
          $FakeNow.Value += [long][Math]::Ceiling($Delay.TotalMilliseconds)
          $FakeUtc.Value = $FakeUtc.Value.Add($Delay)
        }
      )
      $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Clock, 50)
      $RlCtx = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 10
        MaximumTotalRetryDelaySeconds = 20
        NetworkLimiter                = $Limiter
        IntervalSeconds               = 0
      }

      # 1. Group (-100999) returns 429 retry_after=25 -> exceeds 10s context cap immediately (1 attempt, 0 waits!),
      #    proving packaged 60/120s defaults NEVER override stricter 10/20s caps, and publishes 25s cooldown to group bucket only.
      $script:TgGroupHits = 0
      Mock Invoke-RestMethod -ModuleName Telegram {
        param($Uri, $Body)
        $Json = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
        if ($Json.chat_id -eq '-100999') {
          $script:TgGroupHits++
          return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Too Many Requests'; parameters = [pscustomobject]@{ retry_after = 25 } }
        }
        return [pscustomobject]@{ ok = $true; result = [pscustomobject]@{ message_id = 42 } }
      }

      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '-100999'; text = 'group' } -Token 'bot-tok' -MaximumRetryCount 1 -RateLimitContext $RlCtx } |
        Should -Throw '*429*exceeds the configured limit*'
      $script:TgGroupHits | Should -Be 1
      $Waits.Count | Should -Be 0

      # Unrelated private chat (12345) sharing the same bot token succeeds immediately without waiting 25s!
      $Waits.Clear()
      $PrivateResp = Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '12345'; text = 'private' } -Token 'bot-tok' -RateLimitContext $RlCtx
      $PrivateResp.ok | Should -BeTrue
      ($Waits | Measure-Object -Sum).Sum | Should -BeLessOrEqual 100

      # Verify IntervalSeconds=0 does NOT bypass a positive policy MinimumIntervalSeconds (1s on telegram.chat).
      $Waits.Clear()
      $null = Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '12345'; text = 'private-2' } -Token 'bot-tok' -RateLimitContext $RlCtx
      ($Waits | Measure-Object -Sum).Sum | Should -BeGreaterOrEqual 1000

      # 2. Verify group rolling window (18/min) enforces wait on the 19th message to a fresh group (using explicit 0-spacing policy).
      $GroupLimiter = [Dumplings.Networking.NetworkRateLimiter]::new($Clock, 50)
      $GroupCtx = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 60
        MaximumTotalRetryDelaySeconds = 120
        NetworkLimiter                = $GroupLimiter
        IntervalSeconds               = 0
        NetworkPolicies               = @{
          'telegram.account' = @{ MaxConcurrency = 0; MinimumIntervalSeconds = 0.05; SpacingMode = 'StartToStart'; MaxRequestsPerWindow = 0; WindowSeconds = 0 }
          'telegram.group'   = @{ MaxConcurrency = 1; MinimumIntervalSeconds = 0; SpacingMode = 'CompletionToStart'; MaxRequestsPerWindow = 18; WindowSeconds = 60 }
        }
      }
      Mock Invoke-RestMethod -ModuleName Telegram {
        [pscustomobject]@{ ok = $true; result = [pscustomobject]@{ message_id = 1 } }
      }
      $Waits.Clear()
      for ($i = 1; $i -le 18; $i++) {
        $null = Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '-100777'; text = "m$i" } -Token 'bot-tok-w' -RateLimitContext $GroupCtx
      }
      $TotalBefore19 = ($Waits | Measure-Object -Sum).Sum
      $TotalBefore19 | Should -BeLessThan 5000
      # 19th message must wait until the 60s rolling window expires.
      $null = Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '-100777'; text = 'm19' } -Token 'bot-tok-w' -RateLimitContext $GroupCtx
      $TotalAfter19 = ($Waits | Measure-Object -Sum).Sum
      ($TotalAfter19 - $TotalBefore19) | Should -BeGreaterOrEqual 55000

      # 3. Real cooldown published by queued-style call is shared with direct unqueued Invoke-TelegramApi inside runner storage.
      $HadStorage = $null -ne (Get-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore)
      $PrevStorage = if ($HadStorage) { $Global:DumplingsStorage } else { $null }
      $SharedLimiter = [Dumplings.Networking.NetworkRateLimiter]::new($Clock, 50)
      $Global:DumplingsStorage = [hashtable]::Synchronized(@{ '__DumplingsNetworkRateLimiter' = $SharedLimiter })
      try {
        $QueuedCtx = [pscustomobject]@{
          MaximumRetryDelaySeconds      = 10
          MaximumTotalRetryDelaySeconds = 20
          NetworkLimiter                = $SharedLimiter
          IntervalSeconds               = 0
        }
        Mock Invoke-RestMethod -ModuleName Telegram {
          return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Flood wait'; parameters = [pscustomobject]@{ retry_after = 90 } }
        }
        # First call (queued worker context) hits 429 retry_after=90 and publishes cooldown into shared runner storage.
        { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '-100888'; text = 'queued' } -Token 'bot-tok' -MaximumRetryCount 0 -RateLimitContext $QueuedCtx } |
          Should -Throw '*429*'
        # Second call (direct unqueued call with no RateLimitContext) MUST fail fast from the shared cooldown!
        { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '-100888'; text = 'direct' } -Token 'bot-tok' -MaximumRetryDelaySeconds 10 -MaximumTotalRetryDelaySeconds 20 } |
          Should -Throw '*429*exceeds configured wait limit*'
      } finally {
        if ($HadStorage) { $Global:DumplingsStorage = $PrevStorage }
        else { Remove-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore }
      }
    }

    It 'rejects Telegram non-JSON proxy errors, validates message_id, prevents lease leaks on overflow Retry-After, and gates standalone direct calls' {
      $FakeNow = [ref]0L
      $FakeUtc = [ref]([datetimeoffset]::Parse('2026-12-15T12:00:00Z'))
      $Clock = [Dumplings.Networking.DelegateNetworkClock]::new(
        [Func[long]]{ $FakeNow.Value },
        [Func[datetimeoffset]]{ $FakeUtc.Value },
        [Action[timespan, Threading.CancellationToken]]{
          param($Delay, $Token)
          $FakeNow.Value += [long][Math]::Ceiling($Delay.TotalMilliseconds)
          $FakeUtc.Value = $FakeUtc.Value.Add($Delay)
        }
      )
      $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Clock, 50)
      $RlCtx = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 10
        MaximumTotalRetryDelaySeconds = 20
        NetworkLimiter                = $Limiter
        IntervalSeconds               = 0
      }

      # 1. Overflow Retry-After (2147483648 > Int32.MaxValue) must NOT overflow or leak active leases!
      Mock Invoke-RestMethod -ModuleName Telegram {
        return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Huge wait'; parameters = [pscustomobject]@{ retry_after = 2147483648 } }
      }
      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '555'; text = 'overflow' } -Token 'bot-ovf' -MaximumRetryCount 1 -RateLimitContext $RlCtx } |
        Should -Throw '*429*'
      $TargetBucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-ovf', '555') -Suffix 'target'
      $Limiter.GetBucketSnapshot($TargetBucket).ActiveLeases | Should -Be 0

      # 2. Non-JSON proxy HTML error and malformed string ok="false" must NEVER silently succeed!
      Mock Invoke-RestMethod -ModuleName Telegram { '<html><body>502 Bad Gateway</body></html>' }
      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '556'; text = 'proxy' } -Token 'bot-proxy' -MaximumRetryCount 0 -RateLimitContext $RlCtx } |
        Should -Throw '*Unexpected non-JSON*'
      $ProxyBucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-proxy', '556') -Suffix 'target'
      $Limiter.GetBucketSnapshot($ProxyBucket).ActiveLeases | Should -Be 0

      Mock Invoke-RestMethod -ModuleName Telegram { [pscustomobject]@{ ok = 'false'; result = [pscustomobject]@{ message_id = 9 } } }
      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '556'; text = 'badbool' } -Token 'bot-proxy' -MaximumRetryCount 0 -RateLimitContext $RlCtx } |
        Should -Throw '*Unexpected non-JSON*'

      # 2b. Ambiguous HTTP 429 (both plain-text proxy and generic JSON {"ok":false,"error":"gateway limit"} lacking error_code)
      #     on non-idempotent sendMessage must NOT be replayed (1 attempt only!) yet STILL publish cooldown for HTTP 429!
      $TgModRef = Get-Module -Name Telegram | Select-Object -First 1
      $script:Unstruct429Hits = 0
      Mock Invoke-RestMethod -ModuleName Telegram {
        param($StatusCodeVariable)
        $script:Unstruct429Hits++
        if ($StatusCodeVariable) {
          & $TgModRef {
            param($N, $Val)
            for ($s = 1; $s -le 12; $s++) {
              $v = Get-Variable -Name $N -Scope $s -ErrorAction Ignore
              if ($null -ne $v) { $v.Value = $Val; break }
            }
          } $StatusCodeVariable 429
        }
        return 'Too Many Requests (proxy)'
      }
      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '558'; text = 'nondump' } -Token 'bot-p429' -MaximumRetryCount 2 -RateLimitContext $RlCtx } |
        Should -Throw '*Unexpected non-JSON HTTP 429*'
      $script:Unstruct429Hits | Should -Be 1
      $P429Bucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-p429', '558') -Suffix 'target'
      $Limiter.GetBucketSnapshot($P429Bucket).CooldownRemainingMs | Should -BeGreaterThan 0

      $script:Gateway429Hits = 0
      Mock Invoke-RestMethod -ModuleName Telegram {
        param($StatusCodeVariable)
        $script:Gateway429Hits++
        if ($StatusCodeVariable) {
          & $TgModRef {
            param($N, $Val)
            for ($s = 1; $s -le 12; $s++) {
              $v = Get-Variable -Name $N -Scope $s -ErrorAction Ignore
              if ($null -ne $v) { $v.Value = $Val; break }
            }
          } $StatusCodeVariable 429
        }
        return [pscustomobject]@{ ok = $false; error = 'gateway limit' }
      }
      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '559'; text = 'gw' } -Token 'bot-gw429' -MaximumRetryCount 2 -RateLimitContext $RlCtx } |
        Should -Throw '*Unexpected non-JSON HTTP 429*'
      $script:Gateway429Hits | Should -Be 1
      $Gw429Bucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-gw429', '559') -Suffix 'target'
      $Limiter.GetBucketSnapshot($Gw429Bucket).CooldownRemainingMs | Should -BeGreaterThan 0

      # 2c. Strictest retry-budget precedence: explicit argument 10s beats looser 60s context, and stricter Network.Http global cap 1s beats default 60s!
      $LooseCtx = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 60
        MaximumTotalRetryDelaySeconds = 120
        NetworkLimiter                = $Limiter
        IntervalSeconds               = 0
      }
      $script:StrictArgHits = 0
      Mock Invoke-RestMethod -ModuleName Telegram {
        $script:StrictArgHits++
        return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Slow'; parameters = [pscustomobject]@{ retry_after = 25 } }
      }
      { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '560'; text = 'strict' } -Token 'bot-strict' -MaximumRetryCount 1 -MaximumRetryDelaySeconds 10 -RateLimitContext $LooseCtx } |
        Should -Throw '*25s exceeds the configured limit*'
      $script:StrictArgHits | Should -Be 1

      # Configured transport cap 10s must ALSO beat a looser explicit argument (-MaximumRetryDelaySeconds 60)!
      $PrevTgCfg2 = & $TgModRef { $Script:DumplingsPluginConfiguration }
      $TightTgCfg = @{}
      foreach ($K in $PrevTgCfg2.Keys) { $TightTgCfg[$K] = $PrevTgCfg2[$K] }
      $TightTgCfg['MaximumRetryDelaySeconds'] = 10
      & $TgModRef { param($C) $Script:DumplingsPluginConfiguration = $C } $TightTgCfg
      try {
        $script:StrictCfgHits = 0
        Mock Invoke-RestMethod -ModuleName Telegram {
          $script:StrictCfgHits++
          return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Slow'; parameters = [pscustomobject]@{ retry_after = 25 } }
        }
        { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '562'; text = 'strictcfg' } -Token 'bot-scfg' -MaximumRetryCount 1 -MaximumRetryDelaySeconds 60 -RateLimitContext $LooseCtx } |
          Should -Throw '*25s exceeds the configured limit*'
        $script:StrictCfgHits | Should -Be 1
      } finally {
        & $TgModRef { param($C) $Script:DumplingsPluginConfiguration = $C } $PrevTgCfg2
      }

      $HttpModRef = Get-Module -Name Http | Select-Object -First 1
      $PrevHttpCfg = & $HttpModRef { $Script:DumplingsPluginConfiguration }
      $TightHttpCfg = @{}
      foreach ($K in $PrevHttpCfg.Keys) { $TightHttpCfg[$K] = $PrevHttpCfg[$K] }
      $TightHttpCfg['MaximumRetryDelaySeconds'] = 1
      & $HttpModRef { param($C) $Script:DumplingsPluginConfiguration = $C } $TightHttpCfg
      try {
        $script:GlobalCapHits = 0
        Mock Invoke-RestMethod -ModuleName Telegram {
          $script:GlobalCapHits++
          return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Slow'; parameters = [pscustomobject]@{ retry_after = 2 } }
        }
        { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '561'; text = 'globalcap' } -Token 'bot-gcap' -MaximumRetryCount 1 -RateLimitContext $LooseCtx } |
          Should -Throw '*2s exceeds the configured limit*'
        $script:GlobalCapHits | Should -Be 1
      } finally {
        & $HttpModRef { param($C) $Script:DumplingsPluginConfiguration = $C } $PrevHttpCfg
      }

      # 3. Missing/zero message_id in sendMessage response must throw instead of recording 0 in session!
      Mock Invoke-RestMethod -ModuleName Telegram { [pscustomobject]@{ ok = $true; result = [pscustomobject]@{} } }
      { Send-TelegramMessage -Message 'hello' -ChatID '557' -Token 'bot-mid' -RateLimitContext $RlCtx } |
        Should -Throw '*valid positive message_id*'

      # 4. Standalone direct call without DumplingsStorage or RateLimitContext uses the standalone Network.Http limiter.
      $HadStorage = $null -ne (Get-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore)
      $PrevStorage = if ($HadStorage) { $Global:DumplingsStorage } else { $null }
      Remove-Variable -Name DumplingsStorage -Scope Global -ErrorAction Ignore
      try {
        Mock Invoke-RestMethod -ModuleName Telegram {
          return [pscustomobject]@{ ok = $false; error_code = 429; description = 'Standalone limit'; parameters = [pscustomobject]@{ retry_after = 90 } }
        }
        { Invoke-TelegramApi -Method sendMessage -Body @{ chat_id = '-100321'; text = 'standalone' } -Token 'bot-standalone' -MaximumRetryCount 0 -TargetPolicy Group } |
          Should -Throw '*429*'
        # Standalone limiter must now hold the published cooldown for that group!
        $StandaloneBucket = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @('bot-standalone', '-100321') -Suffix 'target'
        (Get-NetworkRateLimiter).GetBucketSnapshot($StandaloneBucket).CooldownRemainingMs | Should -BeGreaterThan 0
      } finally {
        if ($HadStorage) { $Global:DumplingsStorage = $PrevStorage }
      }
    }

    It 'prefers Matrix HTTP Retry-After header over deprecated retry_after_ms, preserves TransactionID, gates encryption probe, fails closed on 503 M_NOT_FOUND, sanitizes proxy errors, and publishes 503 cooldowns' {
      $FakeNow = [ref]0L
      $FakeUtc = [ref]([datetimeoffset]::Parse('2026-12-15T12:00:00Z'))
      $Waits = [Collections.Generic.List[double]]::new()
      $Clock = [Dumplings.Networking.DelegateNetworkClock]::new(
        [Func[long]]{ $FakeNow.Value },
        [Func[datetimeoffset]]{ $FakeUtc.Value },
        [Action[timespan, Threading.CancellationToken]]{
          param($Delay, $Token)
          $Waits.Add($Delay.TotalMilliseconds)
          $FakeNow.Value += [long][Math]::Ceiling($Delay.TotalMilliseconds)
          $FakeUtc.Value = $FakeUtc.Value.Add($Delay)
        }
      )
      $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($Clock, 50)
      $RlCtx = [pscustomobject]@{
        MaximumRetryDelaySeconds      = 10
        MaximumTotalRetryDelaySeconds = 20
        NetworkLimiter                = $Limiter
        IntervalSeconds               = 0
      }

      # Real localhost HttpListener testing:
      # (1) HTTP 429 with Retry-After: 2 vs deprecated retry_after_ms: 90000 -> prefers 2s & preserves TransactionID
      # (2) HTTP 503 carrying M_NOT_FOUND -> MUST fail closed on encryption probe (never permit plaintext!)
      # (3) HTTP 502 with HTML containing secret token -> sanitized & bounded error
      # (4) HTTP 503 with Retry-After: 90 -> publishes 90s account cooldown even with MaximumRetryCount 0, blocking next room/probe!
      # (5) HTTP 429 with Retry-After: 2147483648 -> no Int32 overflow, ActiveLeases == 0
      $Tcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
      $Tcp.Start()
      $Port = ([Net.IPEndPoint]$Tcp.LocalEndpoint).Port
      $Tcp.Stop()
      $Prefix = "http://127.0.0.1:${Port}/"
      $Listener = [Net.HttpListener]::new()
      $Listener.Prefixes.Add($Prefix)
      $Listener.Start()

      $ServerJob = Start-ThreadJob -ArgumentList $Listener -ScriptBlock {
        param($L)
        $Paths = [Collections.Generic.List[string]]::new()
        try {
          for ($n = 1; $n -le 13; $n++) {
            $Ctx = $L.GetContext()
            $Paths.Add($Ctx.Request.RawUrl)
            $Resp = $Ctx.Response
            switch ($n) {
              1 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 429
                $Resp.Headers.Add('Retry-After', '2')
                $Payload = '{"errcode":"M_LIMIT_EXCEEDED","error":"Too fast","retry_after_ms":90000}'
              }
              2 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 200
                $Payload = '{"event_id":"$ev-retry-ok"}'
              }
              3 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 503
                $Payload = '{"errcode":"M_NOT_FOUND","error":"upstream unavailable"}'
              }
              4 {
                $Resp.ContentType = 'text/html'
                $Resp.StatusCode = 502
                $Payload = '<html><body>Authorization: Basic TestOnlyExample Cookie: sid=Demo; auth=FAKE_COOKIE password="demo" Bearer mt-tok-secret</body></html>'
              }
              5 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 400
                $Payload = '{"errcode":"M_BAD_COOKIE","error":"Cookie: sid=Demo; auth=FAKE_COOKIE"}'
              }
              6 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 400
                $Payload = '{"errcode":"M_BAD_JSON","error":"{\"password\":\"FAKE_PASSWORD\",\"token\":\"FAKE_TOKEN\"}"}'
              }
              7 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 400
                $Payload = '{"errcode":"M_BAD_AUTH","error":"Authorization: Basic FAKE_BASIC_VAL"}'
              }
              8 {
                $Resp.ContentType = 'text/html'
                $Resp.StatusCode = 200
                $Payload = '<html>login</html>'
              }
              9 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 200
                $Payload = '{"event_id":false}'
              }
              10 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 500
                $Payload = '{"errcode":"M_UNKNOWN","error":"transient 500"}'
              }
              11 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 429
                $Payload = '{"errcode":"M_LIMIT_EXCEEDED","error":"slow down after 500","retry_after_ms":90000}'
              }
              12 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 429
                $Resp.Headers.Add('Retry-After', '2147483648')
                $Payload = '{"errcode":"M_LIMIT_EXCEEDED","error":"huge"}'
              }
              13 {
                $Resp.ContentType = 'application/json'
                $Resp.StatusCode = 503
                $Resp.Headers.Add('Retry-After', '90')
                $Payload = '{"errcode":"M_UNKNOWN","error":"maintenance"}'
              }
            }
            $Bytes = [Text.Encoding]::UTF8.GetBytes($Payload)
            $Resp.ContentLength64 = $Bytes.Length
            $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
            $Resp.OutputStream.Close()
          }
        } catch {
          $null = $_
        }
        return $Paths.ToArray()
      }

      try {
        $ServerUrl = $Prefix.TrimEnd('/')
        # (1) Retry-After: 2 beats retry_after_ms: 90000 and preserves TransactionID.
        $Res = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomA%3Aexample.org/send/m.room.message' -Method Put `
          -Body @{ msgtype = 'm.text'; body = 'hi' } -HomeServer $ServerUrl -Token 'mt-tok-secret' `
          -TransactionID 'stable-txn-99' -MaximumRetryCount 1 -RateLimitContext $RlCtx
        $Res.event_id | Should -BeExactly '$ev-retry-ok'
        ($Waits | Where-Object { $_ -eq 2000 }).Count | Should -Be 1

        # (2) HTTP 503 with M_NOT_FOUND MUST fail closed!
        { Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomC%3Aexample.org/state/m.room.encryption' -Method Get `
            -HomeServer $ServerUrl -Token 'mt-tok-secret' -AllowedErrorCode 'M_NOT_FOUND' -MaximumRetryCount 0 -RateLimitContext $RlCtx } |
          Should -Throw '*M_NOT_FOUND*'

        # (3) Non-JSON proxy 502 returns concise status-only diagnostic leaking ZERO body/headers/credentials.
        $ProxyErr = $null
        try {
          $null = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomC%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'proxy' } -HomeServer $ServerUrl -Token 'mt-tok-secret' -MaximumRetryCount 0 -RateLimitContext $RlCtx
        } catch {
          $ProxyErr = $_.Exception.Message
        }
        $ProxyErr | Should -Match 'Unexpected non-JSON HTTP 502'
        $ProxyErr | Should -Not -Match 'TestOnlyExample|sid=Demo|FAKE_COOKIE|password|mt-tok-secret|<html>'

        # (3b) Independent structured Matrix credential sanitization tests: multiple cookies, quoted JSON keys, and Basic auth!
        $CookieErr = $null
        try {
          $null = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomC%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'c' } -HomeServer $ServerUrl -Token 'mt-tok-secret' -MaximumRetryCount 0 -RateLimitContext $RlCtx
        } catch { $CookieErr = $_.Exception.Message }
        $CookieErr | Should -Not -Match 'sid=Demo|FAKE_COOKIE'

        $JsonCredErr = $null
        try {
          $null = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomC%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'j' } -HomeServer $ServerUrl -Token 'mt-tok-secret' -MaximumRetryCount 0 -RateLimitContext $RlCtx
        } catch { $JsonCredErr = $_.Exception.Message }
        $JsonCredErr | Should -Not -Match 'FAKE_PASSWORD|FAKE_TOKEN'

        $BasicErr = $null
        try {
          $null = Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomC%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'b' } -HomeServer $ServerUrl -Token 'mt-tok-secret' -MaximumRetryCount 0 -RateLimitContext $RlCtx
        } catch { $BasicErr = $_.Exception.Message }
        $BasicErr | Should -Not -Match 'FAKE_BASIC_VAL'

        # (3c) HTTP 200 HTML login page AND non-string {"event_id":false} MUST fail Invoke-MatrixMessageWrite!
        { Invoke-MatrixMessageWrite -Operation New -Message 'hi' -Format PlainText -RoomID '!roomC:example.org' `
            -HomeServer $ServerUrl -Token 'mt-tok-secret' -RateLimitContext $RlCtx } |
          Should -Throw '*valid event_id*'
        { Invoke-MatrixMessageWrite -Operation New -Message 'hi' -Format PlainText -RoomID '!roomC:example.org' `
            -HomeServer $ServerUrl -Token 'mt-tok-secret' -RateLimitContext $RlCtx } |
          Should -Throw '*valid event_id*'

        # (3d) Multi-attempt 500 (fallback interval) -> 429 retry_after_ms=90000 MUST NOT coerce $RequestedDelay to 0.0!
        { Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomSeq%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'seq' } -HomeServer $ServerUrl -Token 'mt-tok-seq' `
            -MaximumRetryCount 2 -RetryIntervalSec 1 -RateLimitContext $RlCtx } |
          Should -Throw '*90s exceeds the configured limit*'

        # (4) Overflow Retry-After: 2147483648 on a separate token leaves ActiveLeases == 0 (no lease leak).
        { Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomOvf%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'ovf' } -HomeServer $ServerUrl -Token 'mt-tok-ovf' -MaximumRetryCount 0 -RateLimitContext $RlCtx } |
          Should -Throw '*M_LIMIT_EXCEEDED*'
        $OvfAcctBucket = Get-NetworkRateLimitBucketId -Scope 'matrix' -Component @('mt-tok-ovf', $ServerUrl) -Suffix 'account'
        $Limiter.GetBucketSnapshot($OvfAcctBucket).ActiveLeases | Should -Be 0

        # (5) HTTP 503 with Retry-After: 90 publishes 90s account cooldown even when MaximumRetryCount = 0,
        #     causing an immediate encryption probe for a DIFFERENT room on the same account to fail fast!
        { Invoke-MatrixApi -EndPoint '/_matrix/client/v3/rooms/%21roomA%3Aexample.org/send/m.room.message' -Method Put `
            -Body @{ msgtype = 'm.text'; body = 'maint' } -HomeServer $ServerUrl -Token 'mt-tok-secret' -MaximumRetryCount 0 -RateLimitContext $RlCtx } |
          Should -Throw '*maintenance*'
        $AcctBucket = Get-NetworkRateLimitBucketId -Scope 'matrix' -Component @('mt-tok-secret', $ServerUrl) -Suffix 'account'
        $Limiter.GetBucketSnapshot($AcctBucket).CooldownRemainingMs | Should -Be 90000
        { Test-MatrixRoomEncrypted -RoomID '!roomB:example.org' -HomeServer $ServerUrl -Token 'mt-tok-secret' -RateLimitContext $RlCtx } |
          Should -Throw '*M_LIMIT_EXCEEDED*exceeds configured wait limit*'

        $null = $ServerJob | Wait-Job -Timeout 10
        $SeenPaths = @($ServerJob | Receive-Job)
        $SeenPaths.Count | Should -Be 13
        $SeenPaths[0] | Should -BeExactly $SeenPaths[1]
        $SeenPaths[0] | Should -Match '/stable-txn-99$'
      } finally {
        try { $Listener.Stop(); $Listener.Close() } catch {}
        try { $ServerJob | Remove-Job -Force } catch {}
      }

      # (6) Encrypted room plaintext refusal still works when cooldown clears.
      $FakeNow.Value += 95000L
      $FakeUtc.Value = $FakeUtc.Value.AddSeconds(95)
      Mock Invoke-RestMethod -ModuleName Matrix {
        param($Uri, $Method)
        if ($Method -eq 'Get') { return [pscustomobject]@{ algorithm = 'm.megolm.v1.aes-sha2' } }
        return [pscustomobject]@{ event_id = '$should-not-send' }
      }
      { Assert-MatrixPlaintextAllowed -RoomID '!enc:example.org' -HomeServer 'https://matrix.example.org' -Token 'mt-tok-secret' -RateLimitContext $RlCtx } |
        Should -Throw '*encrypted*'
    }
  }
}
