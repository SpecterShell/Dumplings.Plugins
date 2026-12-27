# SPDX-License-Identifier: Apache-2.0
# Matrix Client-Server API behavior: https://spec.matrix.org/latest/client-server-api/
# Matrix message hardening was independently implemented after reviewing:
# - https://github.com/NousResearch/hermes-agent
# - https://cgit.rory.gay/matrix/LibMatrix.git (AGPL-3.0-only; behavioral reference only)

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

# Force stop on error
$ErrorActionPreference = 'Stop'

function Get-MatrixApiException {
  [OutputType([System.InvalidOperationException])]
  param (
    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$ErrorCode,

    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Description
  )

  $Exception = [System.InvalidOperationException]::new("Matrix API error ${ErrorCode}: ${Description}")
  $Exception.Data['MatrixErrorCode'] = $ErrorCode
  $Exception.Data['MatrixDescription'] = $Description
  return $Exception
}

function Format-MatrixSanitizedText {
  [OutputType([string])]
  param (
    [AllowNull()][string]$Text,
    [AllowNull()][string]$Token,
    [int]$MaxLength = 240
  )

  if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
  $Clean = $Text
  if (-not [string]::IsNullOrEmpty($Token)) {
    $Clean = $Clean.Replace($Token, '<redacted>')
  }
  # Redact full Cookie / Set-Cookie and Authorization header lines BEFORE flattening line breaks.
  $Clean = $Clean -replace '(?im)((?:^|[\r\n])\s*(?:Set-)?Cookie\s*:\s*)[^\r\n]+', '$1<redacted>'
  $Clean = $Clean -replace '(?im)((?:^|[\r\n])\s*(?:Proxy-)?Authorization\s*:\s*)[^\r\n]+', '$1<redacted>'
  $Clean = $Clean -replace '[\r\n\t\p{Cc}]+', ' '
  $Clean = $Clean.Trim()
  # Also redact inline Cookie lists (multiple semicolon-separated pairs), Bearer/Basic auth, and quoted/unquoted JSON or KV credentials.
  $Clean = $Clean -replace '(?i)\b((?:Set-)?Cookie\s*:\s*)(?:[^\s=;,\{\}]+=[^;,\r\n\{\}]*(?:;\s*)?)+', '$1<redacted>'
  $Clean = $Clean -replace '(?i)\b((?:Proxy-)?Authorization\s*:\s*)(Bearer|Basic|Digest|Token)\s+[^\s,;''"]+', '$1$2 <redacted>'
  $Clean = $Clean -replace '(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+', '$1 <redacted>'
  $Clean = $Clean -replace '(?i)(["'']?\b(?:access_token|refresh_token|token|password|passwd|secret|apikey|api_key|sid|sessionid|auth)\b["'']?\s*[:=]\s*)(?:"(?:[^"\\]|\\.)*"|''(?:[^''\\]|\\.)*''|[^\s&;,\}\]]+)', '$1<redacted>'
  if ($Clean.Length -gt $MaxLength) {
    $Clean = $Clean.Substring(0, $MaxLength) + '...'
  }
  return $Clean
}

function Assert-MatrixEventIdResponse {
  param (
    [AllowNull()]$Response,
    [Parameter(Mandatory)][string]$Operation
  )

  if ($null -eq $Response -or $Response -is [string] -or -not $Response.PSObject.Properties['event_id'] -or
    $Response.event_id -isnot [string] -or [string]::IsNullOrWhiteSpace($Response.event_id)) {
    throw [System.InvalidOperationException]::new("Matrix ${Operation} response did not contain a valid event_id.")
  }
}

function Format-MatrixSafeErrorDescription {
  [OutputType([string])]
  param (
    [int]$StatusCode,
    [AllowNull()]$RawBody,
    [AllowNull()][string]$Token
  )

  # Prefer concise status-only diagnostics for unexpected non-JSON intermediary/proxy responses so arbitrary
  # HTML pages or echoed proxy headers/credentials can never leak into exceptions, tickets, or logs.
  $null = $RawBody
  $null = $Token
  if ($StatusCode -gt 0) {
    return "Unexpected non-JSON HTTP ${StatusCode} response from Matrix API"
  }
  return 'Unexpected non-JSON Matrix API response'
}

