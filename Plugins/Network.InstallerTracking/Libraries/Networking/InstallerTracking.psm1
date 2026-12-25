# SPDX-License-Identifier: Apache-2.0
# Versionless installer tracking. HTTP validators are bandwidth-saving hints;
# accepted version evidence belongs to SHA256-confirmed bytes, never to a probe.
# No installer or extracted payload is executed by this module.
#Requires -Version 7.6

function Get-InstallerTrackingValue {
  param ($Object, [string]$Name)
  if ($null -eq $Object) { return $null }
  if ($Object -is [Collections.IDictionary]) { return $Object[$Name] }
  $Property = $Object.PSObject.Properties[$Name]
  if ($Property) { return $Property.Value }
}

function Get-InstallerTrackingDigest {
  param ([string]$Value)
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Value)))
}

function Test-InstallerTrackingCompleteArtifact {
  <#
  .SYNOPSIS
    Check whether a local installer file is eligible for whole-file evidence.
  .DESCRIPTION
    Rejects empty files and evidence of failed, partial or incomplete transfers.
    Without transfer evidence, a nonempty registered file is trusted as complete.
  .PARAMETER File
    Local installer file. This check never hashes, opens or changes its contents.
  .PARAMETER Observation
    Optional transfer, web response (StatusCode/Headers), or cached-file evidence.
    An assembled Delivery Optimization
    download can report a transport range without being a partial local file.
  #>
  param ([IO.FileInfo]$File, $Observation)

  if ($null -eq $File -or $File.Length -eq 0) { return $false }
  if ($null -eq $Observation) { return $true }
  foreach ($Name in 'Success', 'Completed', 'IsComplete', 'WholeFileVerified', 'Bound') {
    if ((Get-InstallerTrackingValue $Observation $Name) -eq $false) { return $false }
  }
  if (Get-InstallerTrackingValue $Observation 'IsPartial') { return $false }
  if ((Get-InstallerTrackingValue $Observation 'EvidenceOnly') -eq $true -and
    (Get-InstallerTrackingValue $Observation 'WholeFileVerified') -ne $true) { return $false }
  foreach ($Name in 'ContentLength', 'BytesDownloaded') {
    $Length = Get-InstallerTrackingValue $Observation $Name
    if ($null -ne $Length -and $Length -ne $File.Length) { return $false }
  }

  $Headers = (Get-InstallerTrackingValue $Observation 'ResponseHeaders') ?? (Get-InstallerTrackingValue $Observation 'Headers')
  $Status = (Get-InstallerTrackingValue $Observation 'HttpStatusCode') ?? (Get-InstallerTrackingValue $Observation 'StatusCode')
  if ($null -ne $Status) {
    try { $Status = [int]$Status } catch { return $false }
    if ($Status -lt 200 -or $Status -ge 300 -or $Status -in 204, 205) { return $false }
  }
  $HasRange = if ($Headers -is [Collections.IDictionary]) {
    foreach ($Name in $Headers.Keys) {
      if ($Name -ine 'Content-Length') { continue }
      $Length = ConvertTo-InstallerTrackingValidator ContentLength $Headers[$Name]
      if ($null -eq $Length -or [long]$Length -ne $File.Length) { return $false }
    }
    $Headers.Keys -icontains 'Content-Range'
  } else { $Headers -match '(?im)^Content-Range\s*:' }
  if ($Status -eq 206 -or $HasRange) {
    return Test-HttpInstallerCompleteRangeArtifact -File $File -Observation $Observation
  }
  return $true
}

function Get-InstallerTrackingFileIdentity {
  <#
  .SYNOPSIS
    Identify a local artifact for operation-owned hash reuse.
  .PARAMETER Path
    Existing filesystem file; resolved against PowerShell's location.
  .OUTPUTS
    Absolute path, length, creation time, and last-write time. This is a cache
    invalidation stamp, not proof against adversarial timestamp restoration.
  #>
  param ([Parameter(Mandatory)][string]$Path)
  $File = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($File -isnot [IO.FileInfo]) { throw 'Installer tracking requires a filesystem file.' }
  return "$($File.FullName)|$($File.Length)|$($File.CreationTimeUtc.Ticks)|$($File.LastWriteTimeUtc.Ticks)"
}

function Get-InstallerTrackingSelectorKey {
  param ([Collections.IDictionary]$Installer)
  if ($Installer.Contains('Query')) { return $null }
  $Selectors = [ordered]@{}
  foreach ($Name in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
    if (-not $Installer.Contains($Name)) { continue }
    $Val = $Installer[$Name]
    if ($null -eq $Val) { continue }
    if ($Val -isnot [string]) { return $null }
    if ([string]::IsNullOrWhiteSpace($Val)) { continue }
    $Selectors[$Name] = $Val
  }
  if ($Selectors.Count -eq 0) { return $null }
  return 'auto:' + (Get-InstallerTrackingDigest ($Selectors | ConvertTo-Json -Compress))
}

function Test-InstallerTrackingSelectorCompatible {
  param ([Collections.IDictionary]$CandidateInstaller, [Collections.IDictionary]$LastInstaller)
  if ($CandidateInstaller.Contains('Query') -or $LastInstaller.Contains('Query')) { return $false }
  foreach ($Name in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
    $HasCand = $CandidateInstaller.Contains($Name) -and $null -ne $CandidateInstaller[$Name]
    $HasLast = $LastInstaller.Contains($Name) -and $null -ne $LastInstaller[$Name]
    if ($HasCand -and $CandidateInstaller[$Name] -isnot [string]) { return $false }
    if ($HasLast -and $LastInstaller[$Name] -isnot [string]) { return $false }
    if ($HasCand -and $HasLast) {
      $CandVal = [string]$CandidateInstaller[$Name]
      $LastVal = [string]$LastInstaller[$Name]
      if (-not [string]::IsNullOrWhiteSpace($CandVal) -and -not [string]::IsNullOrWhiteSpace($LastVal) -and $CandVal -ine $LastVal) {
        return $false
      }
    }
  }
  return $true
}

function Get-InstallerTrackingKey {
  param ([Collections.IDictionary]$Installer, [string]$Key)
  if (-not [string]::IsNullOrWhiteSpace($Key)) { return $Key }
  if ($Installer.Contains('Query')) { throw 'Query-based installer selectors require an explicit tracking Key.' }
  $Selectors = [ordered]@{}
  foreach ($Name in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
    if (-not $Installer.Contains($Name)) { continue }
    if ($Installer[$Name] -isnot [string]) { throw 'Query-based installer selectors require an explicit tracking Key.' }
    $Selectors[$Name] = $Installer[$Name]
  }
  return 'auto:' + (Get-InstallerTrackingDigest ($Selectors | ConvertTo-Json -Compress))
}

function Get-InstallerTrackingRequestIdentity {
  param ([uri]$Uri, [Collections.IDictionary]$Options)
  # Canonicalize request settings, including callback identity. Only the digest
  # is persisted: headers, credentials, callback source and URLs stay transient.
  $Headers = [ordered]@{}
  foreach ($Name in @($Options.Headers.Keys | Sort-Object -CaseSensitive)) {
    $Headers[$Name.ToLowerInvariant()] = [string[]]@($Options.Headers[$Name])
  }
  $Identity = [ordered]@{ Uri = $Uri.AbsoluteUri; Headers = $Headers }
  foreach ($Name in 'Method', 'Proxy', 'UserAgent', 'RequestKey', 'Probe', 'Download') { $Identity[$Name] = [string]$Options[$Name] }
  return Get-InstallerTrackingDigest ($Identity | ConvertTo-Json -Depth 8 -Compress)
}

function Test-InstallerTrackingAcceptedValue {
  param ([AllowNull()]$AcceptedValues, [AllowNull()][string]$Candidate)
  if ($null -eq $Candidate -or $null -eq $AcceptedValues) { return $false }
  foreach ($Item in @($AcceptedValues)) {
    if ($Item -is [string] -and [StringComparer]::Ordinal.Equals($Item, $Candidate)) { return $true }
  }
  return $false
}

function ConvertTo-InstallerTrackingValidator {
  param ([string]$Kind, [AllowNull()]$Value)
  if ($Kind -eq 'Value') {
    if ($Value -isnot [string]) { return $null }
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -cmatch '\p{Cc}' -or $Value.Length -gt 4096) { return $null }
    return $Value
  }
  if ($null -eq $Value -or @($Value).Count -ne 1) { return $null }
  if ($Kind -eq 'LastModified') {
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [datetime]) {
      if ($Value.Kind -eq [DateTimeKind]::Unspecified) { $Value = [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc) }
      return ([DateTimeOffset]$Value).ToUniversalTime().ToString('o')
    }
  }
  $Text = [string]@($Value)[0]
  if ([string]::IsNullOrWhiteSpace($Text) -or $Text -match '[\x00-\x1f\x7f]') { return $null }
  switch ($Kind) {
    'LastModified' {
      $Date = [DateTimeOffset]::MinValue
      if ([DateTimeOffset]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Date)) { return $Date.ToUniversalTime().ToString('o') }
      return $null
    }
    'ContentLength' {
      $Length = 0L
      if ([long]::TryParse($Text, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Length) -and $Length -ge 0) { return $Length.ToString([Globalization.CultureInfo]::InvariantCulture) }
      return $null
    }
    default { return $Text }
  }
}

function Get-InstallerTrackingValidator {
  param ($Response, [Collections.IDictionary]$Options)
  if ($Options.Validator -eq 'Value') {
    $Val = if ($Options.Contains('ValidatorValue')) { ConvertTo-InstallerTrackingValidator 'Value' $Options['ValidatorValue'] } else { $null }
    return [ordered]@{ Kind = 'Value'; Name = 'Value'; Value = $Val }
  }
  $Headers = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
  $InputHeaders = Get-InstallerTrackingValue $Response Headers
  if ($InputHeaders) { foreach ($Name in $InputHeaders.Keys) { $Headers[$Name] = $InputHeaders[$Name] } }
  $Kinds = if ($Options.Validator -eq 'Auto') { @('Header', 'ETag', 'LastModified', 'ContentLength') } else { @($Options.Validator) }
  foreach ($Kind in $Kinds) {
    $Name = switch ($Kind) {
      Header { [string]$Options.HeaderName }
      ETag { 'ETag' }
      LastModified { 'Last-Modified' }
      ContentLength { 'Content-Length' }
      Hash { '' }
    }
    if (-not $Name) { continue }
    if (-not $Headers.ContainsKey($Name) -or $null -eq $Headers[$Name]) { continue }
    $RawValue = $Headers[$Name]
    $HasNonBlankHeader = $false
    foreach ($HeaderItem in @($RawValue)) {
      if ($null -ne $HeaderItem -and -not [string]::IsNullOrWhiteSpace([string]$HeaderItem)) {
        $HasNonBlankHeader = $true
        break
      }
    }
    if (-not $HasNonBlankHeader) { continue }
    if ($Kind -eq 'Header' -and $Options.SelectValue) { $RawValue = & $Options.SelectValue $RawValue }
    $Value = ConvertTo-InstallerTrackingValidator $Kind $RawValue
    if ($null -ne $Value) { return [ordered]@{ Kind = $Kind; Name = $Name; Value = $Value } }
  }
  return [ordered]@{ Kind = 'Hash'; Name = 'SHA256'; Value = $null }
}

function Invoke-InstallerTrackingProbe {
  param ([uri]$Uri, [Collections.IDictionary]$Options)
  if ($Options.Probe) { $Response = & $Options.Probe $Uri $Options }
  else {
    $Arguments = @{ Uri = $Uri; Method = $Options.Method; Header = $Options.Headers }
    foreach ($Name in 'UserAgent', 'Proxy') { if ($Options.Contains($Name)) { $Arguments[$Name] = $Options[$Name] } }
    $Response = Invoke-HttpInstallerHeaderProbe @Arguments
    if ($Arguments.Method -eq 'HEAD' -and $Response.StatusCode -in 405, 501) {
      $Arguments.Method = 'GET'
      $Response = Invoke-HttpInstallerHeaderProbe @Arguments
    }
  }
  $Status = Get-InstallerTrackingValue $Response StatusCode
  if ($null -eq $Status -or [int]$Status -ne 200) { throw "Installer tracking probe failed (HTTP $Status); no validator was accepted." }
  return $Response
}

function Test-InstallerTrackingPromotionState {
  param ([AllowNull()]$Previous)

  $PromoKeys = @('ResolveUrlIdentity', 'Promoted', 'SubmittedUrl', 'SubmittedSourceIdentity', 'SubmittedSha256', 'DestinationVerificationPolicyDigest', 'DestinationVerificationExpiresAtUtc')
  $HasAny = $false
  if ($Previous -is [Collections.IDictionary]) {
    foreach ($K in $PromoKeys) {
      if ($Previous.Contains($K)) { $HasAny = $true; break }
    }
  }
  if (-not $HasAny) {
    return [pscustomobject]@{
      HasPromotionFields      = $false
      Promoted                = $false
      SubmittedUrl            = ''
      SubmittedSourceIdentity = ''
      SubmittedSha256         = ''
      ResolveUrlIdentity      = ''
      DestPolicyDigest        = ''
      DestExpiresAtUtc        = ''
    }
  }
  if (-not $Previous.Contains('Promoted') -or $Previous['Promoted'] -isnot [bool]) {
    throw 'Malformed installer tracking promotion state: Promoted must be a boolean.'
  }
  $Promoted = [bool]$Previous['Promoted']
  $SubmittedUrl = if ($Previous.Contains('SubmittedUrl') -and $Previous['SubmittedUrl'] -is [string]) { $Previous['SubmittedUrl'] } else { '' }
  $SubUri = $null
  if ([string]::IsNullOrWhiteSpace($SubmittedUrl) -or -not [uri]::TryCreate($SubmittedUrl, [UriKind]::Absolute, [ref]$SubUri) -or $SubUri.Scheme -notin 'https', 'http' -or $SubUri.UserInfo) {
    throw 'Malformed installer tracking promotion state: SubmittedUrl must be an absolute HTTP(S) URL without credentials.'
  }
  $ExpectedSubIdentity = Get-InstallerTrackingDigest $SubmittedUrl
  $SubmittedSourceIdentity = if ($Previous.Contains('SubmittedSourceIdentity') -and $Previous['SubmittedSourceIdentity'] -is [string]) { $Previous['SubmittedSourceIdentity'] } else { '' }
  if ($SubmittedSourceIdentity -cne $ExpectedSubIdentity) {
    throw 'Malformed installer tracking promotion state: SubmittedSourceIdentity does not match SubmittedUrl.'
  }
  $SubmittedSha256 = if ($Previous.Contains('SubmittedSha256') -and $Previous['SubmittedSha256'] -is [string]) { $Previous['SubmittedSha256'].ToUpperInvariant() } else { '' }
  $ProbeSha256 = if ($Previous.Contains('Sha256') -and $Previous['Sha256'] -is [string]) { $Previous['Sha256'].ToUpperInvariant() } else { '' }
  if ($SubmittedSha256 -cnotmatch '\A[a-fA-F0-9]{64}\z' -or $SubmittedSha256 -cne $ProbeSha256) {
    throw 'Malformed installer tracking promotion state: SubmittedSha256 must be a 64-hex SHA-256 matching Sha256.'
  }
  $ProbeSourceIdentity = if ($Previous.Contains('SourceIdentity') -and $Previous['SourceIdentity'] -is [string]) { $Previous['SourceIdentity'] } else { '' }
  if ($ProbeSourceIdentity -cnotmatch '\A[a-fA-F0-9]{64}\z') {
    throw 'Malformed installer tracking promotion state: SourceIdentity must be a 64-character hex digest.'
  }
  if (-not $Promoted -and $SubmittedSourceIdentity -cne $ProbeSourceIdentity) {
    throw 'Malformed installer tracking promotion state: unpromoted record must have matching probe and submitted source identities.'
  }
  if ($Promoted -and $SubmittedSourceIdentity -ceq $ProbeSourceIdentity) {
    throw 'Malformed installer tracking promotion state: promoted record must differ from probe source identity.'
  }
  if (-not $Previous.Contains('ResolveUrlIdentity') -or $Previous['ResolveUrlIdentity'] -isnot [string] -or $Previous['ResolveUrlIdentity'] -cnotmatch '\A[a-fA-F0-9]{64}\z') {
    throw 'Malformed installer tracking promotion state: ResolveUrlIdentity must be a 64-character hex digest.'
  }
  $ResolveUrlIdentity = $Previous['ResolveUrlIdentity']
  $DestPolicyDigest = ''
  if ($Previous.Contains('DestinationVerificationPolicyDigest')) {
    if ($Previous['DestinationVerificationPolicyDigest'] -isnot [string] -or $Previous['DestinationVerificationPolicyDigest'] -cnotmatch '\A[a-fA-F0-9]{64}\z') {
      throw 'Malformed installer tracking promotion state: DestinationVerificationPolicyDigest must be a 64-character hex digest.'
    }
    $DestPolicyDigest = $Previous['DestinationVerificationPolicyDigest'].ToUpperInvariant()
  }
  $DestExpiresAtUtc = ''
  if ($Previous.Contains('DestinationVerificationExpiresAtUtc') -and $null -ne $Previous['DestinationVerificationExpiresAtUtc']) {
    if ($Previous['DestinationVerificationExpiresAtUtc'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Previous['DestinationVerificationExpiresAtUtc'])) {
      throw 'Malformed installer tracking promotion state: DestinationVerificationExpiresAtUtc must be an ISO-8601 timestamp string.'
    }
    if ([string]::IsNullOrWhiteSpace($DestPolicyDigest)) {
      throw 'Malformed installer tracking promotion state: DestinationVerificationExpiresAtUtc requires DestinationVerificationPolicyDigest.'
    }
    $DestExpiresAtUtc = $Previous['DestinationVerificationExpiresAtUtc']
    $ParsedExp = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($DestExpiresAtUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$ParsedExp)) {
      throw 'Malformed installer tracking promotion state: DestinationVerificationExpiresAtUtc is not a valid timestamp.'
    }
  }
  return [pscustomobject]@{
    HasPromotionFields      = $true
    Promoted                = $Promoted
    SubmittedUrl            = $SubmittedUrl
    SubmittedSourceIdentity = $SubmittedSourceIdentity
    SubmittedSha256         = $SubmittedSha256
    ResolveUrlIdentity      = $ResolveUrlIdentity
    DestPolicyDigest        = $DestPolicyDigest
    DestExpiresAtUtc        = $DestExpiresAtUtc
  }
}

function Get-InstallerTrackingDestinationHeaders {
  param (
    [Parameter(Mandatory)][uri]$ProbeUri,
    [Parameter(Mandatory)][uri]$DestUri,
    [AllowNull()][Collections.IDictionary]$Headers
  )
  $Copy = [ordered]@{}
  if ($null -eq $Headers) { return $Copy }
  $SameOrigin = $ProbeUri.Scheme -ieq $DestUri.Scheme -and $ProbeUri.Host -ieq $DestUri.Host -and $ProbeUri.Port -eq $DestUri.Port
  foreach ($Key in $Headers.psbase.Keys) {
    $KeyStr = [string]$Key
    if (-not $SameOrigin -and $KeyStr -iin 'Authorization', 'Proxy-Authorization', 'Cookie') { continue }
    $Copy[$KeyStr] = $Headers[$Key]
  }
  return $Copy
}

