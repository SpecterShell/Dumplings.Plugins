# SPDX-License-Identifier: Apache-2.0
# Telegram Bot API behavior: https://core.telegram.org/bots/api
# Long-message and Markdown failure behavior was independently implemented after reviewing
# https://github.com/NousResearch/hermes-agent under its repository license.

# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')

# Force stop on error
$ErrorActionPreference = 'Stop'

filter ConvertTo-TelegramEscapedText {
  <#
  .SYNOPSIS
    Escape plain text for Telegram MarkdownV2.
  #>
  $_ -replace '([_*\[\]()~`>#+\-=|{}.!\\])', '\$1'
}

filter ConvertTo-TelegramEscapedCode {
  <#
  .SYNOPSIS
    Escape inline or fenced code for Telegram MarkdownV2.
  #>
  $_ -replace '([`\\])', '\$1'
}

function ConvertFrom-TelegramMarkdownV2 {
  <#
  .SYNOPSIS
    Convert Telegram MarkdownV2 to readable plain text for parse-error fallback.
  .PARAMETER Text
    Telegram MarkdownV2 text.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, ValueFromPipeline)]
    [AllowEmptyString()]
    [string]$Text
  )

  process {
    $Result = $Text
    $Result = $Result -replace '(?m)^```[^\r\n]*\r?\n?', '' -replace '```', ''
    $Result = $Result -replace '\[([^\]]+)\]\(([^)]+)\)', '$1 ($2)'
    $Result = $Result -replace '\*\*([^*]+)\*\*', '$1'
    $Result = $Result -replace '\*([^*]+)\*', '$1'
    $Result = $Result -replace '(?<!\w)_([^_]+)_(?!\w)', '$1'
    $Result = $Result -replace '~([^~]+)~', '$1'
    $Result = $Result -replace '\|\|([^|]+)\|\|', '$1'
    return $Result -replace '\\([_*\[\]()~`>#+\-=|{}.!\\])', '$1'
  }
}

function Get-TelegramApiException {
  [OutputType([System.InvalidOperationException])]
  param (
    [Parameter(Mandatory)]
    [int]$ErrorCode,

    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Description
  )

  $Exception = [System.InvalidOperationException]::new("Telegram API error ${ErrorCode}: ${Description}")
  $Exception.Data['TelegramErrorCode'] = $ErrorCode
  $Exception.Data['TelegramDescription'] = $Description
  return $Exception
}

