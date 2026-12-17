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

  $Allowed = @('Validator', 'ValidatorValue', 'ReadVersion', 'HeaderName', 'SelectValue', 'Method', 'Headers', 'UserAgent', 'Proxy', 'Probe', 'Download', 'RequestKey', 'VersionKey', 'AllowRollback', 'SubmitOnChanged', 'SkipOlderLastModified', 'SkipOlderLastModifiedScope', 'Installers', 'Key', 'InstallerIndex', 'Verification', 'LegacyBaseline')
  foreach ($Name in $Options.psbase.Keys) { if ($Name -notin $Allowed -or $Name -eq 'InstallerIndex') { throw "Unknown installer tracking option '$Name'." } }
  foreach ($BoolOpt in 'AllowRollback', 'SubmitOnChanged', 'SkipOlderLastModified') {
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
    foreach ($Name in $Override.psbase.Keys) { if ($Name -notin $Allowed -or $Name -in 'Installers', 'AllowRollback', 'SubmitOnChanged', 'LegacyBaseline') { throw "Unknown per-installer tracking option '$Name'." } }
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
    $IsLegacyBootstrap = ($null -eq $Tracking) -and (-not $NewTask) -and (-not $Force)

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
      $AllowedBaselineKeys = @('Key', 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope', 'Validator', 'HeaderName', 'SelectValue', 'Values', 'InstallerUrl')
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
          $NormalizedValues = [Collections.Generic.List[string]]::new()
          foreach ($RawItem in $RawValues) {
            if ($null -eq $RawItem) { continue }
            $Norm = ConvertTo-InstallerTrackingValidator $ResolvedValidator $RawItem
            if ($null -ne $Norm -and -not (Test-InstallerTrackingAcceptedValue -AcceptedValues $NormalizedValues -Candidate $Norm)) {
              $NormalizedValues.Add($Norm)
            }
          }
          $ValOpts = [ordered]@{ Validator = $ResolvedValidator; HeaderName = $ResolvedHeaderName; SelectValue = $ResolvedSelectValue }
          $MatchedRecord.LegacyBaseline = [pscustomobject]@{
            Key              = $EntryKey
            Validator        = $ResolvedValidator
            HeaderName       = $ResolvedHeaderName
            SelectValue      = $ResolvedSelectValue
            InstallerUrl     = $ExplicitUrl
            NormalizedValues = $NormalizedValues.ToArray()
            ValidatorOptions = $ValOpts
          }
        } elseif ($IsLegacyBootstrap) {
          throw "LegacyBaseline entry '$EntryKey' does not match any tracked installer selector/key."
        }
      }
    }

    # Unambiguously match tracked candidate rows to LastState.Installer rows during legacy bootstrap.
    if ($IsLegacyBootstrap) {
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
          if ($LastRow.Contains('InstallerSha256') -and $LastRow['InstallerSha256'] -is [string] -and $LastRow['InstallerSha256'] -cmatch '\A[a-fA-F0-9]{64}\z') {
            $Record.LegacySha256 = $LastRow['InstallerSha256'].ToUpperInvariant()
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

    $VerifyRequests = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Record in $Records) {
      $Settings = $Record.Options
      $Previous = $Record.Previous
      $HasPrevious = $Previous -and $Previous.Sha256 -is [string] -and $Previous.Sha256 -cmatch '\A[a-fA-F0-9]{64}\z' -and -not [string]::IsNullOrWhiteSpace([string]$Previous.Version)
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
      if (($HasPrevious -or $Settings.SkipOlderLastModified) -and $null -ne $Previous -and $Validator.Kind -ceq 'LastModified' -and $null -ne $PreviousNewestLastModified) {
        $Newest = $PreviousNewestLastModified
        $RegressedDate = $Validator.Value -clt $Newest
        $ScopeMatches = ($Settings.SkipOlderLastModifiedScope -ceq 'AnyUrl') -or ($SourceIdentity -ceq $Previous.SourceIdentity)
        if ($RegressedDate -and $Settings.SkipOlderLastModified -and $ScopeMatches) {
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
      } elseif ($IsLegacyBootstrap -and $Settings.SkipOlderLastModified -and $Validator.Kind -ceq 'LastModified' -and $null -ne $Record.LegacyLastIndex -and $null -ne $Record.LegacyBaseline -and $Record.LegacyBaseline.Validator -ceq 'LastModified' -and $Record.LegacyBaseline.NormalizedValues.Count -gt 0) {
        $LegacyNewest = @($Record.LegacyBaseline.NormalizedValues | Sort-Object -Descending)[0]
        $LegacySourceIdentity = if (-not [string]::IsNullOrWhiteSpace($Record.LegacyUrl)) { Get-InstallerTrackingDigest $Record.LegacyUrl } else { '' }
        $LegacyScopeMatches = ($Settings.SkipOlderLastModifiedScope -ceq 'AnyUrl') -or (-not [string]::IsNullOrWhiteSpace($LegacySourceIdentity) -and $SourceIdentity -ceq $LegacySourceIdentity)
        if ($Validator.Value -clt $LegacyNewest -and $LegacyScopeMatches) {
          $Messages.Add("Artifact '$($Record.Key)' returned an older Last-Modified value; retaining the accepted release.")
          return [pscustomobject]@{
            Outcome = 'OlderLastModified'; NeedsMetadata = $false; ShouldWrite = $false; ShouldMessage = $false; ShouldSubmit = $false
            Accepted = $false; CandidateState = $Candidate; Artifacts = @(); Warnings = $Messages.ToArray()
            Files = $Files; FileEvidence = $FileEvidence; OwnedFiles = @(); Completed = $false
          }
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
            if ($Sha256 -isnot [string] -or $Sha256 -cnotmatch '\A[a-fA-F0-9]{64}\z') { $Sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash }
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
      if ($FastMatch) {
        $Sha256 = ([string]$Previous.Sha256).ToUpperInvariant()
        $Version = [string]$Previous.Version
        $RealVersion = [string]$Previous.RealVersion
        $State = [ordered]@{}
        foreach ($Name in 'RequestIdentity', 'SourceIdentity', 'VersionReaderIdentity', 'ValidatorKind', 'ValidatorName', 'AcceptedValues', 'LastAcceptedLastModified', 'Sha256', 'Version', 'RealVersion', 'VerificationPolicyDigest', 'VerificationExpiresAtUtc') {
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
        if (($Task -is [Collections.IDictionary] -and ([Collections.IDictionary]$Task).Contains('InstallerSignatureRecords')) -or $Task.PSObject.Properties['InstallerSignatureRecords']) {
          Register-PackageTaskInstallerSignature -Task $Task -Installer $Candidate.Installer[$Record.InstallerIndex] -Path $Path
        }
        if ($IsLegacyBootstrap) {
          if (-not [string]::IsNullOrWhiteSpace($Record.LegacySha256)) {
            $SameBytes = $Sha256 -ieq $Record.LegacySha256
            if ($SameBytes) {
              $Record.LegacyBootstrapState = 'ConfirmedSameBytes'
              if (-not $Record.LegacyRowHasUrl -or (Get-InstallerTrackingDigest $Record.LegacyUrl) -cne $SourceIdentity) {
                $UrlsChanged = $true
              }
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
                if (-not $Record.LegacyRowHasUrl) { $UrlsChanged = $true }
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
    if ($RealVersion) { $Candidate['RealVersion'] = $RealVersion } else { $null = $Candidate.Remove('RealVersion') }
    $Candidate['InstallerTracking'] = $NewTracking
    $Comparison = if ($NewTask) { 0 } else { ([ChunkVersion]$Version).CompareTo([ChunkVersion]$Task.LastState.Version) }
    if ($Tracking -and $Tracking.Artifacts.Count -ne $NewTracking.Artifacts.Count) { $UrlsChanged = $true }
    $BootstrapInconclusiveRecords = @(if ($IsLegacyBootstrap) { $Records | Where-Object { $_.LegacyBootstrapState -ceq 'Inconclusive' } })
    $Outcome = if ($Force) { 'Forced' }
      elseif ($NewTask) { 'New' }
      elseif ($Comparison -lt 0) { 'Rollbacked' }
      elseif ($Comparison -gt 0 -or $RealVersion -cne [string]$Task.LastState['RealVersion']) { 'Updated' }
      elseif ($BytesChanged) { 'Rebuilt' }
      elseif ($BootstrapInconclusiveRecords.Count -gt 0) { 'BootstrapInconclusive' }
      elseif ($UrlsChanged) { 'Changed' }
      elseif (-not (Test-ObjectValueEqual $Tracking $NewTracking)) { 'EvidenceChanged' }
      else { 'Unchanged' }
    $AllowedRollback = [bool]($Options['AllowRollback'] ?? $false)
    $SubmitChanged = [bool]($Options['SubmitOnChanged'] ?? $false)
    $Accepted = ($Outcome -ne 'Rollbacked' -or $AllowedRollback) -and ($Outcome -ne 'BootstrapInconclusive')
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
            $Candidate.Installer[$Record.LegacyLastIndex]['InstallerSha256'] = $Record.Sha256
          }
        }
      }
    }
    $Publish = $Outcome -in 'Forced', 'Updated', 'Rebuilt' -or ($Outcome -eq 'Rollbacked' -and $AllowedRollback) -or ($Outcome -eq 'Changed' -and $SubmitChanged)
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
