using module Microsoft.PowerShell.Utility

#Requires -Version 7.6

# SPDX-License-Identifier: Apache-2.0
# This module contains a checked-in ProxyCommand generated from
# Microsoft.PowerShell.Utility\Invoke-RestMethod. The generated parameter block
# is retained so GitHub requests support the same transport,
# timeout, proxy, certificate, session, output, and pipeline controls as the
# underlying PowerShell cmdlet. Its basis is
# [System.Management.Automation.ProxyCommand]::Create(
#   [System.Management.Automation.CommandMetadata]::new(
#     (Get-Command Microsoft.PowerShell.Utility\Invoke-RestMethod)))
# with the Token type and execution blocks modified below.

# Use the runner's defaults when present. Standalone imports work without them.
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }

# Forwarded help resolves the target in the caller, not in this module.
Import-Module Microsoft.PowerShell.Utility -Global -Cmdlet Invoke-RestMethod -ErrorAction Stop

function Test-GitHubApprovedApiOrigin {
  param ([AllowNull()][uri]$RequestUri)

  if ($null -eq $RequestUri -or -not $RequestUri.IsAbsoluteUri) { return $false }
  $AllowedHost = [string]::Equals($RequestUri.DnsSafeHost, 'api.github.com', [StringComparison]::OrdinalIgnoreCase) -or
    [string]::Equals($RequestUri.DnsSafeHost, 'uploads.github.com', [StringComparison]::OrdinalIgnoreCase)
  return ($RequestUri.Scheme -ceq 'https' -and
    $RequestUri.Port -eq 443 -and
    [string]::IsNullOrEmpty($RequestUri.UserInfo) -and
    $AllowedHost)
}

function Initialize-GitHubApiRequest {
  <#
  .SYNOPSIS
    Apply GitHub authentication and JSON defaults to REST method parameters.
  .DESCRIPTION
    Mutates the proxy's bound-parameter dictionary before Invoke-RestMethod is
    initialized. An explicit token takes precedence over GH_DUMPLINGS_TOKEN.
    Caller headers are preserved while the GitHub JSON media type is supplied
    when Accept is absent.
  .PARAMETER BoundParameters
    The mutable PSBoundParameters dictionary owned by Invoke-GitHubApi.
  #>
  param (
    [Parameter(Mandatory, HelpMessage = 'The mutable proxy parameter dictionary')]
    [System.Collections.IDictionary]$BoundParameters
  )

  # Remove the wrapper-only opt-out before the dictionary is forwarded to
  # Invoke-RestMethod, which does not define this parameter.
  $AllowNonGitHubUri = [bool]$BoundParameters['AllowNonGitHubUri']
  $null = $BoundParameters.Remove('AllowNonGitHubUri')

  # A bearer token must only be attached to the exact GitHub API origins. Host
  # suffix checks are avoided because names such as
  # api.github.com.example.org are controlled by an unrelated site. Preserving
  # authorization across redirects or unvalidated pagination links is likewise
  # opt-in because PowerShell's native redirect/link follower cannot validate
  # arbitrary destination origins before forwarding credentials.
  $RequestUri = $BoundParameters['Uri'] -as [uri]
  if (-not $AllowNonGitHubUri) {
    if (-not (Test-GitHubApprovedApiOrigin -RequestUri $RequestUri)) {
      $Origin = if ($RequestUri -and $RequestUri.IsAbsoluteUri) {
        "$($RequestUri.Scheme)://$($RequestUri.DnsSafeHost):$($RequestUri.Port)"
      } else {
        '[relative URI]'
      }
      throw "Refusing to send GitHub credentials to unapproved API origin '${Origin}'. Allowed origins are https://api.github.com and https://uploads.github.com. Use -AllowNonGitHubUri only for an endpoint you trust."
    }
    if ($BoundParameters['PreserveAuthorizationOnRedirect']) {
      throw 'Refusing to preserve GitHub authorization across redirects because the destination origin cannot be validated. Use -AllowNonGitHubUri only when every redirect target is trusted.'
    }
    if ($BoundParameters['FollowRelLink']) {
      throw 'Refusing to follow unvalidated pagination links with GitHub credentials because native -FollowRelLink bypasses per-hop origin validation. Use -AllowNonGitHubUri only when every pagination target is trusted.'
    }
  }

  # Preserve the project's existing plain-text token API while converting to
  # the SecureString required by Invoke-RestMethod's bearer authentication.
  $GitHubToken = $BoundParameters['Token']
  if ($null -eq $GitHubToken -and (Test-Path -LiteralPath Env:\GH_DUMPLINGS_TOKEN)) {
    $GitHubToken = $Env:GH_DUMPLINGS_TOKEN
  }
  if ($GitHubToken -is [string]) {
    if ([string]::IsNullOrWhiteSpace($GitHubToken)) { throw 'The GitHub API token is empty.' }
    $SecureGitHubToken = [securestring]::new()
    foreach ($Character in $GitHubToken.GetEnumerator()) { $SecureGitHubToken.AppendChar($Character) }
    $SecureGitHubToken.MakeReadOnly()
    $GitHubToken = $SecureGitHubToken
  } elseif ($GitHubToken -isnot [securestring]) {
    throw 'GitHub API authentication is unavailable. Run the request through Core\Index.ps1, pass -Token explicitly, or set GH_DUMPLINGS_TOKEN in this PowerShell process. Unauthenticated fallback is intentionally disabled because GitHub limits it to 60 requests per hour.'
  }

  $BoundParameters['Authentication'] = [Microsoft.PowerShell.Commands.WebAuthenticationType]::Bearer
  $BoundParameters['Token'] = $GitHubToken

  # Clone caller headers into a case-insensitive dictionary so Accept can be
  # defaulted without mutating a dictionary owned by the caller.
  $RequestHeaders = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
  if ($BoundParameters['Headers']) {
    foreach ($Header in $BoundParameters['Headers'].GetEnumerator()) {
      $RequestHeaders[[string]$Header.Key] = $Header.Value
    }
  }
  if (-not $RequestHeaders.ContainsKey('Accept')) { $RequestHeaders.Accept = 'application/vnd.github+json' }
  $BoundParameters['Headers'] = $RequestHeaders

  # GitHub's REST and GraphQL endpoints consume JSON. Existing string and byte
  # bodies pass through unchanged, while dictionaries receive deterministic
  # deep serialization before Invoke-RestMethod binds them.
  if ([string]::IsNullOrWhiteSpace([string]$BoundParameters['ContentType'])) {
    $BoundParameters['ContentType'] = 'application/json'
  }
  if ($BoundParameters['Body'] -is [System.Collections.IDictionary]) {
    $BoundParameters['Body'] = ConvertTo-Json -InputObject $BoundParameters['Body'] -Depth 100 -Compress -EscapeHandling EscapeNonAscii
  }

  # Always disable PowerShell's native uncapped Retry-After retry loop.
  # Reused WebRequestSession instances also retain positive MaximumRetryCount
  # when only -MaximumRetryCount 0 is bound, so clear the session count explicitly.
  $BoundParameters['MaximumRetryCount'] = 0
  $CallerWebSession = $BoundParameters['WebSession']
  if ($null -ne $CallerWebSession) {
    if (Get-Command -Name 'Disable-WebSessionNativeRetry' -CommandType Function, Alias -ErrorAction Ignore) {
      Disable-WebSessionNativeRetry -WebSession $CallerWebSession
    } elseif ($CallerWebSession -is [Microsoft.PowerShell.Commands.WebRequestSession] -and $CallerWebSession.MaximumRetryCount -gt 0) {
      $CallerWebSession.MaximumRetryCount = 0
    }
  }
}

$Script:GitHubTransportCommandOverride = $null
$Script:GitHubLimiterOverride = $null
$Script:GitHubSameOriginRedirectValidatorOverride = $null

function Test-GitHubSameOriginRedirectTarget {
  param (
    [Parameter(Mandatory)][uri]$CurrentUri,
    [Parameter(Mandatory)][uri]$TargetUri
  )

  if ($null -ne $Script:GitHubSameOriginRedirectValidatorOverride) {
    return [bool](& $Script:GitHubSameOriginRedirectValidatorOverride $CurrentUri $TargetUri)
  }
  return ((Test-GitHubApprovedApiOrigin -RequestUri $TargetUri) -and
    [string]::Equals($TargetUri.DnsSafeHost, $CurrentUri.DnsSafeHost, [StringComparison]::OrdinalIgnoreCase))
}

function Test-GitHubUnauthenticatedRateLimit {
  param (
    [AllowNull()][Nullable[int]]$StatusCode,
    [AllowNull()][string]$Message,
    [AllowNull()][string]$RateLimitRemaining,
    [AllowNull()][Nullable[int]]$RateLimitLimit,
    [AllowNull()][string]$EffectiveResource
  )

  if ($null -eq $StatusCode -or ([int]$StatusCode -notin @(403, 429))) { return $false }
  if (-not [string]::IsNullOrWhiteSpace($Message) -and
    $Message -imatch 'API rate limit exceeded for\s+[0-9a-f.:]+.*Authenticated requests get a higher rate limit') {
    return $true
  }
  if ($null -ne $RateLimitLimit -and [int]$RateLimitLimit -eq 60 -and
    [string]::Equals([string]$EffectiveResource, 'core', [StringComparison]::OrdinalIgnoreCase) -and
    ($RateLimitRemaining -ceq '0' -or (-not [string]::IsNullOrWhiteSpace($Message) -and $Message -imatch 'API rate limit exceeded'))) {
    return $true
  }
  return $false
}

function Copy-GitHubRequestHeader {
  param ([AllowNull()]$Headers)

  $Clone = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
  if ($Headers -is [System.Collections.IDictionary]) {
    foreach ($Entry in $Headers.GetEnumerator()) {
      $Clone[[string]$Entry.Key] = $Entry.Value
    }
  }
  return $Clone
}

