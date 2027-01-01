# SPDX-License-Identifier: Apache-2.0
# Canonical installer inspection request, slice, result, and dispatch contract.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
Set-StrictMode -Version 3

Import-Module (Join-Path $PSScriptRoot 'InstallerDiagnostics.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'InstallerEvidence.psm1') -Scope Local -ErrorAction Stop

$script:ValidWinGetSwitchNames = @(
  'Silent', 'SilentWithProgress', 'Interactive', 'InstallLocation', 'Log', 'Upgrade', 'Custom', 'Repair'
)

function New-InstallerMemberHop {
  <#
  .SYNOPSIS
    Construct one hop in an ordered nested-artifact MemberPath (e.g. ZIP -> MSIXBundle -> MSIX).
  .PARAMETER Kind
    Container hop kind: ZipNestedEntry, BundlePackage, or EmbeddedPayload.
  .PARAMETER Path
    Member path relative to its immediate parent container.
  .PARAMETER Architecture
    Optional architecture selector for bundle packages (must agree with Path on the same package declaration).
  .PARAMETER Extensions
    Optional extensible metadata dictionary.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [ValidateSet('ZipNestedEntry', 'BundlePackage', 'EmbeddedPayload')]
    [string]$Kind,

    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Path,

    [AllowNull()][AllowEmptyString()]
    [ValidateScript({ [string]::IsNullOrWhiteSpace($_) -or $_ -in @('x86', 'x64', 'arm', 'arm64', 'neutral') })]
    [string]$Architecture,

    [AllowNull()][Collections.IDictionary]$Extensions
  )

  $ExtCopy = [ordered]@{}
  if ($null -ne $Extensions) {
    foreach ($Key in $Extensions.Keys) { $ExtCopy[[string]$Key] = $Extensions[$Key] }
  }

  [pscustomobject][ordered]@{
    PSTypeName   = 'Dumplings.Installer.MemberHop'
    Kind         = $Kind
    Path         = $Path.Replace('\', '/').TrimStart('/')
    Architecture = if ([string]::IsNullOrWhiteSpace($Architecture)) { $null } else { $Architecture.ToLowerInvariant() }
    Extensions   = $ExtCopy
  }
}

function New-InstallerSourceHint {
  <#
  .SYNOPSIS
    Construct transport/naming metadata for the outer artifact when local Path lacks its original filename or Content-Type.
  .PARAMETER Url
    Optional original download URL.
  .PARAMETER FileName
    Optional original filename (for example from Content-Disposition or URL path).
  .PARAMETER ContentType
    Optional HTTP Content-Type header value.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][AllowEmptyString()][string]$Url,
    [AllowNull()][AllowEmptyString()][string]$FileName,
    [AllowNull()][AllowEmptyString()][string]$ContentType
  )

  $CleanUrl = if ([string]::IsNullOrWhiteSpace($Url)) { $null } else { $Url.Trim() }
  $CleanFileName = if ([string]::IsNullOrWhiteSpace($FileName)) { $null } else { [IO.Path]::GetFileName($FileName.Trim()) }
  $CleanContentType = if ([string]::IsNullOrWhiteSpace($ContentType)) { $null } else { $ContentType.Split(';', 2)[0].Trim().ToLowerInvariant() }

  # Precedence: explicit FileName extension -> URL path extension.
  $EffectiveExtension = $null
  if ($CleanFileName) {
    $Ext = [IO.Path]::GetExtension($CleanFileName)
    if (-not [string]::IsNullOrWhiteSpace($Ext)) { $EffectiveExtension = $Ext.ToLowerInvariant() }
  }
  if (-not $EffectiveExtension -and $CleanUrl) {
    $UriPath = if ([uri]::IsWellFormedUriString($CleanUrl, [UriKind]::Absolute)) { ([uri]$CleanUrl).AbsolutePath } else { $CleanUrl }
    $Ext = [IO.Path]::GetExtension($UriPath)
    if (-not [string]::IsNullOrWhiteSpace($Ext)) { $EffectiveExtension = $Ext.ToLowerInvariant() }
  }

  [pscustomobject][ordered]@{
    PSTypeName         = 'Dumplings.Installer.SourceHint'
    Url                = $CleanUrl
    FileName           = $CleanFileName
    ContentType        = $CleanContentType
    EffectiveExtension = $EffectiveExtension
  }
}

