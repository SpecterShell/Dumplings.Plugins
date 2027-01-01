# SPDX-License-Identifier: Apache-2.0
# Family-agnostic WinGet ARP evidence extraction and two-stage projection pipeline.

if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
Set-StrictMode -Version 3

$script:ExcludedArpInstallerTypes = @(
  'msix', 'appx', 'appxbundle', 'msixbundle', 'pwa', 'msstore', 'portable', 'font'
)

function Get-WinGetArpInstallerTypeFamily {
  <#
  .SYNOPSIS
    Normalize a WinGet installer type into its ARP technology family so same-family aliases (such as msi/wix) do not trigger false cross-family overrides.
  .PARAMETER InstallerType
    Raw WinGet installer type.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([AllowNull()][AllowEmptyString()][string]$InstallerType)

  if ([string]::IsNullOrWhiteSpace($InstallerType)) { return '' }
  switch ($InstallerType.Trim().ToLowerInvariant()) {
    { $_ -cin @('msi', 'wix') } { return 'msi' }
    { $_ -cin @('appx', 'msix', 'appxbundle', 'msixbundle') } { return 'msix' }
    { $_ -cin @('pwa', 'msstore') } { return 'pwa' }
    default { return $_ }
  }
}

function Test-WinGetArpExcludedInstallerType {
  <#
  .SYNOPSIS
    Determine whether an effective WinGet installer type is excluded from ARP projection.
  .PARAMETER InstallerType
    Raw effective WinGet installer type (checked before Get-WinGetManifestEffectiveInstallerType converts pwa to internal msstore).
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ([AllowNull()][AllowEmptyString()][string]$InstallerType)

  if ([string]::IsNullOrWhiteSpace($InstallerType)) { return $false }
  return $InstallerType.Trim().ToLowerInvariant() -cin $script:ExcludedArpInstallerTypes
}

function Get-WinGetLocalizationIdentitySet {
  <#
  .SYNOPSIS
    Compute normalized PackageName and Publisher lookup sets from finalized manifest localizations.
  .PARAMETER DefaultLocalization
    Default locale dictionary.
  .PARAMETER Localizations
    Additional locale dictionaries.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][Collections.IDictionary]$DefaultLocalization,
    [AllowNull()][Collections.IDictionary[]]$Localizations = @()
  )

  $NormalizedNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $NormalizedPublishers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $Normalizer = Get-Command -Name ConvertTo-WinGetNormalizedNameAndPublisher -CommandType Function -ErrorAction Ignore
  if (-not $Normalizer) {
    return [pscustomobject]@{
      NormalizedNames      = $NormalizedNames
      NormalizedPublishers = $NormalizedPublishers
      HasLocalizations     = $false
    }
  }

  $AllLocalizations = [Collections.Generic.List[Collections.IDictionary]]::new()
  if ($null -ne $DefaultLocalization) { $AllLocalizations.Add($DefaultLocalization) }
  foreach ($Localization in @($Localizations)) {
    if ($Localization -is [Collections.IDictionary]) { $AllLocalizations.Add($Localization) }
  }

  foreach ($Localization in $AllLocalizations) {
    if ($Localization.Contains('PackageName') -and -not [string]::IsNullOrWhiteSpace([string]$Localization['PackageName'])) {
      $NormalizedName = (ConvertTo-WinGetNormalizedNameAndPublisher -Name ([string]$Localization['PackageName']) -Publisher '').NormalizedName
      if (-not [string]::IsNullOrWhiteSpace($NormalizedName)) { $null = $NormalizedNames.Add($NormalizedName) }
    }
    if ($Localization.Contains('Publisher') -and -not [string]::IsNullOrWhiteSpace([string]$Localization['Publisher'])) {
      $NormalizedPublisher = (ConvertTo-WinGetNormalizedNameAndPublisher -Name 'Dumplings Package' -Publisher ([string]$Localization['Publisher'])).NormalizedPublisher
      if (-not [string]::IsNullOrWhiteSpace($NormalizedPublisher)) { $null = $NormalizedPublishers.Add($NormalizedPublisher) }
    }
  }

  [pscustomobject]@{
    NormalizedNames      = $NormalizedNames
    NormalizedPublishers = $NormalizedPublishers
    HasLocalizations     = ($NormalizedNames.Count -gt 0 -or $NormalizedPublishers.Count -gt 0)
  }
}

function Compare-WinGetArpDisplayVersion {
  <#
  .SYNOPSIS
    Compare a resolved ARP DisplayVersion against a manifest PackageVersion using WinGetVersion normalization.
  .PARAMETER DisplayVersion
    Resolved ARP DisplayVersion string.
  .PARAMETER PackageVersion
    Manifest PackageVersion string.
  .PARAMETER DisplayVersionSource
    Provenance of DisplayVersion ('Arp', 'PropertyTable', 'PEFallback', 'PackageMetadata', 'Unknown').
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][AllowEmptyString()][string]$DisplayVersion,
    [AllowNull()][AllowEmptyString()][string]$PackageVersion,
    [AllowNull()][AllowEmptyString()][string]$DisplayVersionSource = 'Arp'
  )

  if ([string]::IsNullOrWhiteSpace($DisplayVersion) -or [string]::IsNullOrWhiteSpace($PackageVersion)) {
    return [pscustomobject]@{ Status = 'Unavailable'; Equal = $null; DisplayVersion = $DisplayVersion; PackageVersion = $PackageVersion }
  }
  if ($DisplayVersionSource -ceq 'PEFallback') {
    return [pscustomobject]@{ Status = 'FallbackSource'; Equal = $null; DisplayVersion = $DisplayVersion; PackageVersion = $PackageVersion }
  }

  $ParsedDisplay = $null
  $ParsedPackage = $null
  if (-not [Dumplings.Versioning.WinGetVersion]::TryParse($DisplayVersion.Trim(), [ref]$ParsedDisplay) -or
    -not [Dumplings.Versioning.WinGetVersion]::TryParse($PackageVersion.Trim(), [ref]$ParsedPackage)) {
    return [pscustomobject]@{ Status = 'NonConcrete'; Equal = $null; DisplayVersion = $DisplayVersion; PackageVersion = $PackageVersion }
  }

  if ($ParsedDisplay.IsLatest -or $ParsedDisplay.IsUnknown -or $ParsedDisplay.IsApproximate -or
    $ParsedPackage.IsLatest -or $ParsedPackage.IsUnknown -or $ParsedPackage.IsApproximate) {
    return [pscustomobject]@{ Status = 'NonConcrete'; Equal = $null; DisplayVersion = $DisplayVersion; PackageVersion = $PackageVersion }
  }

  $IsEqual = ($ParsedDisplay.CompareTo($ParsedPackage) -eq 0)
  return [pscustomobject]@{
    Status         = 'Compared'
    Equal          = $IsEqual
    DisplayVersion = $DisplayVersion.Trim()
    PackageVersion = $PackageVersion.Trim()
  }
}

