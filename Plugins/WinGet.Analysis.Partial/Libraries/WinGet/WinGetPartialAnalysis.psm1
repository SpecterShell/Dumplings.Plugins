#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
# This consumer projects qualified base identity fields, not final installed-state
# evidence. Families and source acquisition are injected and remain independently owned.

function Get-WinGetPartialProperty {
  param ($Object, [string]$Name)
  if ($null -eq $Object) { return $null }
  if ($Object -is [Collections.IDictionary]) {
    if ($Object.Contains($Name)) { return $Object[$Name] }
    return $null
  }
  $Property = $Object.PSObject.Properties[$Name]
  if ($Property) { return $Property.Value }
  return $null
}

function Get-WinGetPartialSourceIdentity {
  <#
  .SYNOPSIS
    Compute a non-leaking SHA-256 source identity digest for an installer URL.
  #>
  param ([AllowNull()][string]$Url)
  if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
  $Normalized = $Url.Trim().Replace(' ', '%20')
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Normalized)))
}

function ConvertTo-WinGetPartialNullableInt64 {
  param ($Value)
  if ($Value -is [long]) { return [long]$Value }
  if ($Value -is [int]) { return [long]$Value }
  return $null
}

function Get-WinGetPartialMemberIdentity {
  <#
  .SYNOPSIS
    Extract detached, non-leaking identity for a direct source or selected wrapper member.
  #>
  param (
    [AllowNull()][string]$Family,
    [bool]$IsWrapper,
    $Evidence,
    [Collections.IDictionary]$Options = @{}
  )
  if ([string]::IsNullOrWhiteSpace($Family)) { return $null }

  $Range = Get-WinGetPartialProperty $Evidence 'SourceRange'
  $Selection = Get-WinGetPartialProperty $Evidence 'Selection'
  $Offset = if ($IsWrapper) {
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Selection 'Offset')) ??
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Options 'Offset'))
  } else {
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Range 'Offset')) ??
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Options 'Offset'))
  }
  $Length = if ($IsWrapper) {
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Selection 'DecodedLength')) ??
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Selection 'Length')) ??
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Options 'Length'))
  } else {
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Range 'Length')) ??
    (ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $Options 'Length'))
  }
  $ContainerId = (Get-WinGetPartialProperty $Selection 'ContainerId') ?? (Get-WinGetPartialProperty $Options 'ContainerId')
  $PayloadId = (Get-WinGetPartialProperty $Selection 'PayloadId') ?? (Get-WinGetPartialProperty $Options 'PayloadId')
  $SourceName = Get-WinGetPartialProperty $Selection 'SourceName'
  $FilePath = (Get-WinGetPartialProperty $Selection 'FilePath') ?? (Get-WinGetPartialProperty $Options 'RelativeFilePath')
  $Architecture = (Get-WinGetPartialProperty $Selection 'Architecture') ?? (Get-WinGetPartialProperty $Options 'Architecture')
  $Acquisition = Get-WinGetPartialProperty $Selection 'Acquisition'

  $Canonical = [ordered]@{
    Family       = $Family
    IsWrapper    = $IsWrapper
    Scope        = $(if ($IsWrapper) { 'SelectedMember' } else { 'Direct' })
    Offset       = $Offset
    Length       = $Length
    ContainerId  = $(if ($null -ne $ContainerId -and [string]$ContainerId -cne '') { [string]$ContainerId } else { $null })
    PayloadId    = $(if ($null -ne $PayloadId -and [string]$PayloadId -cne '') { [string]$PayloadId } else { $null })
    SourceName   = $(if ($null -ne $SourceName -and [string]$SourceName -cne '') { [string]$SourceName } else { $null })
    FilePath     = $(if ($null -ne $FilePath -and [string]$FilePath -cne '') { [string]$FilePath } else { $null })
    Architecture = $(if ($null -ne $Architecture -and [string]$Architecture -cne '') { [string]$Architecture } else { $null })
    Acquisition  = $(if ($null -ne $Acquisition -and [string]$Acquisition -cne '') { [string]$Acquisition } else { $null })
  }
  $Digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($Canonical | ConvertTo-Json -Depth 4 -Compress))))
  $Canonical['Digest'] = $Digest
  [pscustomobject]$Canonical
}

function Copy-WinGetPartialTransport {
  param ($Transport)
  if ($null -eq $Transport) { return $null }
  $Requests = Get-WinGetPartialProperty $Transport 'Requests'
  $Bytes = Get-WinGetPartialProperty $Transport 'ResponseBodyBytes'
  $Ranges = Get-WinGetPartialProperty $Transport 'Ranges'
  $CopiedRanges = @(
    foreach ($Range in @($Ranges)) {
      if ($null -eq $Range) { continue }
      [pscustomobject][ordered]@{
        Offset = Get-WinGetPartialProperty $Range 'Offset'
        Length = Get-WinGetPartialProperty $Range 'Length'
      }
    }
  )
  [pscustomobject][ordered]@{
    Requests          = $Requests
    ResponseBodyBytes = $Bytes
    Ranges            = $CopiedRanges
  }
}

function Test-WinGetPartialWholeSourceRange {
  param ($Evidence, [long]$FileLength)
  $Range = Get-WinGetPartialProperty $Evidence 'SourceRange'
  if ($null -eq $Range) { return $false }
  $Offset = Get-WinGetPartialProperty $Range 'Offset'
  $Length = Get-WinGetPartialProperty $Range 'Length'
  ($Offset -is [long] -or $Offset -is [int]) -and $Offset -eq 0 -and
  ($Length -is [long] -or $Length -is [int]) -and $Length -eq $FileLength
}