function New-InstallerSelectedSlice {
  <#
  .SYNOPSIS
    Describe the actual artifact slice selected by an installer inspection.
  .PARAMETER SelectionSucceeded
    Whether payload/route selection for the requested slice succeeded deterministically.
  .PARAMETER ArtifactPath
    Outer artifact path.
  .PARAMETER Architecture
    Effective architecture selected for this slice.
  .PARAMETER Scope
    Effective scope selected for this slice.
  .PARAMETER Locale
    Effective locale or LCID selected for this slice.
  .PARAMETER MemberPath
    Ordered MemberHop array describing the selected nested member path.
  .PARAMETER Reason
    Optional explanation when SelectionSucceeded is false or selection fell back.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [bool]$SelectionSucceeded = $true,
    [AllowNull()][AllowEmptyString()][string]$ArtifactPath,
    [AllowNull()][AllowEmptyString()][string]$Architecture,
    [AllowNull()][AllowEmptyString()][string]$Scope,
    [AllowNull()][AllowEmptyString()][string]$Locale,
    [AllowNull()][AllowEmptyCollection()][object[]]$MemberPath = @(),
    [AllowNull()][AllowEmptyString()][string]$Reason
  )

  $Hops = [Collections.Generic.List[object]]::new()
  foreach ($Hop in @($MemberPath)) {
    if ($null -eq $Hop) { continue }
    if ($Hop.PSObject.TypeNames -contains 'Dumplings.Installer.MemberHop') {
      $Hops.Add($Hop)
    } elseif ($Hop -is [Collections.IDictionary]) {
      $Hops.Add((New-InstallerMemberHop @Hop))
    }
  }

  [pscustomobject][ordered]@{
    PSTypeName         = 'Dumplings.Installer.SelectedSlice'
    SelectionSucceeded = $SelectionSucceeded
    ArtifactPath       = if ([string]::IsNullOrWhiteSpace($ArtifactPath)) { $null } else { $ArtifactPath }
    Architecture       = if ([string]::IsNullOrWhiteSpace($Architecture)) { $null } else { $Architecture.ToLowerInvariant() }
    Scope              = if ([string]::IsNullOrWhiteSpace($Scope)) { $null } else { $Scope.ToLowerInvariant() }
    Locale             = if ([string]::IsNullOrWhiteSpace($Locale)) { $null } else { $Locale.Trim() }
    MemberPath         = [object[]]@($Hops.ToArray())
    Reason             = if ([string]::IsNullOrWhiteSpace($Reason)) { $null } else { $Reason.Trim() }
  }
}

function New-InstallerInspectionRequest {
  <#
  .SYNOPSIS
    Construct a canonical, extensible installer inspection request.
  .PARAMETER Path
    Local filesystem path to the outer installer artifact.
  .PARAMETER Architecture
    Requested target architecture.
  .PARAMETER Scope
    Requested target installation scope ('user' or 'machine').
  .PARAMETER Locale
    Requested BCP-47 locale tag or decimal LCID (parser input).
  .PARAMETER InstallerSwitches
    WinGet schema-aligned InstallerSwitches dictionary.
  .PARAMETER CommandLine
    Virtual command line passed to command-aware static parsers (separate from InstallerSwitches).
  .PARAMETER InvocationMode
    Optional installation invocation mode ('Silent', 'SilentWithProgress', 'Interactive').
  .PARAMETER MemberPath
    Ordered array of MemberHops addressing nested artifacts (empty for outer file).
  .PARAMETER SourceHint
    Optional transport/naming hint for the outer artifact.
  .PARAMETER ExtractEmbeddedPayloads
    Whether wrapper parsers may extract embedded payloads into temporary storage.
  .PARAMETER DeclaredInstallerType
    Optional caller-declared WinGet installer type.
  .PARAMETER Session
    Optional caller-owned orchestration session cache (never disposed by borrowers, excluded from cache keys).
  .PARAMETER Extensions
    Optional extensible dictionary for family-specific or future options.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Path,

    [AllowNull()][AllowEmptyString()]
    [ValidateScript({ [string]::IsNullOrWhiteSpace($_) -or $_ -in @('x86', 'x64', 'arm', 'arm64', 'neutral') })]
    [string]$Architecture,

    [AllowNull()][AllowEmptyString()]
    [ValidateScript({ [string]::IsNullOrWhiteSpace($_) -or $_ -in @('user', 'machine') })]
    [string]$Scope,

    [AllowNull()][AllowEmptyString()][string]$Locale,

    [AllowNull()][Collections.IDictionary]$InstallerSwitches,

    [AllowNull()][AllowEmptyString()][string]$CommandLine,

    [AllowNull()][AllowEmptyString()]
    [ValidateScript({ [string]::IsNullOrWhiteSpace($_) -or $_ -in @('Silent', 'SilentWithProgress', 'Interactive') })]
    [string]$InvocationMode,

    [AllowNull()][AllowEmptyCollection()][object[]]$MemberPath = @(),

    [AllowNull()]$SourceHint,

    [switch]$ExtractEmbeddedPayloads,

    [AllowNull()][AllowEmptyString()][string]$DeclaredInstallerType,

    [AllowNull()]$Session,

    [AllowNull()][Collections.IDictionary]$Extensions
  )

  $SwitchCopy = [ordered]@{}
  if ($null -ne $InstallerSwitches) {
    foreach ($Key in $InstallerSwitches.Keys) {
      $KeyName = [string]$Key
      if ($KeyName -cnotin $script:ValidWinGetSwitchNames) {
        throw "Unsupported InstallerSwitches key '$KeyName'. Valid WinGet switch keys are: $($script:ValidWinGetSwitchNames -join ', ')."
      }
      if ($null -ne $InstallerSwitches[$Key] -and -not [string]::IsNullOrWhiteSpace([string]$InstallerSwitches[$Key])) {
        $SwitchCopy[$KeyName] = [string]$InstallerSwitches[$Key]
      }
    }
  }

  $Hops = [Collections.Generic.List[object]]::new()
  foreach ($Hop in @($MemberPath)) {
    if ($null -eq $Hop) { continue }
    if ($Hop.PSObject.TypeNames -contains 'Dumplings.Installer.MemberHop') {
      $Hops.Add($Hop)
    } elseif ($Hop -is [Collections.IDictionary]) {
      $Hops.Add((New-InstallerMemberHop @Hop))
    } else {
      throw 'MemberPath entries must be InstallerMemberHop objects or dictionaries.'
    }
  }

  $NormalizedHint = $null
  if ($null -ne $SourceHint) {
    if ($SourceHint.PSObject.TypeNames -contains 'Dumplings.Installer.SourceHint') {
      $NormalizedHint = $SourceHint
    } elseif ($SourceHint -is [Collections.IDictionary]) {
      $NormalizedHint = New-InstallerSourceHint @SourceHint
    } else {
      throw 'SourceHint must be an InstallerSourceHint object or dictionary.'
    }
  }

  $ExtCopy = [ordered]@{}
  if ($null -ne $Extensions) {
    foreach ($Key in $Extensions.Keys) { $ExtCopy[[string]$Key] = $Extensions[$Key] }
  }

  [pscustomobject][ordered]@{
    PSTypeName              = 'Dumplings.Installer.InspectionRequest'
    ContractVersion         = 1
    Path                    = $Path
    Architecture            = if ([string]::IsNullOrWhiteSpace($Architecture)) { $null } else { $Architecture.ToLowerInvariant() }
    Scope                   = if ([string]::IsNullOrWhiteSpace($Scope)) { $null } else { $Scope.ToLowerInvariant() }
    Locale                  = if ([string]::IsNullOrWhiteSpace($Locale)) { $null } else { $Locale.Trim() }
    InstallerSwitches       = $SwitchCopy
    CommandLine             = if ([string]::IsNullOrWhiteSpace($CommandLine)) { $null } else { $CommandLine }
    InvocationMode          = if ([string]::IsNullOrWhiteSpace($InvocationMode)) { $null } else { $InvocationMode }
    MemberPath              = [object[]]@($Hops.ToArray())
    SourceHint              = $NormalizedHint
    ExtractEmbeddedPayloads = $ExtractEmbeddedPayloads.IsPresent
    DeclaredInstallerType   = if ([string]::IsNullOrWhiteSpace($DeclaredInstallerType)) { $null } else { $DeclaredInstallerType.ToLowerInvariant() }
    Session                 = $Session
    Extensions              = $ExtCopy
  }
}