function Get-TelegramRateLimitBucketSpec {
  <#
  .SYNOPSIS
    Build the effective account and target Network.Http bucket specs for a Telegram bot and chat.
  .PARAMETER Token
    Telegram bot token.
  .PARAMETER ChatID
    Optional Telegram chat identifier.
  .PARAMETER TargetPolicy
    Target policy selection (Auto, Chat, or Group).
  .PARAMETER RateLimitContext
    Optional message-queue runtime or rate-limit context carrying effective policies and IntervalSeconds.
  .PARAMETER MaximumRetryDelaySeconds
    Initial per-retry delay ceiling to intersect with effective policy ceilings.
  .PARAMETER MaximumTotalRetryDelaySeconds
    Initial cumulative retry delay ceiling to intersect with effective policy ceilings.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token,

    [AllowNull()]
    [AllowEmptyString()]
    [string]$ChatID = $null,

    [ValidateSet('Auto', 'Chat', 'Group')]
    [string]$TargetPolicy = 'Auto',

    [AllowNull()]
    [object]$RateLimitContext = $null,

    [int]$MaximumRetryDelaySeconds = [int]::MaxValue,

    [int]$MaximumTotalRetryDelaySeconds = [int]::MaxValue
  )

  $Policies = if ($RateLimitContext -and $RateLimitContext.PSObject.Properties['NetworkPolicies'] -and $RateLimitContext.NetworkPolicies -is [Collections.IDictionary]) {
    $RateLimitContext.NetworkPolicies
  } else {
    @{}
  }
  $AccountPolicy = if ($Policies.Contains('telegram.account')) { $Policies['telegram.account'] } else { Get-NetworkHttpPolicy -Name 'telegram.account' }
  if ($null -ne $AccountPolicy.MaximumRetryDelaySeconds) {
    $MaximumRetryDelaySeconds = [Math]::Min($MaximumRetryDelaySeconds, [int]$AccountPolicy.MaximumRetryDelaySeconds)
  }
  if ($null -ne $AccountPolicy.MaximumTotalRetryDelaySeconds) {
    $MaximumTotalRetryDelaySeconds = [Math]::Min($MaximumTotalRetryDelaySeconds, [int]$AccountPolicy.MaximumTotalRetryDelaySeconds)
  }
  $AccountBucketId = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @($Token) -Suffix 'account'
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

  if (-not [string]::IsNullOrWhiteSpace($ChatID)) {
    $EffectivePolicyName = switch ($TargetPolicy) {
      'Group' { 'telegram.group' }
      'Chat' { 'telegram.chat' }
      default { if ($ChatID -match '^(-|@)') { 'telegram.group' } else { 'telegram.chat' } }
    }
    $TargetPol = if ($Policies.Contains($EffectivePolicyName)) { $Policies[$EffectivePolicyName] } else { Get-NetworkHttpPolicy -Name $EffectivePolicyName }
    if ($null -ne $TargetPol.MaximumRetryDelaySeconds) {
      $MaximumRetryDelaySeconds = [Math]::Min($MaximumRetryDelaySeconds, [int]$TargetPol.MaximumRetryDelaySeconds)
    }
    if ($null -ne $TargetPol.MaximumTotalRetryDelaySeconds) {
      $MaximumTotalRetryDelaySeconds = [Math]::Min($MaximumTotalRetryDelaySeconds, [int]$TargetPol.MaximumTotalRetryDelaySeconds)
    }
    $TargetInterval = if ($RateLimitContext -and $RateLimitContext.PSObject.Properties['IntervalSeconds'] -and $null -ne $RateLimitContext.IntervalSeconds) {
      [Math]::Max([double]$RateLimitContext.IntervalSeconds, [double]$TargetPol.MinimumIntervalSeconds)
    } else {
      [double]$TargetPol.MinimumIntervalSeconds
    }
    $TargetBucketId = Get-NetworkRateLimitBucketId -Scope 'telegram' -Component @($Token, $ChatID) -Suffix 'target'
    $BucketList.Add(@{
        BucketId               = $TargetBucketId
        MaxConcurrency         = [Math]::Max(1, [int]$TargetPol.MaxConcurrency)
        MinimumIntervalSeconds = $TargetInterval
        SpacingMode            = $TargetPol.SpacingMode
        MaxRequestsPerWindow   = $TargetPol.MaxRequestsPerWindow
        WindowSeconds          = $TargetPol.WindowSeconds
      })
    $CooldownBucketId = $TargetBucketId
  }

  return [pscustomobject]@{
    Buckets                       = $BucketList.ToArray()
    CooldownBucketId              = $CooldownBucketId
    MaximumRetryDelaySeconds      = $MaximumRetryDelaySeconds
    MaximumTotalRetryDelaySeconds = $MaximumTotalRetryDelaySeconds
  }
}