function Invoke-MatrixApi {
  <#
  .SYNOPSIS
    Invoke the Matrix Client-Server API with bounded idempotent retries.
  .PARAMETER EndPoint
    Matrix endpoint relative to the homeserver.
  .PARAMETER Method
    HTTP method.
  .PARAMETER Body
    JSON request body.
  .PARAMETER HomeServer
    Matrix homeserver URL.
  .PARAMETER Token
    Matrix client access token.
  .PARAMETER TransactionID
    Stable transaction ID. A GUID is generated once for PUT requests with a body.
  .PARAMETER AllowedErrorCode
    Matrix errors that should be returned to the caller instead of thrown.
  .PARAMETER ConnectionTimeoutSeconds
    Maximum time to establish the connection and receive response headers.
  .PARAMETER OperationTimeoutSeconds
    Maximum time without response progress.
  .PARAMETER MaximumRetryCount
    Maximum number of retries after the initial request.
  .PARAMETER RetryIntervalSec
    Default retry delay when Matrix does not provide retry_after_ms.
  .PARAMETER MaximumRetryDelaySeconds
    Maximum accepted delay for one retry.
  .PARAMETER MaximumTotalRetryDelaySeconds
    Maximum cumulative retry delay for one operation.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$EndPoint,

    [Parameter(Mandatory)]
    [Microsoft.PowerShell.Commands.WebRequestMethod]$Method,

    [Parameter(ValueFromPipeline)]
    [AllowNull()]
    [System.Collections.IDictionary]$Body,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:MT_BOT_TOKEN,

    [AllowNull()]
    [string]$TransactionID,

    [string[]]$AllowedErrorCode = @(),

    [ValidateRange(0, [int]::MaxValue)]
    [int]$ConnectionTimeoutSeconds = $Script:DumplingsPluginConfiguration.ConnectionTimeoutSeconds,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$OperationTimeoutSeconds = $Script:DumplingsPluginConfiguration.OperationTimeoutSeconds,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$MaximumRetryCount = $Script:DumplingsPluginConfiguration.MaximumRetryCount,

    [ValidateRange(1, [int]::MaxValue)]
    [int]$RetryIntervalSec = $Script:DumplingsPluginConfiguration.RetryIntervalSec,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$MaximumRetryDelaySeconds = $Script:DumplingsPluginConfiguration.MaximumRetryDelaySeconds,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$MaximumTotalRetryDelaySeconds = $Script:DumplingsPluginConfiguration.MaximumTotalRetryDelaySeconds,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    # Always honor the strictest applicable retry budget across transport config, explicit arguments, queue context, and Network.Http policies.
    if ($Script:DumplingsPluginConfiguration -and $null -ne $Script:DumplingsPluginConfiguration.MaximumRetryDelaySeconds) {
      $MaximumRetryDelaySeconds = [Math]::Min($MaximumRetryDelaySeconds, [int]$Script:DumplingsPluginConfiguration.MaximumRetryDelaySeconds)
    }
    if ($Script:DumplingsPluginConfiguration -and $null -ne $Script:DumplingsPluginConfiguration.MaximumTotalRetryDelaySeconds) {
      $MaximumTotalRetryDelaySeconds = [Math]::Min($MaximumTotalRetryDelaySeconds, [int]$Script:DumplingsPluginConfiguration.MaximumTotalRetryDelaySeconds)
    }
    if ($RateLimitContext) {
      $MaximumRetryDelaySeconds = [Math]::Min($MaximumRetryDelaySeconds, [int]$RateLimitContext.MaximumRetryDelaySeconds)
      $MaximumTotalRetryDelaySeconds = [Math]::Min($MaximumTotalRetryDelaySeconds, [int]$RateLimitContext.MaximumTotalRetryDelaySeconds)
    }
    $HasBody = $null -ne $Body
    $Uri = $HomeServer.TrimEnd('/') + '/' + $EndPoint.TrimStart('/')
    if ($Method -eq 'Put' -and $HasBody) {
      if ([string]::IsNullOrWhiteSpace($TransactionID)) { $TransactionID = [Guid]::NewGuid().ToString('N') }
      $Uri += '/' + [Uri]::EscapeDataString($TransactionID)
    }

    $Attempt = 0
    $TotalDelay = 0.0

    $ExplicitNetworkLimiter = if ($RateLimitContext -and $RateLimitContext.PSObject.Properties['NetworkLimiter']) { $RateLimitContext.NetworkLimiter } else { $null }
    $UseNetworkLimiter = ($null -ne (Get-Command -Name 'Request-NetworkRateLimitLease' -CommandType Function, Alias -ErrorAction Ignore)) -and
      ($null -ne $ExplicitNetworkLimiter -or $null -eq $RateLimitContext)

    $CancellationToken = if ($RateLimitContext -and $RateLimitContext.PSObject.Properties['CancellationToken'] -and $null -ne $RateLimitContext.CancellationToken) {
      $RateLimitContext.CancellationToken
    } else {
      [Threading.CancellationToken]::None
    }

    $Buckets = $null
    $CooldownBucketId = $null
    if ($UseNetworkLimiter) {
      $NormalizedServer = $HomeServer.TrimEnd('/')
      $Policies = if ($RateLimitContext -and $RateLimitContext.PSObject.Properties['NetworkPolicies'] -and $RateLimitContext.NetworkPolicies -is [Collections.IDictionary]) {
        $RateLimitContext.NetworkPolicies
      } else {
        @{}
      }
      $AccountPolicy = if ($Policies.Contains('matrix.account')) { $Policies['matrix.account'] } else { Get-NetworkHttpPolicy -Name 'matrix.account' }
      if ($null -ne $AccountPolicy.MaximumRetryDelaySeconds) {
        $MaximumRetryDelaySeconds = [Math]::Min($MaximumRetryDelaySeconds, [int]$AccountPolicy.MaximumRetryDelaySeconds)
      }
      if ($null -ne $AccountPolicy.MaximumTotalRetryDelaySeconds) {
        $MaximumTotalRetryDelaySeconds = [Math]::Min($MaximumTotalRetryDelaySeconds, [int]$AccountPolicy.MaximumTotalRetryDelaySeconds)
      }
      $AccountBucketId = Get-NetworkRateLimitBucketId -Scope 'matrix' -Component @($Token, $NormalizedServer) -Suffix 'account'
      $BucketList = [Collections.Generic.List[hashtable]]::new()
      $BucketList.Add(@{
          BucketId               = $AccountBucketId
          MaxConcurrency         = $AccountPolicy.MaxConcurrency
          MinimumIntervalSeconds = $AccountPolicy.MinimumIntervalSeconds
          SpacingMode            = $AccountPolicy.SpacingMode
          MaxRequestsPerWindow   = $AccountPolicy.MaxRequestsPerWindow
          WindowSeconds          = $AccountPolicy.WindowSeconds
        })
      $CooldownBucketId = $AccountBucketId

      if ($Method -ne 'Get' -and $EndPoint -match '/rooms/([^/]+)/') {
        $RoomKey = [Uri]::UnescapeDataString($Matches[1])
        $TargetPolicy = if ($Policies.Contains('matrix.target')) { $Policies['matrix.target'] } else { Get-NetworkHttpPolicy -Name 'matrix.target' }
        if ($null -ne $TargetPolicy.MaximumRetryDelaySeconds) {
          $MaximumRetryDelaySeconds = [Math]::Min($MaximumRetryDelaySeconds, [int]$TargetPolicy.MaximumRetryDelaySeconds)
        }
        if ($null -ne $TargetPolicy.MaximumTotalRetryDelaySeconds) {
          $MaximumTotalRetryDelaySeconds = [Math]::Min($MaximumTotalRetryDelaySeconds, [int]$TargetPolicy.MaximumTotalRetryDelaySeconds)
        }
        $TargetInterval = if ($RateLimitContext -and $RateLimitContext.PSObject.Properties['IntervalSeconds'] -and $null -ne $RateLimitContext.IntervalSeconds) {
          [Math]::Max([double]$RateLimitContext.IntervalSeconds, [double]$TargetPolicy.MinimumIntervalSeconds)
        } else {
          [double]$TargetPolicy.MinimumIntervalSeconds
        }
        $TargetBucketId = Get-NetworkRateLimitBucketId -Scope 'matrix' -Component @($Token, $NormalizedServer, $RoomKey) -Suffix 'target'
        $BucketList.Add(@{
            BucketId               = $TargetBucketId
            MaxConcurrency         = [Math]::Max(1, [int]$TargetPolicy.MaxConcurrency)
            MinimumIntervalSeconds = $TargetInterval
            SpacingMode            = $TargetPolicy.SpacingMode
            MaxRequestsPerWindow   = $TargetPolicy.MaxRequestsPerWindow
            WindowSeconds          = $TargetPolicy.WindowSeconds
          })
      }
      $Buckets = $BucketList.ToArray()
    }

    while ($true) {
      $Attempt++
      $StatusCode = 0
      $__MatrixRespHeaders = $null
      $Response = $null
      $TransportError = $null
      $Parameters = @{
        Uri                      = $Uri
        Method                   = $Method
        Headers                  = @{ Authorization = "Bearer ${Token}" }
        SkipHttpErrorCheck       = $true
        StatusCodeVariable       = 'StatusCode'
        ResponseHeadersVariable  = '__MatrixRespHeaders'
        MaximumRetryCount        = 0
        ConnectionTimeoutSeconds = $ConnectionTimeoutSeconds
        OperationTimeoutSeconds  = $OperationTimeoutSeconds
      }
      if ($HasBody) {
        $Parameters.Body = ConvertTo-Json -InputObject $Body -Compress -EscapeHandling EscapeNonAscii -Depth 20
        $Parameters.ContentType = 'application/json'
      }

      $Lease = $null
      try {
        try {
          if ($UseNetworkLimiter) {
            $Lease = Request-NetworkRateLimitLease `
              -Buckets $Buckets `
              -MaximumRetryDelaySeconds $MaximumRetryDelaySeconds `
              -MaximumTotalRetryDelaySeconds $MaximumTotalRetryDelaySeconds `
              -UsedCooldownSeconds $TotalDelay `
              -Limiter $ExplicitNetworkLimiter `
              -CancellationToken $CancellationToken
            $TotalDelay = [double]$Lease.TotalCooldownWaitedSec
          } elseif ($RateLimitContext -and $Method -ne 'Get') {
            $RateLimitContext.Wait()
          }
          try {
            $Response = Invoke-RestMethod @Parameters
          } finally {
            if (-not $UseNetworkLimiter -and $RateLimitContext -and $Method -ne 'Get') { $RateLimitContext.MarkAttemptCompleted() }
          }
        } catch [OperationCanceledException] {
          throw
        } catch {
          $TransportError = $_
        }

        if ($null -ne $TransportError) {
          if ($null -ne $Lease) { Complete-NetworkRateLimitLease -Lease $Lease; $Lease = $null }
          if ($TransportError.Exception.GetType().FullName -ceq 'Dumplings.Networking.NetworkRateLimitException' -and $TransportError.Exception.ExceededWaitCap) {
            throw (Get-MatrixApiException -ErrorCode 'M_LIMIT_EXCEEDED' -Description $TransportError.Exception.Message)
          }
          $SafeTransportMsg = ([string]$TransportError.Exception.Message).Replace($Token, '<redacted>')
          if ($Attempt -gt $MaximumRetryCount) {
            throw [System.InvalidOperationException]::new("Matrix request transport failure: ${SafeTransportMsg}")
          }

          [double]$Delay = [double]$RetryIntervalSec
          if (-not (Test-RetryDelayBudget -DelaySeconds $Delay -UsedSeconds $TotalDelay -MaximumSeconds $MaximumRetryDelaySeconds -MaximumTotalSeconds $MaximumTotalRetryDelaySeconds)) {
            throw [System.InvalidOperationException]::new("Matrix request transport failure exceeded the retry-delay limit: ${SafeTransportMsg}")
          }
          if ($UseNetworkLimiter) {
            Publish-NetworkRateLimitCooldown -BucketIds @($CooldownBucketId) -CooldownSeconds $Delay -Limiter $ExplicitNetworkLimiter
          } elseif ($RateLimitContext -and $Method -ne 'Get') {
            $RateLimitContext.SetRetryAfter([timespan]::FromSeconds($Delay))
            $TotalDelay += $Delay
          } else {
            Start-Sleep -Seconds ([int][Math]::Ceiling($Delay))
            $TotalDelay += $Delay
          }
          continue
        }

        $IsHttpError = $StatusCode -ge 400
        $HasMatrixErr = $null -ne $Response -and ($Response -isnot [string]) -and $Response.PSObject.Properties['errcode'] -and -not [string]::IsNullOrWhiteSpace([string]$Response.errcode)
        $ErrCodeRaw = if ($HasMatrixErr) { [string]$Response.errcode } elseif ($StatusCode -eq 429) { 'M_LIMIT_EXCEEDED' } elseif ($StatusCode -gt 0) { "HTTP_${StatusCode}" } else { 'M_UNKNOWN' }
        $ErrCode = Format-MatrixSanitizedText -Text $ErrCodeRaw -Token $Token -MaxLength 64
        $IsRateLimited = ($StatusCode -eq 429 -or $ErrCode -ceq 'M_LIMIT_EXCEEDED')
        $IsServerOrTimeoutError = ($StatusCode -eq 408 -or $StatusCode -ge 500)

        # Never let AllowedErrorCode mask HTTP 429, 408, or 5xx; M_NOT_FOUND is only valid on HTTP 404 (or mocked 0).
        $AllowedMatched = (-not $IsRateLimited) -and (-not $IsServerOrTimeoutError) -and $HasMatrixErr -and ($ErrCode -in $AllowedErrorCode) -and (
          $ErrCode -cne 'M_NOT_FOUND' -or $StatusCode -eq 0 -or $StatusCode -eq 404
        )
        if ((-not $HasMatrixErr -and -not $IsHttpError) -or $AllowedMatched) {
          if ($null -ne $Lease) { Complete-NetworkRateLimitLease -Lease $Lease; $Lease = $null }
          return $Response
        }

        $ErrDescription = if ($HasMatrixErr) {
          Format-MatrixSanitizedText -Text ([string]$Response.error) -Token $Token -MaxLength 240
        } else {
          Format-MatrixSafeErrorDescription -StatusCode $StatusCode -RawBody $Response -Token $Token
        }

        # Per Matrix Client-Server spec, prefer the HTTP Retry-After header over deprecated retry_after_ms.
        # Keep $RequestedDelay untyped/nullable so loop iterations never coerce $null to 0.0!
        $HasServerRetryAfter = $false
        $RequestedDelay = $null
        if ($__MatrixRespHeaders -and $__MatrixRespHeaders['Retry-After']) {
          $RawHdr = @($__MatrixRespHeaders['Retry-After'])[0]
          if (Get-Command -Name 'Resolve-HttpRetryAfterSeconds' -CommandType Function, Alias -ErrorAction Ignore) {
            $NowUtc = if ($null -ne $ExplicitNetworkLimiter) { $ExplicitNetworkLimiter.Clock.UtcNow } else { [datetimeoffset]::UtcNow }
            $ParsedHdr = Resolve-HttpRetryAfterSeconds -HeaderValue ([string]$RawHdr) -UtcNow $NowUtc
            if ($null -ne $ParsedHdr -and [double]::IsFinite($ParsedHdr) -and $ParsedHdr -ge 0.0) {
              $RequestedDelay = [double][Math]::Ceiling($ParsedHdr)
              $HasServerRetryAfter = $true
            }
          } else {
            $ParsedVal = 0.0
            if ([double]::TryParse(([string]$RawHdr).Trim(), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedVal) -and [double]::IsFinite($ParsedVal) -and $ParsedVal -ge 0.0) {
              $RequestedDelay = [double][Math]::Ceiling($ParsedVal)
              $HasServerRetryAfter = $true
            }
          }
        }
        if ($null -eq $RequestedDelay -and $null -ne $Response -and ($Response -isnot [string]) -and $Response.PSObject.Properties['retry_after_ms'] -and $null -ne $Response.retry_after_ms) {
          $ParsedMs = 0.0
          if ([double]::TryParse([string]$Response.retry_after_ms, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedMs) -and [double]::IsFinite($ParsedMs) -and $ParsedMs -ge 0.0) {
            $RequestedDelay = [double][Math]::Ceiling($ParsedMs / 1000.0)
            $HasServerRetryAfter = $true
          }
        }
        if ($null -eq $RequestedDelay) {
          $RequestedDelay = [double]$RetryIntervalSec
        }

        $ShouldPublishCooldown = ($IsRateLimited -and $RequestedDelay -gt 0.0) -or ($StatusCode -eq 503 -and $HasServerRetryAfter -and $RequestedDelay -gt 0.0)
        if ($null -ne $Lease) {
          if ($ShouldPublishCooldown) {
            Complete-NetworkRateLimitLease -Lease $Lease -CooldownBucketIds @($CooldownBucketId) -CooldownSeconds $RequestedDelay
          } else {
            Complete-NetworkRateLimitLease -Lease $Lease
          }
          $Lease = $null
        }

        $CanRetry = $Attempt -le $MaximumRetryCount -and ($IsRateLimited -or $IsServerOrTimeoutError)
        if (-not $CanRetry) { throw (Get-MatrixApiException -ErrorCode $ErrCode -Description $ErrDescription) }

        if (-not (Test-RetryDelayBudget -DelaySeconds $RequestedDelay -UsedSeconds $TotalDelay -MaximumSeconds $MaximumRetryDelaySeconds -MaximumTotalSeconds $MaximumTotalRetryDelaySeconds)) {
          throw (Get-MatrixApiException -ErrorCode $ErrCode -Description "${ErrDescription} (requested retry delay ${RequestedDelay}s exceeds the configured limit)")
        }

        if ($UseNetworkLimiter) {
          if (-not $ShouldPublishCooldown -and $RequestedDelay -gt 0.0) {
            Publish-NetworkRateLimitCooldown -BucketIds @($CooldownBucketId) -CooldownSeconds $RequestedDelay -Limiter $ExplicitNetworkLimiter
          }
        } elseif ($RateLimitContext -and $Method -ne 'Get') {
          $RateLimitContext.SetRetryAfter([timespan]::FromSeconds($RequestedDelay))
          $TotalDelay += $RequestedDelay
        } else {
          Start-Sleep -Seconds ([int][Math]::Ceiling($RequestedDelay))
          $TotalDelay += $RequestedDelay
        }
      } finally {
        if ($null -ne $Lease) {
          Complete-NetworkRateLimitLease -Lease $Lease
          $Lease = $null
        }
      }
    }
  }
}