function Get-WinGetArpProfileFromInspection {
  <#
  .SYNOPSIS
    Extract the canonical ContractVersion 1 ArpProfile and merged UnresolvedFields from ordered parser inspection outputs.
  .DESCRIPTION
    Enforces the clean cutover contract without guessing flat legacy parser properties.
    Returns Status = 'Valid', 'SelectionFailed', or 'MissingContract'.
  .PARAMETER InputObject
    One or more parser outputs or InstallerInspectionResult objects in priority order.
  .PARAMETER ParserName
    Optional parser name used for contract diagnostics.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$InputObject,
    [AllowNull()][AllowEmptyString()][string]$ParserName = 'InstallerParser'
  )

  $ReadOptionalProperty = {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [Collections.IDictionary]) {
      if ($Object.Contains($Name)) { return $Object[$Name] }
      return $null
    }
    $Prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $Prop) { return $Prop.Value }
    return $null
  }

  $Diagnostics = [Collections.Generic.List[object]]::new()
  $SelectedProfile = $null
  $SelectedIndex = -1
  $SelectionFailedReason = $null
  $ObservedConfidence = 'high'

  $HasOptionalMember = {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [Collections.IDictionary]) { return $Object.Contains($Name) }
    return ($null -ne $Object.PSObject.Properties[$Name])
  }

  # First pass: inspect all envelopes for malformed contracts, outer SelectedSlice failures, or
  # low/medium confidence before choosing any child/nested ArpProfile.
  for ($Index = 0; $Index -lt $InputObject.Count; $Index++) {
    $Item = $InputObject[$Index]
    if ($null -eq $Item) { continue }
    $LooksLikeEnvelope = ($Item.PSObject.TypeNames -contains 'Dumplings.Installer.InspectionResult') -or
      (& $HasOptionalMember $Item 'SelectedSlice') -or
      (& $HasOptionalMember $Item 'Profiles')
    if (Test-InstallerInspectionResult -InputObject $Item) {
      $SliceOk = & $ReadOptionalProperty $Item.SelectedSlice 'SelectionSucceeded'
      if ($null -ne $Item.SelectedSlice -and ($SliceOk -isnot [bool] -or -not $SliceOk)) {
        $SliceReason = [string](& $ReadOptionalProperty $Item.SelectedSlice 'Reason')
        $SelectionFailedReason = if (-not [string]::IsNullOrWhiteSpace($SliceReason)) { $SliceReason } else { 'Selected installer slice could not be resolved.' }
        break
      }
      if ([string]$Item.Confidence -cne 'high') {
        $ObservedConfidence = [string]$Item.Confidence
      }
    } elseif ($LooksLikeEnvelope) {
      $SelectionFailedReason = 'Malformed InstallerInspectionResult envelope (invalid SelectedSlice or contract fields).'
      break
    }
  }

  if ($null -eq $SelectionFailedReason) {
    for ($Index = 0; $Index -lt $InputObject.Count; $Index++) {
      $Item = $InputObject[$Index]
      if ($null -eq $Item) { continue }

      if (Test-InstallerInspectionResult -InputObject $Item) {
        if ($Item.Profiles.Contains('Arp') -and $null -ne $Item.Profiles['Arp']) {
          $SelectedProfile = $Item.Profiles['Arp']
          $SelectedIndex = $Index
          break
        }
        continue
      }

      if (Test-InstallerArpProfile -InputObject $Item) {
        $SelectedProfile = $Item
        $SelectedIndex = $Index
        break
      }

      $ArpProp = & $ReadOptionalProperty $Item 'ArpProfile'
      if ($null -ne $ArpProp -and (Test-InstallerArpProfile -InputObject $ArpProp)) {
        $SelectedProfile = $ArpProp
        $SelectedIndex = $Index
        break
      }
    }
  }

  # Merge UnresolvedFields with source-index provenance.
  $MergedUnresolved = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $ArpOwnedProperties = @('ProductCode', 'UpgradeCode', 'DisplayName', 'DisplayVersion', 'Publisher', 'AppsAndFeaturesInstallerType')
  $ProfileResolvedFields = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($null -ne $SelectedProfile) {
    foreach ($Field in @(& $ReadOptionalProperty $SelectedProfile 'UnresolvedFields')) {
      if (-not [string]::IsNullOrWhiteSpace([string]$Field)) { $null = $MergedUnresolved.Add([string]$Field) }
    }
    if ($SelectedProfile.State -ceq 'Present' -and $SelectedProfile.OwnerKind -ceq 'Product') {
      foreach ($Entry in @($SelectedProfile.Entries)) {
        if ($null -eq $Entry) { continue }
        if (-not [string]::IsNullOrWhiteSpace([string](& $ReadOptionalProperty $Entry 'ProductCode')) -and -not $MergedUnresolved.Contains('ProductCode')) { $null = $ProfileResolvedFields.Add('ProductCode') }
        if (-not [string]::IsNullOrWhiteSpace([string](& $ReadOptionalProperty $Entry 'UpgradeCode')) -and -not $MergedUnresolved.Contains('UpgradeCode')) { $null = $ProfileResolvedFields.Add('UpgradeCode') }
        if (-not [string]::IsNullOrWhiteSpace([string](& $ReadOptionalProperty $Entry 'DisplayName')) -and -not $MergedUnresolved.Contains('DisplayName')) { $null = $ProfileResolvedFields.Add('DisplayName') }
        if (-not [string]::IsNullOrWhiteSpace([string](& $ReadOptionalProperty $Entry 'DisplayVersion')) -and -not $MergedUnresolved.Contains('DisplayVersion')) { $null = $ProfileResolvedFields.Add('DisplayVersion') }
        if (-not [string]::IsNullOrWhiteSpace([string](& $ReadOptionalProperty $Entry 'Publisher')) -and -not $MergedUnresolved.Contains('Publisher')) { $null = $ProfileResolvedFields.Add('Publisher') }
        if (-not [string]::IsNullOrWhiteSpace([string](& $ReadOptionalProperty $Entry 'InstallerType')) -and -not $MergedUnresolved.Contains('AppsAndFeaturesInstallerType')) { $null = $ProfileResolvedFields.Add('AppsAndFeaturesInstallerType') }
      }
    }
  }

  for ($Index = 0; $Index -lt $InputObject.Count; $Index++) {
    $Item = $InputObject[$Index]
    if ($null -eq $Item) { continue }
    $RawUnresolved = if ($Item -is [Collections.IDictionary]) {
      if ($Item.Contains('UnresolvedFields')) { $Item['UnresolvedFields'] } else { $null }
    } else {
      $Prop = $Item.PSObject.Properties['UnresolvedFields']
      if ($null -ne $Prop) { $Prop.Value } else { $null }
    }
    foreach ($Field in @($RawUnresolved)) {
      $FieldText = [string]$Field
      if ([string]::IsNullOrWhiteSpace($FieldText)) { continue }
      $IsSameOrLowerThanSelected = ($SelectedIndex -ge 0 -and $Index -ge $SelectedIndex)
      if ($IsSameOrLowerThanSelected -and $null -ne $SelectedProfile) {
        if ($Index -eq $SelectedIndex) {
          # The selected object's ArpProfile.UnresolvedFields is authoritative for ARP fields
          # (e.g. a MultiVariant ArpProfile resolves all variant ProductCodes even if the raw
          # scalar ProductCode property is marked unresolved).
          $SelectedProfileUnresolved = @(& $ReadOptionalProperty $SelectedProfile 'UnresolvedFields')
          if ($SelectedProfile.IdentityMode -ceq 'MultiVariant' -and
            $FieldText -iin @('ProductCode', 'AppsAndFeaturesEntries.ProductCode') -and
            -not ($SelectedProfileUnresolved -icontains $FieldText) -and
            -not ($SelectedProfileUnresolved -icontains 'ProductCode')) {
            continue
          }
        } else {
          if ($FieldText -ieq 'AppsAndFeaturesEntries') {
            if ($ProfileResolvedFields.Count -gt 0) {
              foreach ($ArpProp in $ArpOwnedProperties) {
                if (-not $ProfileResolvedFields.Contains($ArpProp)) { $null = $MergedUnresolved.Add($ArpProp) }
              }
              continue
            }
          } else {
            $Leaf = if ($FieldText.StartsWith('AppsAndFeaturesEntries.', [StringComparison]::OrdinalIgnoreCase)) {
              $Sub = $FieldText.Substring('AppsAndFeaturesEntries.'.Length)
              if ($Sub -ieq 'InstallerType') { 'AppsAndFeaturesInstallerType' } else { $Sub }
            } else {
              $FieldText
            }
            if ($ProfileResolvedFields.Contains($Leaf)) { continue }
          }
        }
      }
      $null = $MergedUnresolved.Add($FieldText)
    }
  }

  if ($null -ne $SelectionFailedReason) {
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.SliceSelectionFailed' -Source $ParserName -Message "Selected installer slice failed: $SelectionFailedReason Existing ARP fields are preserved." -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
    return [pscustomobject]@{
      Status           = 'SelectionFailed'
      Profile          = $null
      UnresolvedFields = [string[]]@($MergedUnresolved)
      Diagnostics      = $Diagnostics.ToArray()
    }
  }

  if ($null -eq $SelectedProfile) {
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.ContractMissing' -Source $ParserName -Message "$ParserName did not return a valid ContractVersion 1 ArpProfile; existing ARP fields are preserved." -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
    return [pscustomobject]@{
      Status           = 'MissingContract'
      Profile          = $null
      UnresolvedFields = [string[]]@($MergedUnresolved)
      Diagnostics      = $Diagnostics.ToArray()
    }
  }

  return [pscustomobject]@{
    Status           = 'Valid'
    Profile          = $SelectedProfile
    Confidence       = $ObservedConfidence
    UnresolvedFields = [string[]]@($MergedUnresolved)
    Diagnostics      = $Diagnostics.ToArray()
  }
}