function Invoke-GitHubTransportWithSafeRedirect {
  param (
    [Parameter(Mandatory)]$WrappedCommand,
    [Parameter(Mandatory)][hashtable]$RequestParams,
    [bool]$SupportsCaptureVars,
    [bool]$AllowNonGitHubUri,
    [AllowNull()][Nullable[int]]$CallerMaxRedirection,
    [Parameter(Mandatory)][hashtable]$AttemptState
  )

  $AttemptState['SentAuthenticated'] = $true
  $AttemptState['FinalUri'] = [uri]$RequestParams['Uri']
  $AttemptState['ResponseHeaders'] = $null
  $AttemptState['StatusCode'] = $null
  $AttemptState['Session'] = $null

  $CommandSupportsMaxRedir = ($WrappedCommand -is [Management.Automation.CommandInfo]) -and
    $WrappedCommand.Parameters.ContainsKey('MaximumRedirection')
  $UseSafeRedirectLoop = $CommandSupportsMaxRedir -and ((-not $AllowNonGitHubUri) -or ($null -ne $Script:GitHubSameOriginRedirectValidatorOverride))

  if (-not $UseSafeRedirectLoop) {
    $__GitHubRespHeaders = $null
    $__GitHubStatusCode = $null
    $__GitHubSession = $null
    try {
      $RawItems = @(& $WrappedCommand @RequestParams)
      if ($SupportsCaptureVars) {
        $AttemptState['ResponseHeaders'] = $__GitHubRespHeaders
        $AttemptState['StatusCode'] = $__GitHubStatusCode
        $AttemptState['Session'] = $__GitHubSession
      }
      return $RawItems
    } finally {
      if ($SupportsCaptureVars) {
        if ($null -ne $__GitHubRespHeaders) { $AttemptState['ResponseHeaders'] = $__GitHubRespHeaders }
        if ($null -ne $__GitHubStatusCode) { $AttemptState['StatusCode'] = $__GitHubStatusCode }
        if ($null -ne $__GitHubSession) { $AttemptState['Session'] = $__GitHubSession }
      }
    }
  }

  $MaxHops = if ($null -ne $CallerMaxRedirection) { [int]$CallerMaxRedirection } else { 5 }
  $HopParams = @{}
  foreach ($Entry in $RequestParams.GetEnumerator()) {
    $HopParams[$Entry.Key] = $Entry.Value
  }
  if ($HopParams.ContainsKey('Headers')) {
    $HopParams['Headers'] = Copy-GitHubRequestHeader -Headers $HopParams['Headers']
  }

  $TargetOutFile = if ($HopParams.ContainsKey('OutFile') -and -not [string]::IsNullOrWhiteSpace([string]$HopParams['OutFile'])) { [string]$HopParams['OutFile'] } else { $null }
  $HasResume = [bool]($HopParams.ContainsKey('Resume') -and $HopParams['Resume'])
  $HasSkipHttpError = [bool]($HopParams.ContainsKey('SkipHttpErrorCheck') -and $HopParams['SkipHttpErrorCheck'])
  if ($TargetOutFile -and $HasResume -and $HasSkipHttpError) {
    throw 'Combining -OutFile, -Resume, and -SkipHttpErrorCheck with safe redirect handling is not supported.'
  }
  $ResolvedOut = $null
  $UseTempOutFile = $false
  $StageFile = $null
  if (-not [string]::IsNullOrWhiteSpace($TargetOutFile)) {
    $ResolvedOut = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TargetOutFile)
    if (-not $HasResume -and -not (Test-Path -LiteralPath $ResolvedOut -PathType Container)) {
      $UseTempOutFile = $true
      $OutDir = [IO.Path]::GetDirectoryName($ResolvedOut)
      if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = $PWD.ProviderPath }
      $StageFile = Join-Path $OutDir ".dumplings-gh-hop-$([guid]::NewGuid().ToString('N')).tmp"
    }
  }

  try {
    for ($Hop = 0; $Hop -le $MaxHops; $Hop++) {
      $CurrentUri = [uri]$HopParams['Uri']
      $AttemptState['FinalUri'] = $CurrentUri
      $HopParams['MaximumRedirection'] = 0
      $HopParams['ErrorAction'] = 'Stop'
      if ($UseTempOutFile) {
        $HopParams['OutFile'] = $StageFile
      }

      $__GitHubRespHeaders = $null
      $__GitHubStatusCode = $null
      $__GitHubSession = $null
      try {
        $RawItems = @(& $WrappedCommand @HopParams)
        if ($SupportsCaptureVars) {
          $AttemptState['ResponseHeaders'] = $__GitHubRespHeaders
          $AttemptState['StatusCode'] = $__GitHubStatusCode
          $AttemptState['Session'] = $__GitHubSession
        }
        if ($UseTempOutFile -and (Test-Path -LiteralPath $StageFile -PathType Leaf)) {
          Move-Item -LiteralPath $StageFile -Destination $ResolvedOut -Force
        }
        return $RawItems
      } catch {
        if ($UseTempOutFile -and (Test-Path -LiteralPath $StageFile -PathType Leaf)) {
          Remove-Item -LiteralPath $StageFile -Force -ErrorAction Ignore
        }
        if ($SupportsCaptureVars) {
          $AttemptState['ResponseHeaders'] = $__GitHubRespHeaders
          $AttemptState['StatusCode'] = $__GitHubStatusCode
          $AttemptState['Session'] = $__GitHubSession
        }

        $RedirectStatus = $null
        $LocationRaw = $null
        if ($_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException] -and $null -ne $_.Exception.Response) {
          $Code = [int]$_.Exception.Response.StatusCode
          if ($Code -in @(301, 302, 303, 307, 308) -and $null -ne $_.Exception.Response.Headers.Location) {
            $RedirectStatus = $Code
            $LocationRaw = $_.Exception.Response.Headers.Location.OriginalString
          }
        } elseif ($_.FullyQualifiedErrorId -like 'MaximumRedirectExceeded*' -and $null -ne $__GitHubStatusCode) {
          $Code = [int]$__GitHubStatusCode
          if ($Code -in @(301, 302, 303, 307, 308)) {
            $LocHdr = Get-GitHubHeaderFirstValue -Headers $__GitHubRespHeaders -Name 'Location'
            if (-not [string]::IsNullOrWhiteSpace($LocHdr)) {
              $RedirectStatus = $Code
              $LocationRaw = $LocHdr
            }
          }
        }

        if ($null -eq $RedirectStatus -or [string]::IsNullOrWhiteSpace($LocationRaw) -or $Hop -ge $MaxHops) {
          throw
        }

        $NextUri = [uri]::new($CurrentUri, $LocationRaw)
        $CurrentMethod = if ($HopParams.ContainsKey('CustomMethod') -and -not [string]::IsNullOrWhiteSpace([string]$HopParams['CustomMethod'])) {
          [string]$HopParams['CustomMethod']
        } elseif ($HopParams.ContainsKey('Method') -and -not [string]::IsNullOrWhiteSpace([string]$HopParams['Method'])) {
          [string]$HopParams['Method']
        } else {
          'Get'
        }
        $PreserveMethod = [bool]($HopParams.ContainsKey('PreserveHttpMethodOnRedirect') -and $HopParams['PreserveHttpMethodOnRedirect'])
        $StripBody = $false
        if ($RedirectStatus -eq 303) {
          if (-not [string]::Equals($CurrentMethod, 'Head', [StringComparison]::OrdinalIgnoreCase)) {
            $CurrentMethod = 'Get'
            $StripBody = $true
          }
        } elseif ($RedirectStatus -in @(301, 302) -and -not $PreserveMethod) {
          if ([string]::Equals($CurrentMethod, 'Post', [StringComparison]::OrdinalIgnoreCase)) {
            $CurrentMethod = 'Get'
            $StripBody = $true
          }
        }

        $StayAuthenticated = [bool]$AttemptState['SentAuthenticated'] -and
          (Test-GitHubSameOriginRedirectTarget -CurrentUri $CurrentUri -TargetUri $NextUri)

        if ($StripBody) {
          $HopParams['Method'] = [Microsoft.PowerShell.Commands.WebRequestMethod]::Get
          foreach ($BodyKey in @('CustomMethod', 'Body', 'Form', 'InFile', 'ContentType', 'TransferEncoding')) {
            $null = $HopParams.Remove($BodyKey)
          }
        }

        if ($StayAuthenticated) {
          $HopParams['Uri'] = $NextUri
          continue
        }

        if (-not $NextUri.IsAbsoluteUri -or -not [string]::IsNullOrEmpty($NextUri.UserInfo)) {
          throw "Refusing to follow GitHub redirect to unsupported target URI '$NextUri'."
        }
        $AllowInsecure = [bool]($HopParams.ContainsKey('AllowInsecureRedirect') -and $HopParams['AllowInsecureRedirect'])
        if ($NextUri.Scheme -cne 'https' -and -not ($AllowInsecure -and $NextUri.Scheme -ceq 'http')) {
          throw "Refusing to follow insecure cross-origin redirect from GitHub API to '$($NextUri.Scheme)://$($NextUri.DnsSafeHost)'."
        }

        $HasBodyPayload = ($HopParams.ContainsKey('Body') -and $null -ne $HopParams['Body']) -or
          ($HopParams.ContainsKey('Form') -and $null -ne $HopParams['Form']) -or
          ($HopParams.ContainsKey('InFile') -and -not [string]::IsNullOrWhiteSpace([string]$HopParams['InFile']))
        if (($CurrentMethod -notin @('Get', 'Head')) -or $HasBodyPayload) {
          throw "Refusing to follow cross-origin HTTP $RedirectStatus redirect for $CurrentMethod request with payload or non-GET/HEAD method."
        }

        # Permanently strip credentials, session, and auth headers for the remainder of this redirect chain.
        $AttemptState['SentAuthenticated'] = $false
        foreach ($SensitiveKey in @('Authentication', 'Token', 'WebSession', 'Credential', 'UseDefaultCredentials', 'Certificate', 'CertificateThumbprint', 'PreserveAuthorizationOnRedirect', 'FollowRelLink', 'MaximumFollowRelLink')) {
          $null = $HopParams.Remove($SensitiveKey)
        }
        $CleanHeaders = Copy-GitHubRequestHeader -Headers $HopParams['Headers']
        foreach ($SensitiveHeader in @('Authorization', 'Proxy-Authorization', 'Cookie')) {
          $null = $CleanHeaders.Remove($SensitiveHeader)
        }
        $HopParams['Headers'] = $CleanHeaders
        $HopParams['Uri'] = $NextUri
      }
    }
  } finally {
    if ($UseTempOutFile -and $StageFile -and (Test-Path -LiteralPath $StageFile -PathType Leaf)) {
      Remove-Item -LiteralPath $StageFile -Force -ErrorAction Ignore
    }
  }
}