function Test-MatrixRoomEncrypted {
  <#
  .SYNOPSIS
    Test whether a Matrix room has an m.room.encryption state event.
  .PARAMETER RoomID
    Matrix room ID.
  .PARAMETER HomeServer
    Matrix homeserver URL.
  .PARAMETER Token
    Matrix client access token.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, ValueFromPipeline)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RoomID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:MT_BOT_TOKEN,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $EncodedRoomID = [Uri]::EscapeDataString($RoomID)
    $ApiParams = @{
      EndPoint         = "/_matrix/client/v3/rooms/${EncodedRoomID}/state/m.room.encryption"
      Method           = 'Get'
      HomeServer       = $HomeServer
      Token            = $Token
      AllowedErrorCode = 'M_NOT_FOUND'
    }
    if ($null -ne $RateLimitContext) { $ApiParams.RateLimitContext = $RateLimitContext }
    $Response = Invoke-MatrixApi @ApiParams
    if ($null -eq $Response -or $Response -is [string]) {
      throw [System.InvalidOperationException]::new("Matrix room encryption probe for '${RoomID}' returned a malformed non-JSON response.")
    }
    if ($Response.PSObject.Properties['errcode'] -and [string]$Response.errcode -ceq 'M_NOT_FOUND') {
      return $false
    }
    if ($Response.PSObject.Properties['algorithm'] -and -not [string]::IsNullOrWhiteSpace([string]$Response.algorithm)) {
      return $true
    }
    throw [System.InvalidOperationException]::new("Matrix room encryption probe for '${RoomID}' returned an unrecognized payload; refusing to treat room as unencrypted.")
  }
}