function Test-WinGetPartialSourceBinding {
  <#
  .SYNOPSIS
    Check whether direct metadata describes the complete hash-verified local file.
  .PARAMETER Source
    Borrowed open file inspected by the family. Hashing advances its position to EOF.
  .PARAMETER Evidence
    Family envelope with a SourceRange measured from the start of Source.
  .PARAMETER ExpectedHash
    Declared whole-file SHA-256. Missing or malformed hashes do not qualify fields.
  .OUTPUTS
    Boolean. A selected member cannot qualify the identity of its containing file.
  #>
  param ([IO.FileStream]$Source, $Evidence, $ExpectedHash)

  if ($ExpectedHash -isnot [string] -or $ExpectedHash -cnotmatch '\A[0-9A-Fa-f]{64}\z') { return $false }
  if (!(Test-WinGetPartialWholeSourceRange -Evidence $Evidence -FileLength $Source.Length)) { return $false }

  # Hash the same open file the reader inspected, not a second open of its path.
  $Source.Position = 0
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Source)) -ieq $ExpectedHash
}

function Test-WinGetPartialCompleteTransferEvidence {
  param ([IO.FileInfo]$File, $TransferEvidence)

  if ($null -eq $File -or $File.Length -eq 0) { return $false }
  if ($null -eq $TransferEvidence) { return $true }
  foreach ($Name in 'Success', 'Completed', 'IsComplete') {
    if ((Get-WinGetPartialProperty $TransferEvidence $Name) -eq $false) { return $false }
  }
  if (Get-WinGetPartialProperty $TransferEvidence 'IsPartial') { return $false }
  if ((Get-WinGetPartialProperty $TransferEvidence 'WholeFileVerified') -eq $false) { return $false }
  if ((Get-WinGetPartialProperty $TransferEvidence 'Bound') -eq $false) { return $false }
  if ((Get-WinGetPartialProperty $TransferEvidence 'EvidenceOnly') -eq $true -and
    (Get-WinGetPartialProperty $TransferEvidence 'WholeFileVerified') -ne $true) { return $false }
  foreach ($Name in 'ContentLength', 'BytesDownloaded') {
    $Length = Get-WinGetPartialProperty $TransferEvidence $Name
    if ($null -ne $Length -and $Length -ne $File.Length) { return $false }
  }

  $Headers = (Get-WinGetPartialProperty $TransferEvidence 'ResponseHeaders') ?? (Get-WinGetPartialProperty $TransferEvidence 'Headers')
  $Status = (Get-WinGetPartialProperty $TransferEvidence 'HttpStatusCode') ?? (Get-WinGetPartialProperty $TransferEvidence 'StatusCode')
  if ($null -ne $Status) {
    try { $Status = [int]$Status } catch { return $false }
    if ($Status -lt 200 -or $Status -ge 300 -or $Status -in 204, 205) { return $false }
  }
  $HasRange = if ($Headers -is [Collections.IDictionary]) {
    foreach ($Name in $Headers.Keys) {
      if ($Name -ine 'Content-Length') { continue }
      $Raw = $Headers[$Name]
      if ($null -eq $Raw -or @($Raw).Count -ne 1) { return $false }
      $Parsed = 0L
      if (-not [long]::TryParse([string]@($Raw)[0], [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Parsed) -or $Parsed -ne $File.Length) {
        return $false
      }
    }
    $Headers.Keys -icontains 'Content-Range'
  } elseif ($null -ne $Headers) {
    if ($Headers -isnot [string]) { return $false }
    foreach ($Line in ($Headers -split '\r?\n')) {
      if ($Line -match '^\s*Content-Length\s*:\s*(.+?)\s*$') {
        $Parsed = 0L
        if (-not [long]::TryParse($Matches[1], [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$Parsed) -or $Parsed -ne $File.Length) {
          return $false
        }
      }
    }
    $Headers -match '(?im)^Content-Range\s*:'
  } else { $false }
  if ($Status -eq 206 -or $HasRange) {
    return $TransferEvidence.GetType().FullName -ceq 'Dumplings.WinGetDownload.DownloadResult' -and
    $TransferEvidence.Method -ceq 'DeliveryOptimization' -and $TransferEvidence.Success -and $TransferEvidence.Completed -and
    $null -ne $TransferEvidence.ContentLength -and $TransferEvidence.BytesDownloaded -eq $File.Length
  }
  return $true
}

function Get-WinGetPartialProjectedMetadata {
  param (
    [string]$Family,
    [bool]$IsWrapper,
    $Evidence
  )

  $Metadata = [ordered]@{}
  # Wrapper members never qualify outer identity fields, even after whole-file verification.
  if ($IsWrapper) { return $Metadata }
  $Obtained = @(Get-WinGetPartialProperty $Evidence 'ObtainedFields')
  $EvidenceMetadata = Get-WinGetPartialProperty $Evidence 'Metadata'
  if ($Family -ceq 'msi' -and $Obtained -ccontains 'Properties') {
    $Transforms = Get-WinGetPartialProperty $Evidence 'TransformsApplied'
    if ($Transforms -isnot [bool] -or $Transforms -cne $false) {
      throw [IO.InvalidDataException]::new('Expected an untransformed base MSI database.')
    }
    $Properties = Get-WinGetPartialProperty $EvidenceMetadata 'Properties'
    foreach ($Name in 'ProductCode', 'UpgradeCode') {
      $Value = Get-WinGetPartialProperty $Properties $Name
      # A successfully read table can still lack an optional property.
      # Keep that absence in the raw evidence, not in qualified update fields.
      if ($null -ne $Value -and $Value -cne '') { $Metadata[$Name] = $Value }
    }
  } elseif ($Family -ceq 'msix' -and $Obtained -ccontains 'SignatureSha256') {
    $Value = Get-WinGetPartialProperty $EvidenceMetadata 'SignatureSha256'
    if ($null -ne $Value -and $Value -cne '') { $Metadata.SignatureSha256 = $Value }
  }
  return $Metadata
}

function Test-WinGetPartialMemberIdentityMatch {
  param ($Observed, $Expected)
  if ($null -eq $Expected) { return $true }
  if ($null -eq $Observed) { return $false }
  if ($Expected -is [string]) {
    $ObsDigest = Get-WinGetPartialProperty $Observed 'Digest'
    return $ObsDigest -is [string] -and $ObsDigest -ceq $Expected
  }
  $Fields = @('Family', 'IsWrapper', 'Scope', 'Offset', 'Length', 'ContainerId', 'PayloadId', 'SourceName', 'FilePath', 'Architecture', 'Acquisition', 'Digest')
  $CheckedAny = $false
  foreach ($Field in $Fields) {
    $HasField = if ($Expected -is [Collections.IDictionary]) { $Expected.Contains($Field) } else { $null -ne $Expected.PSObject.Properties[$Field] }
    if (!$HasField) { continue }
    $CheckedAny = $true
    $ExpValue = Get-WinGetPartialProperty $Expected $Field
    $ObsValue = Get-WinGetPartialProperty $Observed $Field
    if ($null -eq $ExpValue -and $null -eq $ObsValue) { continue }
    if ($null -eq $ExpValue -or $null -eq $ObsValue) { return $false }
    if ($ExpValue -is [bool] -or $ObsValue -is [bool]) {
      if ($ExpValue -isnot [bool] -or $ObsValue -isnot [bool] -or $ExpValue -ne $ObsValue) { return $false }
    } elseif ($ExpValue -is [long] -or $ExpValue -is [int] -or $ObsValue -is [long] -or $ObsValue -is [int]) {
      if ([long]$ExpValue -ne [long]$ObsValue) { return $false }
    } elseif ([string]$ExpValue -cne [string]$ObsValue) {
      return $false
    }
  }
  return $CheckedAny
}

function Test-WinGetPartialEvidenceConsistency {
  param (
    [string]$Family,
    [bool]$IsWrapper,
    $RemoteEvidence,
    $LocalEvidence
  )

  if (!$IsWrapper) {
    $RemoteProjected = Get-WinGetPartialProjectedMetadata -Family $Family -IsWrapper $false -Evidence $RemoteEvidence
    $LocalProjected = Get-WinGetPartialProjectedMetadata -Family $Family -IsWrapper $false -Evidence $LocalEvidence
    if ($RemoteProjected.Count -ne $LocalProjected.Count) { return $false }
    foreach ($Key in $RemoteProjected.Keys) {
      if (!$LocalProjected.Contains($Key) -or $RemoteProjected[$Key] -cne $LocalProjected[$Key]) { return $false }
    }
    return $true
  }

  $RemoteMsi = Get-WinGetPartialProperty (Get-WinGetPartialProperty $RemoteEvidence 'Metadata') 'Msi'
  $LocalMsi = Get-WinGetPartialProperty (Get-WinGetPartialProperty $LocalEvidence 'Metadata') 'Msi'
  if (($null -eq $RemoteMsi) -ne ($null -eq $LocalMsi)) { return $false }
  if ($null -eq $RemoteMsi) { return $true }
  $RemoteProps = Get-WinGetPartialProperty (Get-WinGetPartialProperty $RemoteMsi 'Metadata') 'Properties'
  $LocalProps = Get-WinGetPartialProperty (Get-WinGetPartialProperty $LocalMsi 'Metadata') 'Properties'
  foreach ($Name in 'ProductCode', 'UpgradeCode', 'ProductVersion', 'ProductName', 'Manufacturer') {
    $RV = Get-WinGetPartialProperty $RemoteProps $Name
    $LV = Get-WinGetPartialProperty $LocalProps $Name
    if (($null -eq $RV) -ne ($null -eq $LV)) { return $false }
    if ($null -ne $RV -and [string]$RV -cne [string]$LV) { return $false }
  }
  return $true
}

function Test-WinGetPartialInstallerRouteMatch {
  param ([string]$Family, [bool]$IsWrapper, [Collections.IDictionary]$Installer)
  $Type = $Installer['InstallerType']
  if ($IsWrapper) {
    return ($Type -ceq 'exe') -or ($Family -ceq 'burn' -and $Type -ceq 'burn')
  }
  if ($Family -ceq 'msi') { return $Type -cin 'msi', 'wix' }
  if ($Family -ceq 'msix') { return $Type -cin 'msix', 'appx' }
  return $false
}

function Read-WinGetPartialInstallerMetadata {
  <#
  .SYNOPSIS
    Read qualified identity fields through an explicitly supplied partial family.
  .PARAMETER Installer
    Effective authored installer entry. Only direct MSI/WiX and MSIX/AppX route
    implicitly. An explicit wrapper route accepts exe, or burn for Burn.
  .PARAMETER Family
    Explicit wrapper family ID. Only selected-MSI evidence is returned for wrappers,
    even for a caller-supplied local file. No wrapper identity fields are projected.
  .PARAMETER Registry
    Borrowed registry containing the selected family. No family is enabled implicitly.
  .PARAMETER Path
    Complete local file already acquired by the caller. This command owns only its stream.
    Direct fields require a whole-source range and a matching InstallerSha256 on that stream.
  .PARAMETER OpenStream
    Optional trusted factory accepting Uri and returning one owned readable, seekable
    stream. Configure HTTP request, response-byte and timeout bounds in that factory.
    It is never called when Path is supplied. There is no full-download fallback.
  .PARAMETER Options
    Family partial-reader options, including logical read bounds. Path and Stream are reserved.
    Wrapper routes require a trusted aggregate ReadMsi callback and any family-specific
    selectors. The MSI callback accepts Stream, Offset, Length and MaximumReadBytes.
  .OUTPUTS
    Detached evidence, qualified metadata names, non-leaking source and member identities,
    and transport counters. Metadata describes base MSI identity or the outer MSIX
    signature-part hash. Remote reads, subranges and selected MSI members are evidence
    only. WholeFileVerified stays false in the partial service envelope; use
    Resolve-WinGetPartialArtifactBinding to bind a remote observation to a complete
    hash-verified acquired artifact.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [Parameter(Mandatory)]$Registry,
    [ValidateSet('burn', 'installshield', 'advanced-installer')][string]$Family,
    [string]$Path,
    [scriptblock]$OpenStream,
    [Collections.IDictionary]$Options = @{}
  )

  $Wrapper = $PSBoundParameters.ContainsKey('Family')
  $Type = $Installer['InstallerType']
  $SelectedFamily = if ($Wrapper) { $Family.ToLowerInvariant() } else {
    switch -CaseSensitive ($Type) {
      { $_ -cin 'msi', 'wix' } { 'msi' }
      { $_ -cin 'msix', 'appx' } { 'msix' }
    }
  }
  $Result = [pscustomobject][ordered]@{
    Status            = 'Incomplete'
    Reason            = 'Unsupported'
    Diagnostic        = 'No qualified partial reader is selected for this installer.'
    Family            = $SelectedFamily
    IsWrapper         = $Wrapper
    SourceKind        = $(if ($Path) { 'Local' } elseif ($OpenStream) { 'Remote' } else { $null })
    SourceIdentity    = Get-WinGetPartialSourceIdentity -Url $Installer['InstallerUrl']
    SourceLength      = $null
    MemberIdentity    = $null
    EvidenceOnly      = $true
    WholeFileVerified = $false
    Evidence          = $null
    Metadata          = $null
    AvailableFields   = [string[]]@()
    Transport         = $null
    Binding           = $null
  }
  if ($Wrapper -and $Type -cne 'exe' -and !($SelectedFamily -ceq 'burn' -and $Type -ceq 'burn')) { return $Result }
  if (!$SelectedFamily -or !$Registry.ByName.ContainsKey($SelectedFamily) -or !$Registry.ByName[$SelectedFamily].PartialInspection) { return $Result }
  if ($Options.get_Keys() -icontains 'Path' -or $Options.get_Keys() -icontains 'Stream') { throw 'Specify partial input through Path or OpenStream, not Options.' }
  if ($Wrapper -and $Options['ReadMsi'] -isnot [scriptblock]) { throw 'Wrapper partial inspection requires an aggregate ReadMsi scriptblock in Options.' }
  if (!$Path -and !$OpenStream) { $Result.Diagnostic = 'No partial source factory was supplied.'; return $Result }

  $Source = $null
  try {
    if ($Path) {
      $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
      if ($File -isnot [IO.FileInfo]) { throw [ArgumentException]::new('Partial inspection requires a filesystem file.') }
      $Source = $File.OpenRead()
    } else {
      $Opened = @(& $OpenStream -Uri $Installer['InstallerUrl'])
      if ($Opened.Count -ne 1 -or $Opened[0] -isnot [IO.Stream]) {
        foreach ($Item in $Opened) { if ($Item -is [IO.Stream]) { $Item.Dispose() } }
        throw [ArgumentException]::new('The partial source factory must return exactly one stream.')
      }
      $Source = $Opened[0]
    }
    try {
      if ($Source.CanSeek) { $Result.SourceLength = [long]$Source.Length }
    } catch { $Result.SourceLength = $null }
    $Read = Invoke-InstallerFamilyOperation -Registry $Registry -Family $SelectedFamily -Operation InspectPartial -Stream $Source -Options $Options
    $Result.Evidence = $Read.Result
    $Result.MemberIdentity = Get-WinGetPartialMemberIdentity -Family $SelectedFamily -IsWrapper $Wrapper -Evidence $Read.Result -Options $Options
    if ($Read.Result) {
      $Result.Status = $Read.Result.Status
      $Result.Reason = $Read.Result.Reason
      $Result.Diagnostic = $Read.Result.Diagnostic
    }
    if ($Result.Status -ceq 'Complete') {
      # A Property table cannot prove ARP overrides, scope, location or switches.
      # Wrapper members do not qualify any outer identity fields, even with a local source.
      $Metadata = Get-WinGetPartialProjectedMetadata -Family $SelectedFamily -IsWrapper $Wrapper -Evidence $Read.Result
      if ($Metadata.Count -and (!$Path -or !(Test-WinGetPartialSourceBinding -Source $Source -Evidence $Read.Result -ExpectedHash $Installer['InstallerSha256']))) {
        $Metadata.Clear()
      }
      $Result.Metadata = $Metadata
      $Result.AvailableFields = [string[]]@($Metadata.Keys)
    }
  } catch [Management.Automation.PipelineStoppedException], [OperationCanceledException] { throw }
  catch {
    # Factory exceptions can contain a signed URL. Keep acquisition details in
    # the owning transport and publish only a safe failure category here.
    $Result.Status = 'Incomplete'; $Result.Reason = 'ReadError'
    $Result.Diagnostic = 'Partial source inspection failed; existing fields are retained.'
    $Result.Evidence = $null; $Result.Metadata = $null; $Result.AvailableFields = [string[]]@()
    if ($null -eq $Result.MemberIdentity) {
      $Result.MemberIdentity = Get-WinGetPartialMemberIdentity -Family $SelectedFamily -IsWrapper $Wrapper -Evidence $null -Options $Options
    }
  } finally {
    if ($Source) {
      try {
        $Requests = $Source.PSObject.Properties['RequestsUsed']
        $Bytes = $Source.PSObject.Properties['ResponseBytesRead']
        $Ranges = $Source.PSObject.Properties['CompletedRanges']
        if ($Requests -and $Bytes) {
          $Result.Transport = [pscustomobject][ordered]@{
            Requests = $Requests.Value; ResponseBodyBytes = $Bytes.Value
            Ranges = @($(if ($Ranges) { foreach ($Range in $Ranges.Value) { [pscustomobject]@{ Offset = $Range.Offset; Length = $Range.Length } } }))
          }
        }
      } finally { $Source.Dispose() }
    }
  }
  $Result
}

function Resolve-WinGetPartialArtifactBinding {
  <#
  .SYNOPSIS
    Bind a prior remote or partial observation to a complete, SHA-256 verified artifact.
  .DESCRIPTION
    Keeps HTTP partial observations strictly evidence-only (WholeFileVerified = false)
    until explicitly bound to a complete local file whose computed SHA-256 matches the
    submitted artifact. Preserves source identity, selected-member identity, transport
    counters, and prior failure lineage across acquisition retries without allowing a
    declared hash or HTTP validator (ETag/Last-Modified) to authenticate unread bytes.
    Rejects binding on hash mismatch, incomplete range, incomplete transfer evidence,
    mismatched source or member identity, or local re-verification drift. Never promotes
    nested wrapper MSI codes to outer wrapper identity.
  .PARAMETER Observation
    Remote or partial observation returned by Read-WinGetPartialInstallerMetadata,
    a prior InstallerAnalysisEvidence entry, or a prior rejected binding result.
  .PARAMETER Installer
    Effective installer entry being bound or submitted.
  .PARAMETER Path
    Complete local file acquired for the installer. Omitting or supplying an incomplete
    file rejects binding without authenticating unread bytes.
  .PARAMETER ExpectedSha256
    Expected whole-file SHA-256 of the submitted artifact. Defaults to Installer.InstallerSha256.
    If both are supplied they must agree.
  .PARAMETER Registry
    Optional family registry used to re-verify the observation on the same open FileStream
    after computing the whole-file SHA-256, preventing TOCTOU drift between partial and
    full acquisition.
  .PARAMETER Options
    Family partial-reader options used for member selector checks and local re-verification.
  .PARAMETER TransferEvidence
    Optional transfer/download observation checked for complete-artifact eligibility.
    Declared hashes, ETag, and Last-Modified never satisfy whole-file verification.
  .PARAMETER ExpectedMemberIdentity
    Optional expected member identity digest or selector object to verify against the
    observation's MemberIdentity.
  .PARAMETER PreviousBinding
    Optional previous rejected binding from an earlier acquisition retry, used to preserve
    attempt counts and prior failure reasons without losing source, member, or transport state.
  .OUTPUTS
    A detached binding object with Status (Bound or Rejected), Bound, WholeFileVerified,
    EvidenceOnly, ArtifactSha256, SourceIdentity, MemberIdentity, Transport, AttemptCount,
    PriorFailures, Evidence, Metadata, and AvailableFields.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]$Observation,
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [string]$Path,
    [string]$ExpectedSha256,
    $Registry,
    [Collections.IDictionary]$Options = @{},
    $TransferEvidence,
    $ExpectedMemberIdentity,
    $PreviousBinding
  )

  # Unwrap prior binding or InstallerAnalysisEvidence envelopes without mutating caller objects.
  $Prior = $PreviousBinding
  $BaseObservation = $Observation
  if ($null -ne (Get-WinGetPartialProperty $BaseObservation 'Observation') -and $null -ne (Get-WinGetPartialProperty $BaseObservation 'Bound')) {
    if ($null -eq $Prior) { $Prior = $BaseObservation }
    $BaseObservation = Get-WinGetPartialProperty $BaseObservation 'Observation'
  } elseif ($null -ne (Get-WinGetPartialProperty $BaseObservation 'Result') -and $null -ne (Get-WinGetPartialProperty $BaseObservation 'InstallerIndex')) {
    if ($null -eq $Prior) { $Prior = Get-WinGetPartialProperty $BaseObservation 'Binding' }
    $BaseObservation = Get-WinGetPartialProperty $BaseObservation 'Result'
  }

  $ObsFamily = Get-WinGetPartialProperty $BaseObservation 'Family'
  $ObsIsWrapperRaw = Get-WinGetPartialProperty $BaseObservation 'IsWrapper'
  $ObsIsWrapper = if ($ObsIsWrapperRaw -is [bool]) { $ObsIsWrapperRaw } else { $ObsFamily -cin 'burn', 'installshield', 'advanced-installer' }
  $ObsSourceIdentity = Get-WinGetPartialProperty $BaseObservation 'SourceIdentity'
  $ObsSourceLength = ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $BaseObservation 'SourceLength')
  $ObsEvidence = Get-WinGetPartialProperty $BaseObservation 'Evidence'
  $ObsMemberIdentity = Get-WinGetPartialProperty $BaseObservation 'MemberIdentity'
  if ($null -eq $ObsMemberIdentity -and $ObsFamily) {
    $ObsMemberIdentity = Get-WinGetPartialMemberIdentity -Family $ObsFamily -IsWrapper $ObsIsWrapper -Evidence $ObsEvidence -Options $Options
  }
  $ObsTransport = Copy-WinGetPartialTransport (Get-WinGetPartialProperty $BaseObservation 'Transport')
  if ($null -eq $ObsTransport -and $null -ne $Prior) {
    $ObsTransport = Copy-WinGetPartialTransport (Get-WinGetPartialProperty $Prior 'Transport')
  }

  $AttemptCount = 1
  $PriorFailures = [Collections.Generic.List[object]]::new()
  if ($null -ne $Prior) {
    $PrevAttempts = Get-WinGetPartialProperty $Prior 'AttemptCount'
    $AttemptCount = $(if ($PrevAttempts -is [int] -and $PrevAttempts -ge 1) { $PrevAttempts + 1 } else { 2 })
    foreach ($Entry in @(Get-WinGetPartialProperty $Prior 'PriorFailures')) {
      if ($null -ne $Entry) { $PriorFailures.Add($Entry) }
    }
    if ((Get-WinGetPartialProperty $Prior 'Bound') -ne $true -and $null -ne (Get-WinGetPartialProperty $Prior 'Reason')) {
      $PriorFailures.Add([pscustomobject][ordered]@{
          Attempt    = $(if ($PrevAttempts -is [int] -and $PrevAttempts -ge 1) { $PrevAttempts } else { 1 })
          Reason     = [string](Get-WinGetPartialProperty $Prior 'Reason')
          Diagnostic = [string](Get-WinGetPartialProperty $Prior 'Diagnostic')
        })
    }
  }

  $DeclaredHash = $Installer['InstallerSha256']
  $EffectiveExpected = if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) { $ExpectedSha256.Trim().ToUpperInvariant() }
  elseif ($DeclaredHash -is [string] -and -not [string]::IsNullOrWhiteSpace($DeclaredHash)) { $DeclaredHash.Trim().ToUpperInvariant() }
  else { $null }

  $Result = [pscustomobject][ordered]@{
    Status            = 'Rejected'
    Reason            = $null
    Diagnostic        = $null
    Bound             = $false
    EvidenceOnly      = $true
    WholeFileVerified = $false
    Family            = $ObsFamily
    IsWrapper         = $ObsIsWrapper
    SourceIdentity    = $ObsSourceIdentity
    MemberIdentity    = $ObsMemberIdentity
    ArtifactSha256    = $null
    ExpectedSha256    = $EffectiveExpected
    ArtifactLength    = $null
    AttemptCount      = $AttemptCount
    PriorFailures     = $PriorFailures.ToArray()
    Transport         = $ObsTransport
    Evidence          = $ObsEvidence
    Metadata          = [ordered]@{}
    AvailableFields   = [string[]]@()
    Observation       = $BaseObservation
  }

  $Reject = {
    param([string]$Reason, [string]$Diagnostic)
    $Result.Status = 'Rejected'
    $Result.Reason = $Reason
    $Result.Diagnostic = $Diagnostic
    $Result.Bound = $false
    $Result.EvidenceOnly = $true
    $Result.WholeFileVerified = $false
    $Result.Metadata = [ordered]@{}
    $Result.AvailableFields = [string[]]@()
    return $Result
  }

  # Gate 0: Retry lineage consistency when chaining from a previous binding attempt.
  if ($null -ne $Prior) {
    $PrevSource = Get-WinGetPartialProperty $Prior 'SourceIdentity'
    if ($null -ne $PrevSource -and $null -ne $ObsSourceIdentity -and $PrevSource -cne $ObsSourceIdentity) {
      return (& $Reject 'SourceIdentityMismatch' 'Retry binding source identity does not match the prior attempt.')
    }
    $PrevMember = Get-WinGetPartialProperty $Prior 'MemberIdentity'
    if ($null -ne $PrevMember -and $null -ne $ObsMemberIdentity -and !(Test-WinGetPartialMemberIdentityMatch -Observed $ObsMemberIdentity -Expected $PrevMember)) {
      return (& $Reject 'MemberIdentityMismatch' 'Retry binding member identity does not match the prior attempt.')
    }
  }

  # Gate 1: Validate observation envelope and strict metadata-only invariants.
  $ObsStatus = Get-WinGetPartialProperty $BaseObservation 'Status'
  $ObsEvidenceOnly = Get-WinGetPartialProperty $BaseObservation 'EvidenceOnly'
  $ObsWholeVerified = Get-WinGetPartialProperty $BaseObservation 'WholeFileVerified'
  if ($ObsEvidenceOnly -isnot [bool] -or $ObsEvidenceOnly -cne $true -or
    $ObsWholeVerified -isnot [bool] -or $ObsWholeVerified -cne $false) {
    return (& $Reject 'InvalidObservation' 'Partial observation failed strict evidence-only envelope validation.')
  }
  if ($ObsStatus -cne 'Complete' -or $null -eq $ObsEvidence -or [string]::IsNullOrWhiteSpace([string]$ObsFamily)) {
    return (& $Reject 'IncompleteObservation' 'Cannot bind an incomplete partial observation.')
  }

  # Gate 2: Source identity and route compatibility.
  $TargetSourceIdentity = Get-WinGetPartialSourceIdentity -Url $Installer['InstallerUrl']
  if ([string]::IsNullOrWhiteSpace([string]$ObsSourceIdentity) -or [string]::IsNullOrWhiteSpace([string]$TargetSourceIdentity) -or
    $ObsSourceIdentity -cne $TargetSourceIdentity) {
    return (& $Reject 'SourceIdentityMismatch' 'Partial observation source identity does not match the target installer source.')
  }
  if (!(Test-WinGetPartialInstallerRouteMatch -Family $ObsFamily -IsWrapper $ObsIsWrapper -Installer $Installer)) {
    return (& $Reject 'InstallerTypeMismatch' 'Partial observation family does not match the target installer route.')
  }

  # Gate 3: Member identity checks against explicit expectations and selector options.
  if ($null -eq $ObsMemberIdentity -or [string]::IsNullOrWhiteSpace([string](Get-WinGetPartialProperty $ObsMemberIdentity 'Digest'))) {
    return (& $Reject 'MemberIdentityMismatch' 'Partial observation does not carry a valid member identity.')
  }
  if ($null -ne $ExpectedMemberIdentity -and !(Test-WinGetPartialMemberIdentityMatch -Observed $ObsMemberIdentity -Expected $ExpectedMemberIdentity)) {
    return (& $Reject 'MemberIdentityMismatch' 'Partial observation member identity does not match the expected member.')
  }
  $OptionSelectors = [ordered]@{}
  foreach ($Selector in 'ContainerId', 'PayloadId', 'Architecture') {
    if ($Options.Contains($Selector) -and $null -ne $Options[$Selector] -and [string]$Options[$Selector] -cne '') {
      $OptionSelectors[$Selector] = [string]$Options[$Selector]
    }
  }
  if ($Options.Contains('RelativeFilePath') -and $null -ne $Options['RelativeFilePath'] -and [string]$Options['RelativeFilePath'] -cne '') {
    $OptionSelectors['FilePath'] = [string]$Options['RelativeFilePath']
  }
  if ($OptionSelectors.Count -gt 0 -and !(Test-WinGetPartialMemberIdentityMatch -Observed $ObsMemberIdentity -Expected $OptionSelectors)) {
    return (& $Reject 'MemberIdentityMismatch' 'Partial observation member identity does not match the requested selector options.')
  }

  # Gate 4: Require an acquired complete local file; validators and declared hashes cannot bind unread bytes.
  if ([string]::IsNullOrWhiteSpace($Path)) {
    return (& $Reject 'ArtifactUnavailable' 'No complete acquired artifact path was supplied; declared hashes and HTTP validators cannot authenticate unread bytes.')
  }
  $File = try { Get-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { $null }
  if ($File -isnot [IO.FileInfo]) {
    return (& $Reject 'ArtifactUnavailable' 'The acquired artifact path does not exist as a filesystem file.')
  }
  if (!(Test-WinGetPartialCompleteTransferEvidence -File $File -TransferEvidence $TransferEvidence)) {
    return (& $Reject 'IncompleteArtifact' 'The acquired artifact or its transfer evidence does not represent a complete file.')
  }

  # Gate 5: Require a valid expected whole-file SHA-256 matching any installer declaration.
  if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and
    $DeclaredHash -is [string] -and -not [string]::IsNullOrWhiteSpace($DeclaredHash) -and
    $ExpectedSha256.Trim() -ine $DeclaredHash.Trim()) {
    return (& $Reject 'HashMismatch' 'Expected SHA-256 conflicts with the installer entry declared InstallerSha256.')
  }
  if ($null -eq $EffectiveExpected -or $EffectiveExpected -cnotmatch '\A[0-9A-Fa-f]{64}\z') {
    return (& $Reject 'MissingExpectedHash' 'Artifact binding requires a valid 64-character SHA-256 digest for the submitted artifact.')
  }

  # Gate 6: Open one FileStream to check range bounds, compute whole-file SHA-256, and re-verify content.
  $Stream = $null
  try {
    $Stream = $File.OpenRead()
    $FileLength = [long]$Stream.Length
    $Result.ArtifactLength = $FileLength

    if ($null -ne $ObsSourceLength -and $ObsSourceLength -ne $FileLength) {
      return (& $Reject 'IncompleteRange' 'Observed source length does not match the complete acquired artifact length.')
    }
    if (!$ObsIsWrapper) {
      if (!(Test-WinGetPartialWholeSourceRange -Evidence $ObsEvidence -FileLength $FileLength)) {
        return (& $Reject 'IncompleteRange' 'Partial observation range does not cover the complete acquired artifact.')
      }
    } else {
      $MemberLength = ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $ObsMemberIdentity 'Length')
      $MemberOffset = ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $ObsMemberIdentity 'Offset')
      if ($null -ne $MemberLength -and $MemberLength -le 0) {
        return (& $Reject 'IncompleteRange' 'Wrapper member length is invalid.')
      }
      if ($null -ne $MemberOffset) {
        if ($MemberOffset -lt 0 -or $MemberOffset -ge $FileLength) {
          return (& $Reject 'IncompleteRange' 'Wrapper member offset lies outside the acquired artifact.')
        }
        $AcquisitionKind = [string](Get-WinGetPartialProperty $ObsMemberIdentity 'Acquisition')
        if ($AcquisitionKind -ceq 'DirectMsiRange' -and $null -ne $MemberLength -and ($MemberOffset + $MemberLength) -gt $FileLength) {
          return (& $Reject 'IncompleteRange' 'Wrapper direct member range exceeds the acquired artifact length.')
        }
      }
      $ObsRange = Get-WinGetPartialProperty $ObsEvidence 'SourceRange'
      if ($null -ne $ObsRange) {
        $RangeOffset = ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $ObsRange 'Offset')
        $RangeLength = ConvertTo-WinGetPartialNullableInt64 (Get-WinGetPartialProperty $ObsRange 'Length')
        if ($null -eq $RangeOffset -or $null -eq $RangeLength -or $RangeOffset -lt 0 -or $RangeLength -le 0 -or ($RangeOffset + $RangeLength) -gt $FileLength) {
          return (& $Reject 'IncompleteRange' 'Wrapper observation range exceeds the acquired artifact length.')
        }
      }
    }

    $Stream.Position = 0
    $ComputedHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Stream))
    $Result.ArtifactSha256 = $ComputedHash
    if ($ComputedHash -ine $EffectiveExpected) {
      return (& $Reject 'HashMismatch' 'Computed whole-file SHA-256 of the acquired artifact does not match the expected digest.')
    }

    if ($Options.get_Keys() -icontains 'Path' -or $Options.get_Keys() -icontains 'Stream') {
      throw 'Specify partial input through Path, not Options.'
    }

    # Validate direct base metadata invariants (e.g., untransformed MSI).
    $Projected = Get-WinGetPartialProjectedMetadata -Family $ObsFamily -IsWrapper $ObsIsWrapper -Evidence $ObsEvidence

    # When a registry is supplied, re-verify the observation against the exact same open FileStream.
    if ($null -ne $Registry) {
      if (!$Registry.ByName.ContainsKey($ObsFamily) -or !$Registry.ByName[$ObsFamily].PartialInspection) {
        return (& $Reject 'Unsupported' 'The supplied registry does not support partial inspection for the observed family.')
      }
      if ($ObsIsWrapper -and $Options['ReadMsi'] -isnot [scriptblock]) {
        return (& $Reject 'InvalidOptions' 'Wrapper binding verification requires the aggregate ReadMsi scriptblock in Options.')
      }
      $Stream.Position = 0
      $LocalRead = Invoke-InstallerFamilyOperation -Registry $Registry -Family $ObsFamily -Operation InspectPartial -Stream $Stream -Options $Options
      if ($null -eq $LocalRead.Result -or $LocalRead.Result.Status -cne 'Complete') {
        return (& $Reject 'ObservationDrift' 'Local re-verification of the acquired artifact did not complete.')
      }
      if (!$ObsIsWrapper -and !(Test-WinGetPartialWholeSourceRange -Evidence $LocalRead.Result -FileLength $FileLength)) {
        return (& $Reject 'IncompleteRange' 'Local re-verification range does not cover the complete acquired artifact.')
      }
      $LocalMember = Get-WinGetPartialMemberIdentity -Family $ObsFamily -IsWrapper $ObsIsWrapper -Evidence $LocalRead.Result -Options $Options
      if (!(Test-WinGetPartialMemberIdentityMatch -Observed $ObsMemberIdentity -Expected $LocalMember)) {
        return (& $Reject 'MemberIdentityMismatch' 'Acquired artifact member identity differs from the remote partial observation.')
      }
      if (!(Test-WinGetPartialEvidenceConsistency -Family $ObsFamily -IsWrapper $ObsIsWrapper -RemoteEvidence $ObsEvidence -LocalEvidence $LocalRead.Result)) {
        return (& $Reject 'ObservationDrift' 'Acquired artifact metadata differs from the remote partial observation.')
      }
    }

    $Result.Status = 'Bound'
    $Result.Reason = $null
    $Result.Diagnostic = $null
    $Result.Bound = $true
    $Result.WholeFileVerified = $true
    if ($ObsIsWrapper) {
      # Nested wrapper MSI codes never become outer wrapper identity fields.
      $Result.EvidenceOnly = $true
      $Result.Metadata = [ordered]@{}
      $Result.AvailableFields = [string[]]@()
    } else {
      $Result.EvidenceOnly = $false
      $Result.Metadata = $Projected
      $Result.AvailableFields = [string[]]@($Projected.Keys)
    }
    return $Result
  } catch [Management.Automation.PipelineStoppedException], [OperationCanceledException] { throw }
  catch [IO.InvalidDataException] {
    return (& $Reject 'InvalidObservation' 'Partial observation failed base-database integrity verification.')
  } catch {
    return (& $Reject 'ReadError' 'Artifact binding verification failed; existing fields are retained.')
  } finally {
    if ($Stream) { $Stream.Dispose() }
  }
}