function Get-GitHubTokenFingerprint {
  param ([Parameter(Mandatory)][securestring]$Token)

  $Bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Token)
  try {
    $Plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($Bstr)
    $Bytes = [Text.Encoding]::UTF8.GetBytes($Plain)
    try {
      $Hash = [Security.Cryptography.SHA256]::HashData($Bytes)
      return [Convert]::ToHexString($Hash).ToLowerInvariant()
    } finally {
      [Array]::Clear($Bytes, 0, $Bytes.Length)
    }
  } finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($Bstr)
  }
}

function Get-GitHubRequestClassification {
  param (
    [Parameter(Mandatory)][uri]$Uri,
    [Parameter(Mandatory)][string]$Method,
    [AllowNull()]$Body,
    [bool]$ExpectingPipelineInput = $false
  )

  $NormalizedPath = $Uri.AbsolutePath.TrimEnd('/')
  $Resource = if ($NormalizedPath -ceq '/graphql') {
    'graphql'
  } elseif ($NormalizedPath -cmatch '^/search/code(?:/|$)') {
    'code_search'
  } elseif ($NormalizedPath -cmatch '^/search(?:/|$)') {
    'search'
  } else {
    'core'
  }

  $IsMutation = $false
  if ($Resource -ceq 'graphql') {
    $QueryText = $null
    $OperationName = $null
    if ($Body -is [Collections.IDictionary]) {
      if ($null -ne $Body['query']) { $QueryText = [string]$Body['query'] }
      if ($null -ne $Body['operationName']) { $OperationName = [string]$Body['operationName'] }
    } elseif ($Body -is [string] -and -not [string]::IsNullOrWhiteSpace($Body)) {
      try {
        $Parsed = $Body | ConvertFrom-Json -Depth 16 -ErrorAction Stop
        if ($Parsed) {
          if ($Parsed.PSObject.Properties['query']) { $QueryText = [string]$Parsed.query }
          if ($Parsed.PSObject.Properties['operationName']) { $OperationName = [string]$Parsed.operationName }
        }
      } catch {}
    }

    if (-not $ExpectingPipelineInput -and -not [string]::IsNullOrWhiteSpace($QueryText)) {
      # Strip GraphQL block strings, quoted strings, and line comments before inspecting operation keywords.
      $Sanitized = [regex]::Replace($QueryText, '"""(?:\\"""|[\s\S])*?"""|"(?:\\.|[^"\\])*"|#[^\r\n]*', ' ')
      # Any document containing mutation or subscription anywhere is conservatively classified as a mutation,
      # preventing multi-operation documents (e.g. `query Read {...} mutation Write {...}` with operationName='Write')
      # from ever being auto-replayed.
      if ($Sanitized -cmatch '\b(?:mutation|subscription)\b') {
        $IsMutation = $true
      } else {
        $Trimmed = $Sanitized.TrimStart()
        $IsMutation = -not ($Trimmed -cmatch '\A(?:query\b|fragment\b|\{)')
      }
    } else {
      $IsMutation = $true
    }
  } else {
    $IsMutation = $Method -notin @('Get', 'Head', 'Options')
  }

  return @{
    Resource   = $Resource
    IsMutation = $IsMutation
    Lane       = if ($IsMutation) { 'mutation' } else { 'read' }
  }
}

function Get-GitHubRateLimitBucketPlan {
  param (
    [Parameter(Mandatory)][string]$TokenFingerprint,
    [Parameter(Mandatory)][Collections.IDictionary]$Classification
  )

  if (-not (Get-Command -Name 'Get-NetworkHttpPolicy' -CommandType Function, Alias -ErrorAction Ignore)) { return $null }

  $GlobalPolicy = Get-NetworkHttpPolicy -Name 'github.global'
  $ResourceName = [string]$Classification['Resource']
  $ResourcePolicy = Get-NetworkHttpPolicy -Name "github.${ResourceName}"
  $LaneName = [string]$Classification['Lane']
  $LanePolicy = Get-NetworkHttpPolicy -Name "github.${LaneName}"

  $GlobalBucketId = "github:cred:${TokenFingerprint}:global"
  $ResourceBucketId = "github:cred:${TokenFingerprint}:resource:${ResourceName}"
  $LaneBucketId = "github:cred:${TokenFingerprint}:lane:${LaneName}"

  $Buckets = @(
    @{
      BucketId               = $GlobalBucketId
      MaxConcurrency         = $GlobalPolicy.MaxConcurrency
      MinimumIntervalSeconds = $GlobalPolicy.MinimumIntervalSeconds
      SpacingMode            = $GlobalPolicy.SpacingMode
      MaxRequestsPerWindow   = $GlobalPolicy.MaxRequestsPerWindow
      WindowSeconds          = $GlobalPolicy.WindowSeconds
    }
    @{
      BucketId               = $ResourceBucketId
      MaxConcurrency         = $ResourcePolicy.MaxConcurrency
      MinimumIntervalSeconds = $ResourcePolicy.MinimumIntervalSeconds
      SpacingMode            = $ResourcePolicy.SpacingMode
      MaxRequestsPerWindow   = $ResourcePolicy.MaxRequestsPerWindow
      WindowSeconds          = $ResourcePolicy.WindowSeconds
    }
    @{
      BucketId               = $LaneBucketId
      MaxConcurrency         = $LanePolicy.MaxConcurrency
      MinimumIntervalSeconds = $LanePolicy.MinimumIntervalSeconds
      SpacingMode            = $LanePolicy.SpacingMode
      MaxRequestsPerWindow   = $LanePolicy.MaxRequestsPerWindow
      WindowSeconds          = $LanePolicy.WindowSeconds
    }
  )

  # Lane policy defines the baseline wait budget; any explicit stricter override on resource or global policy is honored.
  $EffectiveMaxDelay = [int]$LanePolicy.MaximumRetryDelaySeconds
  $EffectiveMaxTotal = [int]$LanePolicy.MaximumTotalRetryDelaySeconds
  foreach ($OtherPolicy in @($ResourcePolicy, $GlobalPolicy)) {
    if ($null -ne $OtherPolicy['ExplicitMaximumRetryDelaySeconds']) {
      $EffectiveMaxDelay = [Math]::Min($EffectiveMaxDelay, [int]$OtherPolicy['ExplicitMaximumRetryDelaySeconds'])
    }
    if ($null -ne $OtherPolicy['ExplicitMaximumTotalRetryDelay']) {
      $EffectiveMaxTotal = [Math]::Min($EffectiveMaxTotal, [int]$OtherPolicy['ExplicitMaximumTotalRetryDelay'])
    }
  }

  return @{
    TokenFingerprint              = $TokenFingerprint
    GlobalBucketId                = $GlobalBucketId
    ResourceBucketId              = $ResourceBucketId
    LaneBucketId                  = $LaneBucketId
    Buckets                       = $Buckets
    MaximumRetryDelaySeconds      = $EffectiveMaxDelay
    MaximumTotalRetryDelaySeconds = $EffectiveMaxTotal
  }
}

function Get-GitHubHeaderFirstValue {
  param (
    [AllowNull()]$Headers,
    [Parameter(Mandatory)][string]$Name
  )

  if ($null -eq $Headers) { return $null }
  if ($Headers -is [Collections.IDictionary]) {
    foreach ($Key in $Headers.Keys) {
      if ([string]::Equals([string]$Key, $Name, [StringComparison]::OrdinalIgnoreCase)) {
        $Val = $Headers[$Key]
        if ($Val -is [Collections.IEnumerable] -and $Val -isnot [string]) {
          foreach ($Item in $Val) { if ($null -ne $Item) { return [string]$Item } }
          return $null
        }
        if ($null -ne $Val) { return [string]$Val }
        return $null
      }
    }
    return $null
  }
  try {
    return ($Headers.GetValues($Name) | Select-Object -First 1)
  } catch {
    return $null
  }
}