function Invoke-TelegramApi {
  <#
  .SYNOPSIS
    Invoke the Telegram Bot API with bounded, operation-aware retry handling.
  .PARAMETER Method
    Telegram method to invoke, for example sendMessage.
  .PARAMETER Body
    JSON request body.
  .PARAMETER Token
    Telegram bot token.
  .PARAMETER Idempotent
    Permit transient transport and server retries for an idempotent operation.
  .PARAMETER ConnectionTimeoutSeconds
    Maximum time to establish the connection and receive response headers.
  .PARAMETER OperationTimeoutSeconds
    Maximum time without response progress.
  .PARAMETER MaximumRetryCount
    Maximum number of retries after the initial request.
  .PARAMETER RetryIntervalSec
    Default retry delay when Telegram does not provide retry_after.
  .PARAMETER MaximumRetryDelaySeconds
    Maximum accepted delay for one retry.
  .PARAMETER MaximumTotalRetryDelaySeconds
    Maximum cumulative retry delay for one API operation.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Method,

    [Parameter(ValueFromPipeline, Mandatory)]
    [System.Collections.IDictionary]$Body,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:TG_BOT_TOKEN,

    [switch]$Idempotent,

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

    [ValidateSet('Auto', 'Chat', 'Group')]
    [string]$TargetPolicy = 'Auto',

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
    $Uri = "https://api.telegram.org/bot${Token}/${Method}"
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
      $ChatIdValue = if ($Body.Contains('chat_id') -and -not [string]::IsNullOrWhiteSpace([string]$Body['chat_id'])) { [string]$Body['chat_id'] } else { $null }
      $BucketSpec = Get-TelegramRateLimitBucketSpec `
        -Token $Token `
        -ChatID $ChatIdValue `
        -TargetPolicy $TargetPolicy `
        -RateLimitContext $RateLimitContext `
        -MaximumRetryDelaySeconds $MaximumRetryDelaySeconds `
        -MaximumTotalRetryDelaySeconds $MaximumTotalRetryDelaySeconds
      $Buckets = $BucketSpec.Buckets
      $CooldownBucketId = $BucketSpec.CooldownBucketId
      $MaximumRetryDelaySeconds = $BucketSpec.MaximumRetryDelaySeconds
      $MaximumTotalRetryDelaySeconds = $BucketSpec.MaximumTotalRetryDelaySeconds
    }

    while ($true) {
      $Attempt++
      $Lease = $null
      $StatusCode = 0
      $__TgRespHeaders = $null
      $Response = $null
      $TransportError = $null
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
          } elseif ($RateLimitContext) {
            $RateLimitContext.Wait()
          }
          try {
            # Disable PowerShell's generic retry behavior. Retrying sendMessage after an ambiguous
            # transport failure can create duplicate messages.
            $Response = Invoke-RestMethod -Uri $Uri -Method Post `
              -Body ([System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Compress -EscapeHandling EscapeNonAscii))) `
              -ContentType 'application/json' -SkipHttpErrorCheck -MaximumRetryCount 0 `
              -StatusCodeVariable 'StatusCode' -ResponseHeadersVariable '__TgRespHeaders' `
              -ConnectionTimeoutSeconds $ConnectionTimeoutSeconds -OperationTimeoutSeconds $OperationTimeoutSeconds
          } finally {
            if (-not $UseNetworkLimiter -and $RateLimitContext) { $RateLimitContext.MarkAttemptCompleted() }
          }
        } catch [OperationCanceledException] {
          throw
        } catch {
          $TransportError = $_
        }

        if ($null -ne $TransportError) {
          if ($null -ne $Lease) { Complete-NetworkRateLimitLease -Lease $Lease; $Lease = $null }
          if ($TransportError.Exception.GetType().FullName -ceq 'Dumplings.Networking.NetworkRateLimitException' -and $TransportError.Exception.ExceededWaitCap) {
            throw (Get-TelegramApiException -ErrorCode 429 -Description $TransportError.Exception.Message)
          }
          $SanitizedMessage = $TransportError.Exception.Message.Replace($Token, '<redacted>')
          if (-not $Idempotent -or $Attempt -gt $MaximumRetryCount) {
            throw [System.InvalidOperationException]::new("Telegram ${Method} transport failure: ${SanitizedMessage}")
          }

          [double]$Delay = [double]$RetryIntervalSec
          if (-not (Test-RetryDelayBudget -DelaySeconds $Delay -UsedSeconds $TotalDelay -MaximumSeconds $MaximumRetryDelaySeconds -MaximumTotalSeconds $MaximumTotalRetryDelaySeconds)) {
            throw [System.InvalidOperationException]::new("Telegram ${Method} transport failure exceeded the retry-delay limit: ${SanitizedMessage}")
          }
          if ($UseNetworkLimiter) {
            Publish-NetworkRateLimitCooldown -BucketIds @($CooldownBucketId) -CooldownSeconds $Delay -Limiter $ExplicitNetworkLimiter
          } elseif ($RateLimitContext) {
            $RateLimitContext.SetRetryAfter([timespan]::FromSeconds($Delay))
            $TotalDelay += $Delay
          } else {
            Start-Sleep -Seconds ([int][Math]::Ceiling($Delay))
            $TotalDelay += $Delay
          }
          continue
        }

        $IsStructuredJson = ($null -ne $Response) -and ($Response -isnot [string]) -and ($null -ne $Response.PSObject.Properties['ok']) -and ($Response.ok -is [bool])
        if ($StatusCode -lt 400 -and $IsStructuredJson -and ($Response.ok -eq $true)) {
          if ($null -ne $Lease) { Complete-NetworkRateLimitLease -Lease $Lease; $Lease = $null }
          return $Response
        }

        $HasExplicitJsonErrorCode = $false
        $ParsedJsonErrorCode = 0
        if ($IsStructuredJson -and $null -ne $Response.PSObject.Properties['error_code'] -and $null -ne $Response.error_code) {
          if ([int]::TryParse([string]$Response.error_code, [ref]$ParsedJsonErrorCode)) {
            $HasExplicitJsonErrorCode = $true
          }
        }
        $ErrorCode = if ($HasExplicitJsonErrorCode) {
          $ParsedJsonErrorCode
        } elseif ($StatusCode -gt 0) {
          $StatusCode
        } else {
          502
        }

        $Description = if ($IsStructuredJson -and $null -ne $Response.PSObject.Properties['description'] -and -not [string]::IsNullOrWhiteSpace([string]$Response.description)) {
          ([string]$Response.description).Replace($Token, '<redacted>')
        } else {
          "Unexpected non-JSON HTTP ${ErrorCode} response from Telegram API"
        }

        $HasServerRetryAfter = $false
        $RequestedDelay = [double]$RetryIntervalSec
        if ($ErrorCode -eq 429 -or $ErrorCode -eq 503) {
          $RawBodyRetry = if ($IsStructuredJson -and $Response.PSObject.Properties['parameters'] -and $Response.parameters -and $Response.parameters.PSObject.Properties['retry_after']) {
            $Response.parameters.retry_after
          } else {
            $null
          }
          $ParsedBodyRetry = 0.0
          if ($null -ne $RawBodyRetry -and [double]::TryParse([string]$RawBodyRetry, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedBodyRetry) -and [double]::IsFinite($ParsedBodyRetry) -and $ParsedBodyRetry -ge 0.0) {
            $RequestedDelay = [double][Math]::Ceiling($ParsedBodyRetry)
            $HasServerRetryAfter = $true
          } elseif ($__TgRespHeaders -and $__TgRespHeaders['Retry-After']) {
            $RawHdr = @($__TgRespHeaders['Retry-After'])[0]
            if (Get-Command -Name 'Resolve-HttpRetryAfterSeconds' -CommandType Function, Alias -ErrorAction Ignore) {
              $NowUtc = if ($null -ne $ExplicitNetworkLimiter) { $ExplicitNetworkLimiter.Clock.UtcNow } else { [datetimeoffset]::UtcNow }
              $ParsedHdr = Resolve-HttpRetryAfterSeconds -HeaderValue ([string]$RawHdr) -UtcNow $NowUtc
              if ($null -ne $ParsedHdr -and [double]::IsFinite($ParsedHdr) -and $ParsedHdr -ge 0.0) {
                $RequestedDelay = [double][Math]::Ceiling($ParsedHdr)
                $HasServerRetryAfter = $true
              }
            }
          }
        }

        $ShouldPublishCooldown = ($ErrorCode -eq 429 -and $RequestedDelay -gt 0.0) -or ($ErrorCode -eq 503 -and $HasServerRetryAfter -and $RequestedDelay -gt 0.0)
        if ($null -ne $Lease) {
          if ($ShouldPublishCooldown) {
            Complete-NetworkRateLimitLease -Lease $Lease -CooldownBucketIds @($CooldownBucketId) -CooldownSeconds $RequestedDelay
          } else {
            Complete-NetworkRateLimitLease -Lease $Lease
          }
          $Lease = $null
        }

        # Only replay non-idempotent operations on a confirmed Telegram JSON rejection with explicit error_code == 429
        # (never an ambiguous proxy or generic gateway JSON response lacking Telegram's error_code).
        $IsConfirmedTelegram429 = $IsStructuredJson -and ($Response.ok -eq $false) -and $HasExplicitJsonErrorCode -and ($ParsedJsonErrorCode -eq 429)
        $CanRetry = $Attempt -le $MaximumRetryCount -and ($IsConfirmedTelegram429 -or ($Idempotent -and ($ErrorCode -eq 429 -or $ErrorCode -ge 500)))
        if (-not $CanRetry) { throw (Get-TelegramApiException -ErrorCode $ErrorCode -Description $Description) }

        if (-not (Test-RetryDelayBudget -DelaySeconds $RequestedDelay -UsedSeconds $TotalDelay -MaximumSeconds $MaximumRetryDelaySeconds -MaximumTotalSeconds $MaximumTotalRetryDelaySeconds)) {
          throw (Get-TelegramApiException -ErrorCode $ErrorCode -Description "${Description} (requested retry delay ${RequestedDelay}s exceeds the configured limit)")
        }

        if ($UseNetworkLimiter) {
          if (-not $ShouldPublishCooldown -and $RequestedDelay -gt 0.0) {
            Publish-NetworkRateLimitCooldown -BucketIds @($CooldownBucketId) -CooldownSeconds $RequestedDelay -Limiter $ExplicitNetworkLimiter
          }
          # Next iteration's Request-NetworkRateLimitLease waits out the shared cooldown and charges $TotalDelay once.
        } elseif ($RateLimitContext) {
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

function New-TelegramMessage {
  <#
  .SYNOPSIS
    Send a new message to a Telegram chat.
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
    [string]$ChatID = $Env:TG_CHAT_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:TG_BOT_TOKEN,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $null = $AsPlainText.IsPresent
    $Body = @{
      chat_id                  = $ChatID
      text                     = $Message
      disable_web_page_preview = $true
    }
    if ($AsHtml) { $Body.parse_mode = 'HTML' }
    if ($AsMarkdown) { $Body.parse_mode = 'MarkdownV2' }
    Invoke-TelegramApi -Method 'sendMessage' -Body $Body -Token $Token -RateLimitContext $RateLimitContext
  }
}