function Get-InstallerInspectionCacheKey {
  <#
  .SYNOPSIS
    Compute a deterministic cache key for an inspection request, excluding Session, loggers, and live handles.
  .PARAMETER Request
    InstallerInspectionRequest object.
  .PARAMETER ArtifactIdentity
    Stable artifact identity (for example SHA-256 or canonical path + size/mtime).
  .PARAMETER Backend
    Parser family or backend identifier.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)]$Request,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$ArtifactIdentity,
    [AllowNull()][AllowEmptyString()][string]$Backend
  )

  $NormalizeKeyValue = $null
  $NormalizeKeyValue = {
    param($Value, [string]$Label, [int]$Depth = 0)
    if ($Depth -gt 8) {
      throw "Cache key value in '$Label' exceeds maximum nesting depth (8)."
    }
    if ($null -eq $Value) { return $null }
    if ($Value -is [string] -or $Value -is [bool] -or $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) {
      return $Value
    }
    if ($Value -is [Collections.IDictionary]) {
      $Ordered = [ordered]@{}
      foreach ($Key in @($Value.Keys | Sort-Object)) {
        $KeyName = [string]$Key
        if ($KeyName -iin @('Session', 'Logger', 'Stream')) { continue }
        $Ordered[$KeyName] = & $NormalizeKeyValue $Value[$Key] "$Label.$KeyName" ($Depth + 1)
      }
      return $Ordered
    }
    if ($Value -is [Collections.IEnumerable]) {
      $List = [Collections.Generic.List[object]]::new()
      foreach ($Item in $Value) { $List.Add((& $NormalizeKeyValue $Item "$Label[]" ($Depth + 1))) }
      return [ordered]@{
        '__kind' = 'array'
        items    = [object[]]$List.ToArray()
      }
    }
    throw "Unsupported non-primitive cache key value in '$Label' of type '$($Value.GetType().FullName)'."
  }

  $SwitchesPayload = [ordered]@{}
  if ($Request.InstallerSwitches -is [Collections.IDictionary]) {
    foreach ($Key in @($Request.InstallerSwitches.Keys | Sort-Object)) {
      $SwitchesPayload[[string]$Key] = [string]$Request.InstallerSwitches[$Key]
    }
  }

  $HopsPayload = @(
    foreach ($Hop in @($Request.MemberPath)) {
      if ($null -eq $Hop) { continue }
      $HopExt = if ($Hop.PSObject.Properties['Extensions'] -and $Hop.Extensions -is [Collections.IDictionary] -and $Hop.Extensions.Count -gt 0) {
        & $NormalizeKeyValue $Hop.Extensions 'MemberPath[].Extensions'
      } else { $null }
      [ordered]@{
        Kind         = [string]$Hop.Kind
        Path         = [string]$Hop.Path
        Architecture = [string]$Hop.Architecture
        Locale       = if ($Hop.PSObject.Properties['Locale']) { [string]$Hop.Locale } else { '' }
        Extensions   = $HopExt
      }
    }
  )

  $HintPayload = if ($null -ne $Request.SourceHint) {
    [ordered]@{
      Url                = [string]$Request.SourceHint.Url
      FileName           = [string]$Request.SourceHint.FileName
      ContentType        = [string]$Request.SourceHint.ContentType
      EffectiveExtension = [string]$Request.SourceHint.EffectiveExtension
    }
  } else { $null }

  $ExtensionsPayload = [ordered]@{}
  if ($Request.Extensions -is [Collections.IDictionary]) {
    foreach ($Key in @($Request.Extensions.Keys | Sort-Object)) {
      $KeyName = [string]$Key
      if ($KeyName -iin @('Session', 'Logger', 'Stream')) { continue }
      $ExtensionsPayload[$KeyName] = & $NormalizeKeyValue $Request.Extensions[$Key] "Extensions.$KeyName"
    }
  }

  $KeyDocument = [ordered]@{
    v        = 1
    artifact = $ArtifactIdentity
    backend  = [string]$Backend
    declared = [string]$Request.DeclaredInstallerType
    arch     = [string]$Request.Architecture
    scope    = [string]$Request.Scope
    locale   = [string]$Request.Locale
    cmd      = [string]$Request.CommandLine
    mode     = [string]$Request.InvocationMode
    extract  = [bool]$Request.ExtractEmbeddedPayloads
    switches = $SwitchesPayload
    hops     = $HopsPayload
    hint     = $HintPayload
    ext      = $ExtensionsPayload
  }
  return (ConvertTo-Json -InputObject $KeyDocument -Depth 24 -Compress)
}