function Assert-MatrixPlaintextAllowed {
  param (
    [Parameter(Mandatory)]
    [string]$RoomID,

    [Parameter(Mandatory)]
    [string]$HomeServer,

    [Parameter(Mandatory)]
    [string]$Token,

    [switch]$AllowUnencryptedInEncryptedRoom,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  $ProbeParams = @{ RoomID = $RoomID; HomeServer = $HomeServer; Token = $Token }
  if ($null -ne $RateLimitContext) { $ProbeParams.RateLimitContext = $RateLimitContext }
  if (-not (Test-MatrixRoomEncrypted @ProbeParams)) { return }
  if (-not $AllowUnencryptedInEncryptedRoom) {
    throw "Matrix room '${RoomID}' is encrypted. This module does not implement Olm/Megolm; refusing to send plaintext."
  }
  Write-Warning "Matrix room '${RoomID}' is encrypted, but -AllowUnencryptedInEncryptedRoom was specified. The message will be sent as plaintext."
}

function ConvertTo-MatrixMessageContent {
  [OutputType([System.Collections.IDictionary])]
  param (
    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Message,

    [ValidateSet('PlainText', 'HTML', 'Markdown')]
    [string]$Format,

    [string]$EditEventID
  )

  $Content = [ordered]@{ msgtype = 'm.text'; body = $Message }
  if ($Format -ne 'PlainText') {
    $FormattedBody = if ($Format -eq 'HTML') {
      ConvertTo-SanitizedMessageHtml -Html $Message -HtmlProfile Matrix
    } else {
      $Document = Convert-MarkdownToHtml -Content $Message -Extensions 'advanced', 'hardlinebreak'
      ConvertTo-SanitizedMessageHtml -Html $Document.OuterHtml -HtmlProfile Matrix
    }
    $PlainBody = $FormattedBody | ConvertFrom-Html | Get-TextContent
    $Content.body = [string]$PlainBody
    $Content.format = 'org.matrix.custom.html'
    $Content.formatted_body = $FormattedBody
  }

  if (-not [string]::IsNullOrWhiteSpace($EditEventID)) {
    $NewContent = [ordered]@{ msgtype = 'm.text'; 'm.mentions' = @{}; body = $Content.body }
    if ($Content.format) {
      $NewContent.format = $Content.format
      $NewContent.formatted_body = $Content.formatted_body
      $Content.formatted_body = '* ' + $Content.formatted_body
    }
    $Content.body = '* ' + $Content.body
    $Content['m.new_content'] = $NewContent
    $Content['m.mentions'] = @{}
    $Content['m.relates_to'] = @{ event_id = $EditEventID; rel_type = 'm.replace' }
  }

  return $Content
}

function Invoke-MatrixMessageWrite {
  param (
    [Parameter(Mandatory)]
    [ValidateSet('New', 'Update')]
    [string]$Operation,

    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Message,

    [ValidateSet('PlainText', 'HTML', 'Markdown')]
    [string]$Format,

    [string]$EventID,

    [Parameter(Mandatory)]
    [string]$RoomID,

    [Parameter(Mandatory)]
    [string]$HomeServer,

    [Parameter(Mandatory)]
    [string]$Token,

    [AllowNull()]
    [object]$RateLimitContext
  )

  $EncodedRoomID = [Uri]::EscapeDataString($RoomID)
  $Body = ConvertTo-MatrixMessageContent -Message $Message -Format $Format -EditEventID ($Operation -eq 'Update' ? $EventID : $null)
  $Response = Invoke-MatrixApi -EndPoint "/_matrix/client/v3/rooms/${EncodedRoomID}/send/m.room.message" -Method Put `
    -Body $Body -HomeServer $HomeServer -Token $Token -RateLimitContext $RateLimitContext
  Assert-MatrixEventIdResponse -Response $Response -Operation "${Operation} message"
  return $Response
}

function New-MatrixMessage {
  <#
  .SYNOPSIS
    Send a new plaintext, HTML, or Markdown message to a Matrix room.
  #>
  [CmdletBinding(DefaultParameterSetName = 'PlainText')]
  param (
    [Parameter(ValueFromPipeline, Mandatory)]
    [string]$Message,

    [Parameter(DontShow, ParameterSetName = 'PlainText')]
    [switch]$AsPlainText,

    [Parameter(ParameterSetName = 'HTML')]
    [switch]$AsHtml,

    [Parameter(ParameterSetName = 'Markdown')]
    [switch]$AsMarkdown,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RoomID = $Env:MT_ROOM_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:MT_BOT_TOKEN,

    [switch]$AllowUnencryptedInEncryptedRoom,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $null = $AsPlainText.IsPresent
    Assert-MatrixPlaintextAllowed -RoomID $RoomID -HomeServer $HomeServer -Token $Token `
      -AllowUnencryptedInEncryptedRoom:$AllowUnencryptedInEncryptedRoom -RateLimitContext $RateLimitContext
    $Format = $AsHtml ? 'HTML' : ($AsMarkdown ? 'Markdown' : 'PlainText')
    Invoke-MatrixMessageWrite -Operation New -Message $Message -Format $Format -RoomID $RoomID -HomeServer $HomeServer -Token $Token `
      -RateLimitContext $RateLimitContext
  }
}

function Remove-MatrixMessage {
  <#
  .SYNOPSIS
    Redact an event from a Matrix room.
  #>
  param (
    [Parameter(ValueFromPipeline, Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$EventID,

    [string]$Reason,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RoomID = $Env:MT_ROOM_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:MT_BOT_TOKEN,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $Body = @{}
    if ($Reason) { $Body.reason = $Reason }
    $EncodedRoomID = [Uri]::EscapeDataString($RoomID)
    $EncodedEventID = [Uri]::EscapeDataString($EventID)
    $Response = Invoke-MatrixApi -EndPoint "/_matrix/client/v3/rooms/${EncodedRoomID}/redact/${EncodedEventID}" `
      -Method Put -Body $Body -HomeServer $HomeServer -Token $Token -RateLimitContext $RateLimitContext
    Assert-MatrixEventIdResponse -Response $Response -Operation 'redact'
    return $Response
  }
}