function Remove-TelegramMessage {
  <#
  .SYNOPSIS
    Delete a message from a Telegram chat.
  #>
  param (
    [Parameter(ValueFromPipeline, Mandatory)]
    [long]$MessageID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ChatID = $Env:TG_CHAT_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:TG_BOT_TOKEN,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    Invoke-TelegramApi -Method 'deleteMessage' -Body @{ chat_id = $ChatID; message_id = $MessageID } -Token $Token -Idempotent -RateLimitContext $RateLimitContext
  }
}

function Update-TelegramMessage {
  <#
  .SYNOPSIS
    Update an existing Telegram message.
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
    [long]$MessageID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ChatID = $Env:TG_CHAT_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:TG_BOT_TOKEN,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $null = $AsPlainText.IsPresent
    $Body = @{
      chat_id                  = $ChatID
      message_id               = $MessageID
      text                     = $Message
      disable_web_page_preview = $true
    }
    if ($AsHtml) { $Body.parse_mode = 'HTML' }
    if ($AsMarkdown) { $Body.parse_mode = 'MarkdownV2' }
    Invoke-TelegramApi -Method 'editMessageText' -Body $Body -Token $Token -Idempotent -RateLimitContext $RateLimitContext
  }
}

function Invoke-TelegramMessageWrite {
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [ValidateSet('New', 'Update')]
    [string]$Operation,

    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Message,

    [long]$MessageID,

    [switch]$AsHtml,

    [switch]$AsMarkdown,

    [Parameter(Mandatory)]
    [string]$ChatID,

    [Parameter(Mandatory)]
    [string]$Token,

    [AllowNull()]
    [object]$RateLimitContext
  )

  $Parameters = @{ Message = $Message; ChatID = $ChatID; Token = $Token; RateLimitContext = $RateLimitContext }
  if ($AsHtml) { $Parameters.AsHtml = $true }
  if ($AsMarkdown) { $Parameters.AsMarkdown = $true }

  try {
    $Response = $Operation -eq 'New' ? (New-TelegramMessage @Parameters) : (Update-TelegramMessage @Parameters -MessageID $MessageID)
    return [pscustomobject]@{ Response = $Response; SentText = $Message; NotModified = $false }
  } catch {
    $ErrorCode = $_.Exception.Data['TelegramErrorCode']
    $Description = [string]$_.Exception.Data['TelegramDescription']

    if ($Operation -eq 'Update' -and $ErrorCode -eq 400 -and $Description -match '(?i)message is not modified') {
      return [pscustomobject]@{ Response = $null; SentText = $Message; NotModified = $true }
    }

    if (-not $AsMarkdown -or $ErrorCode -ne 400 -or $Description -notmatch '(?i)(parse|markdown|entities)') { throw }

    # Telegram did not accept the MarkdownV2 entities. The failed request did not create or
    # modify a message, so retrying once without parse_mode is safe.
    $PlainText = ConvertFrom-TelegramMarkdownV2 -Text $Message
    $Response = if ($Operation -eq 'New') {
      New-TelegramMessage -Message $PlainText -ChatID $ChatID -Token $Token -RateLimitContext $RateLimitContext
    } else {
      Update-TelegramMessage -Message $PlainText -MessageID $MessageID -ChatID $ChatID -Token $Token -RateLimitContext $RateLimitContext
    }
    return [pscustomobject]@{ Response = $Response; SentText = $PlainText; NotModified = $false }
  }
}