function New-InstallerInspectionResult {
  <#
  .SYNOPSIS
    Construct a canonical, versioned installer inspection result envelope.
  .PARAMETER Family
    Detected installer family name.
  .PARAMETER InstallerType
    Effective WinGet installer type reported by the parser.
  .PARAMETER Confidence
    Family detection confidence ('high', 'medium', or 'low').
  .PARAMETER RequestedSlice
    Optional requested slice metadata.
  .PARAMETER SelectedSlice
    Selected slice metadata (defaults to SelectionSucceeded=$true when omitted).
  .PARAMETER ArpProfile
    Optional canonical ArpProfile (placed under Profiles.Arp).
  .PARAMETER Profiles
    Optional dictionary of additional domain facets (Platform, Behavior, Associations, Dependencies, Package).
  .PARAMETER Diagnostics
    Optional installer diagnostics.
  .PARAMETER UnresolvedFields
    Optional unresolved field names.
  .PARAMETER RawMetadata
    Unmodified parser output object preserved for inspection and debugging.
  .PARAMETER Extensions
    Optional extensible metadata dictionary.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Constructs an in-memory value object with no external side effects.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Family,
    [AllowNull()][AllowEmptyString()][string]$InstallerType,
    [ValidateSet('high', 'medium', 'low')][string]$Confidence = 'high',
    [AllowNull()]$RequestedSlice,
    [AllowNull()]$SelectedSlice,
    [AllowNull()]$ArpProfile,
    [AllowNull()][Collections.IDictionary]$Profiles,
    [AllowNull()][AllowEmptyCollection()][object[]]$Diagnostics = @(),
    [AllowNull()][AllowEmptyCollection()][string[]]$UnresolvedFields = @(),
    [AllowNull()]$RawMetadata,
    [AllowNull()][Collections.IDictionary]$Extensions
  )

  if ($null -ne $ArpProfile -and -not (Test-InstallerArpProfile -InputObject $ArpProfile)) {
    throw 'ArpProfile must satisfy the ContractVersion 1 ArpProfile contract.'
  }

  $ProfileMap = [ordered]@{
    Arp          = $ArpProfile
    Platform     = $null
    Behavior     = $null
    Associations = $null
    Dependencies = $null
    Package      = $null
  }
  if ($null -ne $Profiles) {
    foreach ($Key in $Profiles.Keys) {
      $KeyName = [string]$Key
      if ($KeyName -ceq 'Arp' -and $null -ne $ArpProfile) { continue }
      if ($KeyName -ceq 'Arp' -and $null -ne $Profiles[$Key] -and -not (Test-InstallerArpProfile -InputObject $Profiles[$Key])) {
        throw 'Profiles.Arp must satisfy the ContractVersion 1 ArpProfile contract.'
      }
      $ProfileMap[$KeyName] = $Profiles[$Key]
    }
  }

  $ResolvedSlice = if ($null -ne $SelectedSlice) {
    if ($SelectedSlice.PSObject.TypeNames -contains 'Dumplings.Installer.SelectedSlice') {
      $SelectedSlice
    } elseif ($SelectedSlice -is [Collections.IDictionary]) {
      New-InstallerSelectedSlice @SelectedSlice
    } else {
      throw 'SelectedSlice must be an InstallerSelectedSlice object or dictionary.'
    }
  } else {
    New-InstallerSelectedSlice -SelectionSucceeded $true
  }

  $UnresolvedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $UnresolvedList = [Collections.Generic.List[string]]::new()
  foreach ($Field in @($UnresolvedFields)) {
    $Trimmed = [string]$Field
    if (-not [string]::IsNullOrWhiteSpace($Trimmed) -and $UnresolvedSet.Add($Trimmed.Trim())) {
      $UnresolvedList.Add($Trimmed.Trim())
    }
  }

  $ExtCopy = [ordered]@{}
  if ($null -ne $Extensions) {
    foreach ($Key in $Extensions.Keys) { $ExtCopy[[string]$Key] = $Extensions[$Key] }
  }

  [pscustomobject][ordered]@{
    PSTypeName       = 'Dumplings.Installer.InspectionResult'
    ContractVersion  = 1
    Family           = $Family.Trim()
    InstallerType    = if ([string]::IsNullOrWhiteSpace($InstallerType)) { $null } else { $InstallerType.Trim().ToLowerInvariant() }
    Confidence       = $Confidence.ToLowerInvariant()
    RequestedSlice   = $RequestedSlice
    SelectedSlice    = $ResolvedSlice
    Profiles         = $ProfileMap
    Diagnostics      = @(Merge-InstallerDiagnostics -Diagnostic @($Diagnostics | Where-Object { $null -ne $_ }))
    UnresolvedFields = [string[]]@($UnresolvedList.ToArray())
    RawMetadata      = $RawMetadata
    Extensions       = $ExtCopy
  }
}

