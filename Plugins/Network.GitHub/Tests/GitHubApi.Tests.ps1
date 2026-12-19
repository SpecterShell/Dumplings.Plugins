# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $GitHubModulePath = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../Network.GitHub.psm1')).ProviderPath
  $GitHubModule = Import-Module -Name $GitHubModulePath -Force -PassThru -ErrorAction Stop
}

Describe 'Invoke-GitHubApi proxy command' -Tag Unit {
  It 'exports only the public proxy from the implementation module' {
    $GitHubModule.ExportedCommands.Keys | Should -BeExactly 'Invoke-GitHubApi'
    (Get-Command 'Network.GitHub\Invoke-GitHubApi' -ErrorAction Stop).Module.Path | Should -BeExactly $GitHubModulePath
  }

  It 'forwards native help on first use in a fresh PowerShell process' {
    $Output = & "$PSHOME/pwsh" -NoProfile -NonInteractive -Command {
      param($ModulePath)
      Import-Module -Name $ModulePath -ErrorAction Stop
      (Get-Help -Name Invoke-GitHubApi -Full -ErrorAction Stop).Name
    } -args $GitHubModulePath 2>&1

    $LASTEXITCODE | Should -Be 0 -Because ($Output -join "`n")
    $Output | Should -BeExactly 'Invoke-RestMethod'
  }

  It 'preserves native argument completion' {
    $Line = 'Invoke-GitHubApi -Method Po'
    $Completion = [System.Management.Automation.CommandCompletion]::CompleteInput($Line, $Line.Length, $null)
    $Completion.CompletionMatches.CompletionText | Should -Contain 'Post'
  }

  It 'exposes the Invoke-RestMethod parameter surface' {
    $RestMethodParameters = (Get-Command Microsoft.PowerShell.Utility\Invoke-RestMethod).Parameters.Keys
    $GitHubParameters = (Get-Command Invoke-GitHubApi).Parameters.Keys

    Compare-Object -ReferenceObject @($RestMethodParameters) -DifferenceObject @($GitHubParameters | Where-Object { $_ -ne 'AllowNonGitHubUri' }) |
      Should -BeNullOrEmpty
    $GitHubParameters | Should -Contain 'AllowNonGitHubUri'
    (Get-Command Invoke-GitHubApi).Parameters.Token.ParameterType | Should -Be ([object])
  }

  It 'prepares an explicit plain-text token, caller headers, and a dictionary body' {
    $Parameters = [ordered]@{
      Uri     = [uri]'https://api.github.com/repos/example/repo'
      Token   = 'test-token'
      Headers = @{ 'X-Test' = 'value'; Accept = 'application/vnd.github.raw+json' }
      Body    = [ordered]@{ name = 'Dumplings'; nested = [ordered]@{ enabled = $true } }
    }

    & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters

    $Parameters.Token | Should -BeOfType [securestring]
    $Parameters.Authentication | Should -Be ([Microsoft.PowerShell.Commands.WebAuthenticationType]::Bearer)
    $Parameters.Headers.Accept | Should -BeExactly 'application/vnd.github.raw+json'
    $Parameters.Headers['X-Test'] | Should -BeExactly 'value'
    $Parameters.ContentType | Should -BeExactly 'application/json'
    ($Parameters.Body | ConvertFrom-Json).nested.enabled | Should -BeTrue
  }

  It 'uses GH_DUMPLINGS_TOKEN and supplies the default GitHub media type' {
    $PreviousToken = $Env:GH_DUMPLINGS_TOKEN
    try {
      $Env:GH_DUMPLINGS_TOKEN = 'environment-token'
      $Parameters = [ordered]@{ Uri = [uri]'https://api.github.com/user' }

      & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters

      $Parameters.Token | Should -BeOfType [securestring]
      $Parameters.Headers.Accept | Should -BeExactly 'application/vnd.github+json'
    } finally {
      if ($null -eq $PreviousToken) {
        Remove-Item -LiteralPath Env:\GH_DUMPLINGS_TOKEN -ErrorAction SilentlyContinue
      } else {
        $Env:GH_DUMPLINGS_TOKEN = $PreviousToken
      }
    }
  }

  It 'rejects a request without a token' {
    $PreviousToken = $Env:GH_DUMPLINGS_TOKEN
    try {
      Remove-Item -LiteralPath Env:\GH_DUMPLINGS_TOKEN -ErrorAction SilentlyContinue
      $Parameters = [ordered]@{ Uri = [uri]'https://api.github.com/user' }
      { & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters } |
        Should -Throw '*Core\Index.ps1*-Token*GH_DUMPLINGS_TOKEN*60 requests per hour*'
    } finally {
      if ($null -ne $PreviousToken) { $Env:GH_DUMPLINGS_TOKEN = $PreviousToken }
    }
  }

  It 'accepts the real PSBoundParameters dictionary used by the generated proxy' {
    function Invoke-TestGitHubParameterPreparation {
      [CmdletBinding()]
      param (
        [Parameter(Mandatory)][uri]$Uri,
        [Parameter(Mandatory)]$Token,
        [System.Collections.IDictionary]$Body
      )

      & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $PSBoundParameters
      return $PSBoundParameters
    }

    $Parameters = Invoke-TestGitHubParameterPreparation -Uri 'https://api.github.com/user' -Token 'test-token' -Body @{ value = 1 }

    $Parameters.Token | Should -BeOfType [securestring]
    $Parameters.ContentType | Should -BeExactly 'application/json'
    ($Parameters.Body | ConvertFrom-Json).value | Should -Be 1
  }

  It 'accepts the official GitHub API origin <RequestUri>' -ForEach @(
    @{ RequestUri = 'https://api.github.com/user' }
    @{ RequestUri = 'https://uploads.github.com/repos/example/repo/releases/1/assets' }
  ) {
    $Parameters = [ordered]@{ Uri = [uri]$RequestUri; Token = 'test-token' }

    { & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters } | Should -Not -Throw
  }

  It 'rejects the unapproved or ambiguous API origin <RequestUri>' -ForEach @(
    @{ RequestUri = 'https://api.github.com.example.org/user' }
    @{ RequestUri = 'https://github.com/example/repo' }
    @{ RequestUri = 'http://api.github.com/user' }
    @{ RequestUri = 'https://api.github.com:444/user' }
    @{ RequestUri = 'https://user@api.github.com/user' }
  ) {
    $Parameters = [ordered]@{ Uri = [uri]$RequestUri; Token = 'test-token' }

    { & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters } | Should -Throw '*unapproved API origin*'
  }

  It 'rejects a non-GitHub origin through the public proxy before making a request' {
    { Invoke-GitHubApi -Uri 'https://example.org/api' -Token 'test-token' } | Should -Throw '*unapproved API origin*'
  }

  It 'allows an explicitly trusted non-GitHub API origin without forwarding the override parameter' {
    $Parameters = [ordered]@{
      Uri               = [uri]'https://github.example.org/api/v3/user'
      Token             = 'test-token'
      AllowNonGitHubUri = $true
    }

    { & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters } | Should -Not -Throw
    $Parameters.Contains('AllowNonGitHubUri') | Should -BeFalse
    $Parameters.Token | Should -BeOfType [securestring]
  }

  It 'rejects authorization-preserving redirects unless the origin check is overridden' {
    $Parameters = [ordered]@{
      Uri                             = [uri]'https://api.github.com/user'
      Token                           = 'test-token'
      PreserveAuthorizationOnRedirect = $true
    }

    { & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters } | Should -Throw '*preserve GitHub authorization*'
  }
}