function New-WinGetPartialInstallerService {
  <#
  .SYNOPSIS
    Bind a registry and source factory into the updater's partial service contract.
  .PARAMETER Registry
    Caller-owned family registry, kept alive for the lifetime of the returned service.
  .PARAMETER OpenStream
    Trusted bounded source factory. The service disposes each returned stream after reading.
  .PARAMETER Family
    Explicit wrapper route for this service. Without it, only direct families are routed.
  .PARAMETER Options
    Per-operation family options. The top-level map is copied when the service is created.
  .OUTPUTS
    A read-only command map with InspectPartial and BindArtifact, for Services['WinGet.Update.Partial'].
    InspectPartial accepts Installer and optional Path and returns detached evidence.
    BindArtifact binds a prior remote observation to a complete SHA-256 verified acquired artifact.
  #>
  [CmdletBinding()]
  [OutputType([Collections.ObjectModel.ReadOnlyDictionary[string, object]])]
  param (
    [Parameter(Mandatory)]$Registry,
    [ValidateSet('burn', 'installshield', 'advanced-installer')][string]$Family,
    [scriptblock]$OpenStream,
    [Collections.IDictionary]$Options = @{}
  )
  $SavedOptions = @{}
  foreach ($Key in $Options.get_Keys()) { $SavedOptions[$Key] = $Options[$Key] }
  $Route = @{}
  if ($PSBoundParameters.ContainsKey('Family')) { $Route.Family = $Family }
  $InspectCommand = ${function:Read-WinGetPartialInstallerMetadata}
  $BindCommand = ${function:Resolve-WinGetPartialArtifactBinding}
  $InspectCallback = {
    param([Collections.IDictionary]$Installer, [string]$Path)
    & $InspectCommand -Installer $Installer -Path $Path -Registry $Registry -OpenStream $OpenStream -Options $SavedOptions @Route
  }.GetNewClosure()
  $BindCallback = {
    param(
      $Observation,
      [Collections.IDictionary]$Installer,
      [string]$Path,
      [string]$ExpectedSha256,
      $TransferEvidence,
      $ExpectedMemberIdentity,
      $PreviousBinding
    )
    $BindArgs = @{
      Observation = $Observation
      Installer   = $Installer
      Registry    = $Registry
      Options     = $SavedOptions
    }
    if ($PSBoundParameters.ContainsKey('Path') -and $null -ne $Path) { $BindArgs.Path = $Path }
    if ($PSBoundParameters.ContainsKey('ExpectedSha256') -and $null -ne $ExpectedSha256) { $BindArgs.ExpectedSha256 = $ExpectedSha256 }
    if ($PSBoundParameters.ContainsKey('TransferEvidence') -and $null -ne $TransferEvidence) { $BindArgs.TransferEvidence = $TransferEvidence }
    if ($PSBoundParameters.ContainsKey('ExpectedMemberIdentity') -and $null -ne $ExpectedMemberIdentity) { $BindArgs.ExpectedMemberIdentity = $ExpectedMemberIdentity }
    if ($PSBoundParameters.ContainsKey('PreviousBinding') -and $null -ne $PreviousBinding) { $BindArgs.PreviousBinding = $PreviousBinding }
    & $BindCommand @BindArgs
  }.GetNewClosure()
  $Commands = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $Commands.Add('InspectPartial', $InspectCallback)
  $Commands.Add('BindArtifact', $BindCallback)
  [Collections.ObjectModel.ReadOnlyDictionary[string, object]]::new($Commands)
}

Export-ModuleMember -Function Read-WinGetPartialInstallerMetadata, Resolve-WinGetPartialArtifactBinding, New-WinGetPartialInstallerService