function Invoke-InstallerTrackingResolveUrl {
  param (
    [Parameter(Mandatory)]$Record,
    [Parameter(Mandatory)][string]$Version,
    [AllowEmptyString()][string]$RealVersion = '',
    [AllowNull()][object]$ProbePath,
    [Parameter(Mandatory)][Collections.IDictionary]$CandidateInstaller,
    [AllowNull()]$ResolvedVerConfig,
    [Parameter(Mandatory)][Collections.IDictionary]$NormalizedTaskVerifications
  )

  $ActualProbePath = if ($null -eq $ProbePath -or ($ProbePath -is [string] -and [string]::IsNullOrWhiteSpace($ProbePath))) { $null } else { [string]$ProbePath }
  $RawResult = & $Record.Options.ResolveInstallerUrl $Version $RealVersion (Copy-Object $CandidateInstaller) $ActualProbePath
  $ProbeUrlRaw = [string]$CandidateInstaller['InstallerUrl']
  if ($null -eq $RawResult -or ($RawResult -is [string] -and [string]::IsNullOrWhiteSpace($RawResult))) {
    return [pscustomobject]@{
      Promoted                                = $false
      SubmittedUrl                            = $ProbeUrlRaw
      CanonicalSubmittedUrl                   = $Record.CanonicalUrl
      DestUri                                 = $Record.Uri
      DestSpec                                = $null
      ReuseProbeOnMatchingDestinationChecksum = $false
    }
  }

  $DestUrlRaw = ''
  $RawDestVer = $null
  $ReuseOptIn = $false
  if ($RawResult -is [string]) {
    $DestUrlRaw = $RawResult.Trim()
  } elseif ($RawResult -is [Collections.IDictionary]) {
    $AllowedResKeys = @('InstallerUrl', 'Verification', 'ReuseProbeOnMatchingDestinationChecksum')
    foreach ($RK in $RawResult.psbase.Keys) {
      if ($RK -notin $AllowedResKeys) {
        throw "Unknown ResolveInstallerUrl result key '$RK'."
      }
    }
    if (-not $RawResult.Contains('InstallerUrl') -or $RawResult['InstallerUrl'] -isnot [string] -or [string]::IsNullOrWhiteSpace($RawResult['InstallerUrl'])) {
      throw 'ResolveInstallerUrl dictionary result requires a non-empty InstallerUrl string.'
    }
    $DestUrlRaw = $RawResult['InstallerUrl'].Trim()
    if ($RawResult.Contains('Verification') -and $null -ne $RawResult['Verification']) {
      if ($RawResult['Verification'] -isnot [Collections.IDictionary]) {
        throw 'ResolveInstallerUrl Verification must be a dictionary.'
      }
      $RawDestVer = $RawResult['Verification']
    }
    if ($RawResult.Contains('ReuseProbeOnMatchingDestinationChecksum')) {
      if ($RawResult['ReuseProbeOnMatchingDestinationChecksum'] -isnot [bool]) {
        throw 'ResolveInstallerUrl ReuseProbeOnMatchingDestinationChecksum must be a boolean.'
      }
      $ReuseOptIn = [bool]$RawResult['ReuseProbeOnMatchingDestinationChecksum']
    }
  } else {
    throw 'ResolveInstallerUrl must return null, an absolute HTTP(S) URL string, or a dictionary with InstallerUrl.'
  }

  $DestUri = $null
  if (-not [uri]::TryCreate($DestUrlRaw, [UriKind]::Absolute, [ref]$DestUri) -or $DestUri.Scheme -notin 'https', 'http' -or $DestUri.UserInfo) {
    throw 'ResolveInstallerUrl returned an invalid URL; expected an absolute HTTP(S) URL without embedded credentials.'
  }
  $CanonicalDest = Get-InstallerVerificationUrlKey -Uri $DestUrlRaw
  if ($CanonicalDest -ceq $Record.CanonicalUrl) {
    if ($ReuseOptIn) {
      throw 'ResolveInstallerUrl ReuseProbeOnMatchingDestinationChecksum requires a destination URL differing from the probe URL.'
    }
    if ($null -ne $RawDestVer) {
      throw 'ResolveInstallerUrl cannot attach Verification when returning the probe URL unchanged; attach probe verification via tracking Verification or Register-DumplingsInstallerVerification.'
    }
    return [pscustomobject]@{
      Promoted                                = $false
      SubmittedUrl                            = $ProbeUrlRaw
      CanonicalSubmittedUrl                   = $Record.CanonicalUrl
      DestUri                                 = $Record.Uri
      DestSpec                                = $null
      ReuseProbeOnMatchingDestinationChecksum = $false
    }
  }

  $ResolverSpec = if ($null -ne $RawDestVer) {
    New-InstallerVerificationSpec -InstallerUrl $CanonicalDest -RawSpec $RawDestVer -ResolvedConfig $ResolvedVerConfig
  } else { $null }
  $TaskDestSpec = if ($NormalizedTaskVerifications.Contains($CanonicalDest)) { $NormalizedTaskVerifications[$CanonicalDest] } else { $null }
  $EffectiveDestSpec = $null
  if ($null -ne $ResolverSpec -and $null -ne $TaskDestSpec) {
    if ($ResolverSpec.PolicyDigest -cne $TaskDestSpec.PolicyDigest) {
      throw "Conflicting installer verification specifications for destination '$CanonicalDest' between ResolveInstallerUrl and registered task verifications."
    }
    $EffectiveDestSpec = $TaskDestSpec
  } elseif ($null -ne $ResolverSpec) {
    $EffectiveDestSpec = $ResolverSpec
  } elseif ($null -ne $TaskDestSpec) {
    $EffectiveDestSpec = $TaskDestSpec
  }

  if ($ReuseOptIn) {
    if ($null -eq $EffectiveDestSpec -or $EffectiveDestSpec.Mode -cne 'Enforce' -or [string]::IsNullOrWhiteSpace([string]$EffectiveDestSpec.ExpectedHash)) {
      throw "ReuseProbeOnMatchingDestinationChecksum for '$CanonicalDest' requires an Enforce destination Verification specification with ExpectedHash."
    }
    $AlgCheck = [string]$EffectiveDestSpec.ChecksumAlgorithm
    if ($AlgCheck -notin '', 'SHA256') {
      throw "ReuseProbeOnMatchingDestinationChecksum for '$CanonicalDest' requires a SHA256 ExpectedHash (got '$AlgCheck')."
    }
    $RawExpHash = [string]$EffectiveDestSpec.ExpectedHash
    if ($RawExpHash -cnotmatch '\A[a-fA-F0-9]{64}\z') {
      throw "ReuseProbeOnMatchingDestinationChecksum for '$CanonicalDest' requires an exact 64-character hexadecimal SHA-256 ExpectedHash."
    }
  }

  return [pscustomobject]@{
    Promoted                                = $true
    SubmittedUrl                            = $DestUrlRaw
    CanonicalSubmittedUrl                   = $CanonicalDest
    DestUri                                 = $DestUri
    DestSpec                                = $EffectiveDestSpec
    ReuseProbeOnMatchingDestinationChecksum = $ReuseOptIn
  }
}