function ConvertTo-WinGetArpReducedEntryList {
  <#
  .SYNOPSIS
    Run Stage B reduction on a candidate AppsAndFeaturesEntries list: independent DisplayName/Publisher locale elimination, deduplication, and empty-entry removal.
  .PARAMETER Entries
    Candidate AppsAndFeaturesEntries dictionaries.
  .PARAMETER LocalizationIdentity
    Optional finalized localization identity set from Get-WinGetLocalizationIdentitySet.
  #>
  [CmdletBinding()]
  [OutputType([object[]])]
  param (
    [AllowNull()][AllowEmptyCollection()][object[]]$Entries = @(),
    [AllowNull()]$LocalizationIdentity
  )

  $Normalizer = if ($null -ne $LocalizationIdentity -and $LocalizationIdentity.HasLocalizations) {
    Get-Command -Name ConvertTo-WinGetNormalizedNameAndPublisher -CommandType Function -ErrorAction Ignore
  } else { $null }

  $Reduced = [Collections.Generic.List[object]]::new()
  $SeenKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

  foreach ($RawEntry in @($Entries)) {
    if ($RawEntry -isnot [Collections.IDictionary]) { continue }
    $Copy = [ordered]@{}
    foreach ($Key in $RawEntry.Keys) {
      $Val = $RawEntry[$Key]
      if ($null -eq $Val -or ($Val -is [string] -and [string]::IsNullOrWhiteSpace($Val))) { continue }
      $Copy[[string]$Key] = $Val
    }

    if ($null -ne $Normalizer) {
      if ($Copy.Contains('DisplayName') -and $LocalizationIdentity.NormalizedNames.Count -gt 0) {
        $NormName = (ConvertTo-WinGetNormalizedNameAndPublisher -Name ([string]$Copy['DisplayName']) -Publisher '').NormalizedName
        if (-not [string]::IsNullOrWhiteSpace($NormName) -and $LocalizationIdentity.NormalizedNames.Contains($NormName)) {
          $Copy.Remove('DisplayName')
        }
      }
      if ($Copy.Contains('Publisher') -and $LocalizationIdentity.NormalizedPublishers.Count -gt 0) {
        $NormPub = (ConvertTo-WinGetNormalizedNameAndPublisher -Name 'Dumplings Package' -Publisher ([string]$Copy['Publisher'])).NormalizedPublisher
        if (-not [string]::IsNullOrWhiteSpace($NormPub) -and $LocalizationIdentity.NormalizedPublishers.Contains($NormPub)) {
          $Copy.Remove('Publisher')
        }
      }
    }

    if ($Copy.Count -eq 0) { continue }

    # Deterministic canonical key for exact-row deduplication.
    $KeyParts = foreach ($FieldName in @('DisplayName', 'Publisher', 'DisplayVersion', 'ProductCode', 'UpgradeCode', 'InstallerType')) {
      if (-not $Copy.Contains($FieldName)) { continue }
      $FieldVal = [string]$Copy[$FieldName]
      if ($FieldName -cin @('ProductCode', 'UpgradeCode', 'InstallerType')) {
        "$FieldName=$($FieldVal.ToLowerInvariant())"
      } else {
        "$FieldName=$FieldVal"
      }
    }
    $DedupeKey = $KeyParts -join "`0"
    if ($SeenKeys.Add($DedupeKey)) {
      $Reduced.Add($Copy)
    }
  }

  return , ([object[]]@($Reduced.ToArray()))
}