function Test-InstallerInspectionResult {
  <#
  .SYNOPSIS
    Validate whether an object satisfies the ContractVersion 1 InstallerInspectionResult contract.
  .PARAMETER InputObject
    Object to validate.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([AllowNull()]$InputObject)

  if ($null -eq $InputObject) { return $false }
  $Props = $InputObject.PSObject.Properties
  if (-not $Props['ContractVersion'] -or $Props['ContractVersion'].Value -ne 1) { return $false }
  if (-not $Props['Family'] -or [string]::IsNullOrWhiteSpace([string]$Props['Family'].Value)) { return $false }
  if (-not $Props['Confidence'] -or [string]$Props['Confidence'].Value -cnotin @('high', 'medium', 'low')) { return $false }
  if (-not $Props['SelectedSlice'] -or $null -eq $Props['SelectedSlice'].Value) { return $false }
  $Slice = $Props['SelectedSlice'].Value
  $SliceOkVal = if ($Slice -is [Collections.IDictionary]) {
    if ($Slice.Contains('SelectionSucceeded')) { $Slice['SelectionSucceeded'] } else { $null }
  } else {
    $SliceSucceededProp = $Slice.PSObject.Properties['SelectionSucceeded']
    if ($null -ne $SliceSucceededProp) { $SliceSucceededProp.Value } else { $null }
  }
  if ($SliceOkVal -isnot [bool]) { return $false }
  if (-not $Props['Profiles'] -or $Props['Profiles'].Value -isnot [Collections.IDictionary]) { return $false }
  $Profiles = $Props['Profiles'].Value
  if ($Profiles.Contains('Arp') -and $null -ne $Profiles['Arp'] -and -not (Test-InstallerArpProfile -InputObject $Profiles['Arp'])) {
    return $false
  }
  return $true
}

