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
    $RawValue = $Headers[$Name]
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

function Get-InstallerTrackingLegacyRecord {
  param ($Task, [Collections.IDictionary]$Options)
  $Mapping = $Options.LegacyState
  if (-not $Mapping) { return $null }
  if ($Mapping -isnot [Collections.IDictionary]) { throw 'LegacyState requires a dictionary.' }
  if ($Mapping.Contains('ValidatorField')) {
    if ($Mapping.ValidatorField -isnot [string] -or [string]::IsNullOrWhiteSpace($Mapping.ValidatorField) -or $Mapping.ValidatorField -in 'Version', 'RealVersion', 'Installer', 'Locale', 'InstallerTracking', 'ReleaseTime') { throw 'LegacyState.ValidatorField must name a dedicated validator field.' }
  } elseif ($Options.Validator -ne 'Hash' -or !$Mapping.Contains('InstallerIndex')) {
    throw 'LegacyState requires ValidatorField, or InstallerIndex alone for Hash tracking.'
  }
  if ($Options.Validator -eq 'Auto') { throw 'LegacyState requires an explicit validator, not Auto.' }
  if ($Task.LastState['InstallerTracking']) { return $null }
  $OldInstallers = @($Task.LastState.Installer)
  if ($Mapping.Contains('InstallerIndex')) { $Index = [int]$Mapping.InstallerIndex }
  elseif ($OldInstallers.Count -eq 1) { $Index = 0 }
  else { return $null }
  if ($Index -lt 0 -or $Index -ge $OldInstallers.Count) { return $null }
  $Old = $OldInstallers[$Index]
  # Legacy state can identify previous bytes, but cannot prove which request or
  # version reader produced them. Verify once before trusting the new fast path;
  # this also catches old multi-architecture scripts that read only one version.
  $Kind = $Options.Validator
  $Values = [Collections.Generic.List[string]]::new()
  if ($Mapping.Contains('ValidatorField')) {
    $RawField = $null
    if ($Task.LastState.Contains($Mapping.ValidatorField)) { $RawField = $Task.LastState[$Mapping.ValidatorField] }
    if ($Kind -eq 'Value') {
      if ($RawField -is [string]) {
        $Value = ConvertTo-InstallerTrackingValidator 'Value' $RawField
        if ($null -ne $Value) { $Values.Add($Value) }
      } elseif ($RawField -is [Collections.IList]) {
        foreach ($Raw in $RawField) {
          $Value = ConvertTo-InstallerTrackingValidator 'Value' $Raw
          if ($null -ne $Value) { $Values.Add($Value) }
        }
      }
    } else {
      foreach ($Raw in @($RawField)) {
        $Value = ConvertTo-InstallerTrackingValidator $Kind $Raw
        if ($null -ne $Value) { $Values.Add($Value) }
      }
    }
  }
  $Validator = Get-InstallerTrackingValidator $null $Options
  $Name = switch ($Kind) { Header { $Options.HeaderName } ETag { 'ETag' } LastModified { 'Last-Modified' } ContentLength { 'Content-Length' } default { $Validator.Name } }
  return [ordered]@{
    RequestIdentity       = ''
    SourceIdentity        = Get-InstallerTrackingDigest ([string]$Old.InstallerUrl)
    ValidatorKind = $Kind; ValidatorName = $Name; AcceptedValues = $Values.ToArray()
    Sha256 = [string]$Old.InstallerSha256; Version = [string]$Task.LastState.Version
    RealVersion           = [string]$Task.LastState['RealVersion']
    VersionReaderIdentity = ''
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
    Headers, UserAgent, Proxy, Probe(Uri, Options), Download(Uri, DestinationPath,
    Options), RequestKey, VersionKey, AllowRollback and per-entry Installers overrides.
    Overrides require InstallerIndex; Key disambiguates nonliteral selectors.
    LegacyState maps ValidatorField and optional old InstallerIndex explicitly. In Hash mode an index alone selects a saved InstallerSha256.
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

  $Allowed = @('Validator', 'ValidatorValue', 'ReadVersion', 'HeaderName', 'SelectValue', 'Method', 'Headers', 'UserAgent', 'Proxy', 'Probe', 'Download', 'RequestKey', 'VersionKey', 'AllowRollback', 'SkipOlderLastModified', 'Installers', 'Key', 'LegacyState', 'InstallerIndex', 'Verification')
  foreach ($Name in $Options.Keys) { if ($Name -notin $Allowed -or $Name -eq 'InstallerIndex') { throw "Unknown installer tracking option '$Name'." } }
  $Defaults = @{ Validator = 'Auto'; Method = 'HEAD'; Headers = @{} }
  foreach ($Name in $Options.Keys) { $Defaults[$Name] = $Options[$Name] }
  $Overrides = @{}
  foreach ($Override in @($Options.Installers)) {
    if ($null -eq $Override) { continue }
    if ($Override -isnot [Collections.IDictionary] -or -not $Override.Contains('InstallerIndex')) { throw 'An installer tracking override requires InstallerIndex.' }
    foreach ($Name in $Override.Keys) { if ($Name -notin $Allowed -or $Name -in 'Installers', 'AllowRollback') { throw "Unknown per-installer tracking option '$Name'." } }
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
  $OwnedFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Files = New-InstallerOrdinalDictionary
  $FileEvidence = New-InstallerPathDictionary
  $Requests = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $DownloadIdentities = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $KeepFiles = $false
  $Messages = [Collections.Generic.List[string]]::new()
  $TaskConfig = Get-InstallerTrackingValue $Task Config
  $TaskVerificationConfig = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('InstallerVerification')) { $TaskConfig['InstallerVerification'] } else { $null }
  $TaskRootPath = [string](Get-InstallerTrackingValue $Task Path)
  $ResolvedVerConfig = Resolve-InstallerVerificationConfig -Config $TaskVerificationConfig -TaskRootPath $TaskRootPath
  $TaskVerifications = Get-InstallerTrackingValue $Task InstallerVerifications
  $TaskExistingFiles = Get-InstallerTrackingValue $Task InstallerFiles
  $TaskExistingEvidence = Get-InstallerTrackingValue $Task InstallerFileEvidence
  $TaskServices = Get-InstallerTrackingValue $Task Services
  $RawAcquisitionPolicy = if ($TaskConfig -is [Collections.IDictionary] -and $TaskConfig.Contains('WinGetInstallerAcquisitionPolicy')) {
    [string]$TaskConfig['WinGetInstallerAcquisitionPolicy']
  } else { '' }
  $AcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $RawAcquisitionPolicy
  $SidecarFetcher = $null
  if ($TaskServices -is [Collections.IDictionary] -and $TaskServices.Keys -ccontains 'Network.InstallerTracking.SidecarFetcher') {
    $Svc = $TaskServices['Network.InstallerTracking.SidecarFetcher']
    if ($Svc -is [Collections.IDictionary] -and $Svc.Contains('Fetch')) { $SidecarFetcher = $Svc['Fetch'] }
    elseif ($Svc -is [scriptblock]) { $SidecarFetcher = $Svc }
  }
  $VerificationCache = New-InstallerVerificationCache
  $NormalizedTaskVerifications = New-InstallerOrdinalDictionary
  $EffectiveVerifications = New-InstallerOrdinalDictionary
  if ($TaskVerifications -is [Collections.IDictionary]) {
    foreach ($Pair in $TaskVerifications.GetEnumerator()) {
      $VKey = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
      $RawV = if ($Pair.Value -is [Collections.IDictionary] -and $Pair.Value.Contains('RawSpec')) { $Pair.Value['RawSpec'] } else { $Pair.Value }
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
            $Settings.Remove('ValidatorValue')
          } elseif ($Override.Validator -eq 'Value') {
            foreach ($HttpKey in 'Probe', 'HeaderName', 'SelectValue') {
              if (-not $Override.Contains($HttpKey)) { $Settings.Remove($HttpKey) }
            }
          }
        }
        foreach ($Name in $Override.Keys) { $Settings[$Name] = $Override[$Name] }
      }
      if ($Settings.Validator -notin 'Auto', 'ETag', 'LastModified', 'ContentLength', 'Header', 'Hash', 'Value') { throw 'Unknown installer tracking validator.' }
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
      if ($Settings.Method -notin 'HEAD', 'GET') { throw 'Installer tracking Method must be HEAD or GET.' }
      if ($Settings.ReadVersion -isnot [scriptblock]) { throw 'Installer tracking requires a ReadVersion scriptblock.' }
      if ($Settings.Headers -isnot [Collections.IDictionary]) { throw 'Installer tracking Headers must be a dictionary.' }
      foreach ($Name in 'Probe', 'Download', 'SelectValue') { if ($Settings[$Name] -and $Settings[$Name] -isnot [scriptblock]) { throw "$Name must be a scriptblock." } }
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
      $Previous = Get-InstallerTrackingLegacyRecord -Task $Task -Options $Settings
      if ($Tracking) { $Previous = $Tracking.Artifacts[$Key] }
      if ($null -ne $Previous -and $Previous -isnot [Collections.IDictionary]) { throw 'Malformed installer tracking artifact record.' }
      $Records.Add([pscustomobject]@{
          Key = $Key; InstallerIndex = $Index; Uri = $Uri; CanonicalUrl = $CanonicalUrl; DeclaredSha256 = $DeclaredSha256
          VerificationSpec = $VerificationSpec; Options = $Settings; Previous = $Previous; RequestIdentity = $Identity
          HasPrevious = $false; SameReader = $false; ReaderIdentity = ''; SourceIdentity = ''; FastMatch = $false
          EffectiveFastMatch = $false; VerifiedReceipt = $null
        })
    }
    foreach ($Pair in $NormalizedTaskVerifications.GetEnumerator()) {
      if ($Pair.Value.Mode -ceq 'Enforce' -and -not $SeenCandidateUrlKeys.Contains([string]$Pair.Key)) {
        throw "Enforced installer verification registration for '$($Pair.Key)' did not match any installer in the candidate release."
      }
    }
    # Propagate effective shared-URL verification specs to every row sharing that URL,
    # then enforce static Required: true after propagation so shared-URL options work in any row order.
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
    $VerifyRequests = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Record in $Records) {
      $Settings = $Record.Options
      $Previous = $Record.Previous
      $HasPrevious = $Previous -and [string]$Previous.Sha256 -match '^[a-fA-F0-9]{64}$' -and -not [string]::IsNullOrWhiteSpace([string]$Previous.Version)
      $ReaderIdentity = Get-InstallerTrackingDigest ([string]$Settings.ReadVersion + '|' + [string]$Settings.VersionKey)
      $SameReader = $HasPrevious -and $Previous.VersionReaderIdentity -ceq $ReaderIdentity
      $SourceIdentity = Get-InstallerTrackingDigest ([string]$Candidate.Installer[$Record.InstallerIndex].InstallerUrl)
      if ($Previous -and $Previous.SourceIdentity -cne $SourceIdentity) { $UrlsChanged = $true }
      if (-not $Requests.ContainsKey($Record.RequestIdentity)) { $Requests[$Record.RequestIdentity] = @{ Probe = $null; Download = $null } }
      $Request = $Requests[$Record.RequestIdentity]
      $Validator = @{ Kind = 'Hash'; Name = 'SHA256'; Value = $null }
      if ($Settings.Validator -eq 'Value') {
        $Validator = Get-InstallerTrackingValidator $null $Settings
      } elseif ($Settings.Validator -ne 'Hash' -and -not $Force -and -not $NewTask) {
        if (-not $Request.Probe) { $Request.Probe = Invoke-InstallerTrackingProbe $Record.Uri $Settings }
        $Validator = Get-InstallerTrackingValidator $Request.Probe $Settings
      }
      $RegressedDate = $false
      if (($HasPrevious -or $Settings.SkipOlderLastModified) -and $Validator.Kind -eq 'LastModified' -and $Previous.ValidatorKind -eq 'LastModified' -and @($Previous.AcceptedValues).Count) {
        $Newest = @($Previous.AcceptedValues | Sort-Object -Descending)[0]
        $RegressedDate = $Validator.Value -clt $Newest
        if ($RegressedDate -and $Settings.SkipOlderLastModified -and $SourceIdentity -ceq $Previous.SourceIdentity) {
          # This is a timestamp guard, independent of permission to publish a lower package version.
          # Probes run before any downloads, so rejecting one artifact leaves the entire release untouched.
          $Messages.Add("Artifact '$($Record.Key)' returned an older Last-Modified value; retaining the accepted release.")
          return [pscustomobject]@{
            Outcome = 'OlderLastModified'; NeedsMetadata = $false; ShouldWrite = $false; ShouldMessage = $false; ShouldSubmit = $false
            Accepted = $false; CandidateState = $Candidate; Artifacts = @(); Warnings = $Messages.ToArray()
            Files = $Files; FileEvidence = $FileEvidence; OwnedFiles = @(); Completed = $false
          }
        }
        if ($RegressedDate) { $Messages.Add("Artifact '$($Record.Key)' returned an older Last-Modified value; verifying its bytes.") }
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
            $Path = (Get-Item -LiteralPath $Downloaded.DestinationPath -ErrorAction Stop).FullName
            $null = $OwnedFiles.Add($Path)
            $IdentityBefore = Get-InstallerTrackingFileIdentity $Path
            $Sha256 = if ($null -ne $Record.VerificationSpec) {
              (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
            } else {
              $Downloaded.Sha256
            }
            if ([string]$Sha256 -notmatch '^[a-fA-F0-9]{64}$') { $Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash }
            $Response = ConvertFrom-HttpInstallerDownloadResponseHeader -Result $Downloaded -Uri $Record.Uri
            if ($null -eq $Response.StatusCode) { $Response = $null }
            elseif ($Response.StatusCode -eq 206) { $Response.Headers.Remove('Content-Length') }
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
      if ($FastMatch) {
        $Sha256 = ([string]$Previous.Sha256).ToUpperInvariant()
        $Version = [string]$Previous.Version
        $RealVersion = [string]$Previous.RealVersion
        $State = [ordered]@{}
        foreach ($Name in 'RequestIdentity', 'SourceIdentity', 'VersionReaderIdentity', 'ValidatorKind', 'ValidatorName', 'AcceptedValues', 'Sha256', 'Version', 'RealVersion', 'VerificationPolicyDigest', 'VerificationExpiresAtUtc') {
          if ($Previous.Contains($Name)) { $State[$Name] = Copy-Object $Previous[$Name] }
        }
      } else {
        $File = $Request.Download
        $Path = $File.Path
        $Sha256 = $File.Sha256
        $VerReceipt = $Record.VerifiedReceipt
        if ($File.Identity -cne (Get-InstallerTrackingFileIdentity $Path)) {
          throw "Installer file '$Path' changed before ReadVersion."
        }
        if ($Task.PSObject.Properties['InstallerSignatureRecords']) {
          Register-PackageTaskInstallerSignature -Task $Task -Installer $Candidate.Installer[$Record.InstallerIndex] -Path $Path
        }
        $SameBytes = $HasPrevious -and $Sha256 -ieq $Previous.Sha256
        if (-not $SameBytes) { $BytesChanged = $true }
        if ($SameBytes -and $SameReader -and -not $Force) { $Version = [string]$Previous.Version; $RealVersion = [string]$Previous.RealVersion }
        else {
          $Resolved = & $Settings.ReadVersion $Path (Copy-Object $Candidate.Installer[$Record.InstallerIndex])
          if ($Resolved -is [string]) { $Version = $Resolved; $RealVersion = '' }
          elseif ($Resolved -is [Collections.IDictionary] -or $Resolved -is [pscustomobject]) { $Version = [string](Get-InstallerTrackingValue $Resolved Version); $RealVersion = [string](Get-InstallerTrackingValue $Resolved RealVersion) }
          else { throw 'ReadVersion must return exactly one version string or a Version/RealVersion record.' }
          if ([string]::IsNullOrWhiteSpace($Version)) { throw 'ReadVersion returned an empty version.' }
        }
        if ($File.Identity -cne (Get-InstallerTrackingFileIdentity $Path)) { throw 'ReadVersion modified its installer input.' }
        $Files[$Record.CanonicalUrl] = $Path
        $EvToMerge = [ordered]@{ Identity = $File.Identity; Sha256 = $Sha256 }
        if ($null -ne $File.CallbackStatus) {
          $EvToMerge['HttpStatusCode'] = [int]$File.CallbackStatus
          $EvToMerge['IsComplete'] = $true
        }
        Merge-InstallerFileEvidence -Destination $FileEvidence -Path $Path -Entry $EvToMerge
        $Validator = Get-InstallerTrackingValidator $File.Response $Settings
        $Accepted = [Collections.Generic.List[string]]::new()
        if ($Validator.Kind -ceq 'Value') {
          if (-not $HasPrevious -or -not $SameBytes) {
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
          if ($SameBytes -and $Previous.RequestIdentity -ceq $Record.RequestIdentity -and $Previous.ValidatorKind -ceq $Validator.Kind -and $Previous.ValidatorName -ieq $Validator.Name) {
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
        if ($null -ne $VerReceipt -and $VerReceipt.Verified -and $VerReceipt.Mode -ceq 'Enforce') {
          $State['VerificationPolicyDigest'] = $VerReceipt.PolicyDigest
          if ($null -ne $VerReceipt.ExpiresAtUtc) {
            $State['VerificationExpiresAtUtc'] = ([DateTimeOffset]$VerReceipt.ExpiresAtUtc).ToUniversalTime().ToString('o')
          }
        }
      }
      $Candidate.Installer[$Record.InstallerIndex]['InstallerSha256'] = $Sha256
      $NewTracking.Artifacts[$Record.Key] = $State
      $Artifacts.Add([pscustomobject]@{ Key = $Record.Key; InstallerIndex = $Record.InstallerIndex; Downloaded = -not $FastMatch; Path = $Path; Sha256 = $Sha256; Version = $Version; RealVersion = $RealVersion })
    }

    # Reject staggered architecture releases before replacing any accepted state.
    $Version = $Artifacts[0].Version
    $RealVersion = $Artifacts[0].RealVersion
    foreach ($Artifact in $Artifacts) {
      if ($Artifact.Version -cne $Version -or $Artifact.RealVersion -cne $RealVersion) { throw 'Tracked installers report inconsistent Version/RealVersion values; accepted state is retained.' }
    }
    $Candidate.Version = $Version
    if ($RealVersion) { $Candidate['RealVersion'] = $RealVersion } else { $Candidate.Remove('RealVersion') }
    $Candidate['InstallerTracking'] = $NewTracking
    $Comparison = if ($NewTask) { 0 } else { ([ChunkVersion]$Version).CompareTo([ChunkVersion]$Task.LastState.Version) }
    if ($Tracking -and $Tracking.Artifacts.Count -ne $NewTracking.Artifacts.Count) { $UrlsChanged = $true }
    $Outcome = if ($Force) { 'Forced' } elseif ($NewTask) { 'New' } elseif ($Comparison -lt 0) { 'Rollbacked' } elseif ($Comparison -gt 0 -or $RealVersion -cne [string]$Task.LastState['RealVersion']) { 'Updated' } elseif ($BytesChanged) { 'Rebuilt' } elseif ($UrlsChanged) { 'Changed' } elseif (-not (Test-ObjectValueEqual $Tracking $NewTracking)) { 'EvidenceChanged' } else { 'Unchanged' }
    $AllowedRollback = [bool]$Options.AllowRollback
    $Accepted = $Outcome -ne 'Rollbacked' -or $AllowedRollback
    if (-not $Accepted) { $Messages.Add("Installer version regressed from '$($Task.LastState.Version)' to '$Version'; accepted state is retained.") }
    if ($Outcome -in 'Unchanged', 'EvidenceChanged') {
      # Header churn must not erase locale/ARP fields absent from today's discovery.
      $Candidate = Copy-Object $Task.LastState
      $Candidate['InstallerTracking'] = $NewTracking
    }
    # Retire only the explicitly mapped root fields, after carrying forward any unchanged metadata.
    foreach ($Record in $Records) { if ($Record.Options.LegacyState.ValidatorField) { $Candidate.Remove([string]$Record.Options.LegacyState.ValidatorField) } }
    $Publish = $Outcome -in 'Forced', 'Updated', 'Rebuilt' -or ($Outcome -eq 'Rollbacked' -and $AllowedRollback)
    $KeepFiles = $Accepted
    return [pscustomobject]@{
      Outcome = $Outcome; NeedsMetadata = $Accepted -and $Outcome -in 'Forced', 'New', 'Updated', 'Rebuilt', 'Changed', 'Rollbacked'
      ShouldWrite = $Accepted -and $Outcome -ne 'Unchanged'; ShouldMessage = $Publish -or $Outcome -eq 'Changed'; ShouldSubmit = $Publish
      Accepted = $Accepted; CandidateState = $Candidate; Artifacts = $Artifacts.ToArray(); Warnings = $Messages.ToArray()
      Files = $Files; FileEvidence = $FileEvidence; OwnedFiles = [string[]]@($OwnedFiles); Completed = $false
      ResolvedVerifications = $EffectiveVerifications
    }
  } finally {
    foreach ($Path in $OwnedFiles) {
      if ((-not $KeepFiles -or $Path -notin @($Files.Values)) -and (Test-Path -LiteralPath $Path)) { Remove-Item -LiteralPath $Path -Force -ErrorAction Continue }
    }
  }
}

Export-ModuleMember -Function Get-PackageTaskInstallerUpdate, Get-InstallerTrackingFileIdentity, Test-InstallerTrackingCompleteArtifact