Describe 'GitHub API diagnostics' -Tag Unit {
  It 'formats GitHub REST status, validation details, documentation, and request ID' {
    $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::UnprocessableEntity)
    try {
      $Response.ReasonPhrase = 'Unprocessable Entity'
      $Response.Headers.Add('x-github-request-id', 'REQUEST-123')
      $HttpException = [Microsoft.PowerShell.Commands.HttpResponseException]::new('Response status code does not indicate success.', $Response)
      $ErrorRecord = [System.Management.Automation.ErrorRecord]::new($HttpException, 'GitHubFailure', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
      $ErrorRecord.ErrorDetails = '{"message":"Validation Failed","errors":[{"resource":"PullRequest","field":"head","code":"invalid"}],"documentation_url":"https://docs.github.com/rest"}'

      $Exception = & $GitHubModule {
        ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/repos/example/repo/pulls' -Method Post
      } $ErrorRecord

      $Exception.Message | Should -BeLike '*HTTP 422 Unprocessable Entity*'
      $Exception.Message | Should -BeLike '*Validation Failed*resource=PullRequest, field=head, code=invalid*'
      $Exception.Message | Should -BeLike '*documentation: https://docs.github.com/rest*'
      $Exception.Message | Should -BeLike '*request ID: REQUEST-123*'
    } finally {
      $Response.Dispose()
    }
  }

  It 'formats a GitHub REST payload without validation errors' {
    $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Unauthorized)
    try {
      $Response.ReasonPhrase = 'Unauthorized'
      $HttpException = [Microsoft.PowerShell.Commands.HttpResponseException]::new('Response status code does not indicate success.', $Response)
      $ErrorRecord = [System.Management.Automation.ErrorRecord]::new($HttpException, 'GitHubFailure', [System.Management.Automation.ErrorCategory]::AuthenticationError, $null)
      $ErrorRecord.ErrorDetails = '{"message":"Bad credentials","documentation_url":"https://docs.github.com/rest"}'

      $Exception = & $GitHubModule {
        ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/user' -Method Get
      } $ErrorRecord

      $Exception.Message | Should -BeLike '*HTTP 401 Unauthorized*Bad credentials*'
      $Exception.Message | Should -Not -BeLike '*errors:*'
    } finally {
      $Response.Dispose()
    }
  }

  It 'includes GitHub rate-limit reset and retry evidence' {
    $Response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
    try {
      $Response.ReasonPhrase = 'Too Many Requests'
      $Response.Headers.Add('x-ratelimit-remaining', '0')
      $Response.Headers.Add('x-ratelimit-reset', '1786243200')
      $Response.Headers.Add('retry-after', '30')
      $HttpException = [Microsoft.PowerShell.Commands.HttpResponseException]::new('Response status code does not indicate success.', $Response)
      $ErrorRecord = [System.Management.Automation.ErrorRecord]::new($HttpException, 'GitHubFailure', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
      $ErrorRecord.ErrorDetails = '{"message":"API rate limit exceeded"}'

      $Exception = & $GitHubModule {
        ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/user' -Method Get
      } $ErrorRecord

      $Exception.Message | Should -BeLike '*HTTP 429 Too Many Requests*rate limit remaining: 0*'
      $Exception.Message | Should -BeLike '*rate limit resets:*UTC*'
      $Exception.Message | Should -BeLike '*retry after: 30 seconds*'
    } finally {
      $Response.Dispose()
    }
  }

  It 'turns GraphQL errors returned with HTTP 200 into a terminating error' {
    $Response = [pscustomobject]@{
      data   = $null
      errors = @([pscustomobject]@{ message = 'Expected head OID does not match'; path = @('createCommitOnBranch') })
    }

    { & $GitHubModule { Write-GitHubApiResponse -InputObject $args[0] -Uri 'https://api.github.com/graphql' } $Response } |
      Should -Throw '*Expected head OID does not match*path: createCommitOnBranch*'
  }

  It 'enumerates top-level JSON arrays for existing callers' {
    $Response = @(
      [pscustomobject]@{ id = 1 }
      [pscustomobject]@{ id = 2 }
    )

    $Result = @(& $GitHubModule {
        Write-GitHubApiResponse -InputObject $args[0] -Uri 'https://api.github.com/repos/example/repo/releases'
      } $Response)

    $Result.id | Should -Be @(1, 2)
  }

  It 'clears positive MaximumRetryCount on a caller-supplied WebSession and sets MaximumRetryCount to 0' {
    $Session = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
    $Session.MaximumRetryCount = 3
    $Parameters = [ordered]@{
      Uri        = [uri]'https://api.github.com/user'
      Token      = 'test-token'
      WebSession = $Session
    }

    & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters

    $Parameters.MaximumRetryCount | Should -Be 0
    $Session.MaximumRetryCount | Should -Be 0
  }

  It 'classifies anonymous GraphQL queries as reads, mutations as mutations, and /search as search resource' {
    $AnonRead = & $GitHubModule {
      Get-GitHubRequestClassification -Uri 'https://api.github.com/graphql' -Method Post -Body @{ query = "  # comment`n  { repository(owner: `"a`", name: `"b`") { id } }" }
    }
    $AnonRead.Resource | Should -BeExactly 'graphql'
    $AnonRead.IsMutation | Should -BeFalse
    $AnonRead.Lane | Should -BeExactly 'read'

    $Mutation = & $GitHubModule {
      Get-GitHubRequestClassification -Uri 'https://api.github.com/graphql' -Method Post -Body @{ query = 'mutation CreateCommitOnBranch { createCommitOnBranch { commit { oid } } }' }
    }
    $Mutation.Resource | Should -BeExactly 'graphql'
    $Mutation.IsMutation | Should -BeTrue
    $Mutation.Lane | Should -BeExactly 'mutation'

    $Search = & $GitHubModule {
      Get-GitHubRequestClassification -Uri 'https://api.github.com/search/issues?q=test' -Method Get -Body $null
    }
    $Search.Resource | Should -BeExactly 'search'
    $Search.IsMutation | Should -BeFalse
  }

  It 'distinguishes ordinary permission 403 from secondary rate-limit 403 and GraphQL HTTP 200 RATE_LIMITED' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $HttpModPath = Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1'
    Import-Module -Name $HttpModPath -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    # Ordinary permission 403 must NOT classify as rate-limited.
    $PermResp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
    try {
      $PermResp.ReasonPhrase = 'Forbidden'
      $PermResp.Headers.Add('x-ratelimit-remaining', '4999')
      $PermErr = [System.Management.Automation.ErrorRecord]::new(
        [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $PermResp),
        'GitHubPerm',
        [System.Management.Automation.ErrorCategory]::PermissionDenied,
        $null
      )
      $PermErr.ErrorDetails = '{"message":"Resource not accessible by integration"}'
      $PermEx = & $GitHubModule { ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/repos/a/b/pulls' -Method Post } $PermErr
      $PermEx.Data['GitHubError'].IsRateLimited | Should -BeFalse
      $PermEx.Data['GitHubError'].IsPermissionDenied | Should -BeTrue
      Test-NetworkRateLimitException -ErrorObject $PermEx | Should -BeFalse
    } finally {
      $PermResp.Dispose()
    }

    # Secondary 403 with Retry-After: 300 classifies as secondary rate-limited NetworkRateLimitException.
    $SecResp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
    try {
      $SecResp.ReasonPhrase = 'Forbidden'
      $SecResp.Headers.Add('retry-after', '300')
      $SecErr = [System.Management.Automation.ErrorRecord]::new(
        [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $SecResp),
        'GitHubSec',
        [System.Management.Automation.ErrorCategory]::LimitsExceeded,
        $null
      )
      $SecErr.ErrorDetails = '{"message":"You have exceeded a secondary rate limit.","documentation_url":"https://docs.github.com/graphql/overview/rate-limits-and-node-limits-for-the-graphql-api#secondary-rate-limits"}'
      $SecEx = & $GitHubModule { ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/graphql' -Method Post } $SecErr
      $SecEx | Should -BeOfType [Dumplings.Networking.NetworkRateLimitException]
      $SecEx | Should -BeOfType [System.InvalidOperationException]
      $SecEx.Data['GitHubError'].IsSecondaryRateLimit | Should -BeTrue
      $SecEx.Data['GitHubError'].CooldownSeconds | Should -Be 300.0
      Test-NetworkRateLimitException -ErrorObject $SecEx | Should -BeTrue
    } finally {
      $SecResp.Dispose()
    }

    # GraphQL HTTP 200 with RATE_LIMITED error type throws NetworkRateLimitException.
    $GqlResp = [pscustomobject]@{
      data   = $null
      errors = @([pscustomobject]@{ type = 'RATE_LIMITED'; message = 'API rate limit already exceeded for user ID 1.' })
    }
    $Caught = $null
    try {
      & $GitHubModule { Write-GitHubApiResponse -InputObject $args[0] -Uri 'https://api.github.com/graphql' } $GqlResp
    } catch {
      $Caught = $_
    }
    $Caught | Should -Not -BeNullOrEmpty
    $Caught.Exception | Should -BeOfType [Dumplings.Networking.NetworkRateLimitException]
    Test-NetworkRateLimitException -ErrorObject $Caught | Should -BeTrue
  }

  It 'publishes full 300s global cooldown on secondary 403, fails fast on reads, and waits out 300s on mutations within 360s cap' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $HttpModPath = Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1'
    Import-Module -Name $HttpModPath -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    $State = [pscustomobject]@{ NowMs = 1000L; UtcNow = [datetimeoffset]::UtcNow; WaitsMs = [Collections.Generic.List[long]]::new() }
    $FakeClock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $State.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $State.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{
        param($Delay, $Token)
        $Ms = [long][Math]::Ceiling($Delay.TotalMilliseconds)
        $State.WaitsMs.Add($Ms)
        $State.NowMs += $Ms
        $State.UtcNow = $State.UtcNow.AddMilliseconds($Ms)
      }.GetNewClosure()
    )
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($FakeClock, 50)
    $Calls = [Collections.Generic.List[string]]::new()

    & $GitHubModule {
      param($Lim, $CallLog)
      $Script:GitHubLimiterOverride = $Lim
      $Script:GitHubTransportCommandOverride = {
        param([uri]$Uri, [string]$Method = 'Get', $Body, $Headers, $Token, $Authentication, $ContentType, $MaximumRetryCount, $OutBuffer)
        $CallLog.Add("$Method $($Uri.AbsolutePath)")
        if ($CallLog.Count -eq 1) {
          $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
          $Resp.ReasonPhrase = 'Forbidden'
          $Resp.Headers.Add('retry-after', '300')
          $Ex = [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $Resp)
          $Err = [System.Management.Automation.ErrorRecord]::new($Ex, 'SecLimit', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
          $Err.ErrorDetails = '{"message":"You have exceeded a secondary rate limit."}'
          throw $Err
        }
        return [pscustomobject]@{ ok = $true }
      }.GetNewClosure()
    } $Limiter $Calls

    try {
      # 1. Mutation hits secondary 403 (300s): does NOT auto-replay, publishes full 300s global cooldown.
      { Invoke-GitHubApi -Uri 'https://api.github.com/graphql' -Method Post -Token 'tok-1' -Body @{ query = 'mutation X { x }' } } |
        Should -Throw '*secondary rate limit*'
      $Calls.Count | Should -Be 1

      # 2. Subsequent read sees 300s > 60s read cap and fails fast without hitting transport.
      { Invoke-GitHubApi -Uri 'https://api.github.com/user' -Method Get -Token 'tok-1' } |
        Should -Throw '*exceeds configured wait limit*'
      $Calls.Count | Should -Be 1

      # 3. Subsequent mutation sees 300s <= 360s mutation cap, waits out cooldown on fake clock, and succeeds!
      $MutResult = Invoke-GitHubApi -Uri 'https://api.github.com/graphql' -Method Post -Token 'tok-1' -Body @{ query = 'mutation Y { y }' }
      $MutResult.ok | Should -BeTrue
      $Calls.Count | Should -Be 2
      $State.WaitsMs | Should -Contain 300000
    } finally {
      & $GitHubModule {
        $Script:GitHubLimiterOverride = $null
        $Script:GitHubTransportCommandOverride = $null
      }
    }
  }

  It 'classifies multi-operation GraphQL documents with mutations conservatively and never replays them' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    Import-Module -Name (Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    $MultiOpBody = @{
      query         = 'query Read { viewer { id } } mutation Write { x }'
      operationName = 'Write'
    }
    $Cls = & $GitHubModule { Get-GitHubRequestClassification -Uri 'https://api.github.com/graphql' -Method Post -Body $args[0] } $MultiOpBody
    $Cls.IsMutation | Should -BeTrue

    $Calls = [Collections.Generic.List[string]]::new()
    & $GitHubModule {
      param($CallLog)
      $Script:GitHubTransportCommandOverride = {
        param([uri]$Uri, [string]$Method = 'Get', $Body, $Headers, $Token, $Authentication, $ContentType, $MaximumRetryCount, $OutBuffer)
        $CallLog.Add("$Method $($Uri.AbsolutePath)")
        throw [TimeoutException]::new('Simulated network timeout after commit')
      }.GetNewClosure()
    } $Calls
    try {
      { Invoke-GitHubApi -Uri 'https://api.github.com/graphql' -Method Post -Token 'tok-multi' -Body $MultiOpBody } | Should -Throw '*Simulated network timeout*'
      $Calls.Count | Should -Be 1
    } finally {
      & $GitHubModule { $Script:GitHubTransportCommandOverride = $null }
    }
  }

  It 'honors x-ratelimit-reset on secondary 403 with remaining=0, enforces cumulative retry budget, and preserves original error on completion failure' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    Import-Module -Name (Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    # 1. Secondary 403 with remaining=0, 600s reset, and shorter Retry-After: 10 honors the later 600s reset deadline.
    $ResetEpoch = [string][datetimeoffset]::UtcNow.AddSeconds(600).ToUnixTimeSeconds()
    $Resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
    try {
      $Resp.ReasonPhrase = 'Forbidden'
      $Resp.Headers.Add('retry-after', '10')
      $Resp.Headers.Add('x-ratelimit-remaining', '0')
      $Resp.Headers.Add('x-ratelimit-reset', $ResetEpoch)
      $Err = [System.Management.Automation.ErrorRecord]::new(
        [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $Resp),
        'SecReset', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null
      )
      $Err.ErrorDetails = '{"message":"You have exceeded a secondary rate limit."}'
      $Ex = & $GitHubModule { ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/user' -Method Get } $Err
      $Ex.Data['GitHubError'].CooldownSeconds | Should -BeGreaterOrEqual 595
    } finally {
      $Resp.Dispose()
    }

    # Scalar header value works cleanly in Get-GitHubHeaderFirstValue.
    & $GitHubModule { Get-GitHubHeaderFirstValue -Headers @{ 'Retry-After' = '42' } -Name 'retry-after' } | Should -BeExactly '42'

    # 2. Cumulative budget across initial shared cooldown + retry never exceeds MaximumTotalRetryDelaySeconds (120s).
    $State = [pscustomobject]@{ NowMs = 1000L; UtcNow = [datetimeoffset]::UtcNow; WaitsMs = [Collections.Generic.List[long]]::new() }
    $FakeClock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $State.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $State.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{
        param($Delay, $Token)
        $Ms = [long][Math]::Ceiling($Delay.TotalMilliseconds)
        $State.WaitsMs.Add($Ms)
        $State.NowMs += $Ms
        $State.UtcNow = $State.UtcNow.AddMilliseconds($Ms)
      }.GetNewClosure()
    )
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($FakeClock, 50)
    $TokFp = & $GitHubModule {
      $s = [securestring]::new()
      foreach ($c in 'tok-cum'.GetEnumerator()) { $s.AppendChar($c) }
      $s.MakeReadOnly()
      Get-GitHubTokenFingerprint -Token $s
    }
    $Limiter.ReportCooldown(@("github:cred:${TokFp}:global"), 60.0)

    $AttemptCount = [ref]0
    & $GitHubModule {
      param($Lim, $Counter)
      $Script:GitHubLimiterOverride = $Lim
      $Script:GitHubTransportCommandOverride = {
        param([uri]$Uri, [string]$Method = 'Get', $Body, $Headers, $Token, $Authentication, $ContentType, $MaximumRetryCount, $OutBuffer)
        $Counter.Value++
        $R = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
        $R.ReasonPhrase = 'Too Many Requests'
        $R.Headers.Add('retry-after', '60')
        $E = [System.Management.Automation.ErrorRecord]::new([Microsoft.PowerShell.Commands.HttpResponseException]::new('429', $R), 'RL', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
        $E.ErrorDetails = '{"message":"You have exceeded a secondary rate limit."}'
        throw $E
      }.GetNewClosure()
    } $Limiter $AttemptCount

    try {
      { Invoke-GitHubApi -Uri 'https://api.github.com/user' -Method Get -Token 'tok-cum' } | Should -Throw '*secondary rate limit*'
      $TotalWaitedMs = ($State.WaitsMs | Measure-Object -Sum).Sum
      $TotalWaitedMs | Should -BeLessOrEqual 120000
    } finally {
      & $GitHubModule {
        $Script:GitHubLimiterOverride = $null
        $Script:GitHubTransportCommandOverride = $null
      }
    }

    # 3. Completion failure during a retryable GET 429 is invoked once, stops retrying immediately, and preserves NetworkRateLimitException.
    $CompleteCalls = [ref]0
    $GetCalls = [ref]0
    Mock Complete-NetworkRateLimitLease -ModuleName Network.GitHub {
      $CompleteCalls.Value++
      throw [InvalidOperationException]::new('Simulated coordinator broker disconnect')
    }
    & $GitHubModule {
      param($Lim, $Counter)
      $Script:GitHubLimiterOverride = $Lim
      $Script:GitHubTransportCommandOverride = {
        param([uri]$Uri, [string]$Method = 'Get', $Body, $Headers, $Token, $Authentication, $ContentType, $MaximumRetryCount, $OutBuffer)
        $Counter.Value++
        $R = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
        $R.ReasonPhrase = 'Too Many Requests'
        $R.Headers.Add('retry-after', '30')
        $E = [System.Management.Automation.ErrorRecord]::new([Microsoft.PowerShell.Commands.HttpResponseException]::new('429', $R), 'RL', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
        $E.ErrorDetails = '{"message":"API rate limit exceeded"}'
        throw $E
      }.GetNewClosure()
    } $Limiter $GetCalls
    try {
      $Caught = $null
      try {
        Invoke-GitHubApi -Uri 'https://api.github.com/user' -Method Get -Token 'tok-comp-fail'
      } catch {
        $Caught = $_
      }
      $Caught | Should -Not -BeNullOrEmpty
      Test-NetworkRateLimitException -ErrorObject $Caught | Should -BeTrue
      $Caught.Exception.Message | Should -BeLike '*HTTP 429*'
      $CompleteCalls.Value | Should -Be 1
      $GetCalls.Value | Should -Be 1
    } finally {
      & $GitHubModule {
        $Script:GitHubLimiterOverride = $null
        $Script:GitHubTransportCommandOverride = $null
      }
    }
  }

  It 'publishes code_search cooldown to the rejecting request bucket and waits before retrying' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    Import-Module -Name (Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    # /search/code primary limit with x-ratelimit-resource: code_search publishes cooldown to the request's own bucket and waits!
    $CodeSearchState = [pscustomobject]@{ NowMs = 1000L; UtcNow = [datetimeoffset]::UtcNow; WaitsMs = [Collections.Generic.List[long]]::new() }
    $CodeSearchClock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $CodeSearchState.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $CodeSearchState.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{
        param($Delay, $Token)
        $Ms = [long][Math]::Ceiling($Delay.TotalMilliseconds)
        $CodeSearchState.WaitsMs.Add($Ms)
        $CodeSearchState.NowMs += $Ms
        $CodeSearchState.UtcNow = $CodeSearchState.UtcNow.AddMilliseconds($Ms)
      }.GetNewClosure()
    )
    $CodeSearchLimiter = [Dumplings.Networking.NetworkRateLimiter]::new($CodeSearchClock, 50)
    $CodeSearchAttempts = [ref]0
    & $GitHubModule {
      param($Lim, $Counter)
      $Script:GitHubLimiterOverride = $Lim
      $Script:GitHubTransportCommandOverride = {
        param([uri]$Uri, [string]$Method = 'Get', $Body, $Headers, $Token, $Authentication, $ContentType, $MaximumRetryCount, $OutBuffer)
        $Counter.Value++
        if ($Counter.Value -eq 1) {
          $ResetAt = [string][datetimeoffset]::UtcNow.AddSeconds(30).ToUnixTimeSeconds()
          $R = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)
          $R.ReasonPhrase = 'Too Many Requests'
          $R.Headers.Add('x-ratelimit-remaining', '0')
          $R.Headers.Add('x-ratelimit-reset', $ResetAt)
          $R.Headers.Add('x-ratelimit-resource', 'code_search')
          $E = [System.Management.Automation.ErrorRecord]::new([Microsoft.PowerShell.Commands.HttpResponseException]::new('429', $R), 'RL', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
          $E.ErrorDetails = '{"message":"API rate limit exceeded"}'
          throw $E
        }
        return [pscustomobject]@{ total_count = 1; items = @() }
      }.GetNewClosure()
    } $CodeSearchLimiter $CodeSearchAttempts
    try {
      $CsRes = Invoke-GitHubApi -Uri 'https://api.github.com/search/code?q=foo' -Method Get -Token 'tok-code-search'
      $CsRes.total_count | Should -Be 1
      $CodeSearchAttempts.Value | Should -Be 2
      $CodeSearchState.WaitsMs.Count | Should -BeGreaterOrEqual 1
      $CodeSearchState.WaitsMs[0] | Should -BeGreaterOrEqual 28000
      $CodeSearchState.WaitsMs[0] | Should -BeLessOrEqual 32000
    } finally {
      & $GitHubModule {
        $Script:GitHubLimiterOverride = $null
        $Script:GitHubTransportCommandOverride = $null
      }
    }
  }

  It 'validates GraphQL HTTP 200 errors, enumerates top-level arrays, forwards response variables, observes SkipHttpErrorCheck 429, and paces piped POST bodies against a real loopback HTTP server' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    Import-Module -Name (Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    # Pick an ephemeral localhost port.
    $Tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $Tcp.Start()
    $Port = ([System.Net.IPEndPoint]$Tcp.LocalEndpoint).Port
    $Tcp.Stop()

    $Prefix = "http://127.0.0.1:${Port}/"
    $Listener = [System.Net.HttpListener]::new()
    $Listener.Prefixes.Add($Prefix)
    $Listener.Start()

    $ServerJob = Start-ThreadJob -ArgumentList $Listener -ScriptBlock {
      param([System.Net.HttpListener]$Http)
      while ($Http.IsListening) {
        try {
          $Ctx = $Http.GetContext()
        } catch {
          break
        }
        $Path = $Ctx.Request.Url.AbsolutePath
        $Resp = $Ctx.Response
        $Resp.ContentType = 'application/json'
        $BodyText = '{}'
        switch ($Path) {
          '/graphql' {
            $Reader = [IO.StreamReader]::new($Ctx.Request.InputStream)
            $ReqBody = $Reader.ReadToEnd()
            $Reader.Dispose()
            if ($ReqBody -match 'TriggerRateLimit') {
              $Resp.StatusCode = 200
              $Resp.AddHeader('Retry-After', '90')
              $BodyText = '{"errors":[{"type":"RATE_LIMITED","message":"GraphQL rate limit exceeded"}]}'
            } elseif ($ReqBody -match 'TriggerForbidden') {
              $Resp.StatusCode = 200
              $BodyText = '{"errors":[{"type":"FORBIDDEN","message":"Resource not accessible"}]}'
            } else {
              $Resp.StatusCode = 200
              $BodyText = '{"data":{"ok":true}}'
            }
          }
          '/array' {
            $Resp.StatusCode = 200
            $Resp.AddHeader('X-Test-Header', 'hello-loopback')
            $BodyText = '[{"id":1},{"id":2}]'
          }
          '/empty-array' {
            $Resp.StatusCode = 200
            $BodyText = '[]'
          }
          '/skip429' {
            $Resp.StatusCode = 429
            $Resp.AddHeader('Retry-After', '45')
            $BodyText = '{"message":"API rate limit exceeded"}'
          }
          '/pipe' {
            $Resp.StatusCode = 200
            $BodyText = '{"piped":true}'
          }
        }
        $Bytes = [Text.Encoding]::UTF8.GetBytes($BodyText)
        $Resp.ContentLength64 = $Bytes.Length
        $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
        $Resp.OutputStream.Close()
      }
    }

    $State = [pscustomobject]@{ NowMs = 1000L; UtcNow = [datetimeoffset]::UtcNow; WaitsMs = [Collections.Generic.List[long]]::new() }
    $FakeClock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $State.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $State.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{
        param($Delay, $Token)
        $Ms = [long][Math]::Ceiling($Delay.TotalMilliseconds)
        $State.WaitsMs.Add($Ms)
        $State.NowMs += $Ms
        $State.UtcNow = $State.UtcNow.AddMilliseconds($Ms)
      }.GetNewClosure()
    )
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($FakeClock, 50)
    & $GitHubModule { param($L) $Script:GitHubLimiterOverride = $L } $Limiter

    try {
      # 1. Public proxy enumerates 2-element JSON array into 2 downstream items AND populates caller variables!
      $RespHdrs = $null
      $StatusVar = $null
      $SessVar = $null
      $Items = @(Invoke-GitHubApi -Uri "${Prefix}array" -Token 'tok-loop-arr' -AllowNonGitHubUri -AllowUnencryptedAuthentication -ResponseHeadersVariable RespHdrs -StatusCodeVariable StatusVar -SessionVariable SessVar)
      $Items.Count | Should -Be 2
      $Items.id | Should -Be @(1, 2)
      $StatusVar | Should -Be 200
      $RespHdrs['X-Test-Header'] | Should -Contain 'hello-loopback'
      $SessVar | Should -BeOfType [Microsoft.PowerShell.Commands.WebRequestSession]

      # Empty JSON array returns 0 items (no spurious $null item).
      $EmptyItems = @(Invoke-GitHubApi -Uri "${Prefix}empty-array" -Token 'tok-loop-empty' -AllowNonGitHubUri -AllowUnencryptedAuthentication)
      $EmptyItems.Count | Should -Be 0

      # 2. Public proxy catches GraphQL HTTP 200 RATE_LIMITED and honors Retry-After: 90 header!
      $GqlCaught = $null
      try {
        Invoke-GitHubApi -Uri "${Prefix}graphql" -Method Post -Token 'tok-loop-gql' -AllowNonGitHubUri -AllowUnencryptedAuthentication -Body @{ query = 'mutation TriggerRateLimit { x }' }
      } catch {
        $GqlCaught = $_
      }
      $GqlCaught | Should -Not -BeNullOrEmpty
      Test-NetworkRateLimitException -ErrorObject $GqlCaught | Should -BeTrue
      $GqlCaught.Exception.Data['GitHubError'].CooldownSeconds | Should -Be 90.0

      # 3. Public proxy catches GraphQL HTTP 200 FORBIDDEN and marks IsPermissionDenied!
      $ForbCaught = $null
      try {
        Invoke-GitHubApi -Uri "${Prefix}graphql" -Method Post -Token 'tok-loop-forb' -AllowNonGitHubUri -AllowUnencryptedAuthentication -Body @{ query = 'mutation TriggerForbidden { x }' }
      } catch {
        $ForbCaught = $_
      }
      $ForbCaught | Should -Not -BeNullOrEmpty
      Test-NetworkPermissionDeniedException -ErrorObject $ForbCaught | Should -BeTrue

      # 4. -SkipHttpErrorCheck on 429 returns payload without throwing AND publishes 45s cooldown!
      $SkipStatus = $null
      $SkipRes = Invoke-GitHubApi -Uri "${Prefix}skip429" -Token 'tok-loop-skip' -AllowNonGitHubUri -AllowUnencryptedAuthentication -SkipHttpErrorCheck -StatusCodeVariable SkipStatus
      $SkipStatus | Should -Be 429
      $SkipRes.message | Should -BeExactly 'API rate limit exceeded'
      $SkipFp = & $GitHubModule {
        $s = [securestring]::new(); foreach ($c in 'tok-loop-skip'.GetEnumerator()) { $s.AppendChar($c) }; $s.MakeReadOnly()
        Get-GitHubTokenFingerprint -Token $s
      }
      $Limiter.GetBucketSnapshot("github:cred:${SkipFp}:resource:core").CooldownRemainingMs | Should -Be 45000

      # 5. Piped POST bodies acquire separate leases and enforce 1.5s mutation spacing between items!
      $State.WaitsMs.Clear()
      $PipeOut = @(@(@{ a = 1 }, @{ a = 2 }) | Invoke-GitHubApi -Uri "${Prefix}pipe" -Method Post -Token 'tok-loop-pipe' -AllowNonGitHubUri -AllowUnencryptedAuthentication)
      $PipeOut.Count | Should -Be 2
      $State.WaitsMs | Should -Contain 1500
    } finally {
      & $GitHubModule { $Script:GitHubLimiterOverride = $null }
      try { $Listener.Stop(); $Listener.Close() } catch {}
      $null = $ServerJob | Wait-Job -Timeout 5
      $ServerJob | Remove-Job -Force
    }
  }

  It 'rejects -FollowRelLink without -AllowNonGitHubUri and validates production same-origin redirect predicate' {
    $Parameters = [ordered]@{
      Uri           = [uri]'https://api.github.com/repos/a/b/releases'
      Token         = 'test-token'
      FollowRelLink = $true
    }
    { & $GitHubModule { Initialize-GitHubApiRequest -BoundParameters $args[0] } $Parameters } |
      Should -Throw '*FollowRelLink*'

    & $GitHubModule { Test-GitHubSameOriginRedirectTarget -CurrentUri 'https://api.github.com/repos/1History/1History/releases/latest' -TargetUri 'https://api.github.com/repositories/450810712/releases/latest' } | Should -BeTrue
    & $GitHubModule { Test-GitHubSameOriginRedirectTarget -CurrentUri 'https://api.github.com/repos/a/b/tarball' -TargetUri 'https://codeload.github.com/a/b/tar.gz/main' } | Should -BeFalse
    & $GitHubModule { Test-GitHubSameOriginRedirectTarget -CurrentUri 'https://api.github.com/repos/a/b' -TargetUri 'https://uploads.github.com/repos/a/b' } | Should -BeFalse
    & $GitHubModule { Test-GitHubSameOriginRedirectTarget -CurrentUri 'https://api.github.com/repos/a/b' -TargetUri 'http://api.github.com/repositories/1' } | Should -BeFalse
    & $GitHubModule { Test-GitHubSameOriginRedirectTarget -CurrentUri 'https://api.github.com/repos/a/b' -TargetUri 'https://user@api.github.com/repositories/1' } | Should -BeFalse
  }

  It 'isolates anonymous IP rate limits (including with Retry-After and core limit 60) from credential cooldown buckets while preserving authenticated limits' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    Import-Module -Name (Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    # 1. Anonymous IP 403 WITH Retry-After must NOT classify as secondary or poison global/core credential buckets!
    $AnonResp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
    try {
      $AnonResp.ReasonPhrase = 'rate limit exceeded'
      $AnonResp.Headers.Add('x-ratelimit-limit', '60')
      $AnonResp.Headers.Add('x-ratelimit-remaining', '0')
      $AnonResp.Headers.Add('x-ratelimit-reset', [string][datetimeoffset]::UtcNow.AddSeconds(262).ToUnixTimeSeconds())
      $AnonResp.Headers.Add('retry-after', '120')
      $AnonErr = [System.Management.Automation.ErrorRecord]::new(
        [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $AnonResp),
        'AnonIpLimit', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null
      )
      $AnonErr.ErrorDetails = '{"message":"API rate limit exceeded for 20.171.23.176. (But here''s the good news: Authenticated requests get a higher rate limit. Check out the documentation for more details.)"}'
      $AnonEx = & $GitHubModule { ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri 'https://api.github.com/repos/1History/1History/releases/latest' -Method Get } $AnonErr
      $AnonEx.Data['GitHubError'].IsUnauthenticatedRateLimit | Should -BeTrue
      $AnonEx.Data['GitHubError'].IsSecondaryRateLimit | Should -BeFalse
      $AnonEx.Data['GitHubError'].RateLimitLimit | Should -Be 60
    } finally {
      $AnonResp.Dispose()
    }

    # 2. Authenticated search (limit 30) and code_search (limit 10) must NOT be misclassified as unauthenticated!
    foreach ($AuthCase in @(
        @{ Path = '/search/issues?q=foo'; Resource = 'search'; Limit = '30' }
        @{ Path = '/search/code?q=foo'; Resource = 'code_search'; Limit = '10' }
      )) {
      $SearchResp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
      try {
        $SearchResp.ReasonPhrase = 'rate limit exceeded'
        $SearchResp.Headers.Add('x-ratelimit-limit', $AuthCase.Limit)
        $SearchResp.Headers.Add('x-ratelimit-remaining', '0')
        $SearchResp.Headers.Add('x-ratelimit-resource', $AuthCase.Resource)
        $SearchResp.Headers.Add('x-ratelimit-reset', [string][datetimeoffset]::UtcNow.AddSeconds(30).ToUnixTimeSeconds())
        $SearchErr = [System.Management.Automation.ErrorRecord]::new(
          [Microsoft.PowerShell.Commands.HttpResponseException]::new('Forbidden', $SearchResp),
          'SearchLimit', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null
        )
        $SearchErr.ErrorDetails = '{"message":"API rate limit exceeded for user ID 12345."}'
        $SearchEx = & $GitHubModule { ConvertTo-GitHubApiException -ErrorRecord $args[0] -Uri ("https://api.github.com" + $args[1]) -Method Get } $SearchErr $AuthCase.Path
        $SearchEx.Data['GitHubError'].IsUnauthenticatedRateLimit | Should -BeFalse -Because $AuthCase.Resource
      } finally {
        $SearchResp.Dispose()
      }
    }

    # 3. End-to-end: anonymous IP 403 via Invoke-GitHubApi does NOT poison credential bucket and does NOT retry-loop!
    $ClockNow = [pscustomobject]@{ NowMs = 1000L; UtcNow = [datetimeoffset]::UtcNow }
    $FakeClock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $ClockNow.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $ClockNow.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{ param($d, $t) $ClockNow.NowMs += [long]$d.TotalMilliseconds }.GetNewClosure()
    )
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($FakeClock, 50)
    $CallCount = [ref]0
    & $GitHubModule {
      param($Lim, $Counter)
      $Script:GitHubLimiterOverride = $Lim
      $Script:GitHubTransportCommandOverride = {
        param([uri]$Uri, [string]$Method = 'Get', $Body, $Headers, $Token, $Authentication, $ContentType, $MaximumRetryCount, $OutBuffer)
        $Counter.Value++
        if ($Counter.Value -eq 1) {
          $R = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Forbidden)
          $R.ReasonPhrase = 'rate limit exceeded'
          $R.Headers.Add('x-ratelimit-limit', '60')
          $R.Headers.Add('x-ratelimit-remaining', '0')
          $R.Headers.Add('x-ratelimit-reset', [string][datetimeoffset]::UtcNow.AddSeconds(262).ToUnixTimeSeconds())
          $E = [System.Management.Automation.ErrorRecord]::new([Microsoft.PowerShell.Commands.HttpResponseException]::new('403', $R), 'Anon', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
          $E.ErrorDetails = '{"message":"API rate limit exceeded for 20.171.23.176. (But here''s the good news: Authenticated requests get a higher rate limit. Check out the documentation for more details.)"}'
          throw $E
        }
        return [pscustomobject]@{ ok = $true }
      }.GetNewClosure()
    } $Limiter $CallCount
    try {
      { Invoke-GitHubApi -Uri 'https://api.github.com/repos/1History/1History/releases/latest' -Token 'tok-anon-iso' } |
        Should -Throw '*API rate limit exceeded for 20.171.23.176*'
      $CallCount.Value | Should -Be 1 -Because 'Unauthenticated IP limit must not loop-retry on credential bucket'
      $TokFp = & $GitHubModule {
        $s = [securestring]::new(); foreach ($c in 'tok-anon-iso'.GetEnumerator()) { $s.AppendChar($c) }; $s.MakeReadOnly()
        Get-GitHubTokenFingerprint -Token $s
      }
      $Limiter.GetBucketSnapshot("github:cred:${TokFp}:resource:core").CooldownRemainingMs | Should -Be 0
      $Limiter.GetBucketSnapshot("github:cred:${TokFp}:global").CooldownRemainingMs | Should -Be 0
      (Invoke-GitHubApi -Uri 'https://api.github.com/repos/other/repo/releases/latest' -Token 'tok-anon-iso').ok | Should -BeTrue
    } finally {
      & $GitHubModule {
        $Script:GitHubLimiterOverride = $null
        $Script:GitHubTransportCommandOverride = $null
      }
    }
  }

  It 'preserves Bearer auth on strict same-origin redirects and strips credentials, WebSession, and cooldown poisoning on cross-origin redirects' {
    $PluginsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    Import-Module -Name (Join-Path $PluginsRoot 'Network.Http/Libraries/Networking/Http.psm1') -Force -ErrorAction Stop
    $null = Get-NetworkRateLimiter

    # Two distinct loopback ports simulate same-origin (PortA) vs cross-origin (PortB).
    $TcpA = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $TcpA.Start(); $PortA = ([System.Net.IPEndPoint]$TcpA.LocalEndpoint).Port; $TcpA.Stop()
    $TcpB = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $TcpB.Start(); $PortB = ([System.Net.IPEndPoint]$TcpB.LocalEndpoint).Port; $TcpB.Stop()

    $PrefixA = "http://127.0.0.1:${PortA}/"
    $PrefixB = "http://127.0.0.1:${PortB}/"
    $ListenerA = [System.Net.HttpListener]::new(); $ListenerA.Prefixes.Add($PrefixA); $ListenerA.Start()
    $ListenerB = [System.Net.HttpListener]::new(); $ListenerB.Prefixes.Add($PrefixB); $ListenerB.Start()

    $SeenA = [Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    $SeenB = [Collections.Concurrent.ConcurrentQueue[hashtable]]::new()
    $TransientCounter = [Collections.Concurrent.ConcurrentQueue[int]]::new()

    $JobA = Start-ThreadJob -ArgumentList $ListenerA, $PortA, $PortB, $SeenA, $TransientCounter -ScriptBlock {
      param([System.Net.HttpListener]$Http, [int]$PA, [int]$PB, $Log, $RetryQ)
      while ($Http.IsListening) {
        try { $Ctx = $Http.GetContext() } catch { break }
        $Path = $Ctx.Request.Url.AbsolutePath
        $Auth = $Ctx.Request.Headers['Authorization']
        $Method = $Ctx.Request.HttpMethod
        $Reader = [IO.StreamReader]::new($Ctx.Request.InputStream)
        $ReqBody = $Reader.ReadToEnd()
        $Reader.Dispose()
        $Log.Enqueue(@{ Path = $Path; Method = $Method; Auth = $Auth; Body = $ReqBody })
        $Resp = $Ctx.Response
        $Resp.ContentType = 'application/json'
        $BodyText = '{}'
        switch ($Path) {
          '/same-301' {
            $Resp.StatusCode = 301
            $Resp.AddHeader('Location', '/same-target')
            $BodyText = '{"moved":true}'
          }
          '/same-307-post' {
            $Resp.StatusCode = 307
            $Resp.AddHeader('Location', "http://127.0.0.1:${PA}/same-post-target")
            $BodyText = '{"moved":true}'
          }
          '/same-303-post' {
            $Resp.StatusCode = 303
            $Resp.AddHeader('Location', '/same-target')
            $BodyText = '{"seeOther":true}'
          }
          '/same-target' {
            $Resp.StatusCode = 200
            $Resp.AddHeader('X-Final-Hop', 'same-ok')
            $BodyText = "{`"authPresent`":$(if ($Auth) { 'true' } else { 'false' }),`"method`":`"$Method`"}"
          }
          '/same-post-target' {
            $Resp.StatusCode = 200
            $BodyText = "{`"authPresent`":$(if ($Auth) { 'true' } else { 'false' }),`"method`":`"$Method`",`"echo`":$(if ($ReqBody) { $ReqBody } else { 'null' })}"
          }
          '/same-301-to-429' {
            $Resp.StatusCode = 301
            $Resp.AddHeader('Location', '/same-429-sec')
            $BodyText = '{"moved":true}'
          }
          '/same-429-sec' {
            $Resp.StatusCode = 403
            $Resp.AddHeader('Retry-After', '45')
            $BodyText = '{"message":"You have exceeded a secondary rate limit."}'
          }
          '/same-301-skip-429' {
            $Resp.StatusCode = 301
            $Resp.AddHeader('Location', '/same-raw-429')
            $BodyText = '{"moved":true}'
          }
          '/same-raw-429' {
            $Resp.StatusCode = 429
            $Resp.AddHeader('Retry-After', '35')
            $BodyText = '{"message":"API rate limit exceeded"}'
          }
          '/same-301-transient' {
            $Resp.StatusCode = 301
            $Resp.AddHeader('Location', '/same-flaky')
            $BodyText = '{"moved":true}'
          }
          '/same-flaky' {
            $RetryQ.Enqueue(1)
            if ($RetryQ.Count -eq 1) {
              $Resp.StatusCode = 503
              $BodyText = '{"message":"Service Unavailable"}'
            } else {
              $Resp.StatusCode = 200
              $BodyText = "{`"authPresent`":$(if ($Auth) { 'true' } else { 'false' }),`"recovered`":true}"
            }
          }
          '/cross-302-ok' {
            $Resp.StatusCode = 302
            $Resp.AddHeader('Location', "http://127.0.0.1:${PB}/cdn-ok")
            $BodyText = '{"moved":true}'
          }
          '/cross-302-429' {
            $Resp.StatusCode = 302
            $Resp.AddHeader('Location', "http://127.0.0.1:${PB}/cdn-429")
            $BodyText = '{"moved":true}'
          }
          '/cross-302-403' {
            $Resp.StatusCode = 302
            $Resp.AddHeader('Location', "http://127.0.0.1:${PB}/cdn-403")
            $BodyText = '{"moved":true}'
          }
          '/cross-307-post' {
            $Resp.StatusCode = 307
            $Resp.AddHeader('Location', "http://127.0.0.1:${PB}/cdn-ok")
            $BodyText = '{"moved":true}'
          }
          '/cross-bounce' {
            $Resp.StatusCode = 302
            $Resp.AddHeader('Location', "http://127.0.0.1:${PB}/bounce-back")
            $BodyText = '{"moved":true}'
          }
          '/loop-a' {
            $Resp.StatusCode = 301
            $Resp.AddHeader('Location', '/loop-b')
            $BodyText = '{"loop":true}'
          }
          '/loop-b' {
            $Resp.StatusCode = 301
            $Resp.AddHeader('Location', '/loop-a')
            $BodyText = '{"loop":true}'
          }
        }
        $Bytes = [Text.Encoding]::UTF8.GetBytes($BodyText)
        $Resp.ContentLength64 = $Bytes.Length
        $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
        $Resp.OutputStream.Close()
      }
    }

    $JobB = Start-ThreadJob -ArgumentList $ListenerB, $PortA, $SeenB -ScriptBlock {
      param([System.Net.HttpListener]$Http, [int]$PA, $Log)
      while ($Http.IsListening) {
        try { $Ctx = $Http.GetContext() } catch { break }
        $Path = $Ctx.Request.Url.AbsolutePath
        $Auth = $Ctx.Request.Headers['Authorization']
        $Log.Enqueue(@{ Path = $Path; Method = $Ctx.Request.HttpMethod; Auth = $Auth })
        $Resp = $Ctx.Response
        $Resp.ContentType = 'application/json'
        $BodyText = '{}'
        switch ($Path) {
          '/cdn-ok' {
            $Resp.StatusCode = 200
            $BodyText = "{`"authPresent`":$(if ($Auth) { 'true' } else { 'false' })}"
          }
          '/cdn-429' {
            $Resp.StatusCode = 429
            $Resp.AddHeader('Retry-After', '180')
            $BodyText = '{"message":"Too Many Requests from CDN"}'
          }
          '/cdn-403' {
            $Resp.StatusCode = 403
            $Resp.AddHeader('Retry-After', '180')
            $BodyText = '{"message":"API rate limit exceeded"}'
          }
          '/bounce-back' {
            $Resp.StatusCode = 302
            $Resp.AddHeader('Location', "http://127.0.0.1:${PA}/same-target")
            $BodyText = '{"bounce":true}'
          }
        }
        $Bytes = [Text.Encoding]::UTF8.GetBytes($BodyText)
        $Resp.ContentLength64 = $Bytes.Length
        $Resp.OutputStream.Write($Bytes, 0, $Bytes.Length)
        $Resp.OutputStream.Close()
      }
    }

    $ClockState = [pscustomobject]@{ NowMs = 1000L; UtcNow = [datetimeoffset]::UtcNow }
    $FakeClock = [Dumplings.Networking.DelegateNetworkClock]::new(
      [Func[long]]{ $ClockState.NowMs }.GetNewClosure(),
      [Func[datetimeoffset]]{ $ClockState.UtcNow }.GetNewClosure(),
      [Action[timespan, Threading.CancellationToken]]{ param($d, $t) $ClockState.NowMs += [long][Math]::Ceiling($d.TotalMilliseconds) }.GetNewClosure()
    )
    $Limiter = [Dumplings.Networking.NetworkRateLimiter]::new($FakeClock, 50)
    $PortAVal = $PortA
    & $GitHubModule {
      param($Lim, $AllowedPort)
      $Script:GitHubLimiterOverride = $Lim
      $Script:GitHubSameOriginRedirectValidatorOverride = {
        param([uri]$Cur, [uri]$Tgt)
        $Tgt.IsAbsoluteUri -and $Tgt.Scheme -ceq 'http' -and $Tgt.DnsSafeHost -ieq '127.0.0.1' -and $Tgt.Port -eq $AllowedPort -and $Cur.Port -eq $AllowedPort
      }.GetNewClosure()
    } $Limiter $PortAVal

    $OutFilePath = Join-Path $TestDrive 'redirect-out.json'
    try {
      # 1. Same-origin 301 preserves Bearer auth, returns final capture vars, and writes final body to -OutFile.
      $Hdrs = $null; $CodeVar = $null; $SessVar = $null
      $Res1 = Invoke-GitHubApi -Uri "${PrefixA}same-301" -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication -ResponseHeadersVariable Hdrs -StatusCodeVariable CodeVar -SessionVariable SessVar
      $Res1.authPresent | Should -BeTrue
      $CodeVar | Should -Be 200
      $Hdrs['X-Final-Hop'] | Should -Contain 'same-ok'
      $SessVar | Should -BeOfType [Microsoft.PowerShell.Commands.WebRequestSession]

      # 2. Same-origin 307 preserves POST + body + Bearer; 303 converts POST to GET + strips body + keeps Bearer.
      $Res307 = Invoke-GitHubApi -Uri "${PrefixA}same-307-post" -Method Post -Body @{ k = 'v' } -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication
      $Res307.authPresent | Should -BeTrue
      $Res307.method | Should -BeExactly 'POST'
      $Res307.echo.k | Should -BeExactly 'v'

      $Res303 = Invoke-GitHubApi -Uri "${PrefixA}same-303-post" -Method Post -Body @{ k = 'v' } -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication
      $Res303.authPresent | Should -BeTrue
      $Res303.method | Should -BeExactly 'GET'

      # 3. Same-origin 301 with -SkipHttpErrorCheck follows redirect and returns final 429 body + publishes cooldown.
      $SkipCode = $null
      $SkipBody = Invoke-GitHubApi -Uri "${PrefixA}same-301-skip-429" -Token 'tok-redir-skip' -AllowNonGitHubUri -AllowUnencryptedAuthentication -SkipHttpErrorCheck -StatusCodeVariable SkipCode
      $SkipCode | Should -Be 429
      $SkipBody.message | Should -BeExactly 'API rate limit exceeded'
      $SkipFp = & $GitHubModule { $s = [securestring]::new(); foreach ($c in 'tok-redir-skip'.GetEnumerator()) { $s.AppendChar($c) }; $s.MakeReadOnly(); Get-GitHubTokenFingerprint -Token $s }
      $Limiter.GetBucketSnapshot("github:cred:${SkipFp}:resource:core").CooldownRemainingMs | Should -Be 35000

      # 4. Same-origin 301 followed by authenticated secondary 403 preserves existing global cooldown.
      { Invoke-GitHubApi -Uri "${PrefixA}same-301-to-429" -Token 'tok-redir-sec' -AllowNonGitHubUri -AllowUnencryptedAuthentication -MaximumRetryCount 0 } |
        Should -Throw '*secondary rate limit*'
      $SecFp = & $GitHubModule { $s = [securestring]::new(); foreach ($c in 'tok-redir-sec'.GetEnumerator()) { $s.AppendChar($c) }; $s.MakeReadOnly(); Get-GitHubTokenFingerprint -Token $s }
      $Limiter.GetBucketSnapshot("github:cred:${SecFp}:global").CooldownRemainingMs | Should -Be 45000

      # 5. Same-origin 301 -> 503 transient failure retries cleanly from original URI with auth intact.
      $RecRes = Invoke-GitHubApi -Uri "${PrefixA}same-301-transient" -Token 'tok-redir-retry' -AllowNonGitHubUri -AllowUnencryptedAuthentication -RetryIntervalSec 1
      $RecRes.recovered | Should -BeTrue
      $RecRes.authPresent | Should -BeTrue

      # 6. Cross-origin redirect WITH caller WebSession strips Bearer completely (even though PowerShell wrote Authorization into WebSession)!
      $CallerSess = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
      $CrossOk = Invoke-GitHubApi -Uri "${PrefixA}cross-302-ok" -Token 'tok-redir-cross' -WebSession $CallerSess -AllowNonGitHubUri -AllowUnencryptedAuthentication -AllowInsecureRedirect
      $CrossOk.authPresent | Should -BeFalse

      # 7. Cross-origin redirect followed by bounce BACK to origin A stays unauthenticated!
      $BounceRes = Invoke-GitHubApi -Uri "${PrefixA}cross-bounce" -Token 'tok-redir-cross' -AllowNonGitHubUri -AllowUnencryptedAuthentication -AllowInsecureRedirect
      $BounceRes.authPresent | Should -BeFalse

      # 8. Cross-origin 429 (throwing AND -SkipHttpErrorCheck) and piped cross-origin 403 NEVER poison credential bucket!
      $CrossFp = & $GitHubModule { $s = [securestring]::new(); foreach ($c in 'tok-redir-cross'.GetEnumerator()) { $s.AppendChar($c) }; $s.MakeReadOnly(); Get-GitHubTokenFingerprint -Token $s }
      { Invoke-GitHubApi -Uri "${PrefixA}cross-302-429" -Token 'tok-redir-cross' -AllowNonGitHubUri -AllowUnencryptedAuthentication -AllowInsecureRedirect } |
        Should -Throw '*HTTP 429*'
      $Limiter.GetBucketSnapshot("github:cred:${CrossFp}:resource:core").CooldownRemainingMs | Should -Be 0
      $Limiter.GetBucketSnapshot("github:cred:${CrossFp}:global").CooldownRemainingMs | Should -Be 0

      $CrossSkipCode = $null
      $CrossSkip = Invoke-GitHubApi -Uri "${PrefixA}cross-302-429" -Token 'tok-redir-cross' -AllowNonGitHubUri -AllowUnencryptedAuthentication -AllowInsecureRedirect -SkipHttpErrorCheck -StatusCodeVariable CrossSkipCode
      $CrossSkipCode | Should -Be 429
      $CrossSkip.message | Should -BeExactly 'Too Many Requests from CDN'
      $Limiter.GetBucketSnapshot("github:cred:${CrossFp}:resource:core").CooldownRemainingMs | Should -Be 0

      { @(@{ x = 1 }) | Invoke-GitHubApi -Uri "${PrefixA}cross-302-403" -Method Post -Token 'tok-redir-cross' -AllowNonGitHubUri -AllowUnencryptedAuthentication -AllowInsecureRedirect } |
        Should -Throw '*HTTP 403*'
      $Limiter.GetBucketSnapshot("github:cred:${CrossFp}:resource:core").CooldownRemainingMs | Should -Be 0
      $Limiter.GetBucketSnapshot("github:cred:${CrossFp}:global").CooldownRemainingMs | Should -Be 0

      # 9. Cross-origin POST 307 with body is refused!
      { Invoke-GitHubApi -Uri "${PrefixA}cross-307-post" -Method Post -Body @{ secret = 1 } -Token 'tok-redir-cross' -AllowNonGitHubUri -AllowUnencryptedAuthentication -AllowInsecureRedirect } |
        Should -Throw '*Refusing to follow cross-origin*'

      # 10. -MaximumRedirection 0 does not follow redirects; -OutFile stages non-resume paths (including PS-relative paths and zero-budget exhaustion) without corrupting destination!
      { Invoke-GitHubApi -Uri "${PrefixA}same-301" -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication -MaximumRedirection 0 } |
        Should -Throw '*301*'
      Push-Location $TestDrive
      try {
        $null = Invoke-GitHubApi -Uri "${PrefixA}same-301" -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication -OutFile 'redirect-out.json'
        (Get-Content -LiteralPath $OutFilePath -Raw | ConvertFrom-Json).authPresent | Should -BeTrue
      } finally {
        Pop-Location
      }
      Set-Content -LiteralPath $OutFilePath -Value 'original-sentinel' -NoNewline
      { Invoke-GitHubApi -Uri "${PrefixA}loop-a" -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication -MaximumRedirection 2 -SkipHttpErrorCheck -OutFile $OutFilePath } |
        Should -Throw
      (Get-Content -LiteralPath $OutFilePath -Raw) | Should -BeExactly 'original-sentinel'
      { Invoke-GitHubApi -Uri "${PrefixA}same-301" -Token 'tok-redir-1' -AllowNonGitHubUri -AllowUnencryptedAuthentication -MaximumRedirection 0 -SkipHttpErrorCheck -OutFile $OutFilePath } |
        Should -Throw
      (Get-Content -LiteralPath $OutFilePath -Raw) | Should -BeExactly 'original-sentinel'

      # Confirm Port B NEVER received any Authorization header across all cross-origin requests!
      @($SeenB.ToArray() | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Auth) }).Count | Should -Be 0
    } finally {
      & $GitHubModule {
        $Script:GitHubLimiterOverride = $null
        $Script:GitHubSameOriginRedirectValidatorOverride = $null
      }
      try { $ListenerA.Stop(); $ListenerA.Close() } catch {}
      try { $ListenerB.Stop(); $ListenerB.Close() } catch {}
      $null = $JobA, $JobB | Wait-Job -Timeout 5
      $JobA, $JobB | Remove-Job -Force
    }
  }
}