function Update-MatrixMessage {
  <#
  .SYNOPSIS
    Replace an existing Matrix message event.
  #>
  [CmdletBinding(DefaultParameterSetName = 'PlainText')]
  param (
    [Parameter(ValueFromPipeline, Mandatory)]
    [string]$Message,

    [Parameter(DontShow, ParameterSetName = 'PlainText')]
    [switch]$AsPlainText,

    [Parameter(ParameterSetName = 'HTML')]
    [switch]$AsHtml,

    [Parameter(ParameterSetName = 'Markdown')]
    [switch]$AsMarkdown,

    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$EventID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RoomID = $Env:MT_ROOM_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:MT_BOT_TOKEN,

    [switch]$AllowUnencryptedInEncryptedRoom,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $null = $AsPlainText.IsPresent
    Assert-MatrixPlaintextAllowed -RoomID $RoomID -HomeServer $HomeServer -Token $Token `
      -AllowUnencryptedInEncryptedRoom:$AllowUnencryptedInEncryptedRoom -RateLimitContext $RateLimitContext
    $Format = $AsHtml ? 'HTML' : ($AsMarkdown ? 'Markdown' : 'PlainText')
    Invoke-MatrixMessageWrite -Operation Update -Message $Message -Format $Format -EventID $EventID `
      -RoomID $RoomID -HomeServer $HomeServer -Token $Token -RateLimitContext $RateLimitContext
  }
}