function Resolve-GitHubHeaderRateLimitSeconds {
  param (
    [AllowNull()][string]$RetryAfter,
    [AllowNull()][string]$RateLimitRemaining,
    [AllowNull()][string]$RateLimitReset,
    [bool]$IsSecondaryRateLimit = $false,
    [datetimeoffset]$NowUtc = [datetimeoffset]::UtcNow
  )

  $ParsedRetryAfter = $null
  if (-not [string]::IsNullOrWhiteSpace($RetryAfter)) {
    if (Get-Command -Name 'Resolve-HttpRetryAfterSeconds' -CommandType Function, Alias -ErrorAction Ignore) {
      $ParsedRetryAfter = Resolve-HttpRetryAfterSeconds -HeaderValue $RetryAfter -UtcNow $NowUtc
    } else {
      $ParsedVal = 0.0
      if ([double]::TryParse($RetryAfter.Trim(), [Globalization.NumberStyles]::AllowDecimalPoint, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedVal) -and $ParsedVal -ge 0) {
        $ParsedRetryAfter = $ParsedVal
      }
    }
  }

  $ParsedResetSeconds = $null
  $ResetUtc = $null
  if (-not [string]::IsNullOrWhiteSpace($RateLimitReset)) {
    $Epoch = 0L
    if ([long]::TryParse($RateLimitReset.Trim(), [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Epoch)) {
      try { $ResetUtc = [DateTimeOffset]::FromUnixTimeSeconds($Epoch) } catch {}
    }
    if (Get-Command -Name 'Resolve-HttpRateLimitResetSeconds' -CommandType Function, Alias -ErrorAction Ignore) {
      $ParsedResetSeconds = Resolve-HttpRateLimitResetSeconds -HeaderValue $RateLimitReset -UtcNow $NowUtc
    } elseif ($null -ne $ResetUtc) {
      $ParsedResetSeconds = [Math]::Max(0.0, [Math]::Ceiling(($ResetUtc - $NowUtc).TotalSeconds))
    }
  }

  # Honor the later applicable server deadline when both Retry-After and exhausted-quota reset are present.
  $CooldownSeconds = 0.0
  if ($null -ne $ParsedRetryAfter -and $ParsedRetryAfter -gt 0) {
    $CooldownSeconds = [Math]::Max($CooldownSeconds, [double]$ParsedRetryAfter)
  }
  if (($RateLimitRemaining -ceq '0' -or -not $IsSecondaryRateLimit) -and $null -ne $ParsedResetSeconds -and $ParsedResetSeconds -gt 0) {
    $CooldownSeconds = [Math]::Max($CooldownSeconds, [double]$ParsedResetSeconds)
  }
  if ($CooldownSeconds -le 0.0) {
    $CooldownSeconds = 60.0
  }

  return @{
    ParsedRetryAfter   = $ParsedRetryAfter
    ParsedResetSeconds = $ParsedResetSeconds
    ResetUtc           = $ResetUtc
    CooldownSeconds    = $CooldownSeconds
  }
}

function Resolve-GitHubCooldownMetadata {
  param (
    [AllowNull()][Collections.IDictionary]$ErrorMeta,
    [AllowNull()][Collections.IDictionary]$BucketPlan,
    [bool]$SentAuthenticated = $true
  )

  if (-not $SentAuthenticated -or $null -eq $ErrorMeta -or -not [bool]$ErrorMeta['IsRateLimited'] -or $null -eq $BucketPlan) {
    return @{ BucketIds = @(); CooldownSeconds = $null }
  }
  if ([bool]$ErrorMeta['IsUnauthenticatedRateLimit']) {
    return @{ BucketIds = @(); CooldownSeconds = $null }
  }

  $CooldownSec = $ErrorMeta['CooldownSeconds']
  if ($null -eq $CooldownSec -or [double]$CooldownSec -le 0) {
    $CooldownSec = 60.0
  }

  $TargetBuckets = [Collections.Generic.List[string]]::new()
  if ([bool]$ErrorMeta['IsSecondaryRateLimit']) {
    # GitHub shares secondary rate limits across REST and GraphQL on a credential.
    $TargetBuckets.Add([string]$BucketPlan['GlobalBucketId'])
  } else {
    # Always include the rejecting request's own resource bucket so subsequent retries observe the cooldown,
    # plus any distinct resource bucket reported by GitHub's x-ratelimit-resource header.
    $RequestResourceBucket = [string]$BucketPlan['ResourceBucketId']
    if (-not [string]::IsNullOrWhiteSpace($RequestResourceBucket)) {
      $TargetBuckets.Add($RequestResourceBucket)
    }
    $ResName = [string]$ErrorMeta['Resource']
    if (-not [string]::IsNullOrWhiteSpace($ResName)) {
      $NormRes = switch ($ResName.ToLowerInvariant()) {
        'graphql' { 'graphql' }
        'code_search' { 'code_search' }
        'search' { 'search' }
        default { 'core' }
      }
      $HeaderBucket = "github:cred:$($BucketPlan['TokenFingerprint']):resource:${NormRes}"
      if ($HeaderBucket -cne $RequestResourceBucket) {
        $TargetBuckets.Add($HeaderBucket)
      }
    }
  }

  return @{
    BucketIds       = $TargetBuckets.ToArray()
    CooldownSeconds = [double]$CooldownSec
  }
}

function Test-GitHubTransientReadFailure {
  param (
    [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
    [AllowNull()][Collections.IDictionary]$ErrorMeta
  )

  if ($ErrorMeta) {
    if ([bool]$ErrorMeta['IsRateLimited']) { return 'RateLimited' }
    $Status = $ErrorMeta['StatusCode']
    if ($null -ne $Status) {
      $Code = [int]$Status
      if ($Code -eq 408 -or ($Code -ge 500 -and $Code -lt 600)) { return 'Transient' }
      return $null
    }
  }

  for ($Cause = $ErrorRecord.Exception; $null -ne $Cause; $Cause = $Cause.InnerException) {
    if ($Cause -is [TimeoutException] -or $Cause -is [System.Threading.Tasks.TaskCanceledException] -or
      $Cause -is [System.Net.Http.HttpRequestException]) {
      return 'Transient'
    }
  }
  return $null
}

function ConvertTo-GitHubApiException {
  <#
  .SYNOPSIS
    Format a failed GitHub API request as one deterministic exception.
  .PARAMETER ErrorRecord
    The terminating error emitted by Invoke-RestMethod.
  .PARAMETER Uri
    The GitHub API endpoint that failed.
  .PARAMETER Method
    The HTTP method used for the request.
  .OUTPUTS
    System.InvalidOperationException containing available HTTP and GitHub error evidence.
  #>
  [OutputType([System.InvalidOperationException])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The Invoke-RestMethod error record')]
    [System.Management.Automation.ErrorRecord]$ErrorRecord,

    [Parameter(Mandatory, HelpMessage = 'The GitHub API endpoint')]
    [uri]$Uri,

    [Parameter(Mandatory, HelpMessage = 'The HTTP request method')]
    [string]$Method
  )

  $Response = $ErrorRecord.Exception.Response
  $Status = if ($Response -and $null -ne $Response.StatusCode) {
    $ReasonPhrase = [string]$Response.ReasonPhrase
    "HTTP $([int]$Response.StatusCode)$([string]::IsNullOrWhiteSpace($ReasonPhrase) ? '' : " ${ReasonPhrase}")"
  }

  # PowerShell puts GitHub's JSON error body in ErrorDetails. A malformed or
  # non-JSON body must not mask the original transport exception.
  $Payload = $null
  if (-not [string]::IsNullOrWhiteSpace($ErrorRecord.ErrorDetails.Message)) {
    try { $Payload = $ErrorRecord.ErrorDetails.Message | ConvertFrom-Json -Depth 100 } catch {}
  }

  $PayloadMessage = $null
  $PayloadErrors = @()
  $DocumentationUrl = $null
  if ($null -ne $Payload) {
    $PayloadMessageProperty = $Payload.PSObject.Properties['message']
    if ($PayloadMessageProperty) { $PayloadMessage = [string]$PayloadMessageProperty.Value }
    $PayloadErrorsProperty = $Payload.PSObject.Properties['errors']
    if ($PayloadErrorsProperty) { $PayloadErrors = @($PayloadErrorsProperty.Value) }
    $DocumentationProperty = $Payload.PSObject.Properties['documentation_url']
    if ($DocumentationProperty) { $DocumentationUrl = [string]$DocumentationProperty.Value }
  }
  $Message = [string]($PayloadMessage ?? $ErrorRecord.Exception.Message)

  # GitHub validation errors may be strings or objects. Keep only documented
  # fields and tolerate null or partially populated array entries.
  $Details = [System.Collections.Generic.List[string]]::new()
  foreach ($Item in $PayloadErrors) {
    if ($null -eq $Item) { continue }
    if ($Item -is [string]) {
      if (-not [string]::IsNullOrWhiteSpace($Item)) { $Details.Add($Item) }
      continue
    }

    $Fields = foreach ($Name in @('resource', 'field', 'code', 'message', 'value')) {
      $Property = $Item.PSObject.Properties[$Name]
      if ($Property -and $null -ne $Property.Value -and -not [string]::IsNullOrWhiteSpace([string]$Property.Value)) {
        "${Name}=$($Property.Value)"
      }
    }
    if ($Fields) { $Details.Add(($Fields -join ', ')) }
  }

  $StatusCode = if ($Response -and $null -ne $Response.StatusCode) { [int]$Response.StatusCode } else { $null }
  $RequestId = $null
  $RateLimitLimit = $null
  $RateLimitRemaining = $null
  $RateLimitReset = $null
  $RateLimitResource = $null
  $RetryAfter = $null
  if ($Response -and $Response.Headers) {
    try { $RequestId = ($Response.Headers.GetValues('x-github-request-id') | Select-Object -First 1) } catch {}
    try { $RateLimitLimit = ($Response.Headers.GetValues('x-ratelimit-limit') | Select-Object -First 1) } catch {}
    try { $RateLimitRemaining = ($Response.Headers.GetValues('x-ratelimit-remaining') | Select-Object -First 1) } catch {}
    try { $RateLimitReset = ($Response.Headers.GetValues('x-ratelimit-reset') | Select-Object -First 1) } catch {}
    try { $RateLimitResource = ($Response.Headers.GetValues('x-ratelimit-resource') | Select-Object -First 1) } catch {}
    try { $RetryAfter = ($Response.Headers.GetValues('retry-after') | Select-Object -First 1) } catch {}
  }
  $ParsedRateLimitLimit = $null
  if (-not [string]::IsNullOrWhiteSpace([string]$RateLimitLimit)) {
    $ParsedLimitInt = 0
    if ([int]::TryParse(([string]$RateLimitLimit).Trim(), [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ParsedLimitInt) -and $ParsedLimitInt -gt 0) {
      $ParsedRateLimitLimit = $ParsedLimitInt
    }
  }

  $ResetUtc = $null
  $Segments = [System.Collections.Generic.List[string]]::new()
  if ($Status) { $Segments.Add($Status) }
  if (-not [string]::IsNullOrWhiteSpace($Message)) { $Segments.Add($Message) }
  if ($Details.Count -gt 0) { $Segments.Add("errors: $($Details -join '; ')") }
  if (-not [string]::IsNullOrWhiteSpace($DocumentationUrl)) { $Segments.Add("documentation: ${DocumentationUrl}") }
  if (-not [string]::IsNullOrWhiteSpace($RequestId)) { $Segments.Add("request ID: ${RequestId}") }
  if (-not [string]::IsNullOrWhiteSpace([string]$RateLimitRemaining)) { $Segments.Add("rate limit remaining: ${RateLimitRemaining}") }
  if (-not [string]::IsNullOrWhiteSpace([string]$RateLimitReset)) {
    $ResetSeconds = 0L
    $ResetDescription = [string]$RateLimitReset
    if ([long]::TryParse([string]$RateLimitReset, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$ResetSeconds)) {
      try {
        $ResetUtc = [DateTimeOffset]::FromUnixTimeSeconds($ResetSeconds)
        $ResetDescription = $ResetUtc.UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss ''UTC''', [Globalization.CultureInfo]::InvariantCulture)
      } catch {}
    }
    $Segments.Add("rate limit resets: ${ResetDescription}")
  }
  if (-not [string]::IsNullOrWhiteSpace([string]$RetryAfter)) { $Segments.Add("retry after: ${RetryAfter} seconds") }

  $Diagnostic = "GitHub API request $($Method.ToUpperInvariant()) $Uri failed"
  if ($Segments.Count -gt 0) { $Diagnostic += ": $($Segments -join ' | ')" }

  $NowUtc = [DateTimeOffset]::UtcNow
  $Timing = Resolve-GitHubHeaderRateLimitSeconds -RetryAfter ([string]$RetryAfter) -RateLimitRemaining ([string]$RateLimitRemaining) -RateLimitReset ([string]$RateLimitReset) -IsSecondaryRateLimit:$false -NowUtc $NowUtc
  $ParsedRetryAfter = $Timing.ParsedRetryAfter

  $DefaultResource = if ($Uri.AbsolutePath.TrimEnd('/') -ceq '/graphql') { 'graphql' } elseif ($Uri.AbsolutePath -cmatch '^/search/code(?:/|$)') { 'code_search' } elseif ($Uri.AbsolutePath -cmatch '^/search(?:/|$)') { 'search' } else { 'core' }
  $EffectiveResource = if (-not [string]::IsNullOrWhiteSpace([string]$RateLimitResource)) { [string]$RateLimitResource } else { $DefaultResource }

  # Evaluate explicit anonymous IP rate limits BEFORE generic 403 + Retry-After secondary inference
  # so an unauthenticated response can never poison the authenticated credential's global or resource bucket.
  $IsUnauthenticatedRateLimit = Test-GitHubUnauthenticatedRateLimit `
    -StatusCode $StatusCode `
    -Message $Message `
    -RateLimitRemaining ([string]$RateLimitRemaining) `
    -RateLimitLimit $ParsedRateLimitLimit `
    -EffectiveResource $EffectiveResource

  $IsSecondaryRateLimit = (-not $IsUnauthenticatedRateLimit) -and ($StatusCode -in @(403, 429)) -and (
    ($Message -imatch 'secondary rate limit|abuse detection') -or
    ($DocumentationUrl -imatch 'secondary-rate-limits') -or
    ($StatusCode -eq 403 -and $null -ne $ParsedRetryAfter)
  )
  $IsPrimaryRateLimit = ($StatusCode -in @(403, 429)) -and (-not $IsSecondaryRateLimit) -and (
    $IsUnauthenticatedRateLimit -or
    ($RateLimitRemaining -ceq '0') -or
    ($StatusCode -eq 429) -or
    ($Message -imatch 'API rate limit exceeded')
  )
  $IsRateLimited = $IsSecondaryRateLimit -or $IsPrimaryRateLimit
  $IsPermissionDenied = ($StatusCode -in @(401, 403)) -and (-not $IsRateLimited)

  $CooldownSeconds = $null
  if ($IsRateLimited) {
    $FinalTiming = Resolve-GitHubHeaderRateLimitSeconds -RetryAfter ([string]$RetryAfter) -RateLimitRemaining ([string]$RateLimitRemaining) -RateLimitReset ([string]$RateLimitReset) -IsSecondaryRateLimit:$IsSecondaryRateLimit -NowUtc $NowUtc
    $CooldownSeconds = $FinalTiming.CooldownSeconds
    if ($null -eq $ResetUtc) { $ResetUtc = $FinalTiming.ResetUtc }
  }

  $Exception = if ($IsRateLimited -and ([System.Management.Automation.PSTypeName]'Dumplings.Networking.NetworkRateLimitException').Type) {
    [Dumplings.Networking.NetworkRateLimitException]::new(
      $Diagnostic,
      $ErrorRecord.Exception,
      $StatusCode,
      $CooldownSeconds,
      $ResetUtc,
      $EffectiveResource,
      $null,
      $IsSecondaryRateLimit,
      $false,
      $(if ($IsSecondaryRateLimit) { 'SecondaryRateLimit' } else { 'PrimaryRateLimit' })
    )
  } else {
    [System.InvalidOperationException]::new($Diagnostic, $ErrorRecord.Exception)
  }

  $Exception.Data['GitHubError'] = @{
    StatusCode                 = $StatusCode
    IsRateLimited              = $IsRateLimited
    IsSecondaryRateLimit       = $IsSecondaryRateLimit
    IsPrimaryRateLimit         = $IsPrimaryRateLimit
    IsUnauthenticatedRateLimit = $IsUnauthenticatedRateLimit
    IsPermissionDenied         = $IsPermissionDenied
    RateLimitLimit             = $ParsedRateLimitLimit
    CooldownSeconds            = $CooldownSeconds
    RetryAfterSeconds          = $ParsedRetryAfter
    ResetUtc                   = $ResetUtc
    Resource                   = $EffectiveResource
    RequestId                  = $RequestId
  }
  return $Exception
}

function Write-GitHubApiResponse {
  <#
  .SYNOPSIS
    Validate GraphQL errors and emit a GitHub API response.
  .DESCRIPTION
    GitHub GraphQL reports application failures through an errors array while
    retaining HTTP status 200. This helper turns those failures into terminating
    exceptions and otherwise preserves Invoke-RestMethod pipeline output.
  .PARAMETER InputObject
    The parsed response returned by Invoke-RestMethod.
  .PARAMETER Uri
    The GitHub endpoint used for diagnostic context.
  #>
  param (
    [Parameter(Mandatory, ValueFromPipeline, HelpMessage = 'The parsed GitHub response')]
    [AllowNull()]
    $InputObject,

    [Parameter(Mandatory, HelpMessage = 'The GitHub API endpoint')]
    [uri]$Uri,

    [AllowNull()]
    $ResponseHeaders
  )

  process {
    if ($null -eq $InputObject) { return }

    # Only GraphQL endpoints use HTTP 200 with an application-level errors
    # collection. REST payloads are left untouched even if they expose an
    # unrelated property with the same name.
    if ($Uri.AbsolutePath.TrimEnd('/') -eq '/graphql') {
      $ErrorsProperty = $InputObject.PSObject.Properties['errors']
      if ($ErrorsProperty -and @($ErrorsProperty.Value).Count -gt 0) {
        $IsRateLimited = $false
        $IsSecondary = $false
        $IsPermissionDenied = $false
        $Messages = foreach ($Item in @($ErrorsProperty.Value)) {
          if ($null -eq $Item) { continue }
          $TypeProperty = $Item.PSObject.Properties['type']
          $MessageProperty = $Item.PSObject.Properties['message']
          $PathProperty = $Item.PSObject.Properties['path']
          $Type = $TypeProperty ? [string]$TypeProperty.Value : ''
          $Message = $MessageProperty ? [string]$MessageProperty.Value : [string]$Item
          if ($Type -ieq 'RATE_LIMITED' -or $Message -imatch 'rate limit exceeded|secondary rate limit') {
            $IsRateLimited = $true
            if ($Message -imatch 'secondary rate limit') { $IsSecondary = $true }
          } elseif ($Type -ieq 'FORBIDDEN' -or $Message -imatch 'Resource not accessible|Must have .* permission') {
            $IsPermissionDenied = $true
          }
          $Path = $PathProperty ? (@($PathProperty.Value) -join '.') : $null
          if (-not [string]::IsNullOrWhiteSpace($Path)) { "${Message} (path: ${Path})" } else { $Message }
        }
        $Diagnostic = "GitHub GraphQL API request $Uri failed: $($Messages -join '; ')"
        if ($IsRateLimited) {
          $RetryAfterHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'retry-after'
          $RemainingHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-remaining'
          $ResetHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-reset'
          $ResourceHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-resource'
          $RequestIdHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-github-request-id'
          $Timing = Resolve-GitHubHeaderRateLimitSeconds -RetryAfter $RetryAfterHdr -RateLimitRemaining $RemainingHdr -RateLimitReset $ResetHdr -IsSecondaryRateLimit:$IsSecondary
          $EffectiveResource = if (-not [string]::IsNullOrWhiteSpace($ResourceHdr)) { $ResourceHdr } else { 'graphql' }

          $Exception = if (([System.Management.Automation.PSTypeName]'Dumplings.Networking.NetworkRateLimitException').Type) {
            [Dumplings.Networking.NetworkRateLimitException]::new(
              $Diagnostic,
              $null,
              200,
              $Timing.CooldownSeconds,
              $Timing.ResetUtc,
              $EffectiveResource,
              $null,
              $IsSecondary,
              $false,
              'GraphQLRateLimited'
            )
          } else {
            [System.InvalidOperationException]::new($Diagnostic)
          }
          $Exception.Data['GitHubError'] = @{
            StatusCode           = 200
            IsRateLimited        = $true
            IsSecondaryRateLimit = $IsSecondary
            IsPrimaryRateLimit   = (-not $IsSecondary)
            IsPermissionDenied   = $false
            CooldownSeconds      = $Timing.CooldownSeconds
            RetryAfterSeconds    = $Timing.ParsedRetryAfter
            ResetUtc             = $Timing.ResetUtc
            Resource             = $EffectiveResource
            RequestId            = $RequestIdHdr
          }
          throw $Exception
        }
        $Exception = [System.InvalidOperationException]::new($Diagnostic)
        if ($IsPermissionDenied) {
          $Exception.Data['GitHubError'] = @{
            StatusCode           = 200
            IsRateLimited        = $false
            IsSecondaryRateLimit = $false
            IsPrimaryRateLimit   = $false
            IsPermissionDenied   = $true
            CooldownSeconds      = $null
            RetryAfterSeconds    = $null
            ResetUtc             = $null
            Resource             = 'graphql'
            RequestId            = (Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-github-request-id')
          }
        }
        throw $Exception
      }
    }

    return $InputObject
  }
}

function Complete-GitHubAttemptLease {
  [OutputType([bool])]
  param (
    [AllowNull()]$Lease,
    [AllowNull()][Collections.IDictionary]$CooldownInfo,
    [bool]$PreserveOriginalError = $false
  )

  $CooldownBuckets = if ($CooldownInfo) { [string[]]@($CooldownInfo['BucketIds']) } else { @() }
  $CooldownSec = if ($CooldownInfo) { $CooldownInfo['CooldownSeconds'] } else { $null }
  if ($null -eq $Lease -and $CooldownBuckets.Count -eq 0) { return $true }
  if (-not (Get-Command -Name 'Complete-NetworkRateLimitLease' -CommandType Function, Alias -ErrorAction Ignore)) { return $false }

  if ($PreserveOriginalError) {
    try {
      Complete-NetworkRateLimitLease -Lease $Lease -CooldownBucketIds $CooldownBuckets -CooldownSeconds $CooldownSec
      return $true
    } catch {
      Write-Warning "Failed to complete GitHub rate-limit lease after request error: $($_.Exception.Message)"
      return $false
    }
  }

  Complete-NetworkRateLimitLease -Lease $Lease -CooldownBucketIds $CooldownBuckets -CooldownSeconds $CooldownSec
  return $true
}

function Resolve-GitHubSuppressedHttpCooldown {
  param (
    [AllowNull()]$StatusCode,
    [AllowNull()]$ResponseHeaders,
    [AllowNull()]$ResponseItems,
    [Parameter(Mandatory)][uri]$Uri,
    [AllowNull()][Collections.IDictionary]$BucketPlan,
    [bool]$SentAuthenticated = $true
  )

  if (-not $SentAuthenticated -or $null -eq $BucketPlan -or $null -eq $StatusCode) { return @{ BucketIds = @(); CooldownSeconds = $null } }
  $Code = [int]$StatusCode
  if ($Code -notin @(403, 429)) { return @{ BucketIds = @(); CooldownSeconds = $null } }

  $RetryAfterHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'retry-after'
  $LimitHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-limit'
  $RemainingHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-remaining'
  $ResetHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-reset'
  $ResourceHdr = Get-GitHubHeaderFirstValue -Headers $ResponseHeaders -Name 'x-ratelimit-resource'
  $ParsedLimit = $null
  if (-not [string]::IsNullOrWhiteSpace($LimitHdr)) {
    $LimInt = 0
    if ([int]::TryParse($LimitHdr.Trim(), [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$LimInt) -and $LimInt -gt 0) {
      $ParsedLimit = $LimInt
    }
  }
  $Msg = ''
  $DocUrl = ''
  foreach ($Item in @($ResponseItems)) {
    if ($null -eq $Item) { continue }
    if ($Item.PSObject.Properties['message']) { $Msg = [string]$Item.message }
    if ($Item.PSObject.Properties['documentation_url']) { $DocUrl = [string]$Item.documentation_url }
    if ($Msg -or $DocUrl) { break }
  }

  $DefaultRes = if ($Uri.AbsolutePath.TrimEnd('/') -ceq '/graphql') { 'graphql' } elseif ($Uri.AbsolutePath -cmatch '^/search/code(?:/|$)') { 'code_search' } elseif ($Uri.AbsolutePath -cmatch '^/search(?:/|$)') { 'search' } else { 'core' }
  $EffectiveRes = if (-not [string]::IsNullOrWhiteSpace($ResourceHdr)) { $ResourceHdr } else { $DefaultRes }
  $IsUnauthLimit = Test-GitHubUnauthenticatedRateLimit `
    -StatusCode $Code `
    -Message $Msg `
    -RateLimitRemaining $RemainingHdr `
    -RateLimitLimit $ParsedLimit `
    -EffectiveResource $EffectiveRes
  if ($IsUnauthLimit) { return @{ BucketIds = @(); CooldownSeconds = $null } }

  $Timing = Resolve-GitHubHeaderRateLimitSeconds -RetryAfter $RetryAfterHdr -RateLimitRemaining $RemainingHdr -RateLimitReset $ResetHdr -IsSecondaryRateLimit:$false
  $IsSecondary = ($Msg -imatch 'secondary rate limit|abuse detection') -or
    ($DocUrl -imatch 'secondary-rate-limits') -or
    ($Code -eq 403 -and $null -ne $Timing.ParsedRetryAfter)
  $IsPrimary = (-not $IsSecondary) -and (($RemainingHdr -ceq '0') -or ($Code -eq 429) -or ($Msg -imatch 'API rate limit exceeded'))
  if (-not ($IsSecondary -or $IsPrimary)) { return @{ BucketIds = @(); CooldownSeconds = $null } }

  $FinalTiming = Resolve-GitHubHeaderRateLimitSeconds -RetryAfter $RetryAfterHdr -RateLimitRemaining $RemainingHdr -RateLimitReset $ResetHdr -IsSecondaryRateLimit:$IsSecondary
  $Meta = @{
    IsRateLimited              = $true
    IsSecondaryRateLimit       = $IsSecondary
    IsUnauthenticatedRateLimit = $false
    CooldownSeconds            = $FinalTiming.CooldownSeconds
    Resource                   = $EffectiveRes
  }
  return Resolve-GitHubCooldownMetadata -ErrorMeta $Meta -BucketPlan $BucketPlan -SentAuthenticated:$SentAuthenticated
}

function Invoke-GitHubApi {
  <#
  .SYNOPSIS
    Invoke the GitHub REST or GraphQL API through Invoke-RestMethod.
  .DESCRIPTION
    This ProxyCommand preserves Invoke-RestMethod parameters and pipeline
    behavior, injects bearer authentication from -Token or GH_DUMPLINGS_TOKEN,
    serializes dictionary bodies as JSON, and formats GitHub REST and GraphQL
    errors as terminating PowerShell exceptions.
  .PARAMETER Token
    A GitHub token as a SecureString or plain text. GH_DUMPLINGS_TOKEN is used when omitted.
  .PARAMETER AllowNonGitHubUri
    Permit credentials to be sent to an origin other than the official GitHub
    API origins. Use only for a trusted GitHub Enterprise or compatible API.
  .FORWARDHELPTARGETNAME Microsoft.PowerShell.Utility\Invoke-RestMethod
  .FORWARDHELPCATEGORY Cmdlet
  #>
  [CmdletBinding(DefaultParameterSetName = 'StandardMethod', HelpUri = 'https://go.microsoft.com/fwlink/?LinkID=2096706')]
  param (
    [Alias('FL')]
    [switch]${FollowRelLink},

    [Alias('ML')]
    [ValidateRange(1, 2147483647)]
    [int]${MaximumFollowRelLink},

    [Alias('RHV')]
    [string]${ResponseHeadersVariable},

    [string]${StatusCodeVariable},

    [switch]${UseBasicParsing},

    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [uri]${Uri},

    [version]${HttpVersion},

    [Microsoft.PowerShell.Commands.WebRequestSession]${WebSession},

    [Alias('SV')]
    [string]${SessionVariable},

    [switch]${AllowUnencryptedAuthentication},

    [Microsoft.PowerShell.Commands.WebAuthenticationType]${Authentication},

    [pscredential]
    [System.Management.Automation.CredentialAttribute()]
    ${Credential},

    [switch]${UseDefaultCredentials},

    [ValidateNotNullOrEmpty()]
    [string]${CertificateThumbprint},

    [ValidateNotNull()]
    [X509Certificate]${Certificate},

    [switch]${SkipCertificateCheck},

    [Microsoft.PowerShell.Commands.WebSslProtocol]${SslProtocol},

    # ProxyCommand normally exposes SecureString here. Object preserves the
    # historical plain-text token calls while initialization converts safely.
    [object]${Token},

    [string]${UserAgent},

    [switch]${DisableKeepAlive},

    [Alias('TimeoutSec')]
    [ValidateRange(0, 2147483647)]
    [int]${ConnectionTimeoutSeconds},

    [ValidateRange(0, 2147483647)]
    [int]${OperationTimeoutSeconds},

    [System.Collections.IDictionary]${Headers},

    [switch]${SkipHeaderValidation},

    [switch]${AllowInsecureRedirect},

    [ValidateRange(0, 2147483647)]
    [int]${MaximumRedirection},

    [ValidateRange(0, 2147483647)]
    [int]${MaximumRetryCount},

    [switch]${PreserveAuthorizationOnRedirect},

    [ValidateRange(1, 2147483647)]
    [int]${RetryIntervalSec},

    [Parameter(ParameterSetName = 'StandardMethod')]
    [Parameter(ParameterSetName = 'StandardMethodNoProxy')]
    [Microsoft.PowerShell.Commands.WebRequestMethod]${Method},

    [Parameter(ParameterSetName = 'CustomMethod', Mandatory)]
    [Parameter(ParameterSetName = 'CustomMethodNoProxy', Mandatory)]
    [Alias('CM')]
    [ValidateNotNullOrEmpty()]
    [string]${CustomMethod},

    [switch]${PreserveHttpMethodOnRedirect},

    [ValidateNotNullOrEmpty()]
    [System.Net.Sockets.UnixDomainSocketEndPoint]${UnixSocket},

    [Parameter(ParameterSetName = 'CustomMethodNoProxy', Mandatory)]
    [Parameter(ParameterSetName = 'StandardMethodNoProxy', Mandatory)]
    [switch]${NoProxy},

    [Parameter(ParameterSetName = 'StandardMethod')]
    [Parameter(ParameterSetName = 'CustomMethod')]
    [uri]${Proxy},

    [Parameter(ParameterSetName = 'StandardMethod')]
    [Parameter(ParameterSetName = 'CustomMethod')]
    [pscredential]
    [System.Management.Automation.CredentialAttribute()]
    ${ProxyCredential},

    [Parameter(ParameterSetName = 'StandardMethod')]
    [Parameter(ParameterSetName = 'CustomMethod')]
    [switch]${ProxyUseDefaultCredentials},

    [Parameter(ValueFromPipeline)]
    [object]${Body},

    [System.Collections.IDictionary]${Form},

    [string]${ContentType},

    [ValidateSet('chunked', 'compress', 'deflate', 'gzip', 'identity')]
    [string]${TransferEncoding},

    [ValidateNotNullOrEmpty()]
    [string]${InFile},

    [ValidateNotNullOrEmpty()]
    [string]${OutFile},

    [switch]${PassThru},

    [switch]${Resume},

    [switch]${SkipHttpErrorCheck},

    # This wrapper-only parameter is removed before invoking Invoke-RestMethod.
    [switch]${AllowNonGitHubUri}
  )

  begin {
    $ExplicitAllowNonGitHub = [bool]($PSBoundParameters.ContainsKey('AllowNonGitHubUri') -and $PSBoundParameters['AllowNonGitHubUri'])
    $CallerMaxRedirection = if ($PSBoundParameters.ContainsKey('MaximumRedirection')) { [int]$PSBoundParameters['MaximumRedirection'] } else { $null }
    $ExplicitRetryCount = if ($PSBoundParameters.ContainsKey('MaximumRetryCount')) { [int]$PSBoundParameters['MaximumRetryCount'] } else { $null }
    $CallerRetryInterval = if ($PSBoundParameters.ContainsKey('RetryIntervalSec')) { [int]$PSBoundParameters['RetryIntervalSec'] } else { 2 }
    $CallerRhv = if ($PSBoundParameters.ContainsKey('ResponseHeadersVariable')) { [string]$PSBoundParameters['ResponseHeadersVariable'] } else { $null }
    $CallerScv = if ($PSBoundParameters.ContainsKey('StatusCodeVariable')) { [string]$PSBoundParameters['StatusCodeVariable'] } else { $null }
    $CallerSv = if ($PSBoundParameters.ContainsKey('SessionVariable')) { [string]$PSBoundParameters['SessionVariable'] } else { $null }
    $RawBody = if ($PSBoundParameters.ContainsKey('Body')) { $PSBoundParameters['Body'] } else { $null }
    $ExpectingInput = [bool]$MyInvocation.ExpectingInput

    Initialize-GitHubApiRequest -BoundParameters $PSBoundParameters
    $RequestMethod = if ($PSBoundParameters['CustomMethod']) {
      [string]$PSBoundParameters['CustomMethod']
    } elseif ($PSBoundParameters['Method']) {
      [string]$PSBoundParameters['Method']
    } else {
      'Get'
    }

    $TokenFingerprint = Get-GitHubTokenFingerprint -Token $PSBoundParameters['Token']

    # Normalize OutBuffer per ProxyCommand convention.
    $OutBufferValue = $null
    if ($PSBoundParameters.TryGetValue('OutBuffer', [ref]$OutBufferValue)) {
      $PSBoundParameters['OutBuffer'] = 1
    }

    $WrappedCommand = if ($null -ne $Script:GitHubTransportCommandOverride) {
      $Script:GitHubTransportCommandOverride
    } else {
      $ExecutionContext.InvokeCommand.GetCommand(
        'Microsoft.PowerShell.Utility\Invoke-RestMethod',
        [System.Management.Automation.CommandTypes]::Cmdlet
      )
    }
    $SupportsCaptureVars = ($WrappedCommand -is [Management.Automation.CommandInfo]) -and
      $WrappedCommand.Parameters.ContainsKey('ResponseHeadersVariable') -and
      $WrappedCommand.Parameters.ContainsKey('StatusCodeVariable')

    # Snapshot base bound parameters into a plain hashtable for per-attempt invocation.
    $BaseParams = @{}
    foreach ($Entry in $PSBoundParameters.GetEnumerator()) {
      $BaseParams[$Entry.Key] = $Entry.Value
    }
    if ($SupportsCaptureVars) {
      $BaseParams['ResponseHeadersVariable'] = '__GitHubRespHeaders'
      $BaseParams['StatusCodeVariable'] = '__GitHubStatusCode'
      if (-not [string]::IsNullOrWhiteSpace($CallerSv)) {
        $BaseParams['SessionVariable'] = '__GitHubSession'
      }
    }
    $IsSkipHttpErrorCheck = [bool]$BaseParams['SkipHttpErrorCheck']
  }

  process {
    if (-not $ExpectingInput) { return }

    # Each piped Body item executes as its own rate-limited request so spacing,
    # rolling windows, and early pipeline termination are enforced per request.
    $ItemBody = $_
    $ItemParams = @{}
    foreach ($Entry in $BaseParams.GetEnumerator()) { $ItemParams[$Entry.Key] = $Entry.Value }
    $ItemParams['Body'] = if ($ItemBody -is [Collections.IDictionary]) {
      ConvertTo-Json -InputObject $ItemBody -Depth 100 -Compress -EscapeHandling EscapeNonAscii
    } else {
      $ItemBody
    }

    $ItemClassification = Get-GitHubRequestClassification -Uri $Uri -Method $RequestMethod -Body $ItemBody -ExpectingPipelineInput:$false
    $ItemBucketPlan = Get-GitHubRateLimitBucketPlan -TokenFingerprint $TokenFingerprint -Classification $ItemClassification
    $Lease = $null
    $CooldownInfo = @{ BucketIds = @(); CooldownSeconds = $null }
    $AttemptState = @{ SentAuthenticated = $true; FinalUri = $Uri; ResponseHeaders = $null; StatusCode = $null; Session = $null }
    try {
      if ($null -ne $ItemBucketPlan) {
        $Lease = Request-NetworkRateLimitLease `
          -Buckets $ItemBucketPlan.Buckets `
          -MaximumRetryDelaySeconds $ItemBucketPlan.MaximumRetryDelaySeconds `
          -MaximumTotalRetryDelaySeconds $ItemBucketPlan.MaximumTotalRetryDelaySeconds `
          -Limiter $Script:GitHubLimiterOverride
      }
      $RawItems = @(Invoke-GitHubTransportWithSafeRedirect `
          -WrappedCommand $WrappedCommand `
          -RequestParams $ItemParams `
          -SupportsCaptureVars:$SupportsCaptureVars `
          -AllowNonGitHubUri:$ExplicitAllowNonGitHub `
          -CallerMaxRedirection $CallerMaxRedirection `
          -AttemptState $AttemptState)
      if ($SupportsCaptureVars) {
        if (-not [string]::IsNullOrWhiteSpace($CallerRhv)) { $PSCmdlet.SessionState.PSVariable.Set($CallerRhv, $AttemptState['ResponseHeaders']) }
        if (-not [string]::IsNullOrWhiteSpace($CallerScv)) { $PSCmdlet.SessionState.PSVariable.Set($CallerScv, $AttemptState['StatusCode']) }
        if (-not [string]::IsNullOrWhiteSpace($CallerSv)) { $PSCmdlet.SessionState.PSVariable.Set($CallerSv, $AttemptState['Session']) }
      }
      if ($IsSkipHttpErrorCheck) {
        $CooldownInfo = Resolve-GitHubSuppressedHttpCooldown `
          -StatusCode $AttemptState['StatusCode'] `
          -ResponseHeaders $AttemptState['ResponseHeaders'] `
          -ResponseItems $RawItems `
          -Uri $Uri `
          -BucketPlan $ItemBucketPlan `
          -SentAuthenticated:([bool]$AttemptState['SentAuthenticated'])
      }
      foreach ($Item in $RawItems) {
        if ($null -ne $Item) {
          Write-GitHubApiResponse -InputObject $Item -Uri $Uri -ResponseHeaders $AttemptState['ResponseHeaders']
        }
      }
      $DoneLease = $Lease
      $Lease = $null
      $null = Complete-GitHubAttemptLease -Lease $DoneLease -CooldownInfo $CooldownInfo -PreserveOriginalError:$false
    } catch [OperationCanceledException] {
      throw
    } catch {
      if ($SupportsCaptureVars) {
        if (-not [string]::IsNullOrWhiteSpace($CallerRhv) -and $null -ne $AttemptState['ResponseHeaders']) { $PSCmdlet.SessionState.PSVariable.Set($CallerRhv, $AttemptState['ResponseHeaders']) }
        if (-not [string]::IsNullOrWhiteSpace($CallerScv) -and $null -ne $AttemptState['StatusCode']) { $PSCmdlet.SessionState.PSVariable.Set($CallerScv, $AttemptState['StatusCode']) }
        if (-not [string]::IsNullOrWhiteSpace($CallerSv) -and $null -ne $AttemptState['Session']) { $PSCmdlet.SessionState.PSVariable.Set($CallerSv, $AttemptState['Session']) }
      }
      if ($_.Exception.GetType().FullName -ceq 'Dumplings.Networking.NetworkRateLimitException' -and $_.Exception.ExceededWaitCap) {
        throw
      }
      $Ex = if ($_.Exception.Data -and $_.Exception.Data.Contains('GitHubError')) {
        $_.Exception
      } else {
        ConvertTo-GitHubApiException -ErrorRecord $_ -Uri $Uri -Method $RequestMethod
      }
      $Meta = if ($Ex.Data -and $Ex.Data.Contains('GitHubError')) { $Ex.Data['GitHubError'] } else { $null }
      $CooldownInfo = Resolve-GitHubCooldownMetadata -ErrorMeta $Meta -BucketPlan $ItemBucketPlan -SentAuthenticated:([bool]$AttemptState['SentAuthenticated'])
      $DoneLease = $Lease
      $Lease = $null
      $null = Complete-GitHubAttemptLease -Lease $DoneLease -CooldownInfo $CooldownInfo -PreserveOriginalError:$true
      throw $Ex
    } finally {
      if ($null -ne $Lease) {
        $DoneLease = $Lease
        $Lease = $null
        $null = Complete-GitHubAttemptLease -Lease $DoneLease -CooldownInfo $CooldownInfo -PreserveOriginalError:$true
      }
    }
  }

  end {
    if ($ExpectingInput) { return }

    $Classification = Get-GitHubRequestClassification -Uri $Uri -Method $RequestMethod -Body $RawBody -ExpectingPipelineInput:$false
    $BucketPlan = Get-GitHubRateLimitBucketPlan -TokenFingerprint $TokenFingerprint -Classification $Classification

    $CanRetryRead = (-not $Classification.IsMutation) -and
      (-not $PSBoundParameters.ContainsKey('OutFile')) -and
      (-not $PSBoundParameters.ContainsKey('Resume')) -and
      (-not $PSBoundParameters.ContainsKey('SkipHttpErrorCheck')) -and
      (-not $PSBoundParameters.ContainsKey('FollowRelLink')) -and
      ($null -eq $ExplicitRetryCount -or $ExplicitRetryCount -gt 0)
    $MaxReadRetries = if ($CanRetryRead) {
      if ($null -ne $ExplicitRetryCount) { [Math]::Min($ExplicitRetryCount, 3) } else { 2 }
    } else {
      0
    }
    $MaxReadDelaySec = if ($null -ne $BucketPlan) { [int]$BucketPlan.MaximumRetryDelaySeconds } else { 60 }
    $MaxReadTotalSec = if ($null -ne $BucketPlan) { [int]$BucketPlan.MaximumTotalRetryDelaySeconds } else { 120 }
    $UsedBudgetSec = 0.0

    for ($Attempt = 0; $Attempt -le $MaxReadRetries; $Attempt++) {
      $Lease = $null
      $CooldownInfo = @{ BucketIds = @(); CooldownSeconds = $null }
      $AttemptState = @{ SentAuthenticated = $true; FinalUri = $Uri; ResponseHeaders = $null; StatusCode = $null; Session = $null }
      try {
        if ($null -ne $BucketPlan) {
          $Lease = Request-NetworkRateLimitLease `
            -Buckets $BucketPlan.Buckets `
            -MaximumRetryDelaySeconds $BucketPlan.MaximumRetryDelaySeconds `
            -MaximumTotalRetryDelaySeconds $BucketPlan.MaximumTotalRetryDelaySeconds `
            -UsedCooldownSeconds $UsedBudgetSec `
            -Limiter $Script:GitHubLimiterOverride
          $UsedBudgetSec = [double]$Lease.TotalCooldownWaitedSec
        }
        $RawItems = @(Invoke-GitHubTransportWithSafeRedirect `
            -WrappedCommand $WrappedCommand `
            -RequestParams $BaseParams `
            -SupportsCaptureVars:$SupportsCaptureVars `
            -AllowNonGitHubUri:$ExplicitAllowNonGitHub `
            -CallerMaxRedirection $CallerMaxRedirection `
            -AttemptState $AttemptState)
        if ($SupportsCaptureVars) {
          if (-not [string]::IsNullOrWhiteSpace($CallerRhv)) { $PSCmdlet.SessionState.PSVariable.Set($CallerRhv, $AttemptState['ResponseHeaders']) }
          if (-not [string]::IsNullOrWhiteSpace($CallerScv)) { $PSCmdlet.SessionState.PSVariable.Set($CallerScv, $AttemptState['StatusCode']) }
          if (-not [string]::IsNullOrWhiteSpace($CallerSv)) { $PSCmdlet.SessionState.PSVariable.Set($CallerSv, $AttemptState['Session']) }
        }
        if ($IsSkipHttpErrorCheck) {
          $CooldownInfo = Resolve-GitHubSuppressedHttpCooldown `
            -StatusCode $AttemptState['StatusCode'] `
            -ResponseHeaders $AttemptState['ResponseHeaders'] `
            -ResponseItems $RawItems `
            -Uri $Uri `
            -BucketPlan $BucketPlan `
            -SentAuthenticated:([bool]$AttemptState['SentAuthenticated'])
        }
        $Validated = [Collections.Generic.List[object]]::new($RawItems.Count)
        foreach ($Item in $RawItems) {
          if ($null -ne $Item) {
            foreach ($Emitted in @(Write-GitHubApiResponse -InputObject $Item -Uri $Uri -ResponseHeaders $AttemptState['ResponseHeaders'])) {
              if ($null -ne $Emitted) { $Validated.Add($Emitted) }
            }
          }
        }
        $DoneLease = $Lease
        $Lease = $null
        $null = Complete-GitHubAttemptLease -Lease $DoneLease -CooldownInfo $CooldownInfo -PreserveOriginalError:$false
        foreach ($OutItem in $Validated) {
          Write-Output -InputObject $OutItem
        }
        return
      } catch [OperationCanceledException] {
        throw
      } catch {
        if ($SupportsCaptureVars) {
          if (-not [string]::IsNullOrWhiteSpace($CallerRhv) -and $null -ne $AttemptState['ResponseHeaders']) { $PSCmdlet.SessionState.PSVariable.Set($CallerRhv, $AttemptState['ResponseHeaders']) }
          if (-not [string]::IsNullOrWhiteSpace($CallerScv) -and $null -ne $AttemptState['StatusCode']) { $PSCmdlet.SessionState.PSVariable.Set($CallerScv, $AttemptState['StatusCode']) }
          if (-not [string]::IsNullOrWhiteSpace($CallerSv) -and $null -ne $AttemptState['Session']) { $PSCmdlet.SessionState.PSVariable.Set($CallerSv, $AttemptState['Session']) }
        }
        if ($_.Exception.GetType().FullName -ceq 'Dumplings.Networking.NetworkRateLimitException' -and $_.Exception.ExceededWaitCap) {
          throw
        }
        $Ex = if ($_.Exception.Data -and $_.Exception.Data.Contains('GitHubError')) {
          $_.Exception
        } else {
          ConvertTo-GitHubApiException -ErrorRecord $_ -Uri $Uri -Method $RequestMethod
        }
        $Meta = if ($Ex.Data -and $Ex.Data.Contains('GitHubError')) { $Ex.Data['GitHubError'] } else { $null }
        $CooldownInfo = Resolve-GitHubCooldownMetadata -ErrorMeta $Meta -BucketPlan $BucketPlan -SentAuthenticated:([bool]$AttemptState['SentAuthenticated'])

        $DoneLease = $Lease
        $Lease = $null
        $CompletionSucceeded = Complete-GitHubAttemptLease -Lease $DoneLease -CooldownInfo $CooldownInfo -PreserveOriginalError:$true

        if (-not $CanRetryRead -or $Attempt -ge $MaxReadRetries) {
          throw $Ex
        }

        $RetryKind = Test-GitHubTransientReadFailure -ErrorRecord $_ -ErrorMeta $Meta
        if ($RetryKind -ceq 'RateLimited' -and $null -ne $BucketPlan) {
          # Never loop into another rate-limit retry if cooldown publication failed or was skipped
          # (e.g. unauthenticated IP limit or cross-origin redirect).
          if (-not $CompletionSucceeded -or @($CooldownInfo.BucketIds).Count -eq 0) { throw $Ex }
          $RequestedSec = if ($null -ne $CooldownInfo.CooldownSeconds) { [double]$CooldownInfo.CooldownSeconds } else { 60.0 }
          $BudgetOk = if (Get-Command -Name 'Test-NetworkRetryDelayBudget' -CommandType Function, Alias -ErrorAction Ignore) {
            Test-NetworkRetryDelayBudget -DelaySeconds $RequestedSec -UsedSeconds $UsedBudgetSec -MaximumSeconds $MaxReadDelaySec -MaximumTotalSeconds $MaxReadTotalSec
          } else {
            $RequestedSec -le $MaxReadDelaySec -and ($UsedBudgetSec + $RequestedSec) -le $MaxReadTotalSec
          }
          if (-not $BudgetOk) { throw $Ex }
          # Next iteration's Request-NetworkRateLimitLease waits out the shared cooldown and charges $UsedBudgetSec once.
          continue
        }
        if ($RetryKind -ceq 'Transient') {
          $BackoffSec = [double]([Math]::Max(1, $CallerRetryInterval) * ($Attempt + 1))
          $BudgetOk = if (Get-Command -Name 'Test-NetworkRetryDelayBudget' -CommandType Function, Alias -ErrorAction Ignore) {
            Test-NetworkRetryDelayBudget -DelaySeconds $BackoffSec -UsedSeconds $UsedBudgetSec -MaximumSeconds $MaxReadDelaySec -MaximumTotalSeconds $MaxReadTotalSec
          } else {
            $BackoffSec -le $MaxReadDelaySec -and ($UsedBudgetSec + $BackoffSec) -le $MaxReadTotalSec
          }
          if (-not $BudgetOk) { throw $Ex }
          if ($null -ne $Script:GitHubLimiterOverride) {
            $Script:GitHubLimiterOverride.Clock.Wait([timespan]::FromSeconds($BackoffSec), [Threading.CancellationToken]::None)
          } else {
            Start-Sleep -Seconds $BackoffSec
          }
          $UsedBudgetSec += $BackoffSec
          continue
        }
        throw $Ex
      } finally {
        if ($null -ne $Lease) {
          $DoneLease = $Lease
          $Lease = $null
          $null = Complete-GitHubAttemptLease -Lease $DoneLease -CooldownInfo $CooldownInfo -PreserveOriginalError:$true
        }
      }
    }
  }

  clean {
  }
}

Export-ModuleMember -Function Invoke-GitHubApi