function Resolve-InstallerTrackingDestinationArtifact {
  param (
    [Parameter(Mandatory)]$Record,
    [Parameter(Mandatory)]$ResolvedDest,
    [Parameter(Mandatory)][string]$ExpectedProbeSha256,
    [AllowNull()][object]$ProbePath,
    [AllowNull()][string]$ProbeIdentity,
    [Parameter(Mandatory)][string]$AcquisitionPolicy,
    [AllowNull()]$TaskExistingFiles,
    [AllowNull()]$TaskExistingEvidence,
    [Parameter(Mandatory)]$OwnedFiles,
    [Parameter(Mandatory)]$FileEvidence,
    [Parameter(Mandatory)]$VerificationCache,
    [AllowNull()]$SidecarFetcher,
    [Parameter(Mandatory)][DateTimeOffset]$NowUtc,
    [Parameter(Mandatory)]$Messages,
    [Parameter(Mandatory)]$DestDownloads,
    [AllowNull()]$ResolvedVerConfig
  )

  $ActualProbePath = if ($null -eq $ProbePath -or ($ProbePath -is [string] -and [string]::IsNullOrWhiteSpace($ProbePath))) { $null } else { [string]$ProbePath }
  $DestSpec = $ResolvedDest.DestSpec
  $ExpectedProbeUpper = $ExpectedProbeSha256.ToUpperInvariant()
  $DestSettings = Copy-Object $Record.Options
  $DestSettings['Headers'] = Get-InstallerTrackingDestinationHeaders -ProbeUri $Record.Uri -DestUri $ResolvedDest.DestUri -Headers $Record.Options.Headers
  $DestReqId = Get-InstallerTrackingRequestIdentity $ResolvedDest.DestUri $DestSettings

  # Path A: Opt-in zero-redownload fast-reuse ONLY when an independently supplied
  # Enforce exact 64-hex SHA256 ExpectedHash for the destination matches the verified probe bytes.
  if ($ResolvedDest.ReuseProbeOnMatchingDestinationChecksum -and
    $null -ne $DestSpec -and $DestSpec.Mode -ceq 'Enforce' -and
    -not [string]::IsNullOrWhiteSpace([string]$DestSpec.ExpectedHash) -and
    $null -ne $ActualProbePath -and
    (Test-Path -LiteralPath $ActualProbePath)) {
    $AlgCheck = [string]$DestSpec.ChecksumAlgorithm
    $RawExpHash = [string]$DestSpec.ExpectedHash
    if ($AlgCheck -in '', 'SHA256' -and $RawExpHash -cmatch '\A[a-fA-F0-9]{64}\z') {
      if (-not [StringComparer]::OrdinalIgnoreCase.Equals($RawExpHash, $ExpectedProbeUpper)) {
        throw "Promoted destination '$($ResolvedDest.CanonicalSubmittedUrl)' expected SHA-256 '$($RawExpHash.ToUpperInvariant())' does not match probe SHA-256 '$ExpectedProbeUpper'; retaining accepted state."
      }
      if (-not [string]::IsNullOrWhiteSpace($ProbeIdentity) -and $ProbeIdentity -cne (Get-InstallerTrackingFileIdentity $ActualProbePath)) {
        throw "Installer probe file '$ActualProbePath' changed before destination verification."
      }
      $ExistingRec = $null
      foreach ($EvSource in @($FileEvidence, $TaskExistingEvidence)) {
        if ($EvSource -is [Collections.IDictionary] -and $EvSource.Contains($ActualProbePath) -and $EvSource[$ActualProbePath] -is [Collections.IDictionary]) {
          $RMap = $EvSource[$ActualProbePath]['Verifications']
          if ($RMap -is [Collections.IDictionary] -and $RMap.Contains($DestSpec.PolicyDigest)) {
            $CandRec = $RMap[$DestSpec.PolicyDigest]
            if (Test-InstallerVerificationReceiptValid -Receipt $CandRec -PolicyDigest $DestSpec.PolicyDigest -ContentSha256 $ExpectedProbeUpper -NowUtc $NowUtc) {
              $ExistingRec = $CandRec
              break
            }
          }
        }
      }
      $VerReceipt = if ($null -ne $ExistingRec) {
        $ExistingRec
      } else {
        $FreshRec = Invoke-InstallerArtifactVerification -Path $ActualProbePath -Spec $DestSpec -Cache $VerificationCache -SidecarFetcher $SidecarFetcher -NowUtc $NowUtc
        if (-not [StringComparer]::Ordinal.Equals([string]$FreshRec.ContentSha256, $ExpectedProbeUpper)) {
          throw "Installer file '$ActualProbePath' changed between SHA-256 calculation ('$ExpectedProbeUpper') and destination verification ('$($FreshRec.ContentSha256)')."
        }
        $FreshRec
      }
      if (-not $VerReceipt.Verified -or $VerReceipt.Mode -cne 'Enforce') {
        throw "Destination verification for '$($ResolvedDest.CanonicalSubmittedUrl)' did not produce an enforced receipt."
      }
      $RecMap = New-InstallerOrdinalDictionary
      $RecMap[$DestSpec.PolicyDigest] = $VerReceipt
      Merge-InstallerFileEvidence -Destination $FileEvidence -Path $ActualProbePath -Entry ([ordered]@{
          Identity      = (Get-InstallerTrackingFileIdentity $ActualProbePath)
          Sha256        = $ExpectedProbeUpper
          Verifications = $RecMap
        })
      return [pscustomobject]@{
        Path            = $ActualProbePath
        Sha256          = $ExpectedProbeUpper
        Receipt         = $VerReceipt
        Downloaded      = $false
        RequestIdentity = $DestReqId
        CallbackStatus  = $null
        Identity        = (Get-InstallerTrackingFileIdentity $ActualProbePath)
      }
    }
  }

  # Path B: Default direct destination acquisition + exact byte-identity verification against probe.
  # Under Full, always acquire directly (deduplicated within this decision by $DestDownloads);
  # only CachedOnly reuses pre-existing cached destination files.
  if (-not $DestDownloads.ContainsKey($DestReqId)) {
    if ($AcquisitionPolicy -ceq 'CachedOnly') {
      $CachedFile = Find-CompleteCachedInstallerFile -CanonicalUrl $ResolvedDest.CanonicalSubmittedUrl -RawUrl $ResolvedDest.SubmittedUrl `
        -FileMaps @($TaskExistingFiles) -FileEvidence $TaskExistingEvidence
      if ($null -eq $CachedFile) {
        throw "Installer acquisition policy 'CachedOnly' requires a complete cached file for promoted destination '$($ResolvedDest.CanonicalSubmittedUrl)'."
      }
      $DestPath = $CachedFile.FullName
      $IdentityBefore = Get-InstallerTrackingFileIdentity $DestPath
      $DestSha256 = (Get-FileHash -LiteralPath $DestPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
      if ($IdentityBefore -cne (Get-InstallerTrackingFileIdentity $DestPath)) { throw 'Promoted destination installer changed while its hash was being calculated.' }
      $DestDownloads[$DestReqId] = @{ Path = $DestPath; Sha256 = $DestSha256; Identity = $IdentityBefore; CallbackStatus = $null; Downloaded = $false }
    } else {
      $Destination = New-TempFile
      $null = $OwnedFiles.Add($Destination)
      $CallbackStatus = $null
      if ($DestSettings.Download) {
        $Downloaded = & $DestSettings.Download $ResolvedDest.DestUri $Destination $DestSettings
        $DestPath = [string](Get-InstallerTrackingValue $Downloaded Path)
        if ([string]::IsNullOrWhiteSpace($DestPath)) { throw 'Custom Download must return Path, optional OwnsFile, and optional Response.' }
        $LocalFile = Get-Item -LiteralPath $DestPath -ErrorAction Stop
        $DestPath = $LocalFile.FullName
        if (Get-InstallerTrackingValue $Downloaded OwnsFile) { $null = $OwnedFiles.Add($DestPath) }
        $Response = Get-InstallerTrackingValue $Downloaded Response
        $CallbackStatus = Get-InstallerTrackingValue $Response StatusCode
        $CallbackHeaders = Get-InstallerTrackingValue $Response Headers
        if ($LocalFile -isnot [IO.FileInfo] -or
          ($null -ne $Response -and $CallbackStatus -ne 200) -or
          ($null -ne $CallbackHeaders -and $CallbackHeaders -isnot [Collections.IDictionary]) -or
          !(Test-InstallerTrackingCompleteArtifact -File $LocalFile -Observation $Response) -or
          !(Test-InstallerTrackingCompleteArtifact -File $LocalFile -Observation $Downloaded)) {
          throw 'Custom destination installer download did not produce a complete file.'
        }
        $IdentityBefore = Get-InstallerTrackingFileIdentity $DestPath
        $DestSha256 = (Get-FileHash -LiteralPath $DestPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
      } else {
        $Arguments = @{ Uri = $ResolvedDest.DestUri; DestinationPath = $Destination; Header = $DestSettings.Headers }
        foreach ($Name in 'UserAgent', 'Proxy') { if ($DestSettings.Contains($Name)) { $Arguments[$Name] = $DestSettings[$Name] } }
        $Downloaded = Invoke-HttpInstallerDownload @Arguments
        $LocalFile = Get-Item -LiteralPath $Downloaded.DestinationPath -ErrorAction Stop
        $DestPath = $LocalFile.FullName
        $null = $OwnedFiles.Add($DestPath)
        $Response = ConvertFrom-HttpInstallerDownloadResponseHeader -Result $Downloaded -Uri $ResolvedDest.DestUri
        if ($LocalFile -isnot [IO.FileInfo] -or
          ($null -ne $Response -and $null -ne $Response.StatusCode -and $Response.StatusCode -notin 200, 206) -or
          !(Test-InstallerTrackingCompleteArtifact -File $LocalFile -Observation $Downloaded)) {
          throw 'Downloaded promoted destination installer did not produce a complete file.'
        }
        $IdentityBefore = Get-InstallerTrackingFileIdentity $DestPath
        $DestSha256 = (Get-FileHash -LiteralPath $DestPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
      }
      if ($IdentityBefore -cne (Get-InstallerTrackingFileIdentity $DestPath)) { throw 'Promoted destination installer changed while its hash was being calculated.' }
      $DestDownloads[$DestReqId] = @{ Path = $DestPath; Sha256 = $DestSha256; Identity = $IdentityBefore; CallbackStatus = $CallbackStatus; Downloaded = $true }
    }
  }

  $Dl = $DestDownloads[$DestReqId]
  $DestPath = $Dl.Path
  $DestSha256 = $Dl.Sha256
  $VerReceipt = $null
  if ($null -ne $DestSpec) {
    $ExistingRec = $null
    foreach ($EvSource in @($FileEvidence, $TaskExistingEvidence)) {
      if ($EvSource -is [Collections.IDictionary] -and $EvSource.Contains($DestPath) -and $EvSource[$DestPath] -is [Collections.IDictionary]) {
        $RMap = $EvSource[$DestPath]['Verifications']
        if ($RMap -is [Collections.IDictionary] -and $RMap.Contains($DestSpec.PolicyDigest)) {
          $CandRec = $RMap[$DestSpec.PolicyDigest]
          if (Test-InstallerVerificationReceiptValid -Receipt $CandRec -PolicyDigest $DestSpec.PolicyDigest -ContentSha256 $DestSha256 -NowUtc $NowUtc) {
            $ExistingRec = $CandRec
            break
          }
        }
      }
    }
    $VerReceipt = if ($null -ne $ExistingRec) {
      $ExistingRec
    } else {
      $FreshRec = Invoke-InstallerArtifactVerification -Path $DestPath -Spec $DestSpec -Cache $VerificationCache -SidecarFetcher $SidecarFetcher -NowUtc $NowUtc
      if (-not [StringComparer]::Ordinal.Equals([string]$FreshRec.ContentSha256, $DestSha256)) {
        throw "Promoted destination file '$DestPath' changed between SHA-256 calculation ('$DestSha256') and verification ('$($FreshRec.ContentSha256)')."
      }
      $FreshRec
    }
    if ($VerReceipt.Verified -eq $false -and $VerReceipt.Mode -ceq 'Warn' -and $VerReceipt['Error']) {
      $Messages.Add("Installer verification warning for '$($ResolvedDest.CanonicalSubmittedUrl)': $($VerReceipt.Error)")
    }
  }

  if ($DestSha256 -cne $ExpectedProbeUpper) {
    throw "Promoted destination '$($ResolvedDest.CanonicalSubmittedUrl)' SHA-256 '$DestSha256' does not match probe SHA-256 '$ExpectedProbeUpper'; retaining accepted state."
  }

  $EvToMerge = [ordered]@{ Identity = $Dl.Identity; Sha256 = $DestSha256 }
  if ($null -ne $Dl.CallbackStatus) {
    $EvToMerge['HttpStatusCode'] = [int]$Dl.CallbackStatus
    $EvToMerge['IsComplete'] = $true
  }
  if ($null -ne $VerReceipt -and $VerReceipt.Verified -and $VerReceipt.Mode -ceq 'Enforce') {
    $RecMap = New-InstallerOrdinalDictionary
    $RecMap[$DestSpec.PolicyDigest] = $VerReceipt
    $EvToMerge['Verifications'] = $RecMap
  }
  Merge-InstallerFileEvidence -Destination $FileEvidence -Path $DestPath -Entry $EvToMerge

  return [pscustomobject]@{
    Path            = $DestPath
    Sha256          = $DestSha256
    Receipt         = $VerReceipt
    Downloaded      = [bool]$Dl.Downloaded
    RequestIdentity = $DestReqId
    CallbackStatus  = $Dl.CallbackStatus
    Identity        = $Dl.Identity
  }
}

function Get-PackageTaskInstallerUpdate {
  <#
  .SYNOPSIS
    Prepare a versionless PackageTask decision without publishing or persisting it.
  .PARAMETER Task
    PackageTask supplying LastState, CurrentState and existing InstallerFiles.
  .PARAMETER Options
    Validator (Auto/ETag/LastModified/ContentLength/Header/Hash/Value), required
    ReadVersion(Path, Installer), ValidatorValue (non-secret scalar string for
    Value tracking), HeaderName, SelectValue(values), Method,
    SkipOlderLastModified preserves a LastModified task's no-publish guard on a regressed probe timestamp, unless forced.
    SkipOlderLastModifiedScope controls whether SkipOlderLastModified applies only to the same URL ('SameUrl', default) or across URL changes on the same artifact key ('AnyUrl').
    Headers, UserAgent, Proxy, Probe(Uri, Options), Download(Uri, DestinationPath,
    Options), RequestKey, VersionKey, AllowRollback and per-entry Installers overrides.
    Overrides require InstallerIndex; Key disambiguates nonliteral selectors.
  .PARAMETER Force
    Re-download and read every artifact, ignoring accepted validators and hashes.
  .OUTPUTS
    A runtime-only decision with CandidateState, artifact evidence, file ownership,
    and action flags. PackageTask owns applying and completing this decision.
    Custom downloads return Path, OwnsFile (false by default), and optional Response
    with HTTP 200 StatusCode, a Headers dictionary, and optional RequestUri. A
    nonempty Path without Response is a trusted legacy callback assertion that
    the file is complete. Supplied transfer evidence must agree with the file;
    a supplied hash is never a substitute for hashing the file.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Options,
    [switch]$Force,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow
  )

  $Allowed = @('Validator', 'ValidatorValue', 'ReadVersion', 'HeaderName', 'SelectValue', 'Method', 'Headers', 'UserAgent', 'Proxy', 'Probe', 'Download', 'RequestKey', 'VersionKey', 'AllowRollback', 'SubmitOnChanged', 'NotifyOnChanged', 'SkipOlderLastModified', 'SkipOlderLastModifiedScope', 'ResolveInstallerUrl', 'ResolveUrlKey', 'Installers', 'Key', 'InstallerIndex', 'Verification', 'LegacyBaseline')
  foreach ($Name in $Options.psbase.Keys) { if ($Name -notin $Allowed -or $Name -eq 'InstallerIndex') { throw "Unknown installer tracking option '$Name'." } }
  foreach ($BoolOpt in 'AllowRollback', 'SubmitOnChanged', 'NotifyOnChanged', 'SkipOlderLastModified') {
    if ($Options.Contains($BoolOpt) -and $Options[$BoolOpt] -isnot [bool]) {
      throw "Installer tracking option '$BoolOpt' must be a boolean."
    }
  }
  $Defaults = @{ Validator = 'Auto'; Method = 'HEAD'; Headers = @{} }
  foreach ($Name in $Options.psbase.Keys) { $Defaults[$Name] = $Options[$Name] }
  $Overrides = @{}
  foreach ($Override in @($Options.Installers)) {
    if ($null -eq $Override) { continue }
    if ($Override -isnot [Collections.IDictionary] -or -not $Override.Contains('InstallerIndex')) { throw 'An installer tracking override requires InstallerIndex.' }
    foreach ($Name in $Override.psbase.Keys) { if ($Name -notin $Allowed -or $Name -in 'Installers', 'AllowRollback', 'SubmitOnChanged', 'NotifyOnChanged', 'LegacyBaseline') { throw "Unknown per-installer tracking option '$Name'." } }
    $Index = [int]$Override.InstallerIndex
    if ($Index -lt 0 -or $Index -ge $Task.CurrentState.Installer.Count -or $Overrides.Contains($Index)) { throw 'Invalid or duplicate installer tracking override index.' }
    $Overrides[$Index] = $Override
  }
  if ($Task.CurrentState.Installer.Count -eq 0) { throw 'Installer tracking requires at least one installer.' }
  $Tracking = $Task.LastState['InstallerTracking']
  if ($Tracking -and ($Tracking -isnot [Collections.IDictionary] -or $Tracking.SchemaVersion -ne 1 -or $Tracking.Artifacts -isnot [Collections.IDictionary])) { throw 'Unsupported or malformed InstallerTracking state.' }
  $Candidate = Copy-Object $Task.CurrentState
  $NewTracking = [ordered]@{ SchemaVersion = 1; Artifacts = [ordered]@{} }
  $Records = [Collections.Generic.List[object]]::new()
  $Keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
  $OwnedFiles = [Collections.Generic.HashSet[string]]::new($PathComparer)
  $Files = New-InstallerOrdinalDictionary
  $FileEvidence = New-InstallerPathDictionary
  $Requests = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $DownloadIdentities = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $KeepFiles = $false
  $Messages = [Collections.Generic.List[string]]::new()
  $TaskConfig = Get-InstallerTrackingValue $Task Config
  $TaskVerificationConfig = if ($TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('InstallerVerification')) { $TaskConfig['InstallerVerification'] } else { $null }
  $TaskRootPath = [string](Get-InstallerTrackingValue $Task Path)
  $ResolvedVerConfig = Resolve-InstallerVerificationConfig -Config $TaskVerificationConfig -TaskRootPath $TaskRootPath
  $TaskVerifications = Get-InstallerTrackingValue $Task InstallerVerifications
  $TaskExistingFiles = Get-InstallerTrackingValue $Task InstallerFiles
  $TaskExistingEvidence = Get-InstallerTrackingValue $Task InstallerFileEvidence
  $TaskServices = Get-InstallerTrackingValue $Task Services
  $AcquisitionPolicy = if ($TaskConfig -is [Collections.IDictionary] -and ([Collections.IDictionary]$TaskConfig).Contains('WinGetInstallerAcquisitionPolicy')) {
    Resolve-InstallerAcquisitionPolicy -Policy $TaskConfig['WinGetInstallerAcquisitionPolicy']
  } else { 'Full' }
  $SidecarFetcher = $null
  if ($TaskServices -is [Collections.IDictionary] -and $TaskServices.Keys -ccontains 'Network.InstallerTracking.SidecarFetcher') {
    $Svc = $TaskServices['Network.InstallerTracking.SidecarFetcher']
    if ($Svc -is [Collections.IDictionary] -and ([Collections.IDictionary]$Svc).Contains('Fetch')) { $SidecarFetcher = $Svc['Fetch'] }
    elseif ($Svc -is [scriptblock]) { $SidecarFetcher = $Svc }
  }
  $VerificationCache = New-InstallerVerificationCache
  $NormalizedTaskVerifications = New-InstallerOrdinalDictionary
  $EffectiveVerifications = New-InstallerOrdinalDictionary
  if ($TaskVerifications -is [Collections.IDictionary]) {
    foreach ($Pair in $TaskVerifications.GetEnumerator()) {
      $VKey = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
      $RawV = if ($Pair.Value -is [Collections.IDictionary] -and ([Collections.IDictionary]$Pair.Value).Contains('RawSpec')) { $Pair.Value['RawSpec'] } else { $Pair.Value }
      $VSpec = New-InstallerVerificationSpec -InstallerUrl $VKey -RawSpec $RawV -ResolvedConfig $ResolvedVerConfig
      if ($NormalizedTaskVerifications.Contains($VKey) -and $NormalizedTaskVerifications[$VKey].PolicyDigest -cne $VSpec.PolicyDigest) {
        throw "Conflicting installer verification registrations for '$VKey'."
      }
      $NormalizedTaskVerifications[$VKey] = $VSpec
    }
  }
  $SeenCandidateUrlKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  try {
    # Validate all selectors/options before any network activity. Each entry keeps
    # its own version reader even when several entries share physical bytes.
    for ($Index = 0; $Index -lt $Candidate.Installer.Count; $Index++) {
      $Installer = $Candidate.Installer[$Index]
      $Settings = Copy-Object $Defaults
      if ($Overrides.Contains($Index)) {
        $Override = $Overrides[$Index]
        if ($Override.Contains('Validator')) {
          if ($Override.Validator -ne 'Value' -and -not $Override.Contains('ValidatorValue')) {
            $null = $Settings.Remove('ValidatorValue')
          } elseif ($Override.Validator -eq 'Value') {
            foreach ($HttpKey in 'Probe', 'HeaderName', 'SelectValue') {
              if (-not $Override.Contains($HttpKey)) { $null = $Settings.Remove($HttpKey) }
            }
          }
        }
        if ($Override.Contains('SkipOlderLastModified')) {
          if ($Override['SkipOlderLastModified'] -isnot [bool]) {
            throw "Installer tracking option 'SkipOlderLastModified' must be a boolean."
          }
          if (-not $Override['SkipOlderLastModified'] -and -not $Override.Contains('SkipOlderLastModifiedScope')) {
            $null = $Settings.Remove('SkipOlderLastModifiedScope')
          }
        }
        foreach ($Name in $Override.psbase.Keys) { $Settings[$Name] = $Override[$Name] }
      }
      $CanonicalTrackingValidators = @{
        Auto          = 'Auto'
        ETag          = 'ETag'
        LastModified  = 'LastModified'
        ContentLength = 'ContentLength'
        Header        = 'Header'
        Hash          = 'Hash'
        Value         = 'Value'
      }
      if ($Settings.Validator -isnot [string] -or -not $CanonicalTrackingValidators.ContainsKey($Settings.Validator)) { throw 'Unknown installer tracking validator.' }
      $Settings['Validator'] = $CanonicalTrackingValidators[$Settings.Validator]
      if ($Settings.Validator -eq 'Value') {
        if (-not $Settings.Contains('ValidatorValue') -or $null -eq (ConvertTo-InstallerTrackingValidator 'Value' $Settings['ValidatorValue'])) {
          throw 'Value tracking requires a non-empty scalar string ValidatorValue without control characters (max 4096 chars).'
        }
        if ($Settings['Probe'] -or -not [string]::IsNullOrWhiteSpace([string]$Settings['HeaderName']) -or $Settings['SelectValue']) {
          throw 'Value tracking does not probe HTTP headers and cannot be combined with Probe, HeaderName, or SelectValue.'
        }
      } elseif ($Settings.Contains('ValidatorValue') -and $null -ne $Settings['ValidatorValue']) {
        throw "ValidatorValue requires Validator = 'Value'."
      }
      if ($Settings.SkipOlderLastModified -and $Settings.Validator -ne 'LastModified') { throw 'SkipOlderLastModified requires the LastModified validator.' }
      $CanonicalSkipOlderScopes = @{
        SameUrl = 'SameUrl'
        AnyUrl  = 'AnyUrl'
      }
      if ($Settings.Contains('SkipOlderLastModifiedScope') -and $null -ne $Settings['SkipOlderLastModifiedScope']) {
        if ($Settings['SkipOlderLastModifiedScope'] -isnot [string] -or -not $CanonicalSkipOlderScopes.ContainsKey($Settings['SkipOlderLastModifiedScope'])) {
          throw "Installer tracking option 'SkipOlderLastModifiedScope' must be 'SameUrl' or 'AnyUrl'."
        }
        $Settings['SkipOlderLastModifiedScope'] = $CanonicalSkipOlderScopes[$Settings['SkipOlderLastModifiedScope']]
      } else {
        $Settings['SkipOlderLastModifiedScope'] = 'SameUrl'
      }
      if ($Settings['SkipOlderLastModifiedScope'] -ceq 'AnyUrl' -and -not $Settings.SkipOlderLastModified) {
        throw "SkipOlderLastModifiedScope = 'AnyUrl' requires SkipOlderLastModified = `$true."
      }
      if ($Settings.Method -notin 'HEAD', 'GET') { throw 'Installer tracking Method must be HEAD or GET.' }
      if ($Settings.ReadVersion -isnot [scriptblock]) { throw 'Installer tracking requires a ReadVersion scriptblock.' }
      if ($Settings.Headers -isnot [Collections.IDictionary]) { throw 'Installer tracking Headers must be a dictionary.' }
      foreach ($Name in 'Probe', 'Download', 'SelectValue', 'ResolveInstallerUrl') { if ($Settings[$Name] -and $Settings[$Name] -isnot [scriptblock]) { throw "$Name must be a scriptblock." } }
      if ($Settings.Contains('ResolveUrlKey') -and $null -ne $Settings['ResolveUrlKey'] -and $Settings['ResolveUrlKey'] -isnot [string]) {
        throw 'ResolveUrlKey must be a string.'
      }
      if (($Settings.Probe -or $Settings.Download) -and [string]::IsNullOrWhiteSpace($Settings.RequestKey)) { throw 'Custom Probe/Download callbacks require a stable, non-secret RequestKey.' }
      if ($Settings.Validator -eq 'Header' -and [string]::IsNullOrWhiteSpace($Settings.HeaderName)) { throw 'Header tracking requires HeaderName.' }
      $Uri = $null
      $SelectorParts = @(foreach ($Key in 'Architecture', 'Scope', 'InstallerLocale', 'InstallerType', 'NestedInstallerType') {
          if ($Installer.Contains($Key) -and -not [string]::IsNullOrWhiteSpace([string]$Installer[$Key])) { "${Key}=$($Installer[$Key])" }
        })
      $InstallerLabel = "Installer #$($Index + 1)/$($Candidate.Installer.Count)" + ($SelectorParts.Count ? " ($($SelectorParts -join ', '))" : '')
      if ([string]::IsNullOrWhiteSpace([string]$Installer.InstallerUrl)) {
        throw "[$InstallerLabel] Installer tracking requires a non-empty InstallerUrl."
      }
      if (-not [uri]::TryCreate([string]$Installer.InstallerUrl, [UriKind]::Absolute, [ref]$Uri) -or $Uri.Scheme -notin 'https', 'http') {
        throw "[$InstallerLabel] Installer tracking requires an absolute HTTP(S) URL."
      }
      if ($Uri.UserInfo) {
        throw "[$InstallerLabel] Installer tracking requires an HTTP(S) URL without embedded credentials."
      }
      $Key = Get-InstallerTrackingKey $Installer $Settings.Key
      if (-not $Keys.Add($Key)) { throw 'Ambiguous installer tracking selectors; assign distinct Key values in Installers overrides.' }
      $CanonicalUrl = Get-InstallerVerificationUrlKey -Uri ([string]$Installer.InstallerUrl)
      $null = $SeenCandidateUrlKeys.Add($CanonicalUrl)
      $DeclaredSha256 = if ($Installer.Contains('InstallerSha256') -and -not [string]::IsNullOrWhiteSpace([string]$Installer['InstallerSha256'])) {
        ([string]$Installer['InstallerSha256']).Trim().ToUpperInvariant()
      } else { '' }
      $VerificationSpec = $null
      $OptionSpec = $null
      if ($Settings.Contains('Verification') -and $null -ne $Settings['Verification']) {
        if ($Settings['Verification'] -isnot [Collections.IDictionary]) { throw 'Installer tracking Verification option must be a dictionary.' }
        $OptionSpec = New-InstallerVerificationSpec -InstallerUrl $CanonicalUrl -RawSpec $Settings['Verification'] -ResolvedConfig $ResolvedVerConfig
      }
      $RegisteredSpec = if ($NormalizedTaskVerifications.Contains($CanonicalUrl)) { $NormalizedTaskVerifications[$CanonicalUrl] } else { $null }
      if ($null -ne $OptionSpec -and $null -ne $RegisteredSpec) {
        if ($OptionSpec.PolicyDigest -cne $RegisteredSpec.PolicyDigest) {
          throw "Conflicting installer verification specifications for '$CanonicalUrl' between tracking options and registered task verifications."
        }
        $VerificationSpec = $RegisteredSpec
      } elseif ($null -ne $OptionSpec) {
        $VerificationSpec = $OptionSpec
      } elseif ($null -ne $RegisteredSpec) {
        $VerificationSpec = $RegisteredSpec
      }
      if ($null -ne $VerificationSpec) {
        if ($EffectiveVerifications.Contains($CanonicalUrl) -and $EffectiveVerifications[$CanonicalUrl].PolicyDigest -cne $VerificationSpec.PolicyDigest) {
          throw "Conflicting per-row installer verification specifications for shared URL '$CanonicalUrl'."
        }
        $EffectiveVerifications[$CanonicalUrl] = $VerificationSpec
      }
      $Identity = Get-InstallerTrackingRequestIdentity $Uri $Settings
      if ($DownloadIdentities.ContainsKey($CanonicalUrl) -and $DownloadIdentities[$CanonicalUrl] -cne $Identity) { throw 'Different download requests for the same InstallerUrl cannot share InstallerFiles; use distinct artifact URLs.' }
      $DownloadIdentities[$CanonicalUrl] = $Identity
      $Previous = if ($Tracking) { $Tracking.Artifacts[$Key] } else { $null }
      if ($null -ne $Previous -and $Previous -isnot [Collections.IDictionary]) { throw 'Malformed installer tracking artifact record.' }
      $Records.Add([pscustomobject]@{
          Key = $Key; InstallerIndex = $Index; Uri = $Uri; CanonicalUrl = $CanonicalUrl; DeclaredSha256 = $DeclaredSha256
          VerificationSpec = $VerificationSpec; Options = $Settings; Previous = $Previous; RequestIdentity = $Identity
          HasPrevious = $false; SameReader = $false; ReaderIdentity = ''; SourceIdentity = ''; FastMatch = $false
          EffectiveFastMatch = $false; VerifiedReceipt = $null; Sha256 = ''
          LegacyLastIndex = $null; LegacySha256 = ''; LegacyUrl = ''; LegacyRowHasUrl = $false; LegacyBaseline = $null
          LegacyProbeMatched = $false; LegacyBootstrapState = ''; LegacyBootstrapReason = ''
          DeferredValidatorValue = $null; VerifiedDigestValue = $false; ProbeLastModified = $null; PreviousNewestLastModified = $null
          PrevPromo = $null; ResolveUrlIdentity = ''; SameResolveUrl = $true; DestVerificationFastMatchOk = $true; ProbeVerificationFastMatchOk = $true
          SubmittedUrl = [string]$Installer.InstallerUrl; CanonicalSubmittedUrl = $CanonicalUrl; SubmittedSourceIdentity = ''; SubmittedSha256 = ''
          Promoted = $false; DestSpec = $null; DestReceipt = $null; FinalRequestIdentity = $Identity
          NeedsDestPolicyReconstruction = $false; ProbePath = $null; ProbeIdentity = ''; ResolvedVersion = ''; ResolvedRealVersion = ''; SameBytes = $false; FinalFilePath = $null
        })
    }
    $HasAnyResolver = $false
    foreach ($Record in $Records) { if ($null -ne $Record.Options.ResolveInstallerUrl) { $HasAnyResolver = $true; break } }
    if (-not $HasAnyResolver) {
      foreach ($Pair in $NormalizedTaskVerifications.GetEnumerator()) {
        if ($Pair.Value.Mode -ceq 'Enforce' -and -not $SeenCandidateUrlKeys.Contains([string]$Pair.Key)) {
          throw "Enforced installer verification registration for '$($Pair.Key)' did not match any installer in the candidate release."
        }
      }
    }
    # Propagate effective shared-URL verification specs to every row sharing that URL,
    # then enforce static Required: true before ReadVersion so verification always precedes payload parsing.
    foreach ($Record in $Records) {
      if ($null -eq $Record.VerificationSpec -and $EffectiveVerifications.Contains($Record.CanonicalUrl)) {
        $Record.VerificationSpec = $EffectiveVerifications[$Record.CanonicalUrl]
      }
      if ($null -eq $Record.VerificationSpec -and $null -ne $ResolvedVerConfig -and $ResolvedVerConfig.Required) {
        throw "Task requires InstallerVerification for '$($Record.CanonicalUrl)', but no verification specification was registered for this installer."
      }
    }

    $Artifacts = [Collections.Generic.List[object]]::new()
    $BytesChanged = $false
    $UrlsChanged = $false
    $NewTask = $Task.Status.Contains('New') -or [string]::IsNullOrWhiteSpace([string]$Task.LastState.Version)
    $HasLegacySnapshot = ($null -eq $Tracking) -and (-not $NewTask)
    $IsLegacyBootstrap = $HasLegacySnapshot -and (-not $Force)

    # Collect release-wide historical enforced destination policies by canonical URL (P0-1 & P0-2):
    # includes both promoted records (DestinationVerificationPolicyDigest) AND direct/transitioned
    # records (VerificationPolicyDigest matched to SubmittedUrl or LastState.Installer URL) so
    # historical protection survives canonical URL spelling changes, resolver removal, and subsequent polls.
    $HistoricalEnforcedByCanonicalUrl = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $HistoricalPromotedByCanonicalUrl = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
    $LastInstallerCanonBySourceId = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    if ($Task.LastState -is [Collections.IDictionary] -and $Task.LastState.Contains('Installer') -and $null -ne $Task.LastState['Installer']) {
      foreach ($LastRowItem in @($Task.LastState['Installer'])) {
        if ($LastRowItem -is [Collections.IDictionary] -and $LastRowItem.Contains('InstallerUrl') -and $LastRowItem['InstallerUrl'] -is [string] -and -not [string]::IsNullOrWhiteSpace($LastRowItem['InstallerUrl'])) {
          $RawLU = $LastRowItem['InstallerUrl']
          $LastInstallerCanonBySourceId[(Get-InstallerTrackingDigest $RawLU)] = Get-InstallerVerificationUrlKey -Uri $RawLU
        }
      }
    }
    if ($null -ne $Tracking -and $Tracking.Artifacts -is [Collections.IDictionary]) {
      foreach ($ArtEntry in $Tracking.Artifacts.psbase.Values) {
        if ($ArtEntry -isnot [Collections.IDictionary]) { continue }
        $HistPromo = Test-InstallerTrackingPromotionState $ArtEntry
        if ($HistPromo.Promoted) {
          $HistCanon = Get-InstallerVerificationUrlKey -Uri $HistPromo.SubmittedUrl
          if (-not $HistoricalPromotedByCanonicalUrl.ContainsKey($HistCanon)) {
            $HistoricalPromotedByCanonicalUrl[$HistCanon] = [Collections.Generic.List[string]]::new()
          }
          $HistoricalPromotedByCanonicalUrl[$HistCanon].Add([string]$HistPromo.DestPolicyDigest)
          if (-not [string]::IsNullOrWhiteSpace($HistPromo.DestPolicyDigest)) {
            $HistoricalEnforcedByCanonicalUrl[$HistCanon] = $HistPromo.DestPolicyDigest
          }
        } elseif ($ArtEntry.Contains('VerificationPolicyDigest') -and $ArtEntry['VerificationPolicyDigest'] -is [string] -and $ArtEntry['VerificationPolicyDigest'] -cmatch '\A[a-fA-F0-9]{64}\z') {
          $DirectHistCanon = $null
          if ($HistPromo.HasPromotionFields -and -not [string]::IsNullOrWhiteSpace($HistPromo.SubmittedUrl)) {
            $DirectHistCanon = Get-InstallerVerificationUrlKey -Uri $HistPromo.SubmittedUrl
          } elseif ($ArtEntry.Contains('SourceIdentity') -and $ArtEntry['SourceIdentity'] -is [string] -and $LastInstallerCanonBySourceId.ContainsKey($ArtEntry['SourceIdentity'])) {
            $DirectHistCanon = $LastInstallerCanonBySourceId[$ArtEntry['SourceIdentity']]
          }
          if (-not [string]::IsNullOrWhiteSpace($DirectHistCanon)) {
            $HistoricalEnforcedByCanonicalUrl[$DirectHistCanon] = $ArtEntry['VerificationPolicyDigest'].ToUpperInvariant()
          }
        }
      }
      foreach ($Pair in $HistoricalPromotedByCanonicalUrl.GetEnumerator()) {
        $DistinctDigests = @($Pair.Value | Select-Object -Unique)
        if ($DistinctDigests.Count -gt 1) {
          throw "Malformed InstallerTracking state: shared promoted destination '$($Pair.Key)' has divergent DestinationVerificationPolicyDigest values across sibling rows."
        }
      }
    }

    # Validate selector-keyed LegacyBaseline (even when already bootstrapped so schema errors never hide).
    $RecordByKey = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Record in $Records) { $RecordByKey[$Record.Key] = $Record }
    if ($Options.Contains('LegacyBaseline') -and $null -ne $Options['LegacyBaseline']) {
      $RawLegacyBaseline = $Options['LegacyBaseline']
      $BaselineList = if ($RawLegacyBaseline -is [Collections.IDictionary]) {
        @($RawLegacyBaseline)
      } elseif ($RawLegacyBaseline -is [Collections.IEnumerable] -and $RawLegacyBaseline -isnot [string]) {
        @($RawLegacyBaseline)
      } else {
        throw 'LegacyBaseline must be a dictionary or list of selector-keyed dictionaries.'
      }
      $AllowedBaselineKeys = @('Key', 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope', 'Validator', 'HeaderName', 'SelectValue', 'Values', 'InstallerUrl', 'Sha256', 'Promoted')
      $BaselineSelectorKeys = @('InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope')
      $SeenBaselineKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($Entry in $BaselineList) {
        if ($null -eq $Entry) { continue }
        if ($Entry -isnot [Collections.IDictionary]) { throw 'Each LegacyBaseline entry must be a dictionary.' }
        foreach ($BKey in $Entry.psbase.Keys) {
          if ($BKey -notin $AllowedBaselineKeys) { throw "Unknown LegacyBaseline option '$BKey'." }
        }
        $HasExplicitKey = $Entry.Contains('Key')
        $ExplicitKey = $null
        if ($HasExplicitKey) {
          if ($Entry['Key'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry['Key'])) {
            throw 'LegacyBaseline Key must be a non-empty string.'
          }
          $ExplicitKey = $Entry['Key']
        }
        $SelectorDict = [ordered]@{}
        foreach ($SelName in $BaselineSelectorKeys) {
          if (-not $Entry.Contains($SelName)) { continue }
          if ($Entry[$SelName] -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry[$SelName])) {
            throw "LegacyBaseline selector '$SelName' must be a non-empty string."
          }
          $SelectorDict[$SelName] = $Entry[$SelName]
        }
        if ($HasExplicitKey -and $SelectorDict.Count -gt 0) {
          throw 'LegacyBaseline entry cannot specify both Key and selector properties.'
        }
        $EntryKey = Get-InstallerTrackingKey $SelectorDict $ExplicitKey
        if (-not $SeenBaselineKeys.Add($EntryKey)) {
          throw "Duplicate LegacyBaseline entry for selector/key '$EntryKey'."
        }
        $CanonicalLegacyValidators = @{
          ETag          = 'ETag'
          LastModified  = 'LastModified'
          ContentLength = 'ContentLength'
          Header        = 'Header'
        }
        $ExplicitValidator = $null
        if ($Entry.Contains('Validator') -and $null -ne $Entry['Validator']) {
          if ($Entry['Validator'] -isnot [string] -or -not $CanonicalLegacyValidators.ContainsKey($Entry['Validator'])) {
            throw 'LegacyBaseline Validator must be one of ETag, LastModified, ContentLength, or Header.'
          }
          $ExplicitValidator = $CanonicalLegacyValidators[$Entry['Validator']]
        }
        $ExplicitHeaderName = $null
        if ($Entry.Contains('HeaderName') -and $null -ne $Entry['HeaderName']) {
          if ($Entry['HeaderName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry['HeaderName'])) {
            throw 'LegacyBaseline HeaderName must be a non-empty string.'
          }
          $ExplicitHeaderName = $Entry['HeaderName']
        }
        $ExplicitSelectValue = $null
        if ($Entry.Contains('SelectValue') -and $null -ne $Entry['SelectValue']) {
          if ($Entry['SelectValue'] -isnot [scriptblock]) {
            throw 'LegacyBaseline SelectValue must be a scriptblock.'
          }
          $ExplicitSelectValue = $Entry['SelectValue']
        }
        $ExplicitUrl = ''
        if ($Entry.Contains('InstallerUrl') -and $null -ne $Entry['InstallerUrl']) {
          if ($Entry['InstallerUrl'] -isnot [string]) {
            throw 'LegacyBaseline InstallerUrl must be a string.'
          }
          if (-not [string]::IsNullOrWhiteSpace($Entry['InstallerUrl'])) {
            $LegacyUri = $null
            if (-not [uri]::TryCreate($Entry['InstallerUrl'], [UriKind]::Absolute, [ref]$LegacyUri) -or $LegacyUri.Scheme -notin 'https', 'http' -or $LegacyUri.UserInfo) {
              throw 'LegacyBaseline InstallerUrl must be an absolute HTTP(S) URL without embedded credentials.'
            }
            $ExplicitUrl = $Entry['InstallerUrl']
          }
        }
        $ExplicitSha256 = ''
        if ($Entry.Contains('Sha256')) {
          if ($Entry['Sha256'] -isnot [string] -or $Entry['Sha256'] -cnotmatch '\A[a-fA-F0-9]{64}\z') {
            throw 'LegacyBaseline Sha256 must be a 64-character hexadecimal SHA-256 string.'
          }
          $ExplicitSha256 = $Entry['Sha256'].ToUpperInvariant()
        }
        $ExplicitPromoted = $null
        if ($Entry.Contains('Promoted')) {
          if ($Entry['Promoted'] -isnot [bool]) {
            throw 'LegacyBaseline Promoted must be a boolean.'
          }
          $ExplicitPromoted = [bool]$Entry['Promoted']
        }
        $RawValues = if ($Entry.Contains('Values') -and $null -ne $Entry['Values']) {
          if ($Entry['Values'] -is [Collections.IDictionary]) { throw 'LegacyBaseline Values must be a scalar or list of validator values, not a dictionary.' }
          @($Entry['Values'])
        } else { @() }
        foreach ($RawItem in $RawValues) {
          if ($RawItem -is [Collections.IDictionary]) { throw 'LegacyBaseline Values entries cannot be dictionaries.' }
        }
        if ($ExplicitValidator -ceq 'Header' -and [string]::IsNullOrWhiteSpace($ExplicitHeaderName)) {
          # Allow inheriting HeaderName only when matched to a Header-tracked record below.
        } elseif ($null -ne $ExplicitValidator -and $ExplicitValidator -cne 'Header' -and ($null -ne $ExplicitHeaderName -or $null -ne $ExplicitSelectValue)) {
          throw 'LegacyBaseline HeaderName and SelectValue require Validator = Header.'
        }

        [object]$MatchedRecord = $null
        if ($RecordByKey.TryGetValue($EntryKey, [ref]$MatchedRecord)) {
          $HasValidatorInput = ($null -ne $ExplicitValidator) -or ($RawValues.Count -gt 0) -or ($null -ne $ExplicitHeaderName) -or ($null -ne $ExplicitSelectValue)
          $HashOrPromoOnly = (-not $HasValidatorInput) -and (-not [string]::IsNullOrWhiteSpace($ExplicitSha256) -or $null -ne $ExplicitPromoted)
          $ResolvedValidator = $null
          $ResolvedHeaderName = $null
          $ResolvedSelectValue = $null
          $NormalizedValues = [Collections.Generic.List[string]]::new()
          $ValOpts = $null
          if (-not $HashOrPromoOnly) {
            $ResolvedValidator = if ($null -ne $ExplicitValidator) { $ExplicitValidator } else { $MatchedRecord.Options.Validator }
            if (-not $CanonicalLegacyValidators.ContainsKey($ResolvedValidator)) {
              throw "LegacyBaseline entry '$EntryKey' requires an explicit HTTP Validator (ETag, LastModified, ContentLength, or Header) when tracking uses '$ResolvedValidator'."
            }
            $ResolvedValidator = $CanonicalLegacyValidators[$ResolvedValidator]
            $ResolvedHeaderName = if ($ResolvedValidator -ceq 'Header') {
              if (-not [string]::IsNullOrWhiteSpace($ExplicitHeaderName)) { $ExplicitHeaderName }
              elseif ($MatchedRecord.Options.Validator -ceq 'Header' -and -not [string]::IsNullOrWhiteSpace([string]$MatchedRecord.Options.HeaderName)) { [string]$MatchedRecord.Options.HeaderName }
              else { throw "LegacyBaseline entry '$EntryKey' with Validator = 'Header' requires HeaderName." }
            } else { $null }
            if ($ResolvedValidator -cne 'Header' -and ($null -ne $ExplicitHeaderName -or $null -ne $ExplicitSelectValue)) {
              throw "LegacyBaseline entry '$EntryKey' cannot specify HeaderName or SelectValue with Validator = '$ResolvedValidator'."
            }
            $ResolvedSelectValue = if ($ResolvedValidator -ceq 'Header') {
              if ($null -ne $ExplicitSelectValue) { $ExplicitSelectValue }
              elseif ($MatchedRecord.Options.Validator -ceq 'Header' -and $MatchedRecord.Options.HeaderName -ieq $ResolvedHeaderName) { $MatchedRecord.Options.SelectValue }
              else { $null }
            } else { $null }
            foreach ($RawItem in $RawValues) {
              if ($null -eq $RawItem) { continue }
              $Norm = ConvertTo-InstallerTrackingValidator $ResolvedValidator $RawItem
              if ($null -ne $Norm -and -not (Test-InstallerTrackingAcceptedValue -AcceptedValues $NormalizedValues -Candidate $Norm)) {
                $NormalizedValues.Add($Norm)
              }
            }
            $ValOpts = [ordered]@{ Validator = $ResolvedValidator; HeaderName = $ResolvedHeaderName; SelectValue = $ResolvedSelectValue }
          }
          $MatchedRecord.LegacyBaseline = [pscustomobject]@{
            Key              = $EntryKey
            Validator        = $ResolvedValidator
            HeaderName       = $ResolvedHeaderName
            SelectValue      = $ResolvedSelectValue
            InstallerUrl     = $ExplicitUrl
            Sha256           = $ExplicitSha256
            Promoted         = $ExplicitPromoted
            NormalizedValues = $NormalizedValues.ToArray()
            ValidatorOptions = $ValOpts
          }
        } elseif ($IsLegacyBootstrap) {
          throw "LegacyBaseline entry '$EntryKey' does not match any tracked installer selector/key."
        }
      }
    }

    # Unambiguously match tracked candidate rows to LastState.Installer rows whenever a legacy snapshot exists
    # (including under -Force so legacy forced/same-version demotion guards always have historical URLs).
    if ($HasLegacySnapshot) {
      $RawLastInstallerValue = $Task.LastState['Installer']
      if ($RawLastInstallerValue -is [Collections.IDictionary] -or $RawLastInstallerValue -is [string]) {
        throw 'Malformed LastState installer collection.'
      }
      $LastInstallers = @(if ($null -ne $RawLastInstallerValue) { $RawLastInstallerValue })
      for ($Idx = 0; $Idx -lt $LastInstallers.Count; $Idx++) {
        if ($LastInstallers[$Idx] -isnot [Collections.IDictionary]) {
          throw "Malformed LastState installer entry at index $Idx."
        }
      }
      if ($LastInstallers.Count -ne $Candidate.Installer.Count) { $UrlsChanged = $true }
      $CandSelCounts = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
      $CandUrlCounts = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
      $CandSelKeys = @{}
      for ($Idx = 0; $Idx -lt $Candidate.Installer.Count; $Idx++) {
        $SelK = Get-InstallerTrackingSelectorKey $Candidate.Installer[$Idx]
        $CandSelKeys[$Idx] = $SelK
        if ($null -ne $SelK) { $CandSelCounts[$SelK] = ($CandSelCounts.ContainsKey($SelK) ? $CandSelCounts[$SelK] : 0) + 1 }
        $U = [string]$Candidate.Installer[$Idx].InstallerUrl
        $CandUrlCounts[$U] = ($CandUrlCounts.ContainsKey($U) ? $CandUrlCounts[$U] : 0) + 1
      }
      $LastSelIndices = [Collections.Generic.Dictionary[string, Collections.Generic.List[int]]]::new([StringComparer]::Ordinal)
      $LastUrlIndices = [Collections.Generic.Dictionary[string, Collections.Generic.List[int]]]::new([StringComparer]::Ordinal)
      for ($Idx = 0; $Idx -lt $LastInstallers.Count; $Idx++) {
        $SelK = Get-InstallerTrackingSelectorKey $LastInstallers[$Idx]
        if ($null -ne $SelK) {
          if (-not $LastSelIndices.ContainsKey($SelK)) { $LastSelIndices[$SelK] = [Collections.Generic.List[int]]::new() }
          $LastSelIndices[$SelK].Add($Idx)
        }
        $U = if ($LastInstallers[$Idx].Contains('InstallerUrl') -and $LastInstallers[$Idx]['InstallerUrl'] -is [string]) { $LastInstallers[$Idx]['InstallerUrl'] } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($U)) {
          if (-not $LastUrlIndices.ContainsKey($U)) { $LastUrlIndices[$U] = [Collections.Generic.List[int]]::new() }
          $LastUrlIndices[$U].Add($Idx)
        }
      }
      $ProposedLastIdx = @{}
      $LastIdxClaims = [Collections.Generic.Dictionary[int, int]]::new()
      foreach ($Record in $Records) {
        $CandIdx = $Record.InstallerIndex
        $MatchedLastIdx = $null
        $CandSelK = $CandSelKeys[$CandIdx]
        if ($null -ne $CandSelK -and $CandSelCounts[$CandSelK] -eq 1 -and $LastSelIndices.ContainsKey($CandSelK) -and $LastSelIndices[$CandSelK].Count -eq 1) {
          $MatchedLastIdx = $LastSelIndices[$CandSelK][0]
        } elseif ($Candidate.Installer.Count -eq 1 -and $LastInstallers.Count -eq 1 -and (Test-InstallerTrackingSelectorCompatible $Candidate.Installer[0] $LastInstallers[0])) {
          $MatchedLastIdx = 0
        } elseif ($null -ne $Record.LegacyBaseline -and -not [string]::IsNullOrWhiteSpace($Record.LegacyBaseline.InstallerUrl)) {
          $BLUrl = $Record.LegacyBaseline.InstallerUrl
          if ($LastUrlIndices.ContainsKey($BLUrl) -and $LastUrlIndices[$BLUrl].Count -eq 1 -and (Test-InstallerTrackingSelectorCompatible $Candidate.Installer[$CandIdx] $LastInstallers[$LastUrlIndices[$BLUrl][0]])) {
            $MatchedLastIdx = $LastUrlIndices[$BLUrl][0]
          }
        } else {
          $CandU = [string]$Candidate.Installer[$CandIdx].InstallerUrl
          if ($CandUrlCounts[$CandU] -eq 1 -and $LastUrlIndices.ContainsKey($CandU) -and $LastUrlIndices[$CandU].Count -eq 1 -and (Test-InstallerTrackingSelectorCompatible $Candidate.Installer[$CandIdx] $LastInstallers[$LastUrlIndices[$CandU][0]])) {
            $MatchedLastIdx = $LastUrlIndices[$CandU][0]
          }
        }
        if ($null -ne $MatchedLastIdx) {
          $ProposedLastIdx[$CandIdx] = $MatchedLastIdx
          $LastIdxClaims[$MatchedLastIdx] = ($LastIdxClaims.ContainsKey($MatchedLastIdx) ? $LastIdxClaims[$MatchedLastIdx] : 0) + 1
        }
      }
      foreach ($Record in $Records) {
        $CandIdx = $Record.InstallerIndex
        if ($ProposedLastIdx.Contains($CandIdx) -and $LastIdxClaims[$ProposedLastIdx[$CandIdx]] -eq 1) {
          $LastIdx = $ProposedLastIdx[$CandIdx]
          $LastRow = $LastInstallers[$LastIdx]
          $Record.LegacyLastIndex = $LastIdx
          $LastRowHasMalformedSha = $false
          if ($LastRow.Contains('InstallerSha256') -and $null -ne $LastRow['InstallerSha256']) {
            if ($LastRow['InstallerSha256'] -is [string] -and $LastRow['InstallerSha256'] -cmatch '\A[a-fA-F0-9]{64}\z') {
              $Record.LegacySha256 = $LastRow['InstallerSha256'].ToUpperInvariant()
            } elseif ($LastRow['InstallerSha256'] -isnot [string] -or $LastRow['InstallerSha256'].Length -gt 0) {
              $LastRowHasMalformedSha = $true
            }
          }
          if ($null -ne $Record.LegacyBaseline -and -not [string]::IsNullOrWhiteSpace($Record.LegacyBaseline.Sha256)) {
            if ($LastRowHasMalformedSha) {
              throw "Malformed LastState InstallerSha256 '$($LastRow['InstallerSha256'])' on matched legacy installer row cannot be overridden by LegacyBaseline Sha256."
            }
            if (-not [string]::IsNullOrWhiteSpace($Record.LegacySha256) -and $Record.LegacySha256 -cne $Record.LegacyBaseline.Sha256) {
              throw "LegacyBaseline Sha256 '$($Record.LegacyBaseline.Sha256)' contradicts matched LastState InstallerSha256 '$($Record.LegacySha256)'."
            }
            if ([string]::IsNullOrWhiteSpace($Record.LegacySha256)) {
              $Record.LegacySha256 = $Record.LegacyBaseline.Sha256
            }
          }
          $LastRowUrl = if ($LastRow.Contains('InstallerUrl') -and $LastRow['InstallerUrl'] -is [string]) { $LastRow['InstallerUrl'] } else { '' }
          if ($null -ne $Record.LegacyBaseline -and -not [string]::IsNullOrWhiteSpace($Record.LegacyBaseline.InstallerUrl)) {
            if (-not [string]::IsNullOrWhiteSpace($LastRowUrl) -and $Record.LegacyBaseline.InstallerUrl -cne $LastRowUrl) {
              throw "LegacyBaseline InstallerUrl '$($Record.LegacyBaseline.InstallerUrl)' contradicts matched LastState installer URL '$LastRowUrl'."
            }
          }
          $Record.LegacyRowHasUrl = -not [string]::IsNullOrWhiteSpace($LastRowUrl)
          $Record.LegacyUrl = if ($Record.LegacyRowHasUrl) {
            $LastRowUrl
          } elseif ($null -ne $Record.LegacyBaseline -and -not [string]::IsNullOrWhiteSpace($Record.LegacyBaseline.InstallerUrl)) {
            $Record.LegacyBaseline.InstallerUrl
          } else { '' }
        }
      }
    }

    $DestDownloads = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $VerifyRequests = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $SubmitChanged = [bool]($Options['SubmitOnChanged'] ?? $false)
    $NotifyChanged = [bool]($Options['NotifyOnChanged'] ?? $true)
    $AllowedRollback = [bool]($Options['AllowRollback'] ?? $false)
    foreach ($Record in $Records) {
      $Settings = $Record.Options
      $Previous = $Record.Previous
      if ($null -ne $Previous) {
        if ($Previous -isnot [Collections.IDictionary] -or
          -not $Previous.Contains('Sha256') -or $Previous['Sha256'] -isnot [string] -or $Previous['Sha256'] -cnotmatch '\A[a-fA-F0-9]{64}\z' -or
          -not $Previous.Contains('Version') -or $Previous['Version'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Previous['Version'])) {
          throw "Malformed installer tracking artifact state for '$($Record.Key)'."
        }
      }
      $HasPrevious = $null -ne $Previous
      $PrevPromo = if ($HasPrevious) { Test-InstallerTrackingPromotionState $Previous } else { Test-InstallerTrackingPromotionState $null }
      $Record.PrevPromo = $PrevPromo
      $ReaderIdentity = Get-InstallerTrackingDigest ([string]$Settings.ReadVersion + '|' + [string]$Settings.VersionKey)
      $SameReader = $HasPrevious -and $Previous.VersionReaderIdentity -ceq $ReaderIdentity
      $ResolveUrlIdentity = if ($null -ne $Settings.ResolveInstallerUrl) {
        Get-InstallerTrackingDigest ([string]$Settings.ResolveInstallerUrl + '|' + [string]$Settings['ResolveUrlKey'])
      } else { '' }
      $Record.ResolveUrlIdentity = $ResolveUrlIdentity
      $SameResolveUrl = if ($null -ne $Settings.ResolveInstallerUrl) {
        $HasPrevious -and $PrevPromo.HasPromotionFields -and $PrevPromo.ResolveUrlIdentity -ceq $ResolveUrlIdentity
      } else {
        $HasPrevious -and (-not $PrevPromo.HasPromotionFields -or -not $PrevPromo.Promoted)
      }
      $Record.SameResolveUrl = $SameResolveUrl
      $DestVerificationFastMatchOk = $true
      if ($HasPrevious -and $PrevPromo.Promoted) {
        $PrevDestUrlKey = Get-InstallerVerificationUrlKey -Uri $PrevPromo.SubmittedUrl
        $TaskDestReg = if ($NormalizedTaskVerifications.Contains($PrevDestUrlKey)) { $NormalizedTaskVerifications[$PrevDestUrlKey] } else { $null }
        if ($null -ne $TaskDestReg -and $TaskDestReg.PolicyDigest -cne $PrevPromo.DestPolicyDigest) {
          $DestVerificationFastMatchOk = $false
        } elseif (-not [string]::IsNullOrWhiteSpace($PrevPromo.DestExpiresAtUtc)) {
          $ParsedDestExp = [DateTimeOffset]::MinValue
          if (-not [DateTimeOffset]::TryParse($PrevPromo.DestExpiresAtUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$ParsedDestExp) -or $ParsedDestExp -le $NowUtc) {
            $DestVerificationFastMatchOk = $false
          }
        }
      }
      $Record.DestVerificationFastMatchOk = $DestVerificationFastMatchOk
      $SourceIdentity = Get-InstallerTrackingDigest ([string]$Candidate.Installer[$Record.InstallerIndex].InstallerUrl)
      if (-not $Requests.ContainsKey($Record.RequestIdentity)) { $Requests[$Record.RequestIdentity] = @{ Probe = $null; Download = $null } }
      $Request = $Requests[$Record.RequestIdentity]
      $Validator = @{ Kind = 'Hash'; Name = 'SHA256'; Value = $null }
      if ($Settings.Validator -eq 'Value') {
        $Validator = Get-InstallerTrackingValidator $null $Settings
      } elseif ($Settings.Validator -ne 'Hash' -and -not $Force -and -not $NewTask) {
        if (-not $Request.Probe) { $Request.Probe = Invoke-InstallerTrackingProbe $Record.Uri $Settings }
        $Validator = Get-InstallerTrackingValidator $Request.Probe $Settings
      }
      if ($IsLegacyBootstrap -and $null -ne $Record.LegacyBaseline -and $Record.LegacyBaseline.NormalizedValues.Count -gt 0 -and $null -ne $Request.Probe -and $Record.LegacyBaseline.Validator -cne 'Value') {
        $ProbeLegacyValidator = Get-InstallerTrackingValidator $Request.Probe $Record.LegacyBaseline.ValidatorOptions
        $Record.LegacyProbeMatched = ($ProbeLegacyValidator.Kind -ceq $Record.LegacyBaseline.Validator) -and ($null -ne $ProbeLegacyValidator.Value) -and (Test-InstallerTrackingAcceptedValue -AcceptedValues $Record.LegacyBaseline.NormalizedValues -Candidate $ProbeLegacyValidator.Value)
      }
      $Record.ProbeLastModified = if ($Settings.Validator -ceq 'LastModified' -and $Validator.Kind -ceq 'LastModified' -and $null -ne $Validator.Value) {
        $Validator.Value
      } else { $null }
      $RegressedDate = $false
      $PreviousNewestLastModified = $null
      if ($null -ne $Previous) {
        $PrevLmCandidates = [Collections.Generic.List[string]]::new()
        if ($Previous.ValidatorKind -ceq 'LastModified' -and @($Previous.AcceptedValues).Count) {
          foreach ($Val in @($Previous.AcceptedValues)) {
            $NormVal = ConvertTo-InstallerTrackingValidator 'LastModified' $Val
            if ($null -ne $NormVal) { $PrevLmCandidates.Add($NormVal) }
          }
        }
        if ($Previous.Contains('LastAcceptedLastModified') -and -not [string]::IsNullOrWhiteSpace([string]$Previous['LastAcceptedLastModified'])) {
          $NormLast = ConvertTo-InstallerTrackingValidator 'LastModified' $Previous['LastAcceptedLastModified']
          if ($null -ne $NormLast) { $PrevLmCandidates.Add($NormLast) }
        }
        if ($PrevLmCandidates.Count -gt 0) {
          $PreviousNewestLastModified = @($PrevLmCandidates | Sort-Object -Descending)[0]
        }
      }
      $Record.PreviousNewestLastModified = $PreviousNewestLastModified
      $ProbeOlderVeto = $false
      $OlderVetoIsLegacy = $false
      $OlderVetoWatermark = $null
      if (($HasPrevious -or $Settings.SkipOlderLastModified) -and $null -ne $Previous -and $Validator.Kind -ceq 'LastModified' -and $null -ne $PreviousNewestLastModified) {
        $Newest = $PreviousNewestLastModified
        $RegressedDate = $Validator.Value -clt $Newest
        $ScopeMatches = ($Settings.SkipOlderLastModifiedScope -ceq 'AnyUrl') -or ($SourceIdentity -ceq $Previous.SourceIdentity)
        if ($RegressedDate -and $Settings.SkipOlderLastModified -and $ScopeMatches) {
          $ProbeOlderVeto = $true
          $OlderVetoWatermark = $Newest
        } elseif ($RegressedDate) {
          $Messages.Add("Artifact '$($Record.Key)' returned an older Last-Modified value; verifying its bytes.")
        }
      } elseif ($IsLegacyBootstrap -and $Settings.SkipOlderLastModified -and $Validator.Kind -ceq 'LastModified' -and $null -ne $Record.LegacyLastIndex -and $null -ne $Record.LegacyBaseline -and $Record.LegacyBaseline.Validator -ceq 'LastModified' -and $Record.LegacyBaseline.NormalizedValues.Count -gt 0) {
        $LegacyNewest = @($Record.LegacyBaseline.NormalizedValues | Sort-Object -Descending)[0]
        $LegacySourceIdentity = if (-not [string]::IsNullOrWhiteSpace($Record.LegacyUrl)) { Get-InstallerTrackingDigest $Record.LegacyUrl } else { '' }
        # For legacy promotion tasks (e.g. Freedom.Freedom with Mode: true), LastState.LastModified was recorded
        # from the probe URL while LastState.Installer[i].InstallerUrl holds the promoted archive URL.
        $LegacyIsPromotedProbeBaseline = ($null -ne $Settings.ResolveInstallerUrl) -and [string]::IsNullOrWhiteSpace($Record.LegacyBaseline.InstallerUrl)
        $LegacyScopeMatches = ($Settings.SkipOlderLastModifiedScope -ceq 'AnyUrl') -or $LegacyIsPromotedProbeBaseline -or (-not [string]::IsNullOrWhiteSpace($LegacySourceIdentity) -and $SourceIdentity -ceq $LegacySourceIdentity)
        if ($Validator.Value -clt $LegacyNewest -and $LegacyScopeMatches) {
          $ProbeOlderVeto = $true
          $OlderVetoIsLegacy = $true
          $OlderVetoWatermark = $LegacyNewest
        }
      }
      if ($ProbeOlderVeto) {
        # Eligible single-row unpromoted retry: test whether the already-accepted release's
        # versioned archive URL has now appeared, without downloading the regressed probe or
        # accepting the regressed timestamp into the watermark.
        $EligibleOlderRetry = $false
        $RetryVersion = ''
        $RetryRealVersion = ''
        $RetrySha256 = ''
        if ($Records.Count -eq 1 -and $null -ne $Settings.ResolveInstallerUrl) {
          if (-not $OlderVetoIsLegacy -and $HasPrevious -and -not $PrevPromo.Promoted) {
            $EligibleOlderRetry = $true
            $RetryVersion = [string]$Previous.Version
            $RetryRealVersion = [string]$Previous.RealVersion
            $RetrySha256 = ([string]$Previous.Sha256).ToUpperInvariant()
          } elseif ($OlderVetoIsLegacy -and
            $null -ne $Record.LegacyLastIndex -and
            $Record.LegacyRowHasUrl -and
            (Get-InstallerVerificationUrlKey -Uri $Record.LegacyUrl) -ceq $Record.CanonicalUrl -and
            -not ($Record.LegacyBaseline -and $Record.LegacyBaseline.Promoted -eq $true) -and
            -not [string]::IsNullOrWhiteSpace($Record.LegacySha256) -and
            -not [string]::IsNullOrWhiteSpace([string]$Task.LastState.Version)) {
            $EligibleOlderRetry = $true
            $RetryVersion = [string]$Task.LastState.Version
            $RetryRealVersion = [string]$Task.LastState['RealVersion']
            $RetrySha256 = $Record.LegacySha256.ToUpperInvariant()
          }
        }
        if ($EligibleOlderRetry) {
          $RetryProbeSatisfied = $false
          if ($null -ne $Record.VerificationSpec -and $Record.VerificationSpec.Mode -ceq 'Enforce') {
            if ($OlderVetoIsLegacy) {
              throw "Cannot perform OlderLastModified unpromoted retry while enforced probe verification for '$($Record.CanonicalUrl)' has not been verified."
            }
            $PrevPD = if ($Previous.Contains('VerificationPolicyDigest')) { [string]$Previous['VerificationPolicyDigest'] } else { '' }
            $RetryProbeSatisfied = ($PrevPD -ceq $Record.VerificationSpec.PolicyDigest)
            if ($RetryProbeSatisfied -and $Previous.Contains('VerificationExpiresAtUtc') -and -not [string]::IsNullOrWhiteSpace([string]$Previous['VerificationExpiresAtUtc'])) {
              $PExp = [DateTimeOffset]::MinValue
              if (-not [DateTimeOffset]::TryParse([string]$Previous['VerificationExpiresAtUtc'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$PExp) -or $PExp -le $NowUtc) {
                $RetryProbeSatisfied = $false
              }
            }
            if (-not $RetryProbeSatisfied) {
              throw "Cannot perform OlderLastModified unpromoted retry while enforced probe verification for '$($Record.CanonicalUrl)' is missing, changed, or expired."
            }
          }
          $RetryResolved = Invoke-InstallerTrackingResolveUrl -Record $Record -Version $RetryVersion -RealVersion $RetryRealVersion `
            -ProbePath $null -CandidateInstaller $Candidate.Installer[$Record.InstallerIndex] `
            -ResolvedVerConfig $ResolvedVerConfig -NormalizedTaskVerifications $NormalizedTaskVerifications
          if ($RetryResolved.Promoted) {
            if ($HistoricalEnforcedByCanonicalUrl.ContainsKey($RetryResolved.CanonicalSubmittedUrl) -and ($null -eq $RetryResolved.DestSpec -or $RetryResolved.DestSpec.Mode -cne 'Enforce')) {
              throw "Refusing to drop or downgrade previously enforced destination verification policy for '$($RetryResolved.CanonicalSubmittedUrl)'."
            }
            if ($null -eq $RetryResolved.DestSpec -and $null -ne $ResolvedVerConfig -and $ResolvedVerConfig.Required) {
              throw "Task requires InstallerVerification for destination '$($RetryResolved.CanonicalSubmittedUrl)', but no verification specification was registered for this installer."
            }
            $RetryDest = Resolve-InstallerTrackingDestinationArtifact -Record $Record -ResolvedDest $RetryResolved `
              -ExpectedProbeSha256 $RetrySha256 -ProbePath $null -ProbeIdentity '' `
              -AcquisitionPolicy $AcquisitionPolicy -TaskExistingFiles $TaskExistingFiles -TaskExistingEvidence $TaskExistingEvidence `
              -OwnedFiles $OwnedFiles -FileEvidence $FileEvidence -VerificationCache $VerificationCache `
              -SidecarFetcher $SidecarFetcher -NowUtc $NowUtc -Messages $Messages -DestDownloads $DestDownloads `
              -ResolvedVerConfig $ResolvedVerConfig
            if (($null -ne $RetryResolved.DestSpec -or $null -ne $Record.VerificationSpec) -and -not [string]::IsNullOrWhiteSpace($Record.DeclaredSha256) -and $Record.DeclaredSha256 -cne $RetryDest.Sha256) {
              throw "InstallerSha256 mismatch for '$($RetryResolved.CanonicalSubmittedUrl)': candidate declared '$($Record.DeclaredSha256)', but promoted destination has '$($RetryDest.Sha256)'."
            }
            $RetrySubmittedId = Get-InstallerTrackingDigest $RetryResolved.SubmittedUrl
            $RetryState = if (-not $OlderVetoIsLegacy) {
              $CopiedState = [ordered]@{}
              foreach ($Name in 'VersionReaderIdentity', 'ValidatorKind', 'ValidatorName', 'LastAcceptedLastModified', 'Sha256', 'Version', 'RealVersion', 'VerificationPolicyDigest', 'VerificationExpiresAtUtc') {
                if ($Previous.Contains($Name)) { $CopiedState[$Name] = Copy-Object $Previous[$Name] }
              }
              # Bind RequestIdentity/SourceIdentity to the current probe while keeping the prior timestamp watermark.
              # Only carry forward AcceptedValues when RequestIdentity is unchanged; a new probe URL must not
              # inherit fast-match validator history until it has supplied verified bytes (P1-5).
              $CopiedState['RequestIdentity'] = $Record.RequestIdentity
              $CopiedState['SourceIdentity'] = $SourceIdentity
              if ($Record.RequestIdentity -ceq [string]$Previous['RequestIdentity'] -and $Previous.Contains('AcceptedValues')) {
                $CopiedState['AcceptedValues'] = Copy-Object $Previous['AcceptedValues']
              } else {
                $CopiedState['AcceptedValues'] = @()
                if (-not $CopiedState.Contains('LastAcceptedLastModified') -or [string]::IsNullOrWhiteSpace([string]$CopiedState['LastAcceptedLastModified'])) {
                  $CopiedState['LastAcceptedLastModified'] = $OlderVetoWatermark
                }
              }
              $CopiedState
            } else {
              [ordered]@{
                RequestIdentity          = $Record.RequestIdentity
                SourceIdentity           = $SourceIdentity
                VersionReaderIdentity    = $ReaderIdentity
                ValidatorKind            = 'LastModified'
                ValidatorName            = 'Last-Modified'
                AcceptedValues           = @($Record.LegacyBaseline.NormalizedValues)
                LastAcceptedLastModified = $OlderVetoWatermark
                Sha256                   = $RetrySha256
                Version                  = $RetryVersion
                RealVersion              = $RetryRealVersion
              }
            }
            $RetryState['ResolveUrlIdentity'] = $ResolveUrlIdentity
            $RetryState['Promoted'] = $true
            $RetryState['SubmittedUrl'] = $RetryResolved.SubmittedUrl
            $RetryState['SubmittedSourceIdentity'] = $RetrySubmittedId
            $RetryState['SubmittedSha256'] = $RetryDest.Sha256
            if ($null -ne $RetryDest.Receipt -and $RetryDest.Receipt.Verified -and $RetryDest.Receipt.Mode -ceq 'Enforce') {
              $RetryState['DestinationVerificationPolicyDigest'] = $RetryDest.Receipt.PolicyDigest
              if ($null -ne $RetryDest.Receipt.ExpiresAtUtc) {
                $RetryState['DestinationVerificationExpiresAtUtc'] = ([DateTimeOffset]$RetryDest.Receipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
              } else {
                $null = $RetryState.Remove('DestinationVerificationExpiresAtUtc')
              }
            } else {
              $null = $RetryState.Remove('DestinationVerificationPolicyDigest')
              $null = $RetryState.Remove('DestinationVerificationExpiresAtUtc')
            }
            $null = Test-InstallerTrackingPromotionState $RetryState
            $NewTracking.Artifacts[$Record.Key] = $RetryState
            $Candidate.Version = $RetryVersion
            if ($RetryRealVersion) { $Candidate['RealVersion'] = $RetryRealVersion } else { $null = $Candidate.Remove('RealVersion') }
            $Candidate.Installer[$Record.InstallerIndex]['InstallerUrl'] = $RetryResolved.SubmittedUrl
            $Candidate.Installer[$Record.InstallerIndex]['InstallerSha256'] = $RetryDest.Sha256
            $Candidate['InstallerTracking'] = $NewTracking
            $Files[$RetryResolved.CanonicalSubmittedUrl] = $RetryDest.Path
            $RetryFinalVerifications = New-InstallerOrdinalDictionary
            if ($null -ne $RetryResolved.DestSpec) { $RetryFinalVerifications[$RetryResolved.CanonicalSubmittedUrl] = $RetryResolved.DestSpec }
            $RetrySatisfiedProbes = New-InstallerOrdinalDictionary
            if ($RetryProbeSatisfied -and $null -ne $Record.VerificationSpec -and $Record.VerificationSpec.Mode -ceq 'Enforce') {
              $RetrySatisfiedProbes[$Record.CanonicalUrl] = $Record.VerificationSpec.PolicyDigest
            }
            foreach ($Pair in $NormalizedTaskVerifications.GetEnumerator()) {
              $TK = [string]$Pair.Key
              if ($Pair.Value.Mode -ceq 'Enforce' -and $TK -cne $RetryResolved.CanonicalSubmittedUrl -and (-not $RetrySatisfiedProbes.Contains($TK) -or $RetrySatisfiedProbes[$TK] -cne $Pair.Value.PolicyDigest)) {
                throw "Enforced installer verification registration for '$TK' did not match any installer in the candidate release."
              }
            }
            $RetryArtifact = [pscustomobject]@{ Key = $Record.Key; InstallerIndex = $Record.InstallerIndex; Downloaded = $RetryDest.Downloaded; Path = $RetryDest.Path; Sha256 = $RetryDest.Sha256; Version = $RetryVersion; RealVersion = $RetryRealVersion }
            $KeepFiles = $true
            return [pscustomobject]@{
              Outcome = 'Changed'; NeedsMetadata = $true
              ShouldWrite = $true; ShouldMessage = $SubmitChanged -or $NotifyChanged; ShouldSubmit = $SubmitChanged
              Accepted = $true; CandidateState = $Candidate; Artifacts = @($RetryArtifact); Warnings = $Messages.ToArray()
              Files = $Files; FileEvidence = $FileEvidence; OwnedFiles = [string[]]@($OwnedFiles); Completed = $false
              ResolvedVerifications = $RetryFinalVerifications; SatisfiedProbeVerifications = $RetrySatisfiedProbes
            }
          }
        }
        $Messages.Add("Artifact '$($Record.Key)' returned an older Last-Modified value; retaining the accepted release.")
        return [pscustomobject]@{
          Outcome = 'OlderLastModified'; NeedsMetadata = $false; ShouldWrite = $false; ShouldMessage = $false; ShouldSubmit = $false
          Accepted = $false; CandidateState = $Candidate; Artifacts = @(); Warnings = $Messages.ToArray()
          Files = $Files; FileEvidence = $FileEvidence; OwnedFiles = @(); Completed = $false
        }
      }
      $VerificationFastMatchOk = $true
      if ($null -ne $Record.VerificationSpec) {
        $PrevDigest = if ($Previous -is [Collections.IDictionary] -and $Previous.Contains('VerificationPolicyDigest')) { [string]$Previous['VerificationPolicyDigest'] } else { '' }
        if ($PrevDigest -cne $Record.VerificationSpec.PolicyDigest) {
          $VerificationFastMatchOk = $false
        } elseif ($Previous -is [Collections.IDictionary] -and $Previous.Contains('VerificationExpiresAtUtc') -and -not [string]::IsNullOrWhiteSpace([string]$Previous['VerificationExpiresAtUtc'])) {
          $ParsedExp = [DateTimeOffset]::MinValue
          if (-not [DateTimeOffset]::TryParse([string]$Previous['VerificationExpiresAtUtc'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$ParsedExp) -or $ParsedExp -le $NowUtc) {
            $VerificationFastMatchOk = $false
          }
        }
      }
      $Record.ProbeVerificationFastMatchOk = $VerificationFastMatchOk
      $FastMatch = -not $Force -and -not $NewTask -and -not $RegressedDate -and $SameReader -and $VerificationFastMatchOk -and $Previous.RequestIdentity -ceq $Record.RequestIdentity -and $Validator.Kind -cne 'Hash' -and $Previous.ValidatorKind -ceq $Validator.Kind -and $Previous.ValidatorName -ieq $Validator.Name -and (Test-InstallerTrackingAcceptedValue -AcceptedValues $Previous.AcceptedValues -Candidate $Validator.Value)
      $Record.HasPrevious = $HasPrevious
      $Record.SameReader = $SameReader
      $Record.ReaderIdentity = $ReaderIdentity
      $Record.SourceIdentity = $SourceIdentity
      $Record.FastMatch = $FastMatch
      if (-not $FastMatch) { $null = $VerifyRequests.Add($Record.RequestIdentity) }
    }

    # Pass 1: Acquire/resolve files, check declared hashes, and verify ALL protected rows
    # BEFORE invoking any ReadVersion callback or signature observer on any row.
    foreach ($Record in $Records) {
      $Settings = $Record.Options
      $Previous = $Record.Previous
      $Request = $Requests[$Record.RequestIdentity]
      $FastMatch = $Record.FastMatch -and -not $VerifyRequests.Contains($Record.RequestIdentity)
      $Record.EffectiveFastMatch = $FastMatch
      if ($FastMatch) {
        $Sha256 = ([string]$Previous.Sha256).ToUpperInvariant()
        if ($null -ne $Record.VerificationSpec -and -not [string]::IsNullOrWhiteSpace($Record.DeclaredSha256) -and $Record.DeclaredSha256 -cne $Sha256) {
          throw "InstallerSha256 mismatch for '$($Record.CanonicalUrl)': candidate declared '$($Record.DeclaredSha256)', but previously accepted bytes have '$Sha256'."
        }
        continue
      }

      if (-not $Request.Download) {
        $CachedFile = Find-CompleteCachedInstallerFile -CanonicalUrl $Record.CanonicalUrl -RawUrl ([string]$Candidate.Installer[$Record.InstallerIndex].InstallerUrl) `
          -FileMaps @($TaskExistingFiles) -FileEvidence $TaskExistingEvidence
        if ($AcquisitionPolicy -ceq 'CachedOnly') {
          if ($null -eq $CachedFile) {
            throw "Installer acquisition policy 'CachedOnly' requires a complete cached file for '$($Record.CanonicalUrl)'."
          }
          $Path = $CachedFile.FullName
          $IdentityBefore = Get-InstallerTrackingFileIdentity $Path
          $Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
          if ($IdentityBefore -cne (Get-InstallerTrackingFileIdentity $Path)) { throw 'Installer changed while its hash was being calculated.' }
          $Request.Download = @{ Path = $Path; Sha256 = $Sha256.ToUpperInvariant(); Response = $null; Identity = $IdentityBefore; CallbackStatus = $null }
        } else {
          $Destination = New-TempFile
          $null = $OwnedFiles.Add($Destination)
          $CallbackStatus = $null
          if ($Settings.Download) {
            $Downloaded = & $Settings.Download $Record.Uri $Destination $Settings
            $Path = [string](Get-InstallerTrackingValue $Downloaded Path)
            if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Custom Download must return Path, optional OwnsFile, and optional Response.' }
            $LocalFile = Get-Item -LiteralPath $Path -ErrorAction Stop
            $Path = $LocalFile.FullName
            if (Get-InstallerTrackingValue $Downloaded OwnsFile) { $null = $OwnedFiles.Add($Path) }
            $Response = Get-InstallerTrackingValue $Downloaded Response
            $CallbackStatus = Get-InstallerTrackingValue $Response StatusCode
            $CallbackHeaders = Get-InstallerTrackingValue $Response Headers
            if ($LocalFile -isnot [IO.FileInfo] -or
              ($null -ne $Response -and $CallbackStatus -ne 200) -or
              ($null -ne $CallbackHeaders -and $CallbackHeaders -isnot [Collections.IDictionary]) -or
              !(Test-InstallerTrackingCompleteArtifact -File $LocalFile -Observation $Response) -or
              !(Test-InstallerTrackingCompleteArtifact -File $LocalFile -Observation $Downloaded)) {
              throw 'Custom installer download did not produce a complete file.'
            }
            $IdentityBefore = Get-InstallerTrackingFileIdentity $Path
            $Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
          } else {
            $Arguments = @{ Uri = $Record.Uri; DestinationPath = $Destination; Header = $Settings.Headers }
            foreach ($Name in 'UserAgent', 'Proxy') { if ($Settings.Contains($Name)) { $Arguments[$Name] = $Settings[$Name] } }
            $Downloaded = Invoke-HttpInstallerDownload @Arguments
            $LocalFile = Get-Item -LiteralPath $Downloaded.DestinationPath -ErrorAction Stop
            $Path = $LocalFile.FullName
            $null = $OwnedFiles.Add($Path)
            if ($LocalFile -isnot [IO.FileInfo] -or !(Test-InstallerTrackingCompleteArtifact -File $LocalFile -Observation $Downloaded)) {
              throw 'Downloaded installer did not produce a complete file.'
            }
            $IdentityBefore = Get-InstallerTrackingFileIdentity $Path
            $Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
            $Response = ConvertFrom-HttpInstallerDownloadResponseHeader -Result $Downloaded -Uri $Record.Uri
            if ($null -eq $Response.StatusCode) { $Response = $null }
            elseif ($Response.StatusCode -eq 206) { $null = $Response.Headers.Remove('Content-Length') }
          }
          if (!$Settings.Download -and $Response -and $Response.StatusCode -notin 200, 206) { throw 'Downloaded installer response did not have an accepted HTTP success status.' }
          if ($IdentityBefore -cne (Get-InstallerTrackingFileIdentity $Path)) { throw 'Installer changed while its hash was being calculated.' }
          $Request.Download = @{ Path = $Path; Sha256 = $Sha256.ToUpperInvariant(); Response = $Response; Identity = $IdentityBefore; CallbackStatus = $CallbackStatus }
        }
      }
      $File = $Request.Download
      $Path = $File.Path
      $Sha256 = $File.Sha256
      if ($null -ne $Record.VerificationSpec -and -not [string]::IsNullOrWhiteSpace($Record.DeclaredSha256) -and $Record.DeclaredSha256 -cne $Sha256) {
        throw "InstallerSha256 mismatch for '$($Record.CanonicalUrl)': candidate declared '$($Record.DeclaredSha256)', but the installer file has '$Sha256'."
      }
      if ($null -ne $Record.VerificationSpec) {
        $ExistingRec = $null
        foreach ($EvSource in @($FileEvidence, $TaskExistingEvidence)) {
          if ($EvSource -is [Collections.IDictionary] -and $EvSource.Contains($Path) -and $EvSource[$Path] -is [Collections.IDictionary]) {
            $RMap = $EvSource[$Path]['Verifications']
            if ($RMap -is [Collections.IDictionary] -and $RMap.Contains($Record.VerificationSpec.PolicyDigest)) {
              $CandRec = $RMap[$Record.VerificationSpec.PolicyDigest]
              if (Test-InstallerVerificationReceiptValid -Receipt $CandRec -PolicyDigest $Record.VerificationSpec.PolicyDigest -ContentSha256 $Sha256 -NowUtc $NowUtc) {
                $ExistingRec = $CandRec
                break
              }
            }
          }
        }
        $VerReceipt = if ($null -ne $ExistingRec) {
          $ExistingRec
        } else {
          $FreshRec = Invoke-InstallerArtifactVerification -Path $Path -Spec $Record.VerificationSpec `
            -Cache $VerificationCache -SidecarFetcher $SidecarFetcher -NowUtc $NowUtc
          if (-not [StringComparer]::Ordinal.Equals([string]$FreshRec.ContentSha256, $Sha256)) {
            throw "Installer file '$Path' changed between SHA-256 calculation ('$Sha256') and verification ('$($FreshRec.ContentSha256)')."
          }
          $FreshRec
        }
        if ($VerReceipt.Verified -eq $false -and $VerReceipt.Mode -ceq 'Warn' -and $VerReceipt['Error']) {
          $Messages.Add("Installer verification warning for '$($Record.CanonicalUrl)': $($VerReceipt.Error)")
        }
        $Record.VerifiedReceipt = $VerReceipt
        if ($VerReceipt.Verified -and $VerReceipt.Mode -ceq 'Enforce') {
          $RecMap = New-InstallerOrdinalDictionary
          $RecMap[$Record.VerificationSpec.PolicyDigest] = $VerReceipt
          Merge-InstallerFileEvidence -Destination $FileEvidence -Path $Path -Entry ([ordered]@{
              Identity      = $File.Identity
              Sha256        = $Sha256
              Verifications = $RecMap
            })
        }
      }
    }

    # Re-validate all Pass-1 staged file identities BEFORE invoking any ReadVersion or signature callback.
    foreach ($Record in $Records) {
      if ($Record.EffectiveFastMatch) { continue }
      $File = $Requests[$Record.RequestIdentity].Download
      if ($File.Identity -cne (Get-InstallerTrackingFileIdentity $File.Path)) {
        throw "Installer file '$($File.Path)' changed after verification before ReadVersion."
      }
    }

    # Pass 2: All rows passed verification; now invoke ReadVersion and build candidate state.
    foreach ($Record in $Records) {
      $Settings = $Record.Options
      $Previous = $Record.Previous
      $HasPrevious = $Record.HasPrevious
      $SameReader = $Record.SameReader
      $ReaderIdentity = $Record.ReaderIdentity
      $SourceIdentity = $Record.SourceIdentity
      $Request = $Requests[$Record.RequestIdentity]
      $FastMatch = $Record.EffectiveFastMatch
      $Path = $null
      $SameBytes = $false
      $ProbeIdentity = ''
      if ($FastMatch) {
        $SameBytes = $true
        $Sha256 = ([string]$Previous.Sha256).ToUpperInvariant()
        $Version = [string]$Previous.Version
        $RealVersion = [string]$Previous.RealVersion
        $State = [ordered]@{}
        foreach ($Name in 'RequestIdentity', 'SourceIdentity', 'VersionReaderIdentity', 'ValidatorKind', 'ValidatorName', 'AcceptedValues', 'LastAcceptedLastModified', 'Sha256', 'Version', 'RealVersion', 'VerificationPolicyDigest', 'VerificationExpiresAtUtc') {
          if ($Previous.Contains($Name)) {
            if ($Name -ceq 'VerificationExpiresAtUtc' -and $null -eq $Previous[$Name]) { continue }
            $State[$Name] = Copy-Object $Previous[$Name]
          }
        }
      } else {
        $File = $Request.Download
        $Path = $File.Path
        $ProbeIdentity = $File.Identity
        $Sha256 = $File.Sha256
        $VerReceipt = $Record.VerifiedReceipt
        if ($File.Identity -cne (Get-InstallerTrackingFileIdentity $Path)) {
          throw "Installer file '$Path' changed before ReadVersion."
        }
        if (($Task -is [Collections.IDictionary] -and ([Collections.IDictionary]$Task).Contains('InstallerSignatureRecords')) -or $Task.PSObject.Properties['InstallerSignatureRecords']) {
          Register-PackageTaskInstallerSignature -Task $Task -Installer $Candidate.Installer[$Record.InstallerIndex] -Path $Path
        }
        if ($IsLegacyBootstrap) {
          if (-not [string]::IsNullOrWhiteSpace($Record.LegacySha256)) {
            $SameBytes = $Sha256 -ieq $Record.LegacySha256
            if ($SameBytes) {
              $Record.LegacyBootstrapState = 'ConfirmedSameBytes'
            } else {
              $Record.LegacyBootstrapState = 'ConfirmedDifferentBytes'
              $BytesChanged = $true
            }
          } elseif ($null -ne $Record.LegacyBaseline -and $Record.LegacyBaseline.NormalizedValues.Count -gt 0 -and $null -ne $Record.LegacyLastIndex) {
            if ([string]::IsNullOrWhiteSpace($Record.LegacyUrl) -or (Get-InstallerTrackingDigest $Record.LegacyUrl) -cne $SourceIdentity) {
              $SameBytes = $false
              $Record.LegacyBootstrapState = 'Inconclusive'
              $Record.LegacyBootstrapReason = 'URL changed without prior InstallerSha256; HTTP validator cannot certify unchanged bytes across different URLs'
            } else {
              $DownloadLegacyValidator = if ($null -ne $File.Response) {
                Get-InstallerTrackingValidator $File.Response $Record.LegacyBaseline.ValidatorOptions
              } else {
                [ordered]@{ Kind = 'Hash'; Name = 'SHA256'; Value = $null }
              }
              $DownloadMatched = ($DownloadLegacyValidator.Kind -ceq $Record.LegacyBaseline.Validator) -and ($null -ne $DownloadLegacyValidator.Value) -and (Test-InstallerTrackingAcceptedValue -AcceptedValues $Record.LegacyBaseline.NormalizedValues -Candidate $DownloadLegacyValidator.Value)
              if ($DownloadMatched) {
                $SameBytes = $true
                $Record.LegacyBootstrapState = 'ConfirmedSameBytes'
              } else {
                $SameBytes = $false
                $Record.LegacyBootstrapState = 'Inconclusive'
                $Record.LegacyBootstrapReason = if ($Record.LegacyProbeMatched) {
                  "HEAD probe matched legacy validator '$($Record.LegacyBaseline.Validator)', but the download response validator did not match"
                } else {
                  "download response validator '$($Record.LegacyBaseline.Validator)' did not match LegacyBaseline"
                }
              }
            }
          } else {
            $SameBytes = $false
            $Record.LegacyBootstrapState = 'Inconclusive'
            $Record.LegacyBootstrapReason = 'no unambiguous prior InstallerSha256 or matching LegacyBaseline'
          }
        } else {
          $SameBytes = $HasPrevious -and $Sha256 -ieq $Previous.Sha256
          if (-not $SameBytes) { $BytesChanged = $true }
        }
        if ($SameBytes -and $SameReader -and -not $Force) { $Version = [string]$Previous.Version; $RealVersion = [string]$Previous.RealVersion }
        else {
          $Resolved = & $Settings.ReadVersion $Path (Copy-Object $Candidate.Installer[$Record.InstallerIndex])
          if ($null -eq $Resolved) { throw "ReadVersion returned an empty version for '$($Record.CanonicalUrl)'." }
          if ($Resolved -is [string]) { $Version = $Resolved; $RealVersion = '' }
          elseif ($Resolved -is [Collections.IDictionary] -or $Resolved -is [pscustomobject]) { $Version = [string](Get-InstallerTrackingValue $Resolved Version); $RealVersion = [string](Get-InstallerTrackingValue $Resolved RealVersion) }
          else { throw 'ReadVersion must return exactly one version string or a Version/RealVersion record.' }
          if ([string]::IsNullOrWhiteSpace($Version)) { throw "ReadVersion returned an empty version for '$($Record.CanonicalUrl)'." }
        }
        if ($File.Identity -cne (Get-InstallerTrackingFileIdentity $Path)) { throw 'ReadVersion modified its installer input.' }
        $EvToMerge = [ordered]@{ Identity = $File.Identity; Sha256 = $Sha256 }
        if ($null -ne $File.CallbackStatus) {
          $EvToMerge['HttpStatusCode'] = [int]$File.CallbackStatus
          $EvToMerge['IsComplete'] = $true
        }
        Merge-InstallerFileEvidence -Destination $FileEvidence -Path $Path -Entry $EvToMerge
        $Validator = Get-InstallerTrackingValidator $File.Response $Settings
        $Accepted = [Collections.Generic.List[string]]::new()
        if ($Validator.Kind -ceq 'Value') {
          if ($IsLegacyBootstrap -and $Record.LegacyBootstrapState -cne 'ConfirmedDifferentBytes') {
            $Record.DeferredValidatorValue = $Validator.Value
            if ($Record.LegacyBootstrapState -ceq 'ConfirmedSameBytes' -and
              $null -ne $Record.VerificationSpec -and
              $null -ne $VerReceipt -and
              (Test-InstallerVerificationReceiptValid -Receipt $VerReceipt -PolicyDigest $Record.VerificationSpec.PolicyDigest -ContentSha256 $Sha256 -NowUtc $NowUtc) -and
              $null -ne $Validator.Value -and
              [StringComparer]::OrdinalIgnoreCase.Equals([string]$Validator.Value, $Sha256)) {
              $Record.VerifiedDigestValue = $true
            }
          } elseif (-not $HasPrevious -or -not $SameBytes) {
            if ($null -ne $Validator.Value) { $Accepted.Add($Validator.Value) }
          } elseif ($Previous.ValidatorKind -ceq 'Value' -and (Test-InstallerTrackingAcceptedValue -AcceptedValues $Previous.AcceptedValues -Candidate $Validator.Value)) {
            foreach ($Value in @($Previous.AcceptedValues)) {
              if ($Value -is [string] -and -not [string]::IsNullOrWhiteSpace($Value) -and -not (Test-InstallerTrackingAcceptedValue -AcceptedValues $Accepted -Candidate $Value)) {
                $Accepted.Add($Value)
              }
            }
          } else {
            if ($Previous.ValidatorKind -ceq 'Value') {
              foreach ($Value in @($Previous.AcceptedValues)) {
                if ($Value -is [string] -and -not [string]::IsNullOrWhiteSpace($Value) -and -not (Test-InstallerTrackingAcceptedValue -AcceptedValues $Accepted -Candidate $Value)) {
                  $Accepted.Add($Value)
                }
              }
            }
            $Messages.Add("Artifact '$($Record.Key)' ValidatorValue changed while downloaded bytes were unchanged; retaining prior accepted values until installer bytes update.")
          }
        } else {
          if ($SameBytes -and $Previous -and $Previous.RequestIdentity -ceq $Record.RequestIdentity -and $Previous.ValidatorKind -ceq $Validator.Kind -and $Previous.ValidatorName -ieq $Validator.Name) {
            foreach ($Value in @($Previous.AcceptedValues)) {
              if ($Value -is [string] -and -not [string]::IsNullOrWhiteSpace($Value) -and -not [StringComparer]::Ordinal.Equals($Value, $Validator.Value) -and -not (Test-InstallerTrackingAcceptedValue -AcceptedValues $Accepted -Candidate $Value)) {
                $Accepted.Add($Value)
              }
            }
          }
          if ($null -ne $Validator.Value) { $Accepted.Add($Validator.Value) }
        }
        while ($Accepted.Count -gt 16) { $Accepted.RemoveAt(0) }
        $State = [ordered]@{ RequestIdentity = $Record.RequestIdentity; SourceIdentity = $SourceIdentity; VersionReaderIdentity = $ReaderIdentity; ValidatorKind = $Validator.Kind; ValidatorName = $Validator.Name; AcceptedValues = $Accepted.ToArray(); Sha256 = $Sha256; Version = $Version; RealVersion = $RealVersion }
        if ($Settings.Validator -ceq 'LastModified') {
          $ObservedLm = if ($Validator.Kind -ceq 'LastModified' -and $null -ne $Validator.Value) {
            $Validator.Value
          } elseif ($null -ne $Record.ProbeLastModified) {
            $Record.ProbeLastModified
          } else {
            $null
          }
          $SameSourceUrl = if ($null -ne $Previous) {
            $SourceIdentity -ceq $Previous.SourceIdentity
          } elseif ($IsLegacyBootstrap -and $null -ne $Record.LegacyLastIndex -and $null -ne $Settings.ResolveInstallerUrl -and $null -ne $Record.LegacyBaseline -and [string]::IsNullOrWhiteSpace($Record.LegacyBaseline.InstallerUrl)) {
            $true
          } elseif ($IsLegacyBootstrap -and $null -ne $Record.LegacyLastIndex -and -not [string]::IsNullOrWhiteSpace($Record.LegacyUrl)) {
            (Get-InstallerTrackingDigest $Record.LegacyUrl) -ceq $SourceIdentity
          } else {
            $false
          }
          $CanCarryPriorLm = ($Settings.SkipOlderLastModifiedScope -ceq 'AnyUrl') -or $SameSourceUrl
          $PriorLm = if (-not $CanCarryPriorLm) {
            $null
          } elseif ($null -ne $Record.PreviousNewestLastModified) {
            $Record.PreviousNewestLastModified
          } elseif ($IsLegacyBootstrap -and $null -ne $Record.LegacyLastIndex -and $null -ne $Record.LegacyBaseline -and $Record.LegacyBaseline.Validator -ceq 'LastModified' -and $Record.LegacyBaseline.NormalizedValues.Count -gt 0) {
            @($Record.LegacyBaseline.NormalizedValues | Sort-Object -Descending)[0]
          } else {
            $null
          }
          $LmCandidates = [Collections.Generic.List[string]]::new()
          if ($null -ne $ObservedLm) { $LmCandidates.Add($ObservedLm) }
          if ($null -ne $PriorLm -and ($SameBytes -or $null -eq $ObservedLm)) { $LmCandidates.Add($PriorLm) }
          if ($LmCandidates.Count -gt 0) {
            $State['LastAcceptedLastModified'] = @($LmCandidates | Sort-Object -Descending)[0]
          }
        }
        if ($null -ne $VerReceipt -and $VerReceipt.Verified -and $VerReceipt.Mode -ceq 'Enforce') {
          $State['VerificationPolicyDigest'] = $VerReceipt.PolicyDigest
          if ($null -ne $VerReceipt.ExpiresAtUtc) {
            $State['VerificationExpiresAtUtc'] = ([DateTimeOffset]$VerReceipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
          }
        }
      }
      $Record.Sha256 = $Sha256
      $Record.SameBytes = $SameBytes
      $Record.ProbePath = $Path
      $Record.ProbeIdentity = $ProbeIdentity
      $Record.ResolvedVersion = $Version
      $Record.ResolvedRealVersion = $RealVersion
      $ArtifactPath = $Path
      $ArtifactDownloaded = -not $FastMatch
      $ProbeUrlRaw = [string]$Candidate.Installer[$Record.InstallerIndex]['InstallerUrl']
      $SubmittedUrl = $ProbeUrlRaw
      $CanonicalSubmittedUrl = $Record.CanonicalUrl
      $SubmittedSha256 = $Sha256
      $Promoted = $false
      $FinalReqId = $Record.RequestIdentity

      if ($null -ne $Settings.ResolveInstallerUrl) {
        $PrevPromo = $Record.PrevPromo
        $SameResolveUrl = $Record.SameResolveUrl
        $DestVerFastOk = $Record.DestVerificationFastMatchOk
        $State['ResolveUrlIdentity'] = $Record.ResolveUrlIdentity
        $VersionUnchanged = $HasPrevious -and ($Version -ceq [string]$Previous.Version) -and ($RealVersion -ceq [string]$Previous.RealVersion)
        $SameVersionAsLegacy = $HasLegacySnapshot -and ($Version -ceq [string]$Task.LastState.Version) -and ($RealVersion -ceq [string]$Task.LastState['RealVersion'])
        $LegacySameBytes = $HasLegacySnapshot -and -not [string]::IsNullOrWhiteSpace($Record.LegacySha256) -and ($Sha256 -ceq $Record.LegacySha256)
        $ProbeBecamePrevArchive = $HasPrevious -and $PrevPromo.Promoted -and ($Record.CanonicalUrl -ceq (Get-InstallerVerificationUrlKey -Uri $PrevPromo.SubmittedUrl))

        if ($HasPrevious -and $SameBytes -and -not $Force -and $PrevPromo.Promoted -and $SameResolveUrl -and $DestVerFastOk -and $VersionUnchanged -and -not $ProbeBecamePrevArchive) {
          # Case A (fast-match promoted) & Case C (changed validator, unchanged bytes, already promoted):
          # Preserve accepted promoted URL without archive calls unless effects later require policy reconstruction.
          $Promoted = $true
          $SubmittedUrl = $PrevPromo.SubmittedUrl
          $CanonicalSubmittedUrl = Get-InstallerVerificationUrlKey -Uri $SubmittedUrl
          $SubmittedSha256 = $PrevPromo.SubmittedSha256
          $PrevSubUri = [uri]$SubmittedUrl
          $PrevDestSettings = Copy-Object $Settings
          $PrevDestSettings['Headers'] = Get-InstallerTrackingDestinationHeaders -ProbeUri $Record.Uri -DestUri $PrevSubUri -Headers $Settings.Headers
          $FinalReqId = Get-InstallerTrackingRequestIdentity $PrevSubUri $PrevDestSettings
          $State['SourceIdentity'] = $SourceIdentity
          $State['Promoted'] = $true
          $State['SubmittedUrl'] = $SubmittedUrl
          $State['SubmittedSourceIdentity'] = $PrevPromo.SubmittedSourceIdentity
          $State['SubmittedSha256'] = $SubmittedSha256
          if (-not [string]::IsNullOrWhiteSpace($PrevPromo.DestPolicyDigest)) {
            $State['DestinationVerificationPolicyDigest'] = $PrevPromo.DestPolicyDigest
          }
          if (-not [string]::IsNullOrWhiteSpace($PrevPromo.DestExpiresAtUtc)) {
            $State['DestinationVerificationExpiresAtUtc'] = $PrevPromo.DestExpiresAtUtc
          }
          $DestTaskSpec = if ($NormalizedTaskVerifications.Contains($CanonicalSubmittedUrl)) { $NormalizedTaskVerifications[$CanonicalSubmittedUrl] } else { $null }
          if ($null -ne $DestTaskSpec) { $Record.DestSpec = $DestTaskSpec }
          $Record.NeedsDestPolicyReconstruction = (-not [string]::IsNullOrWhiteSpace($PrevPromo.DestPolicyDigest)) -or ($null -ne $ResolvedVerConfig -and $ResolvedVerConfig.Required)
          $ArtifactPath = $null
        } else {
          # Case B (fast-match unpromoted delayed retry) & Case D (changed bytes, Force, New, legacy bootstrap, or changed resolver/dest policy):
          $ResolvedDest = Invoke-InstallerTrackingResolveUrl -Record $Record -Version $Version -RealVersion $RealVersion `
            -ProbePath $Path -CandidateInstaller $Candidate.Installer[$Record.InstallerIndex] `
            -ResolvedVerConfig $ResolvedVerConfig -NormalizedTaskVerifications $NormalizedTaskVerifications
          if (-not $ResolvedDest.Promoted) {
            $WasPreviouslyPromoted = ($HasPrevious -and $PrevPromo.Promoted) -or
              ($HasLegacySnapshot -and (($Record.LegacyBaseline -and $Record.LegacyBaseline.Promoted -eq $true) -or ($Record.LegacyRowHasUrl -and (Get-InstallerVerificationUrlKey -Uri $Record.LegacyUrl) -cne $Record.CanonicalUrl)))
            if ($ProbeBecamePrevArchive) {
              # Probe URL itself moved to the previously promoted archive URL: transition cleanly to unpromoted
              # (historical canonical destination protection is enforced in the unified final pass).
            } elseif ($WasPreviouslyPromoted -and ($SameBytes -or $VersionUnchanged -or $SameVersionAsLegacy)) {
              throw "Previously promoted archive URL for '$($Record.Key)' is no longer available; refusing to silently demote to probe URL '$($Record.CanonicalUrl)'."
            }
            $Promoted = $false
            $SubmittedUrl = $ProbeUrlRaw
            $CanonicalSubmittedUrl = $Record.CanonicalUrl
            $SubmittedSha256 = $Sha256
            $FinalReqId = $Record.RequestIdentity
            $State['SourceIdentity'] = $SourceIdentity
            $State['Promoted'] = $false
            $State['SubmittedUrl'] = $SubmittedUrl
            $State['SubmittedSourceIdentity'] = $SourceIdentity
            $State['SubmittedSha256'] = $SubmittedSha256
            $null = $State.Remove('DestinationVerificationPolicyDigest')
            $null = $State.Remove('DestinationVerificationExpiresAtUtc')
          } else {
            $DestSubId = Get-InstallerTrackingDigest $ResolvedDest.SubmittedUrl
            # P1-2 & P1-8: Confirm legacy already-promoted archive identity on unchanged bytes
            # (including under -Force and explicit LegacyBaseline.Promoted = $true).
            $LegacyWasPromoted = $HasLegacySnapshot -and $Record.LegacyRowHasUrl -and (
              ($Record.LegacyBaseline -and $Record.LegacyBaseline.Promoted -eq $true) -or
              ((Get-InstallerVerificationUrlKey -Uri $Record.LegacyUrl) -cne $Record.CanonicalUrl)
            )
            if ($LegacyWasPromoted -and ($SameBytes -or $LegacySameBytes)) {
              $LegacyArchiveKey = Get-InstallerVerificationUrlKey -Uri $Record.LegacyUrl
              if ($ResolvedDest.CanonicalSubmittedUrl -cne $LegacyArchiveKey) {
                throw "Legacy promoted archive URL mismatch for '$($Record.Key)': expected historical archive '$LegacyArchiveKey' on unchanged bytes, but resolver returned '$($ResolvedDest.CanonicalSubmittedUrl)'."
              }
            }
            $DestArtifact = Resolve-InstallerTrackingDestinationArtifact -Record $Record -ResolvedDest $ResolvedDest `
              -ExpectedProbeSha256 $Sha256 -ProbePath $Path -ProbeIdentity $ProbeIdentity `
              -AcquisitionPolicy $AcquisitionPolicy -TaskExistingFiles $TaskExistingFiles -TaskExistingEvidence $TaskExistingEvidence `
              -OwnedFiles $OwnedFiles -FileEvidence $FileEvidence -VerificationCache $VerificationCache `
              -SidecarFetcher $SidecarFetcher -NowUtc $NowUtc -Messages $Messages -DestDownloads $DestDownloads `
              -ResolvedVerConfig $ResolvedVerConfig
            $Promoted = $true
            $SubmittedUrl = $ResolvedDest.SubmittedUrl
            $CanonicalSubmittedUrl = $ResolvedDest.CanonicalSubmittedUrl
            $SubmittedSha256 = $DestArtifact.Sha256
            $FinalReqId = $DestArtifact.RequestIdentity
            $ArtifactPath = $DestArtifact.Path
            if ($DestArtifact.Downloaded) { $ArtifactDownloaded = $true }
            $Record.DestSpec = $ResolvedDest.DestSpec
            $Record.DestReceipt = $DestArtifact.Receipt
            $State['SourceIdentity'] = $SourceIdentity
            $State['Promoted'] = $true
            $State['SubmittedUrl'] = $SubmittedUrl
            $State['SubmittedSourceIdentity'] = $DestSubId
            $State['SubmittedSha256'] = $SubmittedSha256
            if ($null -ne $DestArtifact.Receipt -and $DestArtifact.Receipt.Verified -and $DestArtifact.Receipt.Mode -ceq 'Enforce') {
              $State['DestinationVerificationPolicyDigest'] = $DestArtifact.Receipt.PolicyDigest
              if ($null -ne $DestArtifact.Receipt.ExpiresAtUtc) {
                $State['DestinationVerificationExpiresAtUtc'] = ([DateTimeOffset]$DestArtifact.Receipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
              } else {
                $null = $State.Remove('DestinationVerificationExpiresAtUtc')
              }
            } else {
              $null = $State.Remove('DestinationVerificationPolicyDigest')
              $null = $State.Remove('DestinationVerificationExpiresAtUtc')
            }
          }
        }
      }

      $SubmittedSourceIdentity = Get-InstallerTrackingDigest $SubmittedUrl
      $Record.Promoted = $Promoted
      $Record.SubmittedUrl = $SubmittedUrl
      $Record.CanonicalSubmittedUrl = $CanonicalSubmittedUrl
      $Record.SubmittedSourceIdentity = $SubmittedSourceIdentity
      $Record.SubmittedSha256 = $SubmittedSha256
      $Record.FinalRequestIdentity = $FinalReqId
      $Record.FinalFilePath = $ArtifactPath

      # Compare final submitted URL identity (not probe URL identity) against previous state.
      if ($IsLegacyBootstrap) {
        if ($Record.LegacyBootstrapState -ceq 'ConfirmedSameBytes') {
          if (-not $Record.LegacyRowHasUrl -or (Get-InstallerTrackingDigest $Record.LegacyUrl) -cne $SubmittedSourceIdentity) {
            $UrlsChanged = $true
          }
        }
      } elseif ($HasPrevious) {
        $PrevSubmittedId = if ($Record.PrevPromo.HasPromotionFields) {
          $Record.PrevPromo.SubmittedSourceIdentity
        } else {
          [string]$Previous.SourceIdentity
        }
        if ($PrevSubmittedId -cne $SubmittedSourceIdentity) { $UrlsChanged = $true }
      }

      $NewTracking.Artifacts[$Record.Key] = $State
      $Artifacts.Add([pscustomobject]@{ Key = $Record.Key; InstallerIndex = $Record.InstallerIndex; Downloaded = $ArtifactDownloaded; Path = $ArtifactPath; Sha256 = $SubmittedSha256; Version = $Version; RealVersion = $RealVersion })
    }

    # Reject staggered architecture releases before replacing any accepted state.
    $Version = $Artifacts[0].Version
    $RealVersion = $Artifacts[0].RealVersion
    foreach ($Artifact in $Artifacts) {
      if ($Artifact.Version -cne $Version -or $Artifact.RealVersion -cne $RealVersion) { throw 'Tracked installers report inconsistent Version/RealVersion values; accepted state is retained.' }
    }
    $Candidate.Version = $Version
    if ($RealVersion) { $Candidate['RealVersion'] = $RealVersion } else { $null = $Candidate.Remove('RealVersion') }
    $Candidate['InstallerTracking'] = $NewTracking
    $Comparison = if ($NewTask) { 0 } else { ([ChunkVersion]$Version).CompareTo([ChunkVersion]$Task.LastState.Version) }
    if ($Tracking -and $Tracking.Artifacts.Count -ne $NewTracking.Artifacts.Count) { $UrlsChanged = $true }
    $BootstrapInconclusiveRecords = @(if ($IsLegacyBootstrap) { $Records | Where-Object { $_.LegacyBootstrapState -ceq 'Inconclusive' } })
    $NormalizeExpiryForCompare = {
      param ($Obj)
      if ($null -eq $Obj) { return $null }
      $Copy = Copy-Object $Obj
      if ($Copy -is [Collections.IDictionary] -and $Copy.Contains('Artifacts') -and $Copy['Artifacts'] -is [Collections.IDictionary]) {
        foreach ($ArtVal in $Copy['Artifacts'].psbase.Values) {
          if ($ArtVal -is [Collections.IDictionary]) {
            foreach ($ExpKey in 'DestinationVerificationExpiresAtUtc', 'VerificationExpiresAtUtc') {
              if ($ArtVal.Contains($ExpKey) -and $null -eq $ArtVal[$ExpKey]) { $null = $ArtVal.Remove($ExpKey) }
            }
          }
        }
      }
      return $Copy
    }
    $TrackingForCompare = & $NormalizeExpiryForCompare $Tracking
    $NewTrackingForCompare = & $NormalizeExpiryForCompare $NewTracking
    $Outcome = if ($Force) { 'Forced' }
      elseif ($NewTask) { 'New' }
      elseif ($Comparison -lt 0) { 'Rollbacked' }
      elseif ($Comparison -gt 0 -or $RealVersion -cne [string]$Task.LastState['RealVersion']) { 'Updated' }
      elseif ($BytesChanged) { 'Rebuilt' }
      elseif ($BootstrapInconclusiveRecords.Count -gt 0) { 'BootstrapInconclusive' }
      elseif ($UrlsChanged) { 'Changed' }
      elseif (-not (Test-ObjectValueEqual $TrackingForCompare $NewTrackingForCompare)) { 'EvidenceChanged' }
      else { 'Unchanged' }
    $Accepted = ($Outcome -ne 'Rollbacked' -or $AllowedRollback) -and ($Outcome -ne 'BootstrapInconclusive')

    # Effect-driven destination policy reconstruction (P0-2): whenever the decision will perform
    # any effect (write/message/submit), reconstruct and enforce any deferred destination policy
    # on promoted rows (including single-row protected EvidenceChanged and mixed-row releases).
    $WillHaveEffects = $Accepted -and ($Outcome -ne 'Unchanged')
    if ($WillHaveEffects) {
      for ($RecIdx = 0; $RecIdx -lt $Records.Count; $RecIdx++) {
        $Record = $Records[$RecIdx]
        if (-not $Record.NeedsDestPolicyReconstruction) { continue }
        $PrevPromo = $Record.PrevPromo
        $ReconstructedDest = Invoke-InstallerTrackingResolveUrl -Record $Record -Version $Record.ResolvedVersion -RealVersion $Record.ResolvedRealVersion `
          -ProbePath $Record.ProbePath -CandidateInstaller (Copy-Object $Task.CurrentState.Installer[$Record.InstallerIndex]) `
          -ResolvedVerConfig $ResolvedVerConfig -NormalizedTaskVerifications $NormalizedTaskVerifications
        if (-not $ReconstructedDest.Promoted) {
          throw "Previously promoted archive URL for '$($Record.Key)' is no longer available during policy reconstruction; refusing to silently demote."
        }
        $ReconSubId = Get-InstallerTrackingDigest $ReconstructedDest.SubmittedUrl
        $ReconArtifact = Resolve-InstallerTrackingDestinationArtifact -Record $Record -ResolvedDest $ReconstructedDest `
          -ExpectedProbeSha256 $Record.Sha256 -ProbePath $Record.ProbePath -ProbeIdentity $Record.ProbeIdentity `
          -AcquisitionPolicy $AcquisitionPolicy -TaskExistingFiles $TaskExistingFiles -TaskExistingEvidence $TaskExistingEvidence `
          -OwnedFiles $OwnedFiles -FileEvidence $FileEvidence -VerificationCache $VerificationCache `
          -SidecarFetcher $SidecarFetcher -NowUtc $NowUtc -Messages $Messages -DestDownloads $DestDownloads `
          -ResolvedVerConfig $ResolvedVerConfig
        $Record.DestSpec = $ReconstructedDest.DestSpec
        $Record.DestReceipt = $ReconArtifact.Receipt
        $Record.SubmittedUrl = $ReconstructedDest.SubmittedUrl
        $Record.CanonicalSubmittedUrl = $ReconstructedDest.CanonicalSubmittedUrl
        $Record.SubmittedSourceIdentity = $ReconSubId
        $Record.SubmittedSha256 = $ReconArtifact.Sha256
        $Record.FinalRequestIdentity = $ReconArtifact.RequestIdentity
        $Record.FinalFilePath = $ReconArtifact.Path
        $Record.NeedsDestPolicyReconstruction = $false
        $ArtState = $NewTracking.Artifacts[$Record.Key]
        $ArtState['SubmittedUrl'] = $ReconstructedDest.SubmittedUrl
        $ArtState['SubmittedSourceIdentity'] = $ReconSubId
        $ArtState['SubmittedSha256'] = $ReconArtifact.Sha256
        if ($null -ne $ReconArtifact.Receipt -and $ReconArtifact.Receipt.Verified -and $ReconArtifact.Receipt.Mode -ceq 'Enforce') {
          $ArtState['DestinationVerificationPolicyDigest'] = $ReconArtifact.Receipt.PolicyDigest
          if ($null -ne $ReconArtifact.Receipt.ExpiresAtUtc) {
            $ArtState['DestinationVerificationExpiresAtUtc'] = ([DateTimeOffset]$ReconArtifact.Receipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
          } else {
            $null = $ArtState.Remove('DestinationVerificationExpiresAtUtc')
          }
        }
        $Artifacts[$RecIdx] = [pscustomobject]@{ Key = $Record.Key; InstallerIndex = $Record.InstallerIndex; Downloaded = $Artifacts[$RecIdx].Downloaded -or $ReconArtifact.Downloaded; Path = $ReconArtifact.Path; Sha256 = $ReconArtifact.Sha256; Version = $Record.ResolvedVersion; RealVersion = $Record.ResolvedRealVersion }
        if ($ReconSubId -cne $PrevPromo.SubmittedSourceIdentity) {
          $UrlsChanged = $true
          if ($Outcome -eq 'EvidenceChanged') { $Outcome = 'Changed' }
        }
      }
    }

    # Final shared-URL conflict detection, order-independent obligation propagation, declared-hash validation,
    # clean final file-map construction, and authoritative ResolvedVerifications / SatisfiedProbeVerifications.
    $FinalSubmittedUrls = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $FinalVerifications = New-InstallerOrdinalDictionary
    $FinalRequestByUrl = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $FinalHashByUrl = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $FinalDeclaredByUrl = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $FinalReceiptByUrl = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $DeferredProtectedUrls = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Record in $Records) {
      $SubKey = $Record.CanonicalSubmittedUrl
      $null = $FinalSubmittedUrls.Add($SubKey)
      if ($Record.NeedsDestPolicyReconstruction) {
        $null = $DeferredProtectedUrls.Add($SubKey)
      }
      if ($FinalRequestByUrl.ContainsKey($SubKey) -and $FinalRequestByUrl[$SubKey] -cne $Record.FinalRequestIdentity) {
        throw "Different download requests for the same final InstallerUrl '$SubKey' cannot share InstallerFiles; use distinct artifact URLs."
      }
      $FinalRequestByUrl[$SubKey] = $Record.FinalRequestIdentity
      if ($FinalHashByUrl.ContainsKey($SubKey) -and $FinalHashByUrl[$SubKey] -cne $Record.SubmittedSha256) {
        throw "Conflicting SHA-256 hashes for shared final InstallerUrl '$SubKey'."
      }
      $FinalHashByUrl[$SubKey] = $Record.SubmittedSha256
      if (-not [string]::IsNullOrWhiteSpace($Record.DeclaredSha256)) {
        if ($FinalDeclaredByUrl.ContainsKey($SubKey) -and $FinalDeclaredByUrl[$SubKey] -cne $Record.DeclaredSha256) {
          throw "Conflicting declared InstallerSha256 values for shared final InstallerUrl '$SubKey'."
        }
        $FinalDeclaredByUrl[$SubKey] = $Record.DeclaredSha256
      }
      $RowFinalSpec = if ($Record.Promoted) { $Record.DestSpec } else { $Record.VerificationSpec }
      $RowFinalReceipt = if ($Record.Promoted) { $Record.DestReceipt } else { $Record.VerifiedReceipt }
      if ($null -ne $RowFinalSpec) {
        if ($FinalVerifications.Contains($SubKey) -and $FinalVerifications[$SubKey].PolicyDigest -cne $RowFinalSpec.PolicyDigest) {
          throw "Conflicting per-row installer verification specifications for shared final URL '$SubKey'."
        }
        $FinalVerifications[$SubKey] = $RowFinalSpec
        if ($null -ne $RowFinalReceipt -and $RowFinalReceipt.Verified -and $RowFinalReceipt.Mode -ceq 'Enforce' -and $RowFinalReceipt.PolicyDigest -ceq $RowFinalSpec.PolicyDigest) {
          $FinalReceiptByUrl[$SubKey] = $RowFinalReceipt
        }
      }
    }
    $Files.Clear()
    for ($RecIdx = 0; $RecIdx -lt $Records.Count; $RecIdx++) {
      $Record = $Records[$RecIdx]
      $SubKey = $Record.CanonicalSubmittedUrl
      if ($FinalVerifications.Contains($SubKey)) {
        $SharedSpec = $FinalVerifications[$SubKey]
        if ($Record.Promoted -and $null -eq $Record.DestSpec) { $Record.DestSpec = $SharedSpec }
        elseif (-not $Record.Promoted -and $null -eq $Record.VerificationSpec) { $Record.VerificationSpec = $SharedSpec }
        # Check sibling's original declared InstallerSha256 against propagated obligation BEFORE stamping candidate!
        if (-not [string]::IsNullOrWhiteSpace($Record.DeclaredSha256) -and $Record.DeclaredSha256 -cne $Record.SubmittedSha256) {
          throw "InstallerSha256 mismatch for '$SubKey': candidate declared '$($Record.DeclaredSha256)', but verified installer bytes have '$($Record.SubmittedSha256)'."
        }
        if ($FinalReceiptByUrl.ContainsKey($SubKey)) {
          $SharedReceipt = $FinalReceiptByUrl[$SubKey]
          $ArtState = $NewTracking.Artifacts[$Record.Key]
          if ($Record.Promoted) {
            $Record.DestReceipt = $SharedReceipt
            $ArtState['DestinationVerificationPolicyDigest'] = $SharedReceipt.PolicyDigest
            if ($null -ne $SharedReceipt.ExpiresAtUtc) {
              $ArtState['DestinationVerificationExpiresAtUtc'] = ([DateTimeOffset]$SharedReceipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
            } else {
              $null = $ArtState.Remove('DestinationVerificationExpiresAtUtc')
            }
          } else {
            $Record.VerifiedReceipt = $SharedReceipt
            $ArtState['VerificationPolicyDigest'] = $SharedReceipt.PolicyDigest
            if ($null -ne $SharedReceipt.ExpiresAtUtc) {
              $ArtState['VerificationExpiresAtUtc'] = ([DateTimeOffset]$SharedReceipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
            } else {
              $null = $ArtState.Remove('VerificationExpiresAtUtc')
            }
          }
        }
      }
      $RowFinalSpec = if ($Record.Promoted) { $Record.DestSpec } else { $Record.VerificationSpec }
      # Unified canonical historical destination protection guard (P0-1, P0-2, P1-2, P1-3):
      # Runs AFTER shared-URL propagation at the shared canonical URL level, independently of raw URL spelling,
      # resolver presence, $SameBytes, or $Force.
      $IsDeferredProtected = (-not $WillHaveEffects) -and $DeferredProtectedUrls.Contains($SubKey)
      if ($HistoricalEnforcedByCanonicalUrl.ContainsKey($SubKey) -and -not $IsDeferredProtected) {
        if ($null -eq $RowFinalSpec -or $RowFinalSpec.Mode -cne 'Enforce') {
          throw "Refusing to drop or downgrade previously enforced destination verification policy for '$SubKey'."
        }
      }
      if ($null -eq $RowFinalSpec -and $null -ne $ResolvedVerConfig -and $ResolvedVerConfig.Required -and -not $IsDeferredProtected) {
        throw "Task requires InstallerVerification for '$SubKey', but no verification specification was registered for this installer."
      }
      if (-not [string]::IsNullOrWhiteSpace([string]$Record.FinalFilePath)) {
        if (-not $Files.Contains($SubKey)) {
          $Files[$SubKey] = [string]$Record.FinalFilePath
        } else {
          # Keep all shared-URL sibling artifact paths pointing at the single retained file (P2-3).
          $RetainedUrlPath = [string]$Files[$SubKey]
          $Record.FinalFilePath = $RetainedUrlPath
          $OldArt = $Artifacts[$RecIdx]
          $Artifacts[$RecIdx] = [pscustomobject]@{ Key = $OldArt.Key; InstallerIndex = $OldArt.InstallerIndex; Downloaded = $OldArt.Downloaded; Path = $RetainedUrlPath; Sha256 = $OldArt.Sha256; Version = $OldArt.Version; RealVersion = $OldArt.RealVersion }
        }
      }
      $Candidate.Installer[$Record.InstallerIndex]['InstallerUrl'] = $Record.SubmittedUrl
      $Candidate.Installer[$Record.InstallerIndex]['InstallerSha256'] = $Record.SubmittedSha256
    }

    $SatisfiedProbeVerifications = New-InstallerOrdinalDictionary
    foreach ($Record in $Records) {
      if ($FinalSubmittedUrls.Contains($Record.CanonicalUrl)) { continue }
      if ($null -eq $Record.VerificationSpec -or $Record.VerificationSpec.Mode -cne 'Enforce') { continue }
      $ProbeSatisfiedFresh = ($null -ne $Record.VerifiedReceipt) -and $Record.VerifiedReceipt.Verified -and ($Record.VerifiedReceipt.Mode -ceq 'Enforce') -and ($Record.VerifiedReceipt.PolicyDigest -ceq $Record.VerificationSpec.PolicyDigest)
      $ProbeSatisfiedFast = $Record.EffectiveFastMatch -and $Record.ProbeVerificationFastMatchOk
      if ($ProbeSatisfiedFresh -or $ProbeSatisfiedFast) {
        $SatisfiedProbeVerifications[$Record.CanonicalUrl] = $Record.VerificationSpec.PolicyDigest
      }
    }
    foreach ($Pair in $NormalizedTaskVerifications.GetEnumerator()) {
      $TK = [string]$Pair.Key
      if ($Pair.Value.Mode -ceq 'Enforce' -and -not $FinalSubmittedUrls.Contains($TK)) {
        if (-not ($SatisfiedProbeVerifications.Contains($TK) -and $SatisfiedProbeVerifications[$TK] -ceq $Pair.Value.PolicyDigest)) {
          throw "Enforced installer verification registration for '$TK' did not match any installer in the candidate release."
        }
      }
    }

    if ($IsLegacyBootstrap) {
      foreach ($Record in $Records) {
        if ($null -eq $Record.DeferredValidatorValue) { continue }
        if ($Accepted -and (
            $Record.VerifiedDigestValue -or
            ($Outcome -in 'Updated', 'Rollbacked' -and $Comparison -ne 0 -and $Record.LegacyBootstrapState -cne 'ConfirmedSameBytes')
          )) {
          $NewTracking.Artifacts[$Record.Key]['AcceptedValues'] = [string[]]@($Record.DeferredValidatorValue)
        } elseif ($Accepted) {
          $Messages.Add("Artifact '$($Record.Key)' migrated to Value tracking without confirmed byte change on this artifact; deferring caching of ValidatorValue until installer bytes update.")
        }
      }
    }
    if ($Outcome -eq 'Rollbacked' -and -not $Accepted) { $Messages.Add("Installer version regressed from '$($Task.LastState.Version)' to '$Version'; accepted state is retained.") }
    if ($Outcome -eq 'BootstrapInconclusive') {
      foreach ($IncRec in $BootstrapInconclusiveRecords) {
        $Messages.Add("Artifact '$($IncRec.Key)' legacy bootstrap was inconclusive ($($IncRec.LegacyBootstrapReason)); retaining accepted state without publishing.")
      }
      $Candidate = Copy-Object $Task.LastState
    } elseif ($Outcome -in 'Unchanged', 'EvidenceChanged') {
      # Header churn must not erase locale/ARP fields absent from today's discovery.
      $Candidate = Copy-Object $Task.LastState
      $Candidate['InstallerTracking'] = $NewTracking
      if ($IsLegacyBootstrap -and $Outcome -eq 'EvidenceChanged') {
        foreach ($Record in $Records) {
          if ($null -ne $Record.LegacyLastIndex -and $Candidate.Installer[$Record.LegacyLastIndex] -is [Collections.IDictionary]) {
            if (-not [string]::IsNullOrWhiteSpace($Record.SubmittedSha256)) {
              $Candidate.Installer[$Record.LegacyLastIndex]['InstallerSha256'] = $Record.SubmittedSha256
            }
          }
        }
      } elseif (-not $IsLegacyBootstrap) {
        # P1-6: Strictly validate persisted LastState.Installer rows 1-to-1 against resolved tracking records,
        # honoring both auto selectors and explicit keys without accepting duplicate selectors or URL mismatches.
        $LastInstArr = @($Candidate['Installer'])
        if ($LastInstArr.Count -ne $Records.Count) {
          throw 'Persisted LastState installer rows contradict InstallerTracking evidence.'
        }
        $LastSelKeys = @()
        $LastCanonUrls = @()
        for ($LIdx = 0; $LIdx -lt $LastInstArr.Count; $LIdx++) {
          $LRow = $LastInstArr[$LIdx]
          if ($LRow -isnot [Collections.IDictionary]) {
            throw "Malformed persisted LastState installer entry at index $LIdx."
          }
          $LastSelKeys += ,(Get-InstallerTrackingSelectorKey $LRow)
          $RawLU = if ($LRow.Contains('InstallerUrl') -and $LRow['InstallerUrl'] -is [string]) { $LRow['InstallerUrl'] } else { '' }
          $LastCanonUrlVal = if ([string]::IsNullOrWhiteSpace($RawLU)) { '' } else { Get-InstallerVerificationUrlKey -Uri $RawLU }
          $LastCanonUrls += ,$LastCanonUrlVal
        }
        $ClaimedLastIndices = [Collections.Generic.HashSet[int]]::new()
        foreach ($Record in $Records) {
          $CandRow = $Task.CurrentState.Installer[$Record.InstallerIndex]
          $CandSelKey = Get-InstallerTrackingSelectorKey $CandRow
          $MatchedIdx = $null
          $IsExplicitKey = -not [string]::IsNullOrWhiteSpace([string]$Record.Options.Key)
          if (-not $IsExplicitKey) {
            # Auto-keyed row: require exact selector key match (or selector-less canonical submitted URL match).
            for ($LIdx = 0; $LIdx -lt $LastInstArr.Count; $LIdx++) {
              if ($ClaimedLastIndices.Contains($LIdx)) { continue }
              if ($null -ne $CandSelKey) {
                if ($LastSelKeys[$LIdx] -ceq $CandSelKey) { $MatchedIdx = $LIdx; break }
              } else {
                if ($null -eq $LastSelKeys[$LIdx] -and $LastCanonUrls[$LIdx] -ceq $Record.CanonicalSubmittedUrl) { $MatchedIdx = $LIdx; break }
              }
            }
          } else {
            # Explicitly keyed row (including query-based URLs or reordered explicit rows):
            # require exact selector compatibility AND matching canonical submitted URL (preferring same index first).
            $CandidateOrder = [Collections.Generic.List[int]]::new()
            if ($Record.InstallerIndex -lt $LastInstArr.Count) { $CandidateOrder.Add($Record.InstallerIndex) }
            for ($LIdx = 0; $LIdx -lt $LastInstArr.Count; $LIdx++) {
              if ($LIdx -ne $Record.InstallerIndex) { $CandidateOrder.Add($LIdx) }
            }
            foreach ($LIdx in $CandidateOrder) {
              if ($ClaimedLastIndices.Contains($LIdx)) { continue }
              $LRowCand = $LastInstArr[$LIdx]
              $SameSel = ($null -eq $CandSelKey -and $null -eq $LastSelKeys[$LIdx]) -or ($null -ne $CandSelKey -and $LastSelKeys[$LIdx] -ceq $CandSelKey)
              $SameQuery = ($CandRow.Contains('Query') -eq $LRowCand.Contains('Query')) -and (
                -not $CandRow.Contains('Query') -or $(
                  if ($CandRow['Query'] -is [scriptblock] -and $LRowCand['Query'] -is [scriptblock]) {
                    [string]$CandRow['Query'] -ceq [string]$LRowCand['Query']
                  } else {
                    Test-ObjectValueEqual $CandRow['Query'] $LRowCand['Query']
                  }
                )
              )
              if ($SameSel -and $SameQuery -and $LastCanonUrls[$LIdx] -ceq $Record.CanonicalSubmittedUrl) {
                $MatchedIdx = $LIdx
                break
              }
            }
          }
          if ($null -eq $MatchedIdx -or -not $ClaimedLastIndices.Add($MatchedIdx)) {
            throw "Persisted LastState installer rows contradict InstallerTracking evidence for '$($Record.Key)'."
          }
          $MatchedLastRow = $LastInstArr[$MatchedIdx]
          $PersistedUrl = if ($MatchedLastRow.Contains('InstallerUrl') -and $MatchedLastRow['InstallerUrl'] -is [string]) { $MatchedLastRow['InstallerUrl'] } else { '' }
          if ([string]::IsNullOrWhiteSpace($PersistedUrl) -or $LastCanonUrls[$MatchedIdx] -cne $Record.CanonicalSubmittedUrl) {
            throw "Persisted LastState installer URL '$PersistedUrl' contradicts InstallerTracking submitted URL '$($Record.CanonicalSubmittedUrl)' for '$($Record.Key)'."
          }
          if ($MatchedLastRow.Contains('InstallerSha256') -and $null -ne $MatchedLastRow['InstallerSha256']) {
            $PersistedSha = ([string]$MatchedLastRow['InstallerSha256']).Trim().ToUpperInvariant()
            if ($PersistedSha.Length -gt 0 -and $PersistedSha -cne $Record.SubmittedSha256) {
              throw "Persisted LastState InstallerSha256 '$PersistedSha' contradicts InstallerTracking SHA-256 '$($Record.SubmittedSha256)' for '$($Record.Key)'."
            }
          }
        }
        if ($ClaimedLastIndices.Count -ne $LastInstArr.Count) {
          throw 'Persisted LastState installer rows contradict InstallerTracking evidence.'
        }
      }
    }
    $Publish = $Outcome -in 'Forced', 'Updated', 'Rebuilt' -or ($Outcome -eq 'Rollbacked' -and $AllowedRollback) -or ($Outcome -eq 'Changed' -and $SubmitChanged)
    $KeepFiles = $Accepted
    return [pscustomobject]@{
      Outcome = $Outcome; NeedsMetadata = $Accepted -and $Outcome -in 'Forced', 'New', 'Updated', 'Rebuilt', 'Changed', 'Rollbacked'
      ShouldWrite = $Accepted -and $Outcome -ne 'Unchanged'; ShouldMessage = $Publish -or ($Outcome -eq 'Changed' -and $NotifyChanged); ShouldSubmit = $Publish
      Accepted = $Accepted; CandidateState = $Candidate; Artifacts = $Artifacts.ToArray(); Warnings = $Messages.ToArray()
      Files = $Files; FileEvidence = $FileEvidence; OwnedFiles = [string[]]@($OwnedFiles); Completed = $false
      ResolvedVerifications = $FinalVerifications; SatisfiedProbeVerifications = $SatisfiedProbeVerifications
    }
  } finally {
    $RetainedPaths = [Collections.Generic.HashSet[string]]::new($PathComparer)
    if ($KeepFiles) {
      foreach ($ValPath in $Files.Values) {
        if (-not [string]::IsNullOrWhiteSpace([string]$ValPath)) { $null = $RetainedPaths.Add([string]$ValPath) }
      }
    }
    # Remove obsolete decision-local evidence for unretained probe files without touching retained rows or borrowed disk files.
    $ObsoleteEvPaths = @(foreach ($EvPath in $FileEvidence.Keys) { if (-not $RetainedPaths.Contains([string]$EvPath)) { [string]$EvPath } })
    foreach ($EvPath in $ObsoleteEvPaths) { $null = $FileEvidence.Remove($EvPath) }
    foreach ($Path in $OwnedFiles) {
      if ((-not $KeepFiles -or -not $RetainedPaths.Contains($Path)) -and (Test-Path -LiteralPath $Path)) { Remove-Item -LiteralPath $Path -Force -ErrorAction Continue }
    }
  }
}

Export-ModuleMember -Function Get-PackageTaskInstallerUpdate, Get-InstallerTrackingFileIdentity, Test-InstallerTrackingCompleteArtifact