function Invoke-InstallerInspection {
  <#
  .SYNOPSIS
    Versioned facade over Invoke-InstallerFamilyOperation (Operations.Inspect) accepting an InstallerInspectionRequest.
  .PARAMETER Request
    InstallerInspectionRequest object.
  .PARAMETER Family
    Optional family ID or alias.
  .PARAMETER Registry
    Optional explicit family registry; defaults to the active preset registry.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]$Request,
    [AllowNull()][AllowEmptyString()][string]$Family,
    [AllowNull()]$Registry
  )

  if ($null -eq $Request -or -not ($Request.PSObject.TypeNames -contains 'Dumplings.Installer.InspectionRequest')) {
    throw 'Expected an InstallerInspectionRequest constructed by New-InstallerInspectionRequest.'
  }

  $Options = @{ __DumplingsInspectionContract = $true }
  if (-not [string]::IsNullOrWhiteSpace([string]$Request.Architecture)) { $Options['Architecture'] = $Request.Architecture }
  if (-not [string]::IsNullOrWhiteSpace([string]$Request.Scope)) { $Options['Scope'] = $Request.Scope }
  if (-not [string]::IsNullOrWhiteSpace([string]$Request.Locale)) { $Options['Locale'] = $Request.Locale }
  if (-not [string]::IsNullOrWhiteSpace([string]$Request.CommandLine)) { $Options['CommandLine'] = $Request.CommandLine }
  if (-not [string]::IsNullOrWhiteSpace([string]$Request.InvocationMode)) { $Options['InvocationMode'] = $Request.InvocationMode }
  if ($Request.InstallerSwitches -is [Collections.IDictionary] -and $Request.InstallerSwitches.Count -gt 0) {
    $Options['InstallerSwitches'] = $Request.InstallerSwitches
  }
  if ($Request.ExtractEmbeddedPayloads) { $Options['ExtractEmbeddedPayloads'] = $true }
  if ($null -ne $Request.Session) { $Options['Session'] = $Request.Session }
  if ($null -ne $Request.SourceHint) {
    $Options['SourceHint'] = $Request.SourceHint
    $HintExt = if ($Request.SourceHint.PSObject.Properties['EffectiveExtension']) { [string]$Request.SourceHint.EffectiveExtension } else { '' }
    $HintExt = $HintExt.TrimStart('.').ToLowerInvariant()
    $HintContentType = [string]$Request.SourceHint.ContentType
    $DerivedHintType = switch ($HintExt) {
      { $_ -cin @('msix', 'msixbundle') } { 'msix'; break }
      { $_ -cin @('appx', 'appxbundle') } { 'appx'; break }
      default {
        if ($HintContentType -match '(?i)msix') { 'msix' }
        elseif ($HintContentType -match '(?i)appx') { 'appx' }
        else { $null }
      }
    }
    if ($DerivedHintType -and -not $Options.ContainsKey('InstallerTypeHint')) {
      $Options['InstallerTypeHint'] = $DerivedHintType
    }
  }
  if (@($Request.MemberPath).Count -gt 0) {
    $Options['MemberPath'] = @($Request.MemberPath)
  }
  if ($Request.Extensions) {
    foreach ($Key in $Request.Extensions.Keys) {
      if (-not $Options.ContainsKey($Key)) { $Options[$Key] = $Request.Extensions[$Key] }
    }
  }

  $RequestedHops = @($Request.MemberPath)
  if ($RequestedHops.Count -gt 0) {
    $FamilyLabel = if (-not [string]::IsNullOrWhiteSpace($Family)) { $Family } elseif (-not [string]::IsNullOrWhiteSpace([string]$Request.DeclaredInstallerType)) { [string]$Request.DeclaredInstallerType } else { 'InstallerInspection' }
    $FailedSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -MemberPath $RequestedHops -Architecture $Request.Architecture -Scope $Request.Scope -Locale $Request.Locale -Reason "Nested MemberPath selection ($($RequestedHops.Count) hop(s)) is not supported by direct single-family dispatch for '$FamilyLabel'."
    return New-InstallerInspectionResult -Family $FamilyLabel -InstallerType $Request.DeclaredInstallerType -Confidence 'low' -RequestedSlice $Request -SelectedSlice $FailedSlice
  }

  $InvokeArgs = @{
    Path      = $Request.Path
    Operation = 'Inspect'
    Options   = $Options
  }
  if (-not [string]::IsNullOrWhiteSpace($Family)) { $InvokeArgs['Family'] = $Family }
  if ($null -ne $Registry) { $InvokeArgs['Registry'] = $Registry }
  $Dispatch = Invoke-InstallerFamilyOperation @InvokeArgs

  $ResolvedFamily = if ($null -ne $Dispatch -and $Dispatch.PSObject.Properties['Family'] -and -not [string]::IsNullOrWhiteSpace([string]$Dispatch.Family)) {
    [string]$Dispatch.Family
  } elseif (-not [string]::IsNullOrWhiteSpace($Family)) {
    $Family
  } else {
    'Unknown'
  }

  $DispatchDiagKind = if ($null -ne $Dispatch -and $Dispatch.PSObject.Properties['DiagnosticKind'] -and -not [string]::IsNullOrWhiteSpace([string]$Dispatch.DiagnosticKind)) {
    [string]$Dispatch.DiagnosticKind
  } else { $null }

  if ($null -eq $Dispatch -or ($Dispatch.PSObject.Properties['Applicability'] -and [string]$Dispatch.Applicability -cne 'match') -or $null -ne $DispatchDiagKind -or $null -eq $Dispatch.Result) {
    $Reason = if ($null -ne $Dispatch -and $Dispatch.PSObject.Properties['DiagnosticMessage'] -and -not [string]::IsNullOrWhiteSpace([string]$Dispatch.DiagnosticMessage)) {
      [string]$Dispatch.DiagnosticMessage
    } elseif ($null -ne $DispatchDiagKind) {
      "Family '$ResolvedFamily' returned diagnostic kind '$DispatchDiagKind'."
    } else {
      "Family '$ResolvedFamily' did not match the artifact."
    }
    $Slice = New-InstallerSelectedSlice -SelectionSucceeded $false -Architecture $Request.Architecture -Scope $Request.Scope -Locale $Request.Locale -Reason $Reason
    return New-InstallerInspectionResult -Family $ResolvedFamily -InstallerType $Request.DeclaredInstallerType -Confidence 'low' -RequestedSlice $Request -SelectedSlice $Slice -RawMetadata ($null -ne $Dispatch ? $Dispatch.Result : $null)
  }

  $ReadOpt = {
    param($Obj, [string]$PropName)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [Collections.IDictionary]) {
      if ($Obj.Contains($PropName)) { return $Obj[$PropName] }
      return $null
    }
    $Prop = $Obj.PSObject.Properties[$PropName]
    if ($null -ne $Prop) { return $Prop.Value }
    return $null
  }

  $HasMember = {
    param($Obj, [string]$PropName)
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [Collections.IDictionary]) { return $Obj.Contains($PropName) }
    return ($null -ne $Obj.PSObject.Properties[$PropName])
  }

  $LooksLikeEnv = ($Dispatch.Result.PSObject.TypeNames -contains 'Dumplings.Installer.InspectionResult') -or
    (& $HasMember $Dispatch.Result 'SelectedSlice') -or
    (& $HasMember $Dispatch.Result 'Profiles')
  if (Test-InstallerInspectionResult -InputObject $Dispatch.Result) {
    $EnvResult = $Dispatch.Result
    $SliceArch = [string](& $ReadOpt $EnvResult.SelectedSlice 'Architecture')
    $SliceSucceededVal = [bool](& $ReadOpt $EnvResult.SelectedSlice 'SelectionSucceeded')
    if (-not [string]::IsNullOrWhiteSpace([string]$Request.Architecture) -and
      $SliceSucceededVal -eq $true -and
      -not [string]::IsNullOrWhiteSpace($SliceArch) -and
      $SliceArch -ine [string]$Request.Architecture) {
      $SliceScope = [string](& $ReadOpt $EnvResult.SelectedSlice 'Scope')
      $SliceLocale = [string](& $ReadOpt $EnvResult.SelectedSlice 'Locale')
      $MismatchSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -Architecture $SliceArch -Scope $SliceScope -Locale $SliceLocale -Reason "Requested architecture '$($Request.Architecture)' does not match selected slice architecture '$SliceArch'."
      $EnvType = [string](& $ReadOpt $EnvResult 'InstallerType')
      $EnvDiags = & $ReadOpt $EnvResult 'Diagnostics'
      $EnvUnres = & $ReadOpt $EnvResult 'UnresolvedFields'
      $EnvRaw = & $ReadOpt $EnvResult 'RawMetadata'
      $EnvExt = & $ReadOpt $EnvResult 'Extensions'
      return New-InstallerInspectionResult -Family $EnvResult.Family -InstallerType $EnvType -Confidence $EnvResult.Confidence -RequestedSlice $Request -SelectedSlice $MismatchSlice -Profiles $EnvResult.Profiles -Diagnostics @($EnvDiags) -UnresolvedFields ([string[]]@($EnvUnres)) -RawMetadata $EnvRaw -Extensions ($EnvExt -is [Collections.IDictionary] ? $EnvExt : $null)
    }
    return $EnvResult
  } elseif ($LooksLikeEnv) {
    $MalformedSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -Architecture $Request.Architecture -Scope $Request.Scope -Locale $Request.Locale -Reason "Family '$ResolvedFamily' returned a malformed InstallerInspectionResult envelope."
    return New-InstallerInspectionResult -Family $ResolvedFamily -InstallerType $Request.DeclaredInstallerType -Confidence 'low' -RequestedSlice $Request -SelectedSlice $MalformedSlice -RawMetadata $Dispatch.Result
  }

  $Raw = $Dispatch.Result
  $RawArp = if ($Raw.PSObject.Properties['ArpProfile'] -and (Test-InstallerArpProfile -InputObject $Raw.ArpProfile)) { $Raw.ArpProfile } else { $null }
  $RawType = if ($Raw.PSObject.Properties['InstallerType'] -and -not [string]::IsNullOrWhiteSpace([string]$Raw.InstallerType)) { [string]$Raw.InstallerType } else { [string]$Request.DeclaredInstallerType }
  $RawDiags = if ($Raw.PSObject.Properties['Diagnostics']) { @($Raw.Diagnostics) } else { @() }
  $RawUnresolved = if ($Raw.PSObject.Properties['UnresolvedFields']) { [string[]]@($Raw.UnresolvedFields) } else { @() }

  # Verify requested architecture against parsed artifact architecture evidence independently:
  # 1) Explicit UnsupportedArchitectures always rejects.
  # 2) Explicit SupportedArchitectures / Architectures lists are checked independently (never overridden by a scalar recommendation).
  # 3) Scalar PackageArchitecture / Architecture / RecommendedWinGetArchitecture is checked when present.
  $ExplicitSupportedArchs = [Collections.Generic.List[string]]::new()
  foreach ($ListPropName in @('SupportedArchitectures', 'Architectures')) {
    if ($Raw.PSObject.Properties[$ListPropName] -and $null -ne $Raw.$ListPropName) {
      foreach ($ArchItem in @($Raw.$ListPropName)) {
        $Val = ([string]$ArchItem).Trim().ToLowerInvariant()
        if ($Val -cin @('x86', 'x64', 'arm', 'arm64', 'neutral') -and -not $ExplicitSupportedArchs.Contains($Val)) { $ExplicitSupportedArchs.Add($Val) }
      }
    }
  }
  $ScalarArchs = [Collections.Generic.List[string]]::new()
  foreach ($ArchPropName in @('PackageArchitecture', 'Architecture', 'RecommendedWinGetArchitecture')) {
    if ($Raw.PSObject.Properties[$ArchPropName] -and -not [string]::IsNullOrWhiteSpace([string]$Raw.$ArchPropName)) {
      $Val = ([string]$Raw.$ArchPropName).Trim().ToLowerInvariant()
      if ($Val -cin @('x86', 'x64', 'arm', 'arm64', 'neutral') -and -not $ScalarArchs.Contains($Val)) { $ScalarArchs.Add($Val) }
    }
  }
  $ExplicitUnsupportedArchs = [Collections.Generic.List[string]]::new()
  if ($Raw.PSObject.Properties['UnsupportedArchitectures'] -and $null -ne $Raw.UnsupportedArchitectures) {
    foreach ($ArchItem in @($Raw.UnsupportedArchitectures)) {
      $Val = ([string]$ArchItem).Trim().ToLowerInvariant()
      if ($Val -cin @('x86', 'x64', 'arm', 'arm64', 'neutral') -and -not $ExplicitUnsupportedArchs.Contains($Val)) { $ExplicitUnsupportedArchs.Add($Val) }
    }
  }
  if (-not [string]::IsNullOrWhiteSpace([string]$Request.Architecture)) {
    if ($ExplicitUnsupportedArchs -icontains [string]$Request.Architecture) {
      $UnsupSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -Architecture ($ExplicitSupportedArchs.Count -eq 1 ? $ExplicitSupportedArchs[0] : ($ScalarArchs.Count -eq 1 ? $ScalarArchs[0] : $null)) -Scope $Request.Scope -Locale $Request.Locale -Reason "Requested architecture '$($Request.Architecture)' is explicitly listed in UnsupportedArchitectures ($($ExplicitUnsupportedArchs -join ', '))."
      return New-InstallerInspectionResult -Family $ResolvedFamily -InstallerType $RawType -Confidence 'high' -RequestedSlice $Request -SelectedSlice $UnsupSlice -ArpProfile $RawArp -Diagnostics $RawDiags -UnresolvedFields $RawUnresolved -RawMetadata $Raw
    }
    if ($ExplicitSupportedArchs.Count -gt 0 -and -not ($ExplicitSupportedArchs -icontains [string]$Request.Architecture)) {
      $MismatchSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -Architecture ($ExplicitSupportedArchs.Count -eq 1 ? $ExplicitSupportedArchs[0] : $null) -Scope $Request.Scope -Locale $Request.Locale -Reason "Requested architecture '$($Request.Architecture)' is not in parsed supported architectures ($($ExplicitSupportedArchs -join ', '))."
      return New-InstallerInspectionResult -Family $ResolvedFamily -InstallerType $RawType -Confidence 'high' -RequestedSlice $Request -SelectedSlice $MismatchSlice -ArpProfile $RawArp -Diagnostics $RawDiags -UnresolvedFields $RawUnresolved -RawMetadata $Raw
    }
    if ($ExplicitSupportedArchs.Count -eq 0 -and $ScalarArchs.Count -gt 0 -and -not ($ScalarArchs -icontains [string]$Request.Architecture)) {
      $MismatchSlice = New-InstallerSelectedSlice -SelectionSucceeded $false -Architecture ($ScalarArchs.Count -eq 1 ? $ScalarArchs[0] : $null) -Scope $Request.Scope -Locale $Request.Locale -Reason "Requested architecture '$($Request.Architecture)' does not match parsed artifact architecture ($($ScalarArchs -join ', '))."
      return New-InstallerInspectionResult -Family $ResolvedFamily -InstallerType $RawType -Confidence 'high' -RequestedSlice $Request -SelectedSlice $MismatchSlice -ArpProfile $RawArp -Diagnostics $RawDiags -UnresolvedFields $RawUnresolved -RawMetadata $Raw
    }
  }

  $ResolvedSliceArch = if (-not [string]::IsNullOrWhiteSpace([string]$Request.Architecture)) {
    [string]$Request.Architecture
  } elseif ($ExplicitSupportedArchs.Count -eq 1) {
    $ExplicitSupportedArchs[0]
  } elseif ($ScalarArchs.Count -eq 1) {
    $ScalarArchs[0]
  } else { $null }
  $Selected = New-InstallerSelectedSlice -SelectionSucceeded $true -Architecture $ResolvedSliceArch -Scope $Request.Scope -Locale $Request.Locale
  return New-InstallerInspectionResult -Family $ResolvedFamily -InstallerType $RawType -Confidence 'high' -RequestedSlice $Request -SelectedSlice $Selected -ArpProfile $RawArp -Diagnostics $RawDiags -UnresolvedFields $RawUnresolved -RawMetadata $Raw
}

Export-ModuleMember -Function New-InstallerMemberHop, New-InstallerSourceHint, New-InstallerSelectedSlice, New-InstallerInspectionRequest, Get-InstallerInspectionCacheKey, New-InstallerInspectionResult, Test-InstallerInspectionResult, Invoke-InstallerInspection