function Resolve-WinGetManifestArpProjection {
  <#
  .SYNOPSIS
    Atomically resolve ProductCode and AppsAndFeaturesEntries for one installer slice using the two-stage Generate-then-Reduce pipeline.
  .PARAMETER ArpProfile
    Validated ContractVersion 1 ArpProfile from the selected parser owner.
  .PARAMETER EffectiveInstallerType
    Raw effective WinGet installer type (NestedInstallerType when InstallerType is zip, otherwise InstallerType).
  .PARAMETER Mode
    'Update' (updating an existing manifest) or 'Authoring' (creating a new manifest).
  .PARAMETER PackageVersion
    Target manifest PackageVersion used for WinGetVersion DisplayVersion comparison.
  .PARAMETER LocalizationIdentity
    Optional finalized localization identity set. When omitted in Update mode with DeferLocalizationReduction, DisplayName/Publisher reduction is deferred until after locale updates.
  .PARAMETER DeferLocalizationReduction
    In Update mode, retain DisplayName/Publisher candidates on the returned entries so the caller can reduce them after Update-WinGetLocaleManifest finishes.
  .PARAMETER OldInstaller
    Previous effective installer dictionary (Update mode only).
  .PARAMETER UnresolvedFields
    Merged unresolved field names.
  .PARAMETER ParserName
    Parser display name for diagnostics.
  .PARAMETER IncludeUpgradeCode
    In Authoring mode, emit evidenced UpgradeCode on generated AFE entries.
  #>
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)]$ArpProfile,
    [Parameter(Mandatory)][AllowEmptyString()][string]$EffectiveInstallerType,
    [Parameter(Mandatory)][ValidateSet('Update', 'Authoring')][string]$Mode,
    [AllowNull()][AllowEmptyString()][string]$PackageVersion,
    [AllowNull()]$LocalizationIdentity,
    [switch]$DeferLocalizationReduction,
    [AllowNull()][Collections.IDictionary]$OldInstaller,
    [AllowNull()][AllowEmptyCollection()][string[]]$UnresolvedFields = @(),
    [AllowNull()][AllowEmptyString()][string]$ParserName = 'InstallerParser',
    [ValidateSet('high', 'medium', 'low')][string]$FamilyConfidence = 'high',
    [switch]$IncludeUpgradeCode
  )

  $ReadField = {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [Collections.IDictionary]) {
      if ($Object.Contains($Name)) { return $Object[$Name] }
      return $null
    }
    $Prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $Prop) { return $Prop.Value }
    return $null
  }

  $Diagnostics = [Collections.Generic.List[object]]::new()
  $IsUpdate = $Mode -ceq 'Update'
  $CleanSource = ($ParserName -replace '[^A-Za-z0-9]+', '.').Trim('.')
  if ([string]::IsNullOrWhiteSpace($CleanSource)) { $CleanSource = 'InstallerParser' }

  if (Test-WinGetArpExcludedInstallerType -InstallerType $EffectiveInstallerType) {
    return [pscustomobject][ordered]@{
      Outcome                 = 'Skip'
      ProductCode             = $null
      HasProductCode          = $false
      AppsAndFeaturesEntries  = $null
      Diagnostics             = @()
      NeedsDeferredReduction  = $false
      ArpIdentitySuggestion   = $null
    }
  }

  $UnresolvedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Field in @($UnresolvedFields) + @(& $ReadField $ArpProfile 'UnresolvedFields')) {
    if (-not [string]::IsNullOrWhiteSpace([string]$Field)) { $null = $UnresolvedSet.Add([string]$Field) }
  }

  # Scan ALL historical ARP locations in OldInstaller (effective entry).
  $HadInstallerProductCode = $false
  $HadAnyAfeProductCode = $false
  $OldDisplayNames = [Collections.Generic.List[string]]::new()
  $OldDisplayNameSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $OldPublishers = [Collections.Generic.List[string]]::new()
  $OldPublisherSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $OldUpgradeCodes = [Collections.Generic.List[string]]::new()
  $OldUpgradeCodeSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $OldDisplayVersions = [Collections.Generic.List[string]]::new()
  $OldDisplayVersionSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $OldAuthoredCrossFamilyTypes = [Collections.Generic.List[string]]::new()
  $OldCrossFamilyTypeSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $EffectiveFamily = Get-WinGetArpInstallerTypeFamily -InstallerType $EffectiveInstallerType

  if ($null -ne $OldInstaller) {
    if ($OldInstaller.Contains('ProductCode') -and -not [string]::IsNullOrWhiteSpace([string]$OldInstaller['ProductCode'])) {
      $HadInstallerProductCode = $true
    }
    if ($OldInstaller.Contains('AppsAndFeaturesEntries') -and $null -ne $OldInstaller['AppsAndFeaturesEntries']) {
      foreach ($OldEntry in @($OldInstaller['AppsAndFeaturesEntries'])) {
        if ($OldEntry -isnot [Collections.IDictionary]) { continue }
        if ($OldEntry.Contains('ProductCode') -and -not [string]::IsNullOrWhiteSpace([string]$OldEntry['ProductCode'])) { $HadAnyAfeProductCode = $true }
        if ($OldEntry.Contains('DisplayName') -and -not [string]::IsNullOrWhiteSpace([string]$OldEntry['DisplayName'])) {
          $Dn = ([string]$OldEntry['DisplayName']).Trim()
          if ($OldDisplayNameSet.Add($Dn)) { $OldDisplayNames.Add($Dn) }
        }
        if ($OldEntry.Contains('Publisher') -and -not [string]::IsNullOrWhiteSpace([string]$OldEntry['Publisher'])) {
          $Pub = ([string]$OldEntry['Publisher']).Trim()
          if ($OldPublisherSet.Add($Pub)) { $OldPublishers.Add($Pub) }
        }
        if ($OldEntry.Contains('UpgradeCode') -and -not [string]::IsNullOrWhiteSpace([string]$OldEntry['UpgradeCode'])) {
          $Code = ([string]$OldEntry['UpgradeCode']).Trim()
          if ($OldUpgradeCodeSet.Add($Code)) { $OldUpgradeCodes.Add($Code) }
        }
        if ($OldEntry.Contains('DisplayVersion') -and -not [string]::IsNullOrWhiteSpace([string]$OldEntry['DisplayVersion'])) {
          $Ver = ([string]$OldEntry['DisplayVersion']).Trim()
          if ($OldDisplayVersionSet.Add($Ver)) { $OldDisplayVersions.Add($Ver) }
        }
        if ($OldEntry.Contains('InstallerType') -and -not [string]::IsNullOrWhiteSpace([string]$OldEntry['InstallerType'])) {
          $AuthType = ([string]$OldEntry['InstallerType']).Trim().ToLowerInvariant()
          $AuthFamily = Get-WinGetArpInstallerTypeFamily -InstallerType $AuthType
          if ($AuthFamily -ine $EffectiveFamily -and $OldCrossFamilyTypeSet.Add($AuthType)) {
            $OldAuthoredCrossFamilyTypes.Add($AuthType)
          }
        }
      }
    }
  }
  $HadAnyProductCode = $HadInstallerProductCode -or $HadAnyAfeProductCode
  $HadAnyDisplayName = $OldDisplayNames.Count -gt 0
  $HadAnyPublisher = $OldPublishers.Count -gt 0
  $HadAnyUpgradeCode = $OldUpgradeCodes.Count -gt 0
  $HadAnyDisplayVersion = $OldDisplayVersions.Count -gt 0
  $HadAnyOldArp = $HadAnyProductCode -or ($null -ne $OldInstaller -and $OldInstaller.Contains('AppsAndFeaturesEntries') -and @($OldInstaller['AppsAndFeaturesEntries']).Count -gt 0)

  $PreserveResult = {
    param([object[]]$ExtraDiagnostics)
    foreach ($Diag in @($ExtraDiagnostics)) { if ($Diag) { $Diagnostics.Add($Diag) } }
    [pscustomobject][ordered]@{
      Outcome                 = $IsUpdate ? 'Preserve' : 'Empty'
      ProductCode             = $null
      HasProductCode          = $false
      AppsAndFeaturesEntries  = $null
      Diagnostics             = $Diagnostics.ToArray()
      NeedsDeferredReduction  = $false
      ArpIdentitySuggestion   = $null
    }
  }

  # Eligibility gate: require high family confidence, State = Present, and OwnerKind = Product.
  if ($FamilyConfidence -cne 'high') {
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.ConfidenceInsufficient' -Source $ParserName -Message "$ParserName detection confidence is '$FamilyConfidence' (high confidence is required for automatic ARP rebuild); existing ARP metadata is preserved." -Kind Incomplete -Areas Detection, Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
    return (& $PreserveResult @())
  }
  if ($ArpProfile.State -cne 'Present' -or $ArpProfile.OwnerKind -cne 'Product') {
    if ($IsUpdate -and $HadAnyOldArp -and ($ArpProfile.State -cin @('Hidden', 'None') -or $ArpProfile.OwnerKind -cin @('NestedPayload', 'WrapperOnly'))) {
      $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.VisibleArpUnavailable" -Source $ParserName -Message "$ParserName reports that the outer installer does not write a visible Apps & Features entry; existing ARP metadata belongs to a nested payload or custom registration" -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
    }
    return (& $PreserveResult @())
  }

  if ($UnresolvedSet.Contains('AppsAndFeaturesEntries')) {
    return (& $PreserveResult @())
  }
  if ($ArpProfile.IdentityMode -ceq 'Unknown') {
    return (& $PreserveResult @())
  }
  if ($IsUpdate -and $HadAnyProductCode -and ($UnresolvedSet.Contains('ProductCode') -or $UnresolvedSet.Contains('AppsAndFeaturesEntries.ProductCode'))) {
    return (& $PreserveResult @())
  }

  $VisibleEntries = @($ArpProfile.Entries | Where-Object {
      if ($null -eq $_) { return $false }
      $Vis = & $ReadField $_ 'IsVisible'
      ($null -eq $Vis -or [bool]$Vis)
    })

  # Pre-reduction validation per IdentityMode (MUST run BEFORE suppression/reduction).
  $ValidatedEntries = [Collections.Generic.List[object]]::new()
  switch ($ArpProfile.IdentityMode) {
    'RandomPerInstall' {
      foreach ($Entry in $VisibleEntries) { $ValidatedEntries.Add($Entry) }
      if ($IsUpdate -and $HadAnyProductCode) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.ProductCode.RandomRemoved' -Source $ParserName -Message "$ParserName generates a random uninstall ProductCode at install time; removing stale ProductCode from the installer manifest." -Kind Information -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries.ProductCode')))
      }
    }
    'Single' {
      if ($VisibleEntries.Count -eq 0) {
        if ($IsUpdate -and $HadAnyProductCode) {
          $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.Missing.ProductCode" -Source $ParserName -Message "$ParserName did not return a value for existing installer field 'ProductCode'" -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode')))
        }
        return (& $PreserveResult @())
      }
      if ($VisibleEntries.Count -gt 1) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.SingleModeMultipleEntries' -Source $ParserName -Message "$ParserName reported Single ARP identity mode with $($VisibleEntries.Count) visible entries; preserving existing ARP metadata." -Kind Ambiguous -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries')))
        return (& $PreserveResult @())
      }
      $SingleEntry = $VisibleEntries[0]
      if ($IsUpdate -and $HadAnyProductCode -and [string]::IsNullOrWhiteSpace([string]$SingleEntry.ProductCode)) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.Missing.ProductCode" -Source $ParserName -Message "$ParserName did not return a value for existing installer field 'ProductCode'" -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode')))
        return (& $PreserveResult @())
      }
      if (-not [string]::IsNullOrWhiteSpace([string]$SingleEntry.ProductCode) -and ([string]$SingleEntry.ProductCode).Length -gt 255) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.ProductCode.ExceedsSchemaLength' -Source $ParserName -Message "Resolved ProductCode exceeds WinGet schema maxLength (255); preserving existing ARP metadata." -Kind Invalid -Areas Metadata -AffectedFields @('ProductCode')))
        return (& $PreserveResult @())
      }
      $ValidatedEntries.Add($SingleEntry)
    }
    'MultiVariant' {
      if ($VisibleEntries.Count -eq 0) {
        return (& $PreserveResult @((New-InstallerDiagnostic -Id 'WinGetArpPipeline.MultiVariant.Empty' -Source $ParserName -Message "$ParserName reported MultiVariant ARP mode without visible entries; preserving existing ARP metadata." -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries'))))
      }
      # Sort deterministically by VariantKey then ProductCode before deduplication.
      $OrderedVariants = @($VisibleEntries | Sort-Object -Property @{ Expression = { [string](& $ReadField $_ 'VariantKey') } }, @{ Expression = { [string](& $ReadField $_ 'ProductCode') } })
      $ByCode = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($Variant in $OrderedVariants) {
        $VCode = [string](& $ReadField $Variant 'ProductCode')
        if ([string]::IsNullOrWhiteSpace($VCode)) {
          return (& $PreserveResult @((New-InstallerDiagnostic -Id 'WinGetArpPipeline.MultiVariant.MissingProductCode' -Source $ParserName -Message "$ParserName MultiVariant ARP set contains an entry without ProductCode; preserving existing ARP metadata." -Kind Incomplete -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries'))))
        }
        if ($VCode.Length -gt 255) {
          return (& $PreserveResult @((New-InstallerDiagnostic -Id 'WinGetArpPipeline.MultiVariant.ExceedsSchemaLength' -Source $ParserName -Message "MultiVariant ProductCode '$VCode' exceeds WinGet schema maxLength (255); preserving existing ARP metadata." -Kind Invalid -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries'))))
        }
        $Merged = $null
        if ($ByCode.TryGetValue($VCode, [ref]$Merged)) {
          $GetVersionSourceRank = {
            param([string]$Src)
            switch ($Src) {
              'Arp' { return 3 }
              'PropertyTable' { return 2 }
              'PackageMetadata' { return 2 }
              'Unknown' { return 1 }
              'PEFallback' { return 0 }
              default { return 1 }
            }
          }
          # Merge non-empty fields onto the per-code record and reject conflicting values across all rows.
          foreach ($CheckField in @('DisplayName', 'DisplayVersion', 'Publisher', 'UpgradeCode', 'InstallerType')) {
            $A = [string]$Merged[$CheckField]
            $B = [string](& $ReadField $Variant $CheckField)
            if (-not [string]::IsNullOrWhiteSpace($B)) {
              if ([string]::IsNullOrWhiteSpace($A)) {
                $Merged[$CheckField] = $B.Trim()
                if ($CheckField -ceq 'DisplayVersion') {
                  $Merged['DisplayVersionSource'] = [string]((& $ReadField $Variant 'DisplayVersionSource') ?? 'Arp')
                }
              } elseif ($A -ine $B.Trim()) {
                return (& $PreserveResult @((New-InstallerDiagnostic -Id 'WinGetArpPipeline.MultiVariant.ConflictingMetadata' -Source $ParserName -Message "$ParserName MultiVariant entries for ProductCode '$VCode' disagree on '$CheckField' ('$A' vs '$($B.Trim())'); preserving existing ARP metadata." -Kind Ambiguous -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries'))))
              } elseif ($CheckField -ceq 'DisplayVersion') {
                $IncomingSrc = [string]((& $ReadField $Variant 'DisplayVersionSource') ?? 'Arp')
                if ((& $GetVersionSourceRank $IncomingSrc) -gt (& $GetVersionSourceRank ([string]$Merged['DisplayVersionSource']))) {
                  $Merged['DisplayVersionSource'] = $IncomingSrc
                }
              }
            }
          }
          continue
        }
        $MergedRecord = [ordered]@{
          ProductCode          = $VCode.Trim()
          UpgradeCode          = [string](& $ReadField $Variant 'UpgradeCode')
          DisplayName          = [string](& $ReadField $Variant 'DisplayName')
          DisplayVersion       = [string](& $ReadField $Variant 'DisplayVersion')
          DisplayVersionSource = [string]((& $ReadField $Variant 'DisplayVersionSource') ?? 'Arp')
          Publisher            = [string](& $ReadField $Variant 'Publisher')
          InstallerType        = [string](& $ReadField $Variant 'InstallerType')
          VariantKey           = [string](& $ReadField $Variant 'VariantKey')
          IsVisible            = $true
        }
        $ByCode.Add($VCode, $MergedRecord)
        $ValidatedEntries.Add($MergedRecord)
      }
      if ($ValidatedEntries.Count -lt 1 -or $ValidatedEntries.Count -gt 128) {
        return (& $PreserveResult @((New-InstallerDiagnostic -Id 'WinGetArpPipeline.MultiVariant.ExceedsMaxItems' -Source $ParserName -Message "$ParserName MultiVariant ARP set produced $($ValidatedEntries.Count) distinct ProductCodes (WinGet schema limit is 128); preserving existing ARP metadata." -Kind Ambiguous -Areas Metadata -AffectedFields @('ProductCode', 'AppsAndFeaturesEntries'))))
      }
    }
  }

  # Determine whether a visible ARP entry's installer family supports UpgradeCode correlation.
  # winget-cli ARPHelper.cpp only populates UpgradeCode when ARP has WindowsInstaller=1 (msi/wix);
  # Burn bundles optionally preserve authored UpgradeCode, whereas non-MSI ARP entries (exe/inno/nullsoft)
  # never scan UpgradeCodes in WinGet and must not retain stale MSI UpgradeCodes.
  $TestRowSupportsUpgradeCode = {
    param($Entry)
    $RawType = [string](& $ReadField $Entry 'InstallerType')
    $ResolvedFamily = if (-not [string]::IsNullOrWhiteSpace($RawType)) {
      Get-WinGetArpInstallerTypeFamily -InstallerType $RawType
    } else {
      $EffectiveFamily
    }
    $ResolvedFamily -cin @('msi', 'burn')
  }

  # Validate UpgradeCode fallback before mutating when Update mode had conflicting old upgrade codes,
  # using the exact same resolved-value predicate as Stage A generation.
  $UpgradeCodeUnresolved = $UnresolvedSet.Contains('UpgradeCode') -or $UnresolvedSet.Contains('AppsAndFeaturesEntries.UpgradeCode')
  if ($IsUpdate -and $HadAnyUpgradeCode) {
    $UpgradeCapableEntries = @($ValidatedEntries | Where-Object { & $TestRowSupportsUpgradeCode $_ })
    if ($UpgradeCapableEntries.Count -gt 0) {
      $AnyMissingUpgradeCode = $UpgradeCodeUnresolved -or
        @($UpgradeCapableEntries | Where-Object { [string]::IsNullOrWhiteSpace([string](& $ReadField $_ 'UpgradeCode')) }).Count -gt 0
      if ($AnyMissingUpgradeCode -and $OldUpgradeCodes.Count -gt 1) {
        return (& $PreserveResult @((New-InstallerDiagnostic -Id 'WinGetArpPipeline.UpgradeCode.AmbiguousPreservation' -Source $ParserName -Message "$ParserName did not supply an UpgradeCode and the previous manifest contained multiple distinct UpgradeCodes; preserving existing ARP metadata." -Kind Ambiguous -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries'))))
      }
    }
  }

  # Stage A: Generate candidate AFE entries with all permitted fields.
  $EmitProductCode = if ($ArpProfile.IdentityMode -ceq 'RandomPerInstall') {
    $false
  } elseif ($IsUpdate) {
    $HadAnyProductCode
  } else {
    -not $UnresolvedSet.Contains('ProductCode') -and -not $UnresolvedSet.Contains('AppsAndFeaturesEntries.ProductCode')
  }
  $EmitUpgradeCode = if ($IsUpdate) { $HadAnyUpgradeCode } else { $IncludeUpgradeCode.IsPresent }
  $HasLocaleContext = $null -ne $LocalizationIdentity -and $LocalizationIdentity.HasLocalizations
  $IncludeCandidateIdentity = $HasLocaleContext -or $DeferLocalizationReduction.IsPresent
  $ArpIdentitySuggestion = $null

  $CandidateRows = [Collections.Generic.List[object]]::new()
  $EmittedVersionMismatch = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Entry in $ValidatedEntries) {
    $Row = [ordered]@{}

    # DisplayName
    $DisplayNameUnresolved = $UnresolvedSet.Contains('DisplayName') -or $UnresolvedSet.Contains('AppsAndFeaturesEntries.DisplayName')
    $RawEntryDisplayName = [string](& $ReadField $Entry 'DisplayName')
    $EntryDisplayName = if (-not $DisplayNameUnresolved -and -not [string]::IsNullOrWhiteSpace($RawEntryDisplayName)) {
      $RawEntryDisplayName.Trim()
    } else { $null }
    if ($EntryDisplayName) {
      if ($IncludeCandidateIdentity -or ($IsUpdate -and $HadAnyDisplayName)) {
        $Row['DisplayName'] = $EntryDisplayName
      }
    } elseif ($IsUpdate -and $HadAnyDisplayName) {
      if ($OldDisplayNames.Count -eq 1) { $Row['DisplayName'] = $OldDisplayNames[0] }
      if (-not $DisplayNameUnresolved) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.Missing.AppsAndFeaturesEntries.DisplayName" -Source $ParserName -Message "$ParserName did not return a value for existing installer field 'AppsAndFeaturesEntries.DisplayName'" -Kind Incomplete -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries.DisplayName')))
      }
    }

    # Publisher
    $PublisherUnresolved = $UnresolvedSet.Contains('Publisher') -or $UnresolvedSet.Contains('AppsAndFeaturesEntries.Publisher')
    $RawEntryPublisher = [string](& $ReadField $Entry 'Publisher')
    $EntryPublisher = if (-not $PublisherUnresolved -and -not [string]::IsNullOrWhiteSpace($RawEntryPublisher)) {
      $RawEntryPublisher.Trim()
    } else { $null }
    if ($EntryPublisher) {
      if ($IncludeCandidateIdentity -or ($IsUpdate -and $HadAnyPublisher)) {
        $Row['Publisher'] = $EntryPublisher
      }
    } elseif ($IsUpdate -and $HadAnyPublisher) {
      if ($OldPublishers.Count -eq 1) { $Row['Publisher'] = $OldPublishers[0] }
      if (-not $PublisherUnresolved) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.Missing.AppsAndFeaturesEntries.Publisher" -Source $ParserName -Message "$ParserName did not return a value for existing installer field 'AppsAndFeaturesEntries.Publisher'" -Kind Incomplete -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries.Publisher')))
      }
    }

    if (-not $IsUpdate -and -not $HasLocaleContext -and ($EntryDisplayName -or $EntryPublisher) -and $null -eq $ArpIdentitySuggestion) {
      $ArpIdentitySuggestion = [ordered]@{ DisplayName = $EntryDisplayName; Publisher = $EntryPublisher }
    }

    # DisplayVersion (using WinGetVersion normalization; retain + warn when missing in old manifest and normalized version differs!)
    $RawEntryDisplayVersion = [string](& $ReadField $Entry 'DisplayVersion')
    $EntryDisplayVersion = if (-not $UnresolvedSet.Contains('DisplayVersion') -and -not $UnresolvedSet.Contains('AppsAndFeaturesEntries.DisplayVersion') -and -not [string]::IsNullOrWhiteSpace($RawEntryDisplayVersion)) {
      $RawEntryDisplayVersion.Trim()
    } else { $null }
    $RawVersionSource = [string](& $ReadField $Entry 'DisplayVersionSource')
    $VersionSource = if (-not [string]::IsNullOrWhiteSpace($RawVersionSource)) { $RawVersionSource } else { 'Arp' }

    if ($EntryDisplayVersion) {
      $VersionComparison = Compare-WinGetArpDisplayVersion -DisplayVersion $EntryDisplayVersion -PackageVersion $PackageVersion -DisplayVersionSource $VersionSource
      if ($VersionComparison.Status -ceq 'Compared') {
        if (-not $VersionComparison.Equal) {
          $Row['DisplayVersion'] = $EntryDisplayVersion
          if ($IsUpdate -and -not $HadAnyDisplayVersion -and $EmittedVersionMismatch.Add($EntryDisplayVersion)) {
            $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetArpPipeline.DisplayVersion.Mismatch' -Source $ParserName -Message "Installer ARP DisplayVersion '$EntryDisplayVersion' differs from PackageVersion '$PackageVersion' after WinGet version normalization; retaining DisplayVersion in AppsAndFeaturesEntries." -Kind Mismatch -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries', 'AppsAndFeaturesEntries.DisplayVersion') -Evidence ([ordered]@{ DisplayVersion = $EntryDisplayVersion; PackageVersion = $PackageVersion })))
          }
        }
      } elseif ($VersionComparison.Status -ceq 'Unavailable') {
        # No PackageVersion supplied (e.g. direct unit call to Update-WinGetInstallerManifestInstallerMetadata).
        if ($IsUpdate -and $HadAnyDisplayVersion) {
          $Row['DisplayVersion'] = $EntryDisplayVersion
        }
      } elseif ($VersionComparison.Status -ceq 'FallbackSource') {
        if ($IsUpdate -and $HadAnyDisplayVersion) {
          $Row['DisplayVersion'] = $EntryDisplayVersion
        }
      } elseif ($VersionComparison.Status -ceq 'NonConcrete') {
        if ($IsUpdate -and $HadAnyDisplayVersion) {
          $ParsedDisplayVer = $null
          $DisplayVerIsConcrete = [Dumplings.Versioning.WinGetVersion]::TryParse($EntryDisplayVersion, [ref]$ParsedDisplayVer) -and
            -not ($ParsedDisplayVer.IsLatest -or $ParsedDisplayVer.IsUnknown -or $ParsedDisplayVer.IsApproximate)
          if ($DisplayVerIsConcrete) {
            $Row['DisplayVersion'] = $EntryDisplayVersion
          } elseif ($OldDisplayVersions.Count -eq 1) {
            $Row['DisplayVersion'] = $OldDisplayVersions[0]
          }
        }
      }
    } elseif ($IsUpdate -and $HadAnyDisplayVersion) {
      if ($OldDisplayVersions.Count -eq 1) { $Row['DisplayVersion'] = $OldDisplayVersions[0] }
      if (-not $UnresolvedSet.Contains('DisplayVersion') -and -not $UnresolvedSet.Contains('AppsAndFeaturesEntries.DisplayVersion')) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.Missing.AppsAndFeaturesEntries.DisplayVersion" -Source $ParserName -Message "$ParserName did not return a value for existing installer field 'AppsAndFeaturesEntries.DisplayVersion'" -Kind Incomplete -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries.DisplayVersion')))
      }
    }

    # ProductCode
    $RawEntryProductCode = [string](& $ReadField $Entry 'ProductCode')
    if ($EmitProductCode -and -not [string]::IsNullOrWhiteSpace($RawEntryProductCode)) {
      $Row['ProductCode'] = $RawEntryProductCode.Trim()
    }

    # UpgradeCode (only emitted/preserved for ARP families where UpgradeCode is meaningful; stripped for exe ARP)
    if ($EmitUpgradeCode -and (& $TestRowSupportsUpgradeCode $Entry)) {
      $RawEntryUpgradeCode = [string](& $ReadField $Entry 'UpgradeCode')
      $EntryUpgradeCode = if (-not $UpgradeCodeUnresolved -and -not [string]::IsNullOrWhiteSpace($RawEntryUpgradeCode)) {
        $RawEntryUpgradeCode.Trim()
      } else { $null }
      if ($EntryUpgradeCode) {
        $Row['UpgradeCode'] = $EntryUpgradeCode
      } elseif ($IsUpdate) {
        if ($OldUpgradeCodes.Count -eq 1) { $Row['UpgradeCode'] = $OldUpgradeCodes[0] }
        if (-not $UpgradeCodeUnresolved) {
          $Diagnostics.Add((New-InstallerDiagnostic -Id "$CleanSource.Missing.AppsAndFeaturesEntries.UpgradeCode" -Source $ParserName -Message "$ParserName did not return a value for existing installer field 'AppsAndFeaturesEntries.UpgradeCode'" -Kind Incomplete -Areas Metadata -AffectedFields @('AppsAndFeaturesEntries.UpgradeCode')))
        }
      }
    }

    # InstallerType (same-family vs cross-family)
    $RawEntryInstallerType = [string](& $ReadField $Entry 'InstallerType')
    $EntryInstallerType = if (-not $UnresolvedSet.Contains('AppsAndFeaturesInstallerType') -and -not $UnresolvedSet.Contains('AppsAndFeaturesEntries.InstallerType') -and -not [string]::IsNullOrWhiteSpace($RawEntryInstallerType)) {
      $RawEntryInstallerType.Trim().ToLowerInvariant()
    } else { $null }
    if ($EntryInstallerType) {
      $EntryTypeFamily = Get-WinGetArpInstallerTypeFamily -InstallerType $EntryInstallerType
      if (-not [string]::IsNullOrWhiteSpace($EntryTypeFamily) -and -not [string]::IsNullOrWhiteSpace($EffectiveFamily) -and $EntryTypeFamily -ine $EffectiveFamily) {
        $Row['InstallerType'] = $EntryInstallerType
      } elseif ($IsUpdate -and $OldAuthoredCrossFamilyTypes.Count -eq 1) {
        $Row['InstallerType'] = $OldAuthoredCrossFamilyTypes[0]
      }
    } elseif ($IsUpdate -and $OldAuthoredCrossFamilyTypes.Count -eq 1) {
      $Row['InstallerType'] = $OldAuthoredCrossFamilyTypes[0]
    }

    $CandidateRows.Add($Row)
  }

  # Stage B Step 1: Hoist ProductCode when >=1 row exists, EVERY row has ProductCode, and all equal ignoring case.
  $ProjectedProductCode = $null
  if ($CandidateRows.Count -ge 1) {
    $FirstCode = $null
    $AllHaveSameCode = $true
    foreach ($Row in $CandidateRows) {
      if (-not $Row.Contains('ProductCode') -or [string]::IsNullOrWhiteSpace([string]$Row['ProductCode'])) {
        $AllHaveSameCode = $false
        break
      }
      if ($null -eq $FirstCode) {
        $FirstCode = [string]$Row['ProductCode']
      } elseif (-not [StringComparer]::OrdinalIgnoreCase.Equals($FirstCode, [string]$Row['ProductCode'])) {
        $AllHaveSameCode = $false
        break
      }
    }
    if ($AllHaveSameCode -and $null -ne $FirstCode) {
      $ProjectedProductCode = $FirstCode
      foreach ($Row in $CandidateRows) { $Row.Remove('ProductCode') }
    }
  }

  # Stage B Step 2-5: If locale identity is available (or not deferred), reduce DisplayName/Publisher, dedupe, and drop empty rows now.
  $NeedsDeferred = $IsUpdate -and $DeferLocalizationReduction.IsPresent -and -not $HasLocaleContext
  $FinalEntries = $null
  if ($NeedsDeferred) {
    $NonEmpty = [Collections.Generic.List[object]]::new()
    foreach ($Row in $CandidateRows) {
      if ($Row -is [Collections.IDictionary] -and $Row.Count -gt 0) { $NonEmpty.Add($Row) }
    }
    $FinalEntries = [object[]]$NonEmpty.ToArray()
  } else {
    $FinalEntries = ConvertTo-WinGetArpReducedEntryList -Entries $CandidateRows.ToArray() -LocalizationIdentity $LocalizationIdentity
  }

  $ProjectedEntries = $null
  if ($FinalEntries.Count -gt 0) {
    $ProjectedEntries = [object[]]$FinalEntries
  }

  [pscustomobject][ordered]@{
    Outcome                 = 'Replace'
    ProductCode             = $ProjectedProductCode
    HasProductCode          = ($null -ne $ProjectedProductCode)
    AppsAndFeaturesEntries  = $ProjectedEntries
    Diagnostics             = $Diagnostics.ToArray()
    NeedsDeferredReduction  = $NeedsDeferred -and ($FinalEntries.Count -gt 0)
    ArpIdentitySuggestion   = $ArpIdentitySuggestion
  }
}

function Complete-WinGetPendingArpReduction {
  <#
  .SYNOPSIS
    Complete deferred DisplayName/Publisher reduction and empty-entry cleanup after final manifest localizations are produced.
  .PARAMETER PendingItems
    List of deferred installer records populated during Update-WinGetManifest.
  .PARAMETER LocalizationIdentity
    Finalized localization identity set from Get-WinGetLocalizationIdentitySet.
  #>
  [CmdletBinding()]
  [OutputType([void])]
  param (
    [AllowNull()][Collections.Generic.List[object]]$PendingItems,
    [AllowNull()]$LocalizationIdentity
  )

  if ($null -eq $PendingItems -or $PendingItems.Count -eq 0) { return }
  foreach ($Item in $PendingItems) {
    if ($null -eq $Item -or $Item.Installer -isnot [Collections.IDictionary]) { continue }
    $Installer = $Item.Installer
    if (-not $Installer.Contains('AppsAndFeaturesEntries') -or $null -eq $Installer['AppsAndFeaturesEntries']) { continue }
    $Reduced = ConvertTo-WinGetArpReducedEntryList -Entries @($Installer['AppsAndFeaturesEntries']) -LocalizationIdentity $LocalizationIdentity
    if ($Reduced.Count -gt 0) {
      $Installer['AppsAndFeaturesEntries'] = $Reduced
    } else {
      $Installer.Remove('AppsAndFeaturesEntries')
    }
  }
}

Export-ModuleMember -Function Get-WinGetArpInstallerTypeFamily, Test-WinGetArpExcludedInstallerType, Get-WinGetLocalizationIdentitySet, Compare-WinGetArpDisplayVersion, Get-WinGetArpProfileFromInspection, ConvertTo-WinGetArpReducedEntryList, Resolve-WinGetManifestArpProjection, Complete-WinGetPendingArpReduction