function Send-TelegramMessage {
  <#
  .SYNOPSIS
    Send or reconcile a line-split Telegram message session.
  .PARAMETER Message
    Complete desired message content.
  .PARAMETER AsHtml
    Send sanitized Telegram HTML.
  .PARAMETER AsMarkdown
    Send Telegram MarkdownV2.
  .PARAMETER Session
    Mutable list containing the content and ID of each existing message chunk.
  .PARAMETER MaximumMessageLength
    Telegram message length limit measured in UTF-16 code units.
  #>
  [CmdletBinding(DefaultParameterSetName = 'PlainText')]
  [OutputType([System.Collections.Generic.List[System.Tuple[string, long]]])]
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
    [System.Collections.Generic.List[System.Tuple[string, long]]]$Session,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ChatID = $Env:TG_CHAT_ID,

    [Parameter()]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Token = $Env:TG_BOT_TOKEN,

    [ValidateRange(16, 4096)]
    [int]$MaximumMessageLength = 4096,

    [Parameter(DontShow)]
    [AllowNull()]
    [object]$RateLimitContext
  )

  process {
    $null = $AsPlainText.IsPresent
    if ($null -eq $Session) { $Session = [System.Collections.Generic.List[System.Tuple[string, long]]]::new() }

    # Wrap the complete conditional output in an array. Otherwise PowerShell can
    # unwrap a single string, and indexing it sends only its first character.
    [string[]]$Messages = @(
      if ([string]::IsNullOrWhiteSpace($Message)) {
        # An empty desired state removes every message currently owned by this session.
      } elseif ($AsHtml) {
        Split-HtmlMessage -Html $Message -MaximumLength $MaximumMessageLength -LengthMode UTF16 -HtmlProfile Telegram
      } elseif ($AsMarkdown) {
        Split-MessageText -Message $Message -MaximumLength $MaximumMessageLength -LengthMode UTF16 -Format MarkdownV2
      } else {
        Split-MessageText -Message $Message -MaximumLength $MaximumMessageLength -LengthMode UTF16 -Format PlainText
      }
    )

    $CommonCount = [Math]::Min($Messages.Count, $Session.Count)
    for ($Index = 0; $Index -lt $CommonCount; $Index++) {
      if ($Messages[$Index] -ceq $Session[$Index].Item1) { continue }

      $WriteResult = Invoke-TelegramMessageWrite -Operation Update -Message $Messages[$Index] -MessageID $Session[$Index].Item2 `
        -AsHtml:$AsHtml -AsMarkdown:$AsMarkdown -ChatID $ChatID -Token $Token -RateLimitContext $RateLimitContext
      $Session[$Index] = [System.Tuple]::Create([string]$WriteResult.SentText, [long]$Session[$Index].Item2)
    }

    for ($Index = $CommonCount; $Index -lt $Messages.Count; $Index++) {
      $WriteResult = Invoke-TelegramMessageWrite -Operation New -Message $Messages[$Index] `
        -AsHtml:$AsHtml -AsMarkdown:$AsMarkdown -ChatID $ChatID -Token $Token -RateLimitContext $RateLimitContext
      [long]$MessageId = 0
      $RawMessageId = if ($WriteResult.Response -and $WriteResult.Response.PSObject.Properties['result'] -and $WriteResult.Response.result -and $WriteResult.Response.result.PSObject.Properties['message_id']) {
        $WriteResult.Response.result.message_id
      } else {
        $null
      }
      if ($null -eq $RawMessageId -or -not [long]::TryParse([string]$RawMessageId, [ref]$MessageId) -or $MessageId -le 0) {
        throw [System.InvalidOperationException]::new('Telegram sendMessage did not return a valid positive message_id.')
      }
      $Session.Add([System.Tuple]::Create([string]$WriteResult.SentText, $MessageId))
    }

    for ($Index = $Session.Count - 1; $Index -ge $Messages.Count; $Index--) {
      $null = Remove-TelegramMessage -MessageID $Session[$Index].Item2 -ChatID $ChatID -Token $Token -RateLimitContext $RateLimitContext
      $Session.RemoveAt($Index)
    }

    Write-Output -InputObject $Session -NoEnumerate
  }
}

if (Get-Command -Name Register-MessageQueueTransport -CommandType Function, Alias -ErrorAction Ignore) {
  $TelegramModulePaths = [Collections.Generic.List[string]]::new()
  foreach ($DepMod in @('Text', 'Web')) {
    $Loaded = Get-Module -Name $DepMod | Select-Object -First 1
    if ($Loaded -and $Loaded.Path) { $TelegramModulePaths.Add($Loaded.Path) }
  }
  $TelegramModulePaths.Add((Join-Path $PSScriptRoot 'Telegram.psm1'))
  Register-MessageQueueTransport `
    -Name 'Telegram' `
    -SendCommand 'Send-TelegramMessage' `
    -ModulePaths $TelegramModulePaths.ToArray() `
    -SessionType ([System.Collections.Generic.List[System.Tuple[string, long]]])
}

Export-ModuleMember -Function ConvertTo-TelegramEscapedCode, ConvertTo-TelegramEscapedText, ConvertFrom-TelegramMarkdownV2, Get-TelegramApiException, Get-TelegramRateLimitBucketSpec, Invoke-TelegramApi, Invoke-TelegramMessageWrite, New-TelegramMessage, Remove-TelegramMessage, Send-TelegramMessage, Update-TelegramMessage