function Send-MatrixMessage {
  <#
  .SYNOPSIS
    Send or reconcile a line-split Matrix message session.
  .PARAMETER Message
    Complete desired message content.
  .PARAMETER Session
    Mutable list containing the content and event ID of each existing message chunk.
  .PARAMETER EventID
    Legacy single-event edit input. Prefer Session for messages that may split.
  .PARAMETER MaximumMessageLength
    Maximum number of Unicode text elements in each Matrix chunk.
  .PARAMETER AllowUnencryptedInEncryptedRoom
    Explicitly allow plaintext in a room with m.room.encryption state.
  #>
  [CmdletBinding(DefaultParameterSetName = 'PlainText')]
  param (
    [Parameter(ValueFromPipeline, Mandatory)]
    [AllowEmptyString()]
    [string]$Message,

    [Parameter(DontShow, ParameterSetName = 'PlainText')]
    [switch]$AsPlainText,

    [Parameter(ParameterSetName = 'HTML')]
    [switch]$AsHtml,

    [Parameter(ParameterSetName = 'Markdown')]
    [switch]$AsMarkdown,

    [Parameter()]
    [AllowEmptyCollection()]
    [System.Collections.Generic.List[System.Tuple[string, string]]]$Session,

    [string]$EventID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$RoomID = $Env:MT_ROOM_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$HomeServer = $Env:MT_HOME_SERVER ?? 'https://matrix-client.matrix.org',

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:MT_BOT_TOKEN,

    [ValidateRange(16, [int]::MaxValue)]
    [int]$MaximumMessageLength = 4000,

    [switch]$AllowUnencryptedInEncryptedRoom,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $null = $AsPlainText.IsPresent
    $SessionWasSupplied = $PSBoundParameters.ContainsKey('Session')
    if ($SessionWasSupplied -and -not [string]::IsNullOrWhiteSpace($EventID)) {
      throw 'Session and EventID cannot be used together'
    }
    if ($null -eq $Session) { $Session = [System.Collections.Generic.List[System.Tuple[string, string]]]::new() }
    if (-not [string]::IsNullOrWhiteSpace($EventID)) { $Session.Add([System.Tuple]::Create([string]'', [string]$EventID)) }

    Assert-MatrixPlaintextAllowed -RoomID $RoomID -HomeServer $HomeServer -Token $Token `
      -AllowUnencryptedInEncryptedRoom:$AllowUnencryptedInEncryptedRoom -RateLimitContext $RateLimitContext

    $Format = $AsHtml ? 'HTML' : ($AsMarkdown ? 'Markdown' : 'PlainText')
    # Materialize the complete conditional output as an array. Without this outer boundary,
    # PowerShell unwraps a single chunk into a scalar string and $Messages[0] becomes one character.
    [string[]]$Messages = @(
      if ([string]::IsNullOrWhiteSpace($Message)) {
        # An empty desired state redacts every Matrix event currently owned by this session.
      } elseif ($AsHtml) {
        Split-HtmlMessage -Html $Message -MaximumLength $MaximumMessageLength -LengthMode TextElement -HtmlProfile Matrix
      } elseif ($AsMarkdown) {
        Split-MessageText -Message $Message -MaximumLength $MaximumMessageLength -LengthMode TextElement -Format Markdown
      } else {
        Split-MessageText -Message $Message -MaximumLength $MaximumMessageLength -LengthMode TextElement -Format PlainText
      }
    )

    $CommonCount = [Math]::Min($Messages.Count, $Session.Count)
    for ($Index = 0; $Index -lt $CommonCount; $Index++) {
      if ($Messages[$Index] -ceq $Session[$Index].Item1) { continue }
      $null = Invoke-MatrixMessageWrite -Operation Update -Message $Messages[$Index] -Format $Format -EventID $Session[$Index].Item2 `
        -RoomID $RoomID -HomeServer $HomeServer -Token $Token -RateLimitContext $RateLimitContext
      $Session[$Index] = [System.Tuple]::Create([string]$Messages[$Index], [string]$Session[$Index].Item2)
    }

    for ($Index = $CommonCount; $Index -lt $Messages.Count; $Index++) {
      $Response = Invoke-MatrixMessageWrite -Operation New -Message $Messages[$Index] -Format $Format `
        -RoomID $RoomID -HomeServer $HomeServer -Token $Token -RateLimitContext $RateLimitContext
      $Session.Add([System.Tuple]::Create([string]$Messages[$Index], [string]$Response.event_id))
    }

    for ($Index = $Session.Count - 1; $Index -ge $Messages.Count; $Index--) {
      $null = Remove-MatrixMessage -EventID $Session[$Index].Item2 -RoomID $RoomID -HomeServer $HomeServer -Token $Token `
        -RateLimitContext $RateLimitContext
      $Session.RemoveAt($Index)
    }

    if ($SessionWasSupplied) {
      Write-Output -InputObject $Session -NoEnumerate
    } elseif ($Session.Count -eq 1) {
      return $Session[0].Item2
    } elseif ($Session.Count -gt 1) {
      Write-Output -InputObject ([string[]]@($Session | ForEach-Object Item2)) -NoEnumerate
    }
  }
}

if (Get-Command -Name Register-MessageQueueTransport -CommandType Function, Alias -ErrorAction Ignore) {
  $MatrixModulePaths = [Collections.Generic.List[string]]::new()
  foreach ($DepMod in @('Text', 'HTML', 'Web')) {
    $Loaded = Get-Module -Name $DepMod | Select-Object -First 1
    if ($Loaded -and $Loaded.Path) { $MatrixModulePaths.Add($Loaded.Path) }
  }
  $MatrixModulePaths.Add((Join-Path $PSScriptRoot 'Matrix.psm1'))
  Register-MessageQueueTransport `
    -Name 'Matrix' `
    -SendCommand 'Send-MatrixMessage' `
    -ModulePaths $MatrixModulePaths.ToArray() `
    -SessionType ([System.Collections.Generic.List[System.Tuple[string, string]]])
}

Export-ModuleMember -Function Get-MatrixApiException, Invoke-MatrixApi, Test-MatrixRoomEncrypted, Assert-MatrixPlaintextAllowed, ConvertTo-MatrixMessageContent, Invoke-MatrixMessageWrite, New-MatrixMessage, Remove-MatrixMessage, Update-MatrixMessage, Send-MatrixMessage
