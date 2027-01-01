# SPDX-License-Identifier: GPL-3.0-or-later

function ConvertFrom-QtInstallerFrameworkInstallerXml {
  <#
  .SYNOPSIS
    Convert IFW installer config XML into static manifest-authoring metadata
  .PARAMETER Xml
    The parsed IFW installer XML document
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parsed IFW installer XML document')]
    [xml]$Xml
  )

  # Read direct config children only. Script-generated values remain unresolved rather than being
  # inferred from unrelated XML text.
  $Values = [ordered]@{}
  foreach ($Child in @($Xml.Installer.ChildNodes)) {
    if ($Child.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
    if (-not $Values.Contains($Child.LocalName)) { $Values[$Child.LocalName] = $Child.InnerText.Trim() }
  }

  # Qt IFW 2.0 renamed the public configuration keys while continuing to accept the 1.x names.
  # Normalize both spellings here so downstream ARP and upgrade logic is generation-independent.
  $MaintenanceToolNameValue = if (-not [string]::IsNullOrWhiteSpace($Values['MaintenanceToolName'])) { $Values['MaintenanceToolName'] } else { $Values['UninstallerName'] }
  $MaintenanceToolName = if ([string]::IsNullOrWhiteSpace($MaintenanceToolNameValue)) { 'maintenancetool' } else { $MaintenanceToolNameValue }
  $MaintenanceToolIniValue = if (-not [string]::IsNullOrWhiteSpace($Values['MaintenanceToolIniFile'])) { $Values['MaintenanceToolIniFile'] } else { $Values['UninstallerIniFile'] }
  $ProductCode = $null
  foreach ($Name in @('ProductUUID', 'ProductCode')) {
    if (-not [string]::IsNullOrWhiteSpace($Values[$Name])) {
      $ProductCode = $Values[$Name]
      break
    }
  }

  [pscustomobject]@{
    Name                        = $Values['Name']
    PackageName                 = $Values['Name']
    DisplayName                 = $Values['Name']
    DisplayVersion              = $Values['Version']
    ProductVersion              = $Values['Version']
    Publisher                   = $Values['Publisher']
    ProductUrl                  = $Values['ProductUrl']
    Title                       = $Values['Title']
    ProductCode                 = $ProductCode
    TargetDir                   = $Values['TargetDir']
    AdminTargetDir              = $Values['AdminTargetDir']
    DisableCommandLineInterface = $Values['DisableCommandLineInterface']
    StartMenuDir                = $Values['StartMenuDir']
    MaintenanceToolName         = $MaintenanceToolName
    MaintenanceToolIniFile      = if ([string]::IsNullOrWhiteSpace($MaintenanceToolIniValue)) { "$MaintenanceToolName.ini" } else { $MaintenanceToolIniValue }
    SupportsModify              = $Values['SupportsModify']
    RawValues                   = $Values
  }
}

function ConvertTo-QtInstallerFrameworkBoolean {
  <#
  .SYNOPSIS
    Convert common Qt Installer Framework string boolean values
  .PARAMETER Value
    The string value to convert
  #>
  [OutputType([bool])]
  param (
    [Parameter(HelpMessage = 'The string value to convert')]
    [AllowNull()]
    [AllowEmptyString()]
    [string]$Value
  )

  if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
  return $Value.Trim() -match '^(?i:true|1|yes)$'
}

function Find-QtInstallerFrameworkAsciiMarker {
  <#
  .SYNOPSIS
    Find source-backed ASCII markers in a bounded IFW executable prefix
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer file stream')]
    [System.IO.Stream]$Stream,

    [Parameter(Mandatory, HelpMessage = 'The maximum prefix length to scan')]
    [long]$Length,

    [Parameter(Mandatory, HelpMessage = 'The ASCII markers to find')]
    [string[]]$Marker
  )

  Import-QtInstallerFrameworkManaged
  return [string[]]@([Dumplings.InstallerParsers.QtInstallerFramework.QtIfwLauncherScanner]::FindAsciiMarkers($Stream, $Length, $Marker))
}

function Get-QtInstallerFrameworkVersionEvidence {
  <#
  .SYNOPSIS
    Read source-defined Qt IFW and Qt runtime version markers from the launcher.
  .PARAMETER Path
    Path to the Qt IFW binary.
  .PARAMETER Layout
    Validated binary-content layout used to bound the launcher scan.
  .PARAMETER Stream
    Caller-owned seekable stream shared by the analysis context.
  .PARAMETER PELayout
    Optional PE layout already parsed from Stream.
  .PARAMETER IncludeCliMarkers
    When set, collect CLI launcher markers during the same bounded executable-prefix pass.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [System.IO.Stream]$Stream,
    [AllowNull()][pscustomobject]$PELayout,
    [switch]$IncludeCliMarkers
  )

  Import-QtInstallerFrameworkManaged
  $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
  if ($OwnsStream) { $Stream = [IO.File]::Open((Get-Item -Path $Path -Force).FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite) }
  try {
    $Scan = [Dumplings.InstallerParsers.QtInstallerFramework.QtIfwLauncherScanner]::ScanLauncher(
      $Stream,
      [int64]$Layout.EndOfExecutable,
      [int64]$QTIFW_MAX_EXECUTABLE_SCAN_BYTES,
      $Script:QtInstallerFrameworkCliMarkers,
      [bool]$IncludeCliMarkers
    )

    $PEVersion = $null
    try {
      if (-not $PELayout) { $PELayout = Get-PELayout -Stream $Stream }
      $VersionTable = Get-PEVersionStringTable -Stream $Stream -Layout $PELayout
      if ($VersionTable.PSObject.Properties['FileVersion']) { $PEVersion = [string]$VersionTable.FileVersion }
    } catch {
      # PE version resources were added after the binary format and remain optional evidence.
      $null = $_
    }

    [pscustomobject]@{
      FrameworkVersion       = $Scan.FrameworkVersion
      FrameworkVersionSource = if ($Scan.FrameworkVersion) { 'EmbeddedSourceMarker' } else { $null }
      QtRuntimeVersion       = $Scan.QtRuntimeVersion
      MatchedText            = $Scan.MatchedText
      PEFileVersion          = $PEVersion
      ScanLength             = $Scan.ScanLength
      ScanWasLimited         = $Scan.ScanWasLimited
      FoundCliMarkers        = [string[]]$Scan.FoundCliMarkers
      CliMarkersScanned      = [bool]$Scan.CliMarkersScanned
    }
  } finally {
    if ($OwnsStream) { $Stream.Dispose() }
  }
}

function Get-QtInstallerFrameworkPackageManifestInfo {
  <#
  .SYNOPSIS
    Project source-defined Package and Updates XML into package payload declarations.
  .PARAMETER Resource
    Parsed XML resources recovered from the installer or a repository Updates.xml file.
  .PARAMETER SourceKind
    Evidence origin used to distinguish embedded metadata from a caller-provided repository.
  .OUTPUTS
    Package records containing component identity, version, virtual state, and version-prefixed archive paths used by Qt IFW repositories.
  #>
  [OutputType([pscustomobject[]])]
  param (
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource,
    [ValidateSet('Embedded', 'Repository')][string]$SourceKind = 'Embedded'
  )

  $Packages = [Collections.Generic.List[object]]::new()
  $SeenPackages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Item in @($Resource)) {
    if (-not $Item -or -not $Item.Xml) { continue }
    $Root = $Item.Xml.DocumentElement
    if (-not $Root) { continue }
    $Nodes = switch ($Root.LocalName) {
      'Updates' { @($Root.ChildNodes | Where-Object { $_.NodeType -eq [Xml.XmlNodeType]::Element -and $_.LocalName -eq 'PackageUpdate' }) }
      'Package' { @($Root) }
      'PackageUpdate' { @($Root) }
      default { @() }
    }
    foreach ($Node in $Nodes) {
      if ($Packages.Count -ge $QTIFW_MAX_PACKAGE_METADATA_COUNT) {
        throw "Qt Installer Framework package metadata exceeds the $QTIFW_MAX_PACKAGE_METADATA_COUNT-record limit"
      }
      $Values = [ordered]@{}
      foreach ($Child in @($Node.ChildNodes)) {
        if ($Child.NodeType -ne [Xml.XmlNodeType]::Element) { continue }
        if (-not $Values.Contains($Child.LocalName)) { $Values[$Child.LocalName] = $Child.InnerText.Trim() }
      }
      $Name = [string]$Values['Name']
      $Version = [string]$Values['Version']
      $ArchiveNames = [Collections.Generic.List[string]]::new()
      foreach ($ArchiveName in ([string]$Values['DownloadableArchives'] -split ',')) {
        $TrimmedName = $ArchiveName.Trim()
        if (-not [string]::IsNullOrWhiteSpace($TrimmedName)) { $ArchiveNames.Add($TrimmedName) }
      }
      $ArchiveReferences = [Collections.Generic.List[object]]::new()
      foreach ($ArchiveName in $ArchiveNames) {
        $VersionedName = "$Version$ArchiveName"
        $ArchiveReferences.Add([pscustomobject][ordered]@{
            Name          = $ArchiveName
            VersionedName = $VersionedName
            RelativePath  = if ([string]::IsNullOrWhiteSpace($Name)) { $VersionedName } else { "$Name/$VersionedName" }
          })
      }
      $PackageKey = "$SourceKind`0$([string]$Item.Source)`0$Name`0$Version`0$($ArchiveNames -join ',')"
      if (-not $SeenPackages.Add($PackageKey)) { continue }
      $UpdateFile = @($Node.ChildNodes | Where-Object { $_.NodeType -eq [Xml.XmlNodeType]::Element -and $_.LocalName -eq 'UpdateFile' } | Select-Object -First 1)
      $Packages.Add([pscustomobject][ordered]@{
          Name                 = $Name
          Version              = $Version
          DisplayName          = [string]$Values['DisplayName']
          Virtual              = ConvertTo-QtInstallerFrameworkBoolean -Value ([string]$Values['Virtual'])
          DownloadableArchives = [string[]]$ArchiveNames.ToArray()
          ArchiveReferences    = [object[]]$ArchiveReferences.ToArray()
          CompressedSize       = if ($UpdateFile) { [string]$UpdateFile[0].GetAttribute('CompressedSize') } else { $null }
          UncompressedSize     = if ($UpdateFile) { [string]$UpdateFile[0].GetAttribute('UncompressedSize') } else { $null }
          Source               = [string]$Item.Source
          SourceKind           = $SourceKind
          DocumentKind         = $Node.LocalName
          RawValues            = $Values
        })
    }
  }
  return $Packages.ToArray()
}

function Get-QtInstallerFrameworkRepositoryUrl {
  <#
  .SYNOPSIS
    Read source-defined RemoteRepositories URLs from installer configuration XML.
  .PARAMETER Resource
    Parsed embedded XML resources.
  #>
  [OutputType([string[]])]
  param ([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource)

  $Urls = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Item in @($Resource)) {
    if (-not $Item.Xml -or $Item.Xml.DocumentElement.LocalName -ne 'Installer') { continue }
    foreach ($Node in @($Item.Xml.SelectNodes("//*[local-name()='RemoteRepositories']/*[local-name()='Repository']/*[local-name()='Url']"))) {
      $Value = $Node.InnerText.Trim()
      if (-not [string]::IsNullOrWhiteSpace($Value)) { $null = $Urls.Add($Value) }
    }
  }
  return [string[]]@($Urls)
}

function Get-QtInstallerFrameworkPayloadAvailabilityInfo {
  <#
  .SYNOPSIS
    Classify where Qt IFW package data lives using structured package and repository evidence.
  .PARAMETER Path
    Resolved executable or DAT path.
  .PARAMETER Layout
    Parsed Qt IFW binary layout.
  .PARAMETER Collection
    Parsed embedded package collections.
  .PARAMETER PackageMetadata
    Parsed Package or PackageUpdate records.
  .PARAMETER RepositoryUrl
    Remote repository URLs declared by installer configuration.
  .PARAMETER HasDynamicDownloadableArchive
    Indicates that component JavaScript may add archives at runtime.
  .PARAMETER OfflineOnly
    Explicit builder flag from the validated installer configuration RCC, if present.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Collection,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PackageMetadata,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$RepositoryUrl,
    [bool]$HasDynamicDownloadableArchive,
    [Nullable[bool]]$OfflineOnly
  )

  $EmbeddedArchiveCount = @($Collection | ForEach-Object Resources | Where-Object { [string]$_.Name -match $QTIFW_PACKAGE_ARCHIVE_PATTERN }).Count
  $DeclaredArchives = @($PackageMetadata | ForEach-Object ArchiveReferences)
  $SidecarCandidates = [Collections.Generic.List[string]]::new()
  $File = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  foreach ($Candidate in @(
      [IO.Path]::ChangeExtension($File.FullName, '.dat')
    )) {
    if ($Candidate -ne $File.FullName -and (Test-Path -LiteralPath $Candidate -PathType Leaf)) { $SidecarCandidates.Add((Get-Item -LiteralPath $Candidate -Force).FullName) }
  }

  $HasOnlinePackages = $RepositoryUrl.Count -gt 0 -or $HasDynamicDownloadableArchive -or @($PackageMetadata | Where-Object DocumentKind -EQ 'PackageUpdate').Count -gt 0
  if ($OfflineOnly -eq $false) { $HasOnlinePackages = $true }
  $HasSidecarData = $Layout.CookieKind -eq 'Data' -or $SidecarCandidates.Count -gt 0
  $HasPackageMetadata = $PackageMetadata.Count -gt 0
  $AllDeclaredEmpty = $HasPackageMetadata -and $DeclaredArchives.Count -eq 0 -and -not $HasDynamicDownloadableArchive
  $Availability = if ($EmbeddedArchiveCount -gt 0) {
    'Embedded'
  } elseif ($HasSidecarData) {
    'SidecarData'
  } elseif ($HasOnlinePackages) {
    'OnlinePackages'
  } elseif ($DeclaredArchives.Count -gt 0 -or -not $HasPackageMetadata) {
    'MissingFiles'
  } elseif ($AllDeclaredEmpty) {
    'IntentionallyEmpty'
  } else {
    'MissingFiles'
  }

  [pscustomobject][ordered]@{
    Availability                  = $Availability
    EmbeddedPackageArchiveCount   = $EmbeddedArchiveCount
    DeclaredPackageArchiveCount   = $DeclaredArchives.Count
    HasOnlinePackages             = $HasOnlinePackages
    HasSidecarData                = $HasSidecarData
    HasMissingFiles               = $Availability -eq 'MissingFiles'
    IsIntentionallyEmpty          = $Availability -eq 'IntentionallyEmpty'
    SidecarCandidates             = [string[]]$SidecarCandidates.ToArray()
    RepositoryUrls                = [string[]]$RepositoryUrl
    DeclaredArchiveReferences     = [object[]]$DeclaredArchives
    MissingArchiveReferences      = if ($Availability -eq 'MissingFiles') { [object[]]$DeclaredArchives } else { [object[]]@() }
    HasDynamicDownloadableArchive = $HasDynamicDownloadableArchive
    BuilderOfflineOnly            = $OfflineOnly
  }
}

function ConvertTo-QtInstallerFrameworkComparableVersion {
  <#
  .SYNOPSIS
    Convert the numeric prefix of an embedded Qt IFW version into System.Version.
  .PARAMETER Version
    Embedded framework or PE version text. Prerelease suffixes are ignored for catalog routing.
  #>
  [OutputType([version])]
  param ([AllowNull()][string]$Version)
  if ($Version -match '^(?<value>[0-9]+(?:\.[0-9]+){1,3})') { return [version]$Matches.value }
  return $null
}

function Resolve-QtInstallerFrameworkFormatProfile {
  <#
  .SYNOPSIS
    Select a catalog profile from explicit version and validated index structure.
  .PARAMETER Stream
    Caller-owned stream used by every candidate package-index route.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][pscustomobject]$VersionEvidence,
    [System.IO.Stream]$Stream
  )

  $ComparableVersion = ConvertTo-QtInstallerFrameworkComparableVersion -Version $VersionEvidence.FrameworkVersion
  $SelectedProfile = $null
  if ($ComparableVersion) {
    if ($ComparableVersion -lt [version]'1.2.0') {
      throw "Qt Installer Framework version '$($VersionEvidence.FrameworkVersion)' predates the supported 1.2 binary format"
    }
    foreach ($Candidate in @($Script:QtInstallerFrameworkCatalog.Profiles)) {
      $Minimum = [version]$Candidate.MinimumVersion
      $Maximum = if ($Candidate.MaximumVersionExclusive) { [version]$Candidate.MaximumVersionExclusive } else { $null }
      if ($ComparableVersion -ge $Minimum -and (-not $Maximum -or $ComparableVersion -lt $Maximum)) {
        $SelectedProfile = [pscustomobject]$Candidate
        break
      }
    }
  }

  $Candidates = if ($SelectedProfile) {
    @($SelectedProfile)
  } elseif ($ComparableVersion -and $ComparableVersion -ge [version]'4.12.0') {
    @([pscustomobject]$Script:QtInstallerFrameworkCatalog.CompatibilityProfiles.Modern)
  } else {
    @(
      [pscustomobject]$Script:QtInstallerFrameworkCatalog.CompatibilityProfiles.Modern
      [pscustomobject]$Script:QtInstallerFrameworkCatalog.CompatibilityProfiles.Legacy
    )
  }

  $Validated = [System.Collections.Generic.List[object]]::new()
  foreach ($Candidate in $Candidates) {
    $HandlerName = Get-QtInstallerFrameworkRouteHandler -Category PackageIndex -Route $Candidate.PackageIndexRoute
    try {
      $Collections = @(& $HandlerName -Path $Path -Layout $Layout -Stream $Stream)
      $Validated.Add([pscustomobject]@{ Profile = $Candidate; Collections = $Collections; SelectionEvidence = 'Catalog version and complete package-index validation' })
    } catch {
      if ($SelectedProfile) { throw }
    }
  }

  if ($Validated.Count -eq 0) { throw 'No Qt Installer Framework catalog profile validated the package index' }
  if ($Validated.Count -gt 1) {
    # The 2.0 overhaul retained the count/name/range index framing. For the unversioned 1.2
    # launcher, use source-defined configuration key generations to disambiguate the meaning of
    # the otherwise byte-compatible primary index.
    $ConfigText = [Text.StringBuilder]::new()
    foreach ($Segment in @($Layout.MetaResourceSegments)) {
      if ($Segment.Length -gt $QTIFW_MAX_TEXT_EVIDENCE_BYTES) { continue }
      $null = $ConfigText.Append([Text.Encoding]::Latin1.GetString((Read-QtInstallerFrameworkBytes -Stream $Stream -Offset $Segment.Start -Count $Segment.Length)))
    }
    $HasLegacyKeys = $ConfigText.ToString() -match 'Uninstaller(Name|IniFile)'
    $HasModernKeys = $ConfigText.ToString() -match 'MaintenanceTool(Name|IniFile)|ProductUUID|DisableCommandLineInterface'
    $SelectedGeneration = if ($HasLegacyKeys -and -not $HasModernKeys) {
      'LegacyComponentIndex'
    } elseif ($HasModernKeys -and -not $HasLegacyKeys) {
      'BinaryContent'
    } else {
      throw 'The unversioned Qt Installer Framework package index is structurally ambiguous between legacy and modern routes'
    }
    $Selected = @($Validated | Where-Object { $_.Profile.FormatGeneration -eq $SelectedGeneration } | Select-Object -First 1)
    if (-not $Selected) { throw 'The Qt Installer Framework package index is ambiguous between legacy and modern routes' }
    if ($SelectedGeneration -eq 'LegacyComponentIndex') {
      # Qt IFW 1.2 predates the embedded IFW version string. A complete ComponentIndex plus the
      # source-defined legacy config names is enough to select the normal known 1.x profile.
      $Selected[0].Profile = [pscustomobject](@($Script:QtInstallerFrameworkCatalog.Profiles | Where-Object Id -EQ 'ifw-1.x-legacy')[0])
    }
    $Selected[0].SelectionEvidence = if ($HasLegacyKeys -and -not $HasModernKeys) { 'Legacy configuration keys disambiguate the byte-compatible 1.x component index.' } else { 'Modern configuration keys disambiguate the byte-compatible 2.0+ resource-collection index.' }
    return $Selected[0]
  }
  return $Validated[0]
}

function Get-QtInstallerFrameworkFormatInfoInternal {
  <#
  .SYNOPSIS
    Resolve one validated Qt IFW layout to its catalog profile and internal parse context.
  .PARAMETER Path
    Resolved path to the installer or separate binary-content file.
  .PARAMETER Layout
    Validated common binary-content trailer and rebased segment ranges.
  .PARAMETER Stream
    Caller-owned stream shared by all route readers.
  .PARAMETER PELayout
    Cached PE layout, or null for DAT content.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][pscustomobject]$Layout,
    [Parameter(Mandatory)][System.IO.Stream]$Stream,
    [AllowNull()][pscustomobject]$PELayout,
    [switch]$IncludeCliMarkers
  )

  $VersionEvidence = Get-QtInstallerFrameworkVersionEvidence -Path $Path -Layout $Layout -Stream $Stream -PELayout $PELayout -IncludeCliMarkers:$IncludeCliMarkers
  $ResolutionError = $null
  try {
    $Resolution = Resolve-QtInstallerFrameworkFormatProfile -Path $Path -Layout $Layout -VersionEvidence $VersionEvidence -Stream $Stream
  } catch {
    $ResolutionError = $_.Exception.Message
    $ComparableVersion = ConvertTo-QtInstallerFrameworkComparableVersion -Version $VersionEvidence.FrameworkVersion
    $Compatibility = if ($ComparableVersion -and $ComparableVersion -lt [version]'2.0.0') { $Script:QtInstallerFrameworkCatalog.CompatibilityProfiles.Legacy } else { $Script:QtInstallerFrameworkCatalog.CompatibilityProfiles.Modern }
    $Resolution = [pscustomobject]@{ Profile = [pscustomobject]$Compatibility; Collections = @(); SelectionEvidence = 'No package-index route validated completely.' }
  }
  $Operations = @()
  if (-not $ResolutionError) {
    try {
      $Operations = @(Get-QtInstallerFrameworkOperation -Path $Path -Layout $Layout -Stream $Stream)
    } catch {
      $ResolutionError = "The performed-operation route is malformed: $($_.Exception.Message)"
    }
  }
  $SelectedProfile = $Resolution.Profile
  # Validate every selected route before exposing a supported profile. Most generations share
  # physical readers, but the route IDs preserve source-level semantics and capability boundaries.
  foreach ($RouteCategory in @(
      @{ Category = 'Trailer'; Route = $SelectedProfile.TrailerRoute },
      @{ Category = 'Metadata'; Route = $SelectedProfile.MetadataRoute },
      @{ Category = 'PackageIndex'; Route = $SelectedProfile.PackageIndexRoute },
      @{ Category = 'Payload'; Route = $SelectedProfile.PayloadRoute },
      @{ Category = 'Config'; Route = $SelectedProfile.ConfigRoute },
      @{ Category = 'Interface'; Route = $SelectedProfile.InterfaceRoute }
    )) {
    $null = Get-QtInstallerFrameworkRouteHandler -Category $RouteCategory.Category -Route $RouteCategory.Route
  }
  $Warnings = [System.Collections.Generic.List[object]]::new()
  if (-not $VersionEvidence.FrameworkVersion) {
    $Warnings.Add('No source-defined Qt IFW version marker was found; the framework version is reported as a structurally validated range.')
  }
  if ($VersionEvidence.ScanWasLimited) { $Warnings.Add('The launcher version scan reached its bounded limit before the complete executable prefix was inspected.') }
  if ($SelectedProfile.IsFallback) { $Warnings.Add('The Qt IFW media uses a structurally compatible fallback profile; release-specific capabilities require review.') }
  if ($ResolutionError) { $Warnings.Add("The Qt IFW format route is unsupported or malformed: $ResolutionError") }
  if ($Layout.MagicMarkerName -ne 'Installer') { $Warnings.Add("The Qt IFW media role is '$($Layout.MagicMarkerName)', not Installer; manifest metadata projection is diagnostic only.") }

  $MetadataResources = @()
  $TextResources = @()
  if (-not $ResolutionError) {
    $MetadataHandler = Get-QtInstallerFrameworkRouteHandler -Category Metadata -Route $SelectedProfile.MetadataRoute
    if ($MetadataHandler -ceq 'Get-QtInstallerFrameworkMetadataResource') {
      $Combined = Get-QtInstallerFrameworkMetadataBundle -Path $Path -Layout $Layout -Collection @($Resolution.Collections) -PackageIndexRoute $SelectedProfile.PackageIndexRoute -Stream $Stream
      $MetadataResources = @($Combined.XmlResources)
      $TextResources = @($Combined.TextResources)
    } else {
      $MetadataResources = @(& $MetadataHandler -Path $Path -Layout $Layout -Collection @($Resolution.Collections) -PackageIndexRoute $SelectedProfile.PackageIndexRoute -Stream $Stream)
      $TextResources = @(Get-QtInstallerFrameworkMetadataTextResource -Path $Path -Layout $Layout -Collection @($Resolution.Collections) -PackageIndexRoute $SelectedProfile.PackageIndexRoute -Stream $Stream)
    }
  }
  $PackageMetadata = @(Get-QtInstallerFrameworkPackageManifestInfo -Resource $MetadataResources)
  $RepositoryUrls = @(Get-QtInstallerFrameworkRepositoryUrl -Resource $MetadataResources)
  $HasDynamicDownloadableArchive = @($TextResources | Where-Object { [string]$_.Text -match '\baddDownloadableArchive\s*\(' }).Count -gt 0
  $BuilderModes = @($TextResources | Where-Object Kind -CEQ 'BuilderOfflineMode')
  $OfflineOnly = if ($Layout.MagicMarkerName -eq 'Installer' -and $BuilderModes.Count -eq 1) { $BuilderModes[0].OfflineOnly }
  $PayloadInfo = Get-QtInstallerFrameworkPayloadAvailabilityInfo -Path $Path -Layout $Layout -Collection @($Resolution.Collections) -PackageMetadata $PackageMetadata -RepositoryUrl $RepositoryUrls -HasDynamicDownloadableArchive $HasDynamicDownloadableArchive -OfflineOnly $OfflineOnly
  if (-not $ResolutionError) {
    switch ($PayloadInfo.Availability) {
      'OnlinePackages' {
        if ($OfflineOnly -eq $false -and $RepositoryUrls.Count -eq 0) {
          $Warnings.Add('The Qt IFW builder enabled online package retrieval, but no repository URLs were identified in the embedded metadata.')
        } else {
          $Warnings.Add('Package payloads are supplied by the configured online repository and are not embedded in this media.')
        }
      }
      'SidecarData' { $Warnings.Add('Package payloads are stored in a separate Qt IFW DAT sidecar; provide it to Expand-QtInstallerFramework with -DataPath.') }
      'MissingFiles' { $Warnings.Add('Package metadata declares or implies external payload files, but no embedded, sidecar, or online repository source was resolved.') }
      'IntentionallyEmpty' { $Warnings.Add('Package metadata is present but declares no package archives; this media is intentionally payload-free.') }
    }
  }

  if ($VersionEvidence.FrameworkVersion -and $VersionEvidence.PEFileVersion) {
    $Embedded = ConvertTo-QtInstallerFrameworkComparableVersion $VersionEvidence.FrameworkVersion
    $PE = ConvertTo-QtInstallerFrameworkComparableVersion $VersionEvidence.PEFileVersion
    if ($Embedded -and $PE -and ($Embedded.Major -ne $PE.Major -or $Embedded.Minor -ne $PE.Minor)) {
      $Warnings.Add("The embedded IFW version '$($VersionEvidence.FrameworkVersion)' conflicts with PE FileVersion '$($VersionEvidence.PEFileVersion)'; the embedded source marker takes precedence.")
    }
  }
  $PESubsystem = try { Get-QtInstallerFrameworkPESubsystemInfo -Path $Path -PELayout $PELayout } catch { $null }

  [pscustomobject][ordered]@{
    Path                         = $Path
    IsQtInstallerFramework       = $true
    IsSupported                  = -not [bool]$ResolutionError
    FormatGeneration             = $SelectedProfile.FormatGeneration
    FormatProfileId              = $SelectedProfile.Id
    FrameworkVersion             = $VersionEvidence.FrameworkVersion
    FrameworkVersionSource       = $VersionEvidence.FrameworkVersionSource
    FrameworkVersionRange        = $SelectedProfile.FrameworkVersionRange
    QtRuntimeVersion             = $VersionEvidence.QtRuntimeVersion
    MediaRole                    = $Layout.MagicMarkerName
    CookieKind                   = $Layout.CookieKind
    PESubsystem                  = $PESubsystem
    TrailerRoute                 = $SelectedProfile.TrailerRoute
    MetadataRoute                = $SelectedProfile.MetadataRoute
    PackageIndexRoute            = $SelectedProfile.PackageIndexRoute
    PayloadRoute                 = $SelectedProfile.PayloadRoute
    ConfigRoute                  = $SelectedProfile.ConfigRoute
    InterfaceRoute               = $SelectedProfile.InterfaceRoute
    VersionEvidenceRoute         = $SelectedProfile.VersionEvidenceRoute
    CatalogVersion               = [int]$Script:QtInstallerFrameworkCatalog.CatalogVersion
    SupportsProductUuid          = [bool]$SelectedProfile.SupportsProductUuid
    SupportsCommandLineInterface = [bool]$SelectedProfile.SupportsCommandLineInterface
    SupportsLibArchive           = [bool]$SelectedProfile.SupportsLibArchive
    PayloadAvailability          = $PayloadInfo.Availability
    PayloadAvailabilityEvidence  = $PayloadInfo
    PackageMetadata              = [object[]]$PackageMetadata
    RepositoryUrls               = [string[]]$RepositoryUrls
    Capabilities                 = [pscustomobject]@{
      ProductUuid          = [bool]$SelectedProfile.SupportsProductUuid
      CommandLineInterface = [bool]$SelectedProfile.SupportsCommandLineInterface
      LibArchive           = [bool]$SelectedProfile.SupportsLibArchive
    }
    IsFallback                   = [bool]$SelectedProfile.IsFallback
    Evidence                     = [pscustomobject]@{
      EmbeddedVersionText         = $VersionEvidence.MatchedText
      PEFileVersion               = $VersionEvidence.PEFileVersion
      VersionScanLength           = $VersionEvidence.ScanLength
      MagicMarker                 = $Layout.MagicMarker
      MagicCookie                 = $Layout.MagicCookie
      PrimaryIndexSegment         = $Layout.PrimaryIndexSegment
      CollectionCount             = @($Resolution.Collections).Count
      EmbeddedPackageArchiveCount = $PayloadInfo.EmbeddedPackageArchiveCount
      DeclaredPackageArchiveCount = $PayloadInfo.DeclaredPackageArchiveCount
      OperationCount              = $Operations.Count
      ProfileSelection            = $Resolution.SelectionEvidence
    }
    Diagnostics                  = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata)
    Layout                       = $Layout
    PackageCollections           = @($Resolution.Collections)
    Operations                   = @($Operations)
    MetadataResources            = @($MetadataResources)
    TextResources                = @($TextResources)
    CliMarkersScanned            = [bool]$VersionEvidence.CliMarkersScanned
    PrecomputedCliMarkers        = [string[]]$VersionEvidence.FoundCliMarkers
  }
}

function Get-QtInstallerFrameworkProbe {
  <#
  .SYNOPSIS
    Recognize Qt IFW and distinguish executable installers from companion media.
  .PARAMETER Path
    Installer or companion file to probe. Only an absent cookie is a mismatch.
  #>
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Path)

  try { $Format = Get-QtInstallerFrameworkFormatInfo -Path $Path }
  catch {
    if ($_.Exception.GetBaseException().Message -cne 'No Qt Installer Framework magic cookie was found near the end of the file') { throw }
    return [pscustomobject]@{ Applicability = 'mismatch'; Role = $null; Unsupported = $false; Context = $null }
  }
  $Role = if ($Format.MediaRole -eq 'Installer' -and $Format.CookieKind -eq 'Executable') { 'outer' } else { 'nested' }
  [pscustomobject]@{ Applicability = 'match'; Role = $Role; Unsupported = -not $Format.IsSupported; Context = $Format }
}

function Get-QtInstallerFrameworkFormatInfo {
  <#
  .SYNOPSIS
    Identify the Qt IFW binary generation, framework version, media role, and parser routes.
  .PARAMETER Path
    Path to a Qt IFW executable or DAT binary.
  .OUTPUTS
    Format routes, version evidence, package declarations, repository URLs, and precise payload availability without internal stream-bound parse objects.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Position = 0, ValueFromPipeline, Mandatory)][string]$Path)
  process {
    $InstallerPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
    $Stream = [IO.File]::Open($InstallerPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $Layout = Get-QtInstallerFrameworkBinaryLayout -Path $InstallerPath -Stream $Stream
      if ($Layout.MagicMarkerName -eq 'Unknown') { throw "Unsupported Qt Installer Framework magic marker: $($Layout.MagicMarker)" }
      $PELayout = try { Get-PELayout -Stream $Stream } catch { $null }
      $Result = Get-QtInstallerFrameworkFormatInfoInternal -Path $InstallerPath -Layout $Layout -Stream $Stream -PELayout $PELayout
      # Internal parse objects are omitted from the public diagnostic contract.
      foreach ($PropertyName in @('Layout', 'PackageCollections', 'Operations', 'MetadataResources', 'TextResources', 'CliMarkersScanned', 'PrecomputedCliMarkers')) { $Result.PSObject.Properties.Remove($PropertyName) }
      return $Result
    } finally {
      $Stream.Dispose()
    }
  }
}

function Get-QtInstallerFrameworkAnalysisContext {
  <#
  .SYNOPSIS
    Parse each Qt IFW structural layer once for one top-level metadata operation.
  .PARAMETER Path
    Path to an installer-role Qt IFW executable.
  #>
  [OutputType([pscustomobject])]
  param ([Parameter(Mandatory)][string]$Path)
  $InstallerPath = Resolve-InstallerFileSystemPath -Path $Path -PathType Leaf
  $Stream = [IO.File]::Open($InstallerPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  try {
    $Layout = Get-QtInstallerFrameworkBinaryLayout -Path $InstallerPath -Stream $Stream
    $PELayout = try { Get-PELayout -Stream $Stream } catch { $null }
    $FormatInfo = Get-QtInstallerFrameworkFormatInfoInternal -Path $InstallerPath -Layout $Layout -Stream $Stream -PELayout $PELayout -IncludeCliMarkers
    if (-not $FormatInfo.IsSupported) { throw (@($FormatInfo.Diagnostics).Message -join ' ') }
    $MetadataResources = @($FormatInfo.MetadataResources)
    $InstallerXmlResource = @($MetadataResources | Where-Object { $_.Root -eq 'Installer' } | Select-Object -First 1)
    $InstallerConfig = if ($InstallerXmlResource) {
      $ConfigHandler = Get-QtInstallerFrameworkRouteHandler -Category Config -Route $FormatInfo.ConfigRoute
      & $ConfigHandler -Xml $InstallerXmlResource[0].Xml
    } else {
      $null
    }
    if ($InstallerConfig -and $FormatInfo.PackageIndexRoute -eq 'component-index-v1' -and [string]::IsNullOrWhiteSpace($InstallerConfig.ProductCode)) {
      $InstallerConfig.ProductCode = $InstallerConfig.PackageName
    }
    $InterfaceHandler = Get-QtInstallerFrameworkRouteHandler -Category Interface -Route $FormatInfo.InterfaceRoute
    $InterfaceInfo = & $InterfaceHandler -Path $InstallerPath -Layout $Layout -InstallerConfig $InstallerConfig -FormatInfo $FormatInfo -Stream $Stream -PELayout $PELayout
    [pscustomobject]@{
      Path                 = $InstallerPath
      Layout               = $Layout
      PELayout             = $PELayout
      FormatInfo           = $FormatInfo
      PackageCollections   = @($FormatInfo.PackageCollections)
      Operations           = @($FormatInfo.Operations)
      MetadataResources    = $MetadataResources
      TextResources        = @($FormatInfo.TextResources)
      InstallerXmlResource = if ($InstallerXmlResource) { $InstallerXmlResource[0] } else { $null }
      InstallerConfig      = $InstallerConfig
      InterfaceInfo        = $InterfaceInfo
    }
  } finally {
    $Stream.Dispose()
  }
}

function Get-QtInstallerFrameworkPESubsystemInfo {
  <#
  .SYNOPSIS
    Read the PE subsystem used by a Qt Installer Framework launcher
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [AllowNull()][pscustomobject]$PELayout
  )

  if (-not $PELayout) { return Get-PESubsystemInfo -Path $Path }
  [pscustomobject]@{
    Path        = $Path
    Subsystem   = $PELayout.Subsystem
    Name        = $PELayout.SubsystemName
    IsGui       = $PELayout.Subsystem -eq 2
    IsConsole   = $PELayout.Subsystem -in 3, 5, 7
    IsWindowsPE = $PELayout.Subsystem -in 2, 3
  }
}

function Get-QtInstallerFrameworkInterfaceInfo {
  <#
  .SYNOPSIS
    Detect whether a Qt Installer Framework binary contains the modern command-line interface
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .PARAMETER Layout
    The parsed IFW binary-content layout
  .PARAMETER InstallerConfig
    The parsed installer config metadata
  .PARAMETER Stream
    Optional caller-owned stream used for bounded launcher marker scanning.
  .PARAMETER PELayout
    Optional cached PE layout used for subsystem evidence.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path,

    [Parameter(HelpMessage = 'The parsed IFW binary-content layout')]
    [pscustomobject]$Layout,

    [Parameter(HelpMessage = 'The parsed installer config metadata')]
    [AllowNull()]
    [pscustomobject]$InstallerConfig,

    [AllowNull()]
    [pscustomobject]$FormatInfo,

    [System.IO.Stream]$Stream,

    [AllowNull()]
    [pscustomobject]$PELayout
  )

  if (-not $Layout) { $Layout = Get-QtInstallerFrameworkBinaryLayout -Path $Path }
  $RequiredOptionMarkers = @('accept-licenses', 'default-answer', 'confirm-command')
  $CommandMarkers = @('check-updates', 'create-offline', 'clear-cache')
  $FoundMarkers = [System.Collections.Generic.List[string]]::new()
  $Warnings = [System.Collections.Generic.List[object]]::new()
  $PESubsystemInfo = try {
    Get-QtInstallerFrameworkPESubsystemInfo -Path $Path -PELayout $PELayout
  } catch {
    $null
  }

  if ($FormatInfo -and $FormatInfo.InterfaceRoute -eq 'gui-launcher-v1') {
    # Releases before 4.0 do not implement commandlineinterface.cpp. Do not interpret unrelated
    # option literals in bundled Qt code as partial CLI evidence.
    $MarkerVariant = 'GUI'
  } elseif ($Layout.EndOfExecutable -le 0 -or $Layout.EndOfExecutable -gt $QTIFW_MAX_EXECUTABLE_SCAN_BYTES) {
    $MarkerVariant = 'Unknown'
    $Warnings.Add("The Qt IFW executable prefix is outside the $QTIFW_MAX_EXECUTABLE_SCAN_BYTES-byte static scan limit.")
  } else {
    $UsePrecomputed = $FormatInfo -and $FormatInfo.PSObject.Properties['CliMarkersScanned'] -and [bool]$FormatInfo.CliMarkersScanned
    if ($UsePrecomputed) {
      $MarkerMatches = @($FormatInfo.PrecomputedCliMarkers)
      if ($MarkerMatches) { $FoundMarkers.AddRange([string[]]$MarkerMatches) }
    } else {
      $OwnsStream = -not $PSBoundParameters.ContainsKey('Stream')
      if ($OwnsStream) { $Stream = [System.IO.File]::Open((Get-Item -Path $Path -Force -ErrorAction Stop).FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) }
      $OriginalPosition = $Stream.Position
      try {
        # CLI literals are compiled into the launcher. Stop at EndOfExecutable so packaged files cannot create false positives.
        $MarkerMatches = @(Find-QtInstallerFrameworkAsciiMarker -Stream $Stream -Length $Layout.EndOfExecutable -Marker @($RequiredOptionMarkers + $CommandMarkers))
        if ($MarkerMatches) { $FoundMarkers.AddRange([string[]]$MarkerMatches) }
      } finally {
        if ($OwnsStream) { $Stream.Dispose() } else { $Stream.Position = $OriginalPosition }
      }
    }

    $HasRequiredOptions = @($RequiredOptionMarkers | Where-Object { $FoundMarkers -contains $_ }).Count -eq $RequiredOptionMarkers.Count
    $FoundCommandCount = @($CommandMarkers | Where-Object { $FoundMarkers -contains $_ }).Count
    if ($HasRequiredOptions -and $FoundCommandCount -ge 2) {
      $MarkerVariant = 'CLI'
    } elseif ($FoundMarkers.Count -eq 0) {
      $MarkerVariant = 'GUI'
    } else {
      $MarkerVariant = 'Unknown'
      $Warnings.Add('The Qt IFW executable contains only partial command-line interface markers; validate silent support manually.')
    }
  }

  # The PE subsystem is the builder-selected launcher mode and therefore outranks string markers;
  # markers remain useful when the PE header cannot be parsed.
  $InterfaceVariant = if ($FormatInfo -and $FormatInfo.InterfaceRoute -eq 'gui-launcher-v1') {
    'GUI'
  } else {
    switch ($PESubsystemInfo.Name) {
      'WindowsCui' { 'CLI'; break }
      'WindowsGui' { 'GUI'; break }
      default { $MarkerVariant }
    }
  }
  if ($PESubsystemInfo -and $MarkerVariant -ne 'Unknown' -and $InterfaceVariant -ne $MarkerVariant) {
    $Warnings.Add("The PE subsystem identifies this as $InterfaceVariant, but embedded command markers suggest $MarkerVariant. The PE subsystem result takes precedence.")
  }

  $DisabledByConfig = if ($InstallerConfig) {
    ConvertTo-QtInstallerFrameworkBoolean -Value $InstallerConfig.DisableCommandLineInterface
  } else {
    $false
  }
  $CommandLineInterface = switch ($InterfaceVariant) {
    'CLI' { if ($DisabledByConfig) { 'Disabled' } else { 'Enabled' } }
    'GUI' { 'Unavailable' }
    default { 'Unknown' }
  }
  $SupportsSilentInstallation = $CommandLineInterface -eq 'Enabled'

  if ($InterfaceVariant -eq 'GUI') {
    $Warnings.Add((New-InstallerDiagnostic -Id 'QtIFW.Installability.GuiOnly' -Source 'QtInstallerFramework' -Message 'The Qt IFW launcher does not contain the modern command-line interface; GUI-only installers do not support WinGet-compatible silent installation.' -Kind Unsupported -Areas Installability -AffectedFields InstallerSwitches, InstallModes))
  } elseif ($DisabledByConfig) {
    $Warnings.Add((New-InstallerDiagnostic -Id 'QtIFW.Installability.CommandLineDisabled' -Source 'QtInstallerFramework' -Message 'The embedded IFW config disables the command-line interface, so silent installation and AllUsers scope overrides are unavailable.' -Kind Unsupported -Areas Installability -AffectedFields InstallerSwitches, InstallModes, Scope))
  }

  [pscustomobject]@{
    InterfaceVariant            = $InterfaceVariant
    CommandLineInterface        = $CommandLineInterface
    HasCommandLineInterface     = $InterfaceVariant -eq 'CLI'
    CommandLineInterfaceEnabled = $CommandLineInterface -eq 'Enabled'
    SupportsSilentInstallation  = $SupportsSilentInstallation
    DisabledByConfig            = $DisabledByConfig
    Confidence                  = if ($InterfaceVariant -eq 'Unknown') { 'low' } else { 'high' }
    Evidence                    = [pscustomobject]@{
      ScanRange             = [pscustomobject]@{ Start = 0; Length = $Layout.EndOfExecutable }
      PESubsystem           = $PESubsystemInfo
      MarkerVariant         = $MarkerVariant
      RequiredOptionMarkers = $RequiredOptionMarkers
      CommandMarkers        = $CommandMarkers
      FoundMarkers          = $FoundMarkers.ToArray()
      SourceRule            = 'Qt IFW 4.0+ may include the command-line interface; within that generation the Windows CUI subsystem identifies the headless launcher and DisableCommandLineInterface can disable it.'
      InterfaceRoute        = if ($FormatInfo) { $FormatInfo.InterfaceRoute } else { $null }
    }
    Diagnostics                 = @(ConvertTo-InstallerDiagnostic -InputObject @($Warnings.ToArray()) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata)
  }
}

function Get-QtInstallerFrameworkInstallLocationInfo {
  <#
  .SYNOPSIS
    Determine whether a Qt Installer Framework CLI requires an explicit installation root
  .PARAMETER InstallerConfig
    The parsed installer config metadata
  .PARAMETER InterfaceInfo
    Static Qt IFW CLI/GUI interface evidence
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(HelpMessage = 'The parsed installer config metadata')]
    [AllowNull()]
    [pscustomobject]$InstallerConfig,

    [Parameter(HelpMessage = 'Static Qt IFW CLI/GUI interface evidence')]
    [AllowNull()]
    [pscustomobject]$InterfaceInfo
  )

  # IFW's CLI fails an empty targetDir check unless --root supplies a concrete path.
  $DefaultTargetDir = if ($InstallerConfig) { [string]$InstallerConfig.TargetDir } else { $null }
  $HasDefaultTargetDir = -not [string]::IsNullOrWhiteSpace($DefaultTargetDir)
  $SupportsSilentInstallation = [bool]$InterfaceInfo.SupportsSilentInstallation
  $RequiresExplicitInstallLocation = if ($SupportsSilentInstallation) { -not $HasDefaultTargetDir } else { $null }

  [pscustomobject]@{
    DefaultTargetDir                = $DefaultTargetDir
    HasDefaultTargetDir             = $HasDefaultTargetDir
    RequiresExplicitInstallLocation = $RequiresExplicitInstallLocation
    InstallLocationSwitch           = '--root "<INSTALLPATH>"'
    Evidence                        = [pscustomobject]@{
      SourceRule  = 'CommandLineInterface::setTargetDir uses --root when supplied and otherwise uses the embedded TargetDir; an empty target fails targetDirWarning.'
      ConfigKey   = 'TargetDir'
      ConfigValue = $DefaultTargetDir
    }
  }
}

function Get-QtInstallerFrameworkUpgradeInfo {
  <#
  .SYNOPSIS
    Determine whether a Qt Installer Framework installer can overwrite an existing IFW installation
  .PARAMETER InstallerConfig
    The parsed installer config metadata
  .PARAMETER InstallLocationInfo
    Static Qt IFW install-location evidence
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(HelpMessage = 'The parsed installer config metadata')]
    [AllowNull()]
    [pscustomobject]$InstallerConfig,

    [Parameter(HelpMessage = 'Static Qt IFW install-location evidence')]
    [AllowNull()]
    [pscustomobject]$InstallLocationInfo
  )

  $MaintenanceToolName = if ($InstallerConfig -and -not [string]::IsNullOrWhiteSpace($InstallerConfig.MaintenanceToolName)) {
    [string]$InstallerConfig.MaintenanceToolName
  } else {
    'maintenancetool'
  }
  $TargetDir = if ($InstallLocationInfo) { [string]$InstallLocationInfo.DefaultTargetDir } else { $null }
  # PackageManagerCore refuses a target containing its maintenance tool; it does not overwrite an
  # existing installation as an in-place upgrade.
  $ExistingInstallationMarker = if ([string]::IsNullOrWhiteSpace($TargetDir)) {
    "<TARGETDIR>\$MaintenanceToolName.exe"
  } else {
    "$($TargetDir.TrimEnd('/', '\'))\$MaintenanceToolName.exe"
  }

  [pscustomobject]@{
    SupportsExistingInstallationOverride = $false
    ExistingInstallationMarker           = $ExistingInstallationMarker
    RecommendedUpgradeBehavior           = 'uninstallPrevious'
    Evidence                             = [pscustomobject]@{
      SourceRule          = 'PackageManagerCore::installationAllowedToDirectory returns false when the configured maintenance-tool executable exists in the target directory.'
      MaintenanceToolName = $MaintenanceToolName
    }
  }
}

function Get-QtInstallerFrameworkScopeInfo {
  <#
  .SYNOPSIS
    Determine IFW Apps and Features scope from source-compatible AllUsers behavior
  .PARAMETER InstallerConfig
    The parsed installer config metadata
  .PARAMETER TextResource
    Bounded text resources used as additional static evidence
  .PARAMETER InterfaceInfo
    Static Qt IFW CLI/GUI interface evidence
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(HelpMessage = 'The parsed installer config metadata')]
    [AllowNull()]
    [pscustomobject]$InstallerConfig,

    [Parameter(HelpMessage = 'Bounded text resources used as additional static evidence')]
    [object[]]$TextResource = @(),

    [Parameter(HelpMessage = 'Static Qt IFW CLI/GUI interface evidence')]
    [AllowNull()]
    [pscustomobject]$InterfaceInfo
  )

  if (-not $InstallerConfig) {
    return [pscustomobject]@{
      Scope                            = $null
      DefaultScope                     = $null
      SupportedScopes                  = @()
      SupportsUserScope                = $false
      SupportsMachineScope             = $false
      SupportsDualScope                = $false
      SupportsCommandLineScopeOverride = $false
      UserScopeSwitch                  = $null
      MachineScopeSwitch               = $null
      DisableCommandLineInterface      = $null
      Evidence                         = [pscustomobject]@{
        RegisterPathRule               = 'IFW registerPath writes HKLM only when AllUsers == true; otherwise it writes HKCU.'
        DefaultScopeReason             = 'No installer-config metadata was available.'
        AllUsersMentionSources         = @()
        AllUsersTrueAssignmentSources  = @()
        AllUsersFalseAssignmentSources = @()
        RequiresAdminRightsSources     = @()
      }
    }
  }

  $DisableCommandLineInterface = ConvertTo-QtInstallerFrameworkBoolean -Value $InstallerConfig.DisableCommandLineInterface
  # AllUsers determines whether IFW writes its registration under HKLM or HKCU. A functioning CLI
  # can override this value; resource mentions alone do not prove unconditional script behavior.
  $AllUsersRaw = if ($InstallerConfig.RawValues.Contains('AllUsers')) { $InstallerConfig.RawValues['AllUsers'] } else { $null }
  $AllUsersDefault = $AllUsersRaw -ceq 'true'
  $DefaultScope = if ($AllUsersDefault) { 'machine' } else { 'user' }
  $SupportsCommandLineScopeOverride = [bool]$InterfaceInfo.SupportsSilentInstallation -and -not $DisableCommandLineInterface
  $SupportedScopes = if ($SupportsCommandLineScopeOverride) { @('user', 'machine') } else { @($DefaultScope) }

  $AllUsersMentionSources = [System.Collections.Generic.List[string]]::new()
  $AllUsersTrueAssignmentSources = [System.Collections.Generic.List[string]]::new()
  $AllUsersFalseAssignmentSources = [System.Collections.Generic.List[string]]::new()
  $RequiresAdminRightsSources = [System.Collections.Generic.List[string]]::new()
  # Preserve script/config mentions as evidence for manual control-flow review without allowing
  # those strings to replace the explicit default from installer config.
  foreach ($Resource in @($TextResource)) {
    $Text = [string]$Resource.Text
    if ($Text -match '(?i)\bAllUsers\b') { $AllUsersMentionSources.Add([string]$Resource.Source) }
    if ($Text -match '(?i)\bAllUsers\s*=\s*["'']?true\b|setValue\s*\(\s*["'']AllUsers["'']\s*,\s*["'']true["'']\s*\)') {
      $AllUsersTrueAssignmentSources.Add([string]$Resource.Source)
    }
    if ($Text -match '(?i)\bAllUsers\s*=\s*["'']?false\b|setValue\s*\(\s*["'']AllUsers["'']\s*,\s*["'']false["'']\s*\)') {
      $AllUsersFalseAssignmentSources.Add([string]$Resource.Source)
    }
    if ($Text -match '(?i)<RequiresAdminRights>\s*true\s*</RequiresAdminRights>') {
      $RequiresAdminRightsSources.Add([string]$Resource.Source)
    }
  }

  [pscustomobject]@{
    Scope                            = $DefaultScope
    DefaultScope                     = $DefaultScope
    SupportedScopes                  = $SupportedScopes
    SupportsUserScope                = $SupportedScopes -contains 'user'
    SupportsMachineScope             = $SupportedScopes -contains 'machine'
    SupportsDualScope                = $SupportedScopes.Count -gt 1
    SupportsCommandLineScopeOverride = $SupportsCommandLineScopeOverride
    UserScopeSwitch                  = if ($SupportsCommandLineScopeOverride) { 'AllUsers=false' } else { $null }
    MachineScopeSwitch               = if ($SupportsCommandLineScopeOverride) { 'AllUsers=true' } else { $null }
    DisableCommandLineInterface      = $DisableCommandLineInterface
    Evidence                         = [pscustomobject]@{
      RegisterPathRule               = 'IFW registerPath writes HKLM only when AllUsers == true; otherwise it writes HKCU.'
      DefaultScopeReason             = if ($AllUsersDefault) { 'Embedded/user-defined AllUsers value is true.' } else { 'No embedded/user-defined AllUsers=true value was found; IFW defaults to HKCU ARP.' }
      AllUsersRawValue               = $AllUsersRaw
      AllUsersMentionSources         = @($AllUsersMentionSources | Select-Object -Unique)
      AllUsersTrueAssignmentSources  = @($AllUsersTrueAssignmentSources | Select-Object -Unique)
      AllUsersFalseAssignmentSources = @($AllUsersFalseAssignmentSources | Select-Object -Unique)
      RequiresAdminRightsSources     = @($RequiresAdminRightsSources | Select-Object -Unique)
      InterfaceVariant               = $InterfaceInfo.InterfaceVariant
      CommandLineInterface           = $InterfaceInfo.CommandLineInterface
    }
  }
}

function Get-QtInstallerFrameworkAppsAndFeaturesEffectInfo {
  <#
  .SYNOPSIS
    Reconstruct the Windows maintenance-tool ARP registration defined by Qt IFW.
  .DESCRIPTION
    PackageManagerCorePrivate::registerMaintenanceTool writes this entry directly rather than recording it as an UpdateOperation. The result is kept separate from performed-operation effects while sharing the same normalized registry-write shape.
  .PARAMETER InstallerConfig
    Parsed installer configuration containing ProductUUID, product metadata, target directory, and maintenance-tool settings.
  .PARAMETER Scope
    Installed scope that selects HKCU or HKLM.
  #>
  [OutputType([pscustomobject])]
  param (
    [AllowNull()][psobject]$InstallerConfig,
    [Parameter(Mandatory)][ValidateSet('user', 'machine')][string]$Scope
  )

  $Effects = [Collections.Generic.List[object]]::new()
  $RegistryWrites = [Collections.Generic.List[object]]::new()
  $Entries = [Collections.Generic.List[object]]::new()
  $Warnings = [Collections.Generic.List[object]]::new()
  if (-not $InstallerConfig) {
    return [pscustomobject][ordered]@{ Effects = @(); RegistryWrites = @(); Entries = @(); Diagnostics = @(ConvertTo-InstallerDiagnostic -InputObject @(@()) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata) }
  }

  $ProductCode = [string]$InstallerConfig.ProductCode
  if ([string]::IsNullOrWhiteSpace($ProductCode)) {
    return [pscustomobject][ordered]@{ Effects = @(); RegistryWrites = @(); Entries = @(); Diagnostics = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata) }
  }

  $Root = if ($Scope -eq 'machine') { 'HKLM' } else { 'HKCU' }
  $Key = "Software\Microsoft\Windows\CurrentVersion\Uninstall\$ProductCode"
  $MaintenanceToolName = [string]$InstallerConfig.MaintenanceToolName
  if ([string]::IsNullOrWhiteSpace($MaintenanceToolName)) { $MaintenanceToolName = 'maintenancetool' }
  if (-not $MaintenanceToolName.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $MaintenanceToolName += '.exe' }
  $MaintenanceTool = if ([string]::IsNullOrWhiteSpace([string]$InstallerConfig.TargetDir)) { $MaintenanceToolName } else { "$($InstallerConfig.TargetDir.TrimEnd('/','\'))\$MaintenanceToolName" }
  $SyntheticOperation = [pscustomobject]@{ Index = -1; Name = 'MaintenanceRegistration' }

  $Values = [ordered]@{
    DisplayName     = $InstallerConfig.DisplayName
    DisplayVersion  = $InstallerConfig.DisplayVersion
    DisplayIcon     = $MaintenanceTool
    Publisher       = $InstallerConfig.Publisher
    UrlInfoAbout    = $InstallerConfig.ProductUrl
    Comments        = $InstallerConfig.Title
    InstallLocation = $InstallerConfig.TargetDir
    UninstallString = "`"$MaintenanceTool`" --start-uninstaller"
    NoModify        = if ((ConvertTo-QtInstallerFrameworkBoolean -Value $InstallerConfig.SupportsModify) -eq $false) { 1 } else { 0 }
    NoRepair        = 1
  }
  foreach ($Pair in $Values.GetEnumerator()) {
    if ($null -eq $Pair.Value -or ($Pair.Value -is [string] -and [string]::IsNullOrWhiteSpace($Pair.Value))) { continue }
    $Type = if ($Pair.Key -in @('NoModify', 'NoRepair')) { 'DWord' } else { 'String' }
    $Write = New-QtInstallerFrameworkRegistryEffect -Operation $SyntheticOperation -Root $Root -Key $Key -Name $Pair.Key -Value $Pair.Value -Type $Type
    $RegistryWrites.Add($Write)
  }

  $Entry = [pscustomobject][ordered]@{
    ProductCode    = $ProductCode
    DisplayName    = $InstallerConfig.DisplayName
    DisplayVersion = $InstallerConfig.DisplayVersion
    Publisher      = $InstallerConfig.Publisher
    InstallerType  = 'exe'
  }
  $Entries.Add($Entry)
  $Effects.Add([pscustomobject][ordered]@{
      Category        = 'AppsAndFeatures'
      Action          = 'RegisterMaintenanceTool'
      Root            = $Root
      Key             = $Key
      ProductCode     = $ProductCode
      DisplayName     = $InstallerConfig.DisplayName
      DisplayVersion  = $InstallerConfig.DisplayVersion
      Publisher       = $InstallerConfig.Publisher
      InstallLocation = $InstallerConfig.TargetDir
      UninstallString = $Values.UninstallString
      Source          = 'PackageManagerCorePrivate::registerMaintenanceTool'
    })

  [pscustomobject][ordered]@{
    Effects        = [object[]]$Effects.ToArray()
    RegistryWrites = [object[]]$RegistryWrites.ToArray()
    Entries        = [object[]]$Entries.ToArray()
    Diagnostics    = @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings.ToArray()) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata)
  }
}

function Get-QtInstallerFrameworkInfo {
  <#
  .SYNOPSIS
    Get static metadata from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  .OUTPUTS
    Static installer metadata plus package-location evidence, decoded performed-operation effects, maintenance ARP evidence, KnownInstallerValues, verbatim JavaScriptResources with assignment-site values, and JavaScriptAnalysisInstructions. Returned JavaScript is untrusted evidence and is never executed.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    $Context = Get-QtInstallerFrameworkAnalysisContext -Path $Path
    $File = Get-Item -LiteralPath $Context.Path -Force -ErrorAction Stop
    $Layout = $Context.Layout
    $FormatInfo = $Context.FormatInfo
    if ($Layout.MagicMarkerName -eq 'Unknown') { throw "Unsupported Qt Installer Framework magic marker: $($Layout.MagicMarker)" }
    if ($FormatInfo.MediaRole -ne 'Installer') { throw "Qt Installer Framework media role '$($FormatInfo.MediaRole)' is not an installer; use Get-QtInstallerFrameworkFormatInfo for diagnostics" }

    # Recover structured metadata first, then derive interface, install-root, upgrade, and scope
    # evidence from one shared config object.
    $MetadataResources = @($Context.MetadataResources)
    $TextResources = @($Context.TextResources)
    $InstallerXmlResource = $Context.InstallerXmlResource
    $InstallerConfig = $Context.InstallerConfig
    $InterfaceInfo = $Context.InterfaceInfo
    $InstallLocationInfo = Get-QtInstallerFrameworkInstallLocationInfo -InstallerConfig $InstallerConfig -InterfaceInfo $InterfaceInfo
    $UpgradeInfo = Get-QtInstallerFrameworkUpgradeInfo -InstallerConfig $InstallerConfig -InstallLocationInfo $InstallLocationInfo
    $ScopeInfo = Get-QtInstallerFrameworkScopeInfo -InstallerConfig $InstallerConfig -TextResource $TextResources -InterfaceInfo $InterfaceInfo
    $KnownInstallerValues = if ($InstallerConfig) { $InstallerConfig.RawValues } else { [ordered]@{} }
    $JavaScriptResources = @(Get-QtInstallerFrameworkJavaScriptInfo -TextResource $TextResources -InstallerValues $KnownInstallerValues)
    $EffectScope = if ($ScopeInfo.Scope -in @('user', 'machine')) { $ScopeInfo.Scope } else { 'user' }
    $OperationEffectInfo = Get-QtInstallerFrameworkOperationEffectInfo -Operation $Context.Operations -Scope $EffectScope
    $AppsAndFeaturesEffectInfo = Get-QtInstallerFrameworkAppsAndFeaturesEffectInfo -InstallerConfig $InstallerConfig -Scope $EffectScope
    $RegistryWrites = [object[]]@($OperationEffectInfo.RegistryWrites) + [object[]]@($AppsAndFeaturesEffectInfo.RegistryWrites)
    $RegistryAssociationInfo = Get-InstallerRegistryAssociationInfo -RegistryWrite $RegistryWrites

    $Warnings = [System.Collections.Generic.List[object]]::new()
    foreach ($Diagnostic in @($FormatInfo.Diagnostics)) { $Warnings.Add($Diagnostic) }
    foreach ($Diagnostic in @($OperationEffectInfo.Diagnostics)) { $Warnings.Add($Diagnostic) }
    foreach ($Diagnostic in @($AppsAndFeaturesEffectInfo.Diagnostics)) { $Warnings.Add($Diagnostic) }
    foreach ($Diagnostic in @($RegistryAssociationInfo.Diagnostics)) { $Warnings.Add($Diagnostic) }
    if (-not $InstallerConfig) {
      $Warnings.Add('No IFW installer-config/config.xml metadata was recovered from the embedded resources.')
    } elseif ($FormatInfo.PackageIndexRoute -ne 'component-index-v1' -and [string]::IsNullOrWhiteSpace($InstallerConfig.ProductCode)) {
      $Warnings.Add('No embedded ProductUUID was found. Qt IFW generates the Windows uninstall key at install time unless a script/config sets ProductUUID.')
    }
    foreach ($Warning in @($InterfaceInfo.Diagnostics)) { $Warnings.Add($Warning) }
    if ($InstallLocationInfo.RequiresExplicitInstallLocation -eq $true) {
      $Warnings.Add('The embedded TargetDir is empty, so command-line installation requires --root with an absolute installation path.')
    }
    if ($ScopeInfo.Evidence.AllUsersTrueAssignmentSources -or $ScopeInfo.Evidence.AllUsersFalseAssignmentSources) {
      $Warnings.Add('Static resources mention AllUsers assignments. Confirm conditional script control flow before relying on the default scope.')
    }

    $QtUnresolved = [Collections.Generic.List[string]]::new()
    $QtArpProfile = if (-not $InstallerConfig) {
      $QtUnresolved.Add('ProductCode')
      $QtUnresolved.Add('AppsAndFeaturesEntries')
      New-InstallerArpProfile -State 'Unknown' -IdentityMode 'Unknown' -OwnerKind 'Unknown' -Source 'QtInstallerFramework' -UnresolvedFields @('ProductCode', 'AppsAndFeaturesEntries')
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$InstallerConfig.ProductCode)) {
      $QtEntry = New-InstallerArpEntry `
        -ProductCode $InstallerConfig.ProductCode `
        -DisplayName $InstallerConfig.DisplayName `
        -DisplayVersion $InstallerConfig.DisplayVersion `
        -Publisher $InstallerConfig.Publisher `
        -InstallerType 'exe' `
        -Scope $ScopeInfo.Scope
      New-InstallerArpProfile -State 'Present' -IdentityMode 'Single' -OwnerKind 'Product' -Source 'QtInstallerFramework' -Entries @($QtEntry)
    } elseif ($FormatInfo.PackageIndexRoute -ne 'component-index-v1' -and -not $FormatInfo.IsFallback -and $JavaScriptResources.Count -eq 0 -and
      -not ($FormatInfo.PayloadAvailabilityEvidence -and ($FormatInfo.PayloadAvailabilityEvidence.HasOnlinePackages -or $FormatInfo.PayloadAvailabilityEvidence.HasMissingFiles))) {
      $QtEntry = New-InstallerArpEntry `
        -ProductCode $null `
        -DisplayName $InstallerConfig.DisplayName `
        -DisplayVersion $InstallerConfig.DisplayVersion `
        -Publisher $InstallerConfig.Publisher `
        -InstallerType 'exe' `
        -Scope $ScopeInfo.Scope
      New-InstallerArpProfile -State 'Present' -IdentityMode 'RandomPerInstall' -OwnerKind 'Product' -Source 'QtInstallerFramework' -Entries @($QtEntry)
    } else {
      $QtUnresolved.Add('ProductCode')
      $QtEntry = New-InstallerArpEntry `
        -ProductCode $null `
        -DisplayName $InstallerConfig.DisplayName `
        -DisplayVersion $InstallerConfig.DisplayVersion `
        -Publisher $InstallerConfig.Publisher `
        -InstallerType 'exe' `
        -Scope $ScopeInfo.Scope
      New-InstallerArpProfile -State 'Present' -IdentityMode 'Unknown' -OwnerKind 'Product' -Source 'QtInstallerFramework' -Entries @($QtEntry) -UnresolvedFields @('ProductCode')
    }

    # Qt IFW's installer configuration is the authoritative source for the
    # maintenance-tool uninstall identity. Emit that evidence explicitly.
    [pscustomobject][ordered]@{
      Path                                 = $File.FullName
      InstallerType                        = 'exe'
      ProductCode                          = $InstallerConfig.ProductCode
      UpgradeCode                          = $null
      DisplayName                          = $InstallerConfig.DisplayName
      DisplayVersion                       = $InstallerConfig.DisplayVersion
      Publisher                            = $InstallerConfig.Publisher
      Scope                                = $ScopeInfo.Scope
      DefaultInstallLocation               = $InstallerConfig.TargetDir
      WritesAppsAndFeaturesEntry           = $true
      AppsAndFeaturesProductCode           = $InstallerConfig.ProductCode
      AppsAndFeaturesInstallerType         = 'exe'
      AppsAndFeaturesEntries               = [object[]]$AppsAndFeaturesEffectInfo.Entries
      Diagnostics                          = @(Merge-InstallerDiagnostics -Diagnostic @(ConvertTo-InstallerDiagnostic -InputObject @([object[]]$Warnings) -Source 'QtInstallerFramework' -Kind Incomplete -Areas Metadata))
      UnresolvedFields                     = [string[]]@($QtUnresolved.ToArray())
      ArpProfile                           = $QtArpProfile
      Family                               = 'Qt Installer Framework'
      BinaryMarker                         = $Layout.MagicMarkerName
      IsQtInstallerFramework               = $FormatInfo.IsQtInstallerFramework
      IsSupported                          = $FormatInfo.IsSupported
      FormatGeneration                     = $FormatInfo.FormatGeneration
      FormatProfileId                      = $FormatInfo.FormatProfileId
      FrameworkVersion                     = $FormatInfo.FrameworkVersion
      FrameworkVersionSource               = $FormatInfo.FrameworkVersionSource
      FrameworkVersionRange                = $FormatInfo.FrameworkVersionRange
      QtRuntimeVersion                     = $FormatInfo.QtRuntimeVersion
      MediaRole                            = $FormatInfo.MediaRole
      CookieKind                           = $FormatInfo.CookieKind
      TrailerRoute                         = $FormatInfo.TrailerRoute
      MetadataRoute                        = $FormatInfo.MetadataRoute
      PackageIndexRoute                    = $FormatInfo.PackageIndexRoute
      PayloadRoute                         = $FormatInfo.PayloadRoute
      ConfigRoute                          = $FormatInfo.ConfigRoute
      InterfaceRoute                       = $FormatInfo.InterfaceRoute
      VersionEvidenceRoute                 = $FormatInfo.VersionEvidenceRoute
      CatalogVersion                       = $FormatInfo.CatalogVersion
      SupportsProductUuid                  = $FormatInfo.SupportsProductUuid
      SupportsCommandLineInterface         = $FormatInfo.SupportsCommandLineInterface
      SupportsLibArchive                   = $FormatInfo.SupportsLibArchive
      PayloadAvailability                  = $FormatInfo.PayloadAvailability
      PayloadAvailabilityEvidence          = $FormatInfo.PayloadAvailabilityEvidence
      PackageMetadata                      = [object[]]$FormatInfo.PackageMetadata
      RepositoryUrls                       = [string[]]$FormatInfo.RepositoryUrls
      FormatCapabilities                   = $FormatInfo.Capabilities
      IsFallback                           = $FormatInfo.IsFallback
      FormatEvidence                       = $FormatInfo.Evidence
      InterfaceVariant                     = $InterfaceInfo.InterfaceVariant
      CommandLineInterface                 = $InterfaceInfo.CommandLineInterface
      HasCommandLineInterface              = $InterfaceInfo.HasCommandLineInterface
      CommandLineInterfaceEnabled          = $InterfaceInfo.CommandLineInterfaceEnabled
      SupportsSilentInstallation           = $InterfaceInfo.SupportsSilentInstallation
      DisableCommandLineInterface          = $InterfaceInfo.DisabledByConfig
      CommandLineInterfaceEvidence         = $InterfaceInfo.Evidence
      PESubsystem                          = $InterfaceInfo.Evidence.PESubsystem
      PackageName                          = $InstallerConfig.PackageName
      ProductUrl                           = $InstallerConfig.ProductUrl
      Title                                = $InstallerConfig.Title
      AdminTargetDir                       = $InstallerConfig.AdminTargetDir
      HasDefaultTargetDir                  = $InstallLocationInfo.HasDefaultTargetDir
      RequiresExplicitInstallLocation      = $InstallLocationInfo.RequiresExplicitInstallLocation
      InstallLocationSwitch                = $InstallLocationInfo.InstallLocationSwitch
      InstallLocationEvidence              = $InstallLocationInfo.Evidence
      SupportsExistingInstallationOverride = $UpgradeInfo.SupportsExistingInstallationOverride
      ExistingInstallationMarker           = $UpgradeInfo.ExistingInstallationMarker
      RecommendedUpgradeBehavior           = $UpgradeInfo.RecommendedUpgradeBehavior
      UpgradeEvidence                      = $UpgradeInfo.Evidence
      DefaultScope                         = $ScopeInfo.DefaultScope
      SupportedScopes                      = $ScopeInfo.SupportedScopes
      SupportsUserScope                    = $ScopeInfo.SupportsUserScope
      SupportsMachineScope                 = $ScopeInfo.SupportsMachineScope
      SupportsDualScope                    = $ScopeInfo.SupportsDualScope
      SupportsCommandLineScopeOverride     = $ScopeInfo.SupportsCommandLineScopeOverride
      UserScopeSwitch                      = $ScopeInfo.UserScopeSwitch
      MachineScopeSwitch                   = $ScopeInfo.MachineScopeSwitch
      ScopeEvidence                        = $ScopeInfo.Evidence
      StartMenuDir                         = $InstallerConfig.StartMenuDir
      MaintenanceToolName                  = $InstallerConfig.MaintenanceToolName
      MaintenanceToolIniFile               = $InstallerConfig.MaintenanceToolIniFile
      SupportsModify                       = $InstallerConfig.SupportsModify
      InstallerConfigSource                = if ($InstallerXmlResource) { $InstallerXmlResource.Source } else { $null }
      MetadataResourceCount                = $Layout.MetaResourceCount
      ResourceCollectionCount              = @($Context.PackageCollections).Count
      OperationCount                       = @($Context.Operations).Count
      Operations                           = @($Context.Operations)
      OperationEffects                     = [object[]]$OperationEffectInfo.Effects
      FileSystemEffects                    = [object[]]$OperationEffectInfo.FileSystemEffects
      RegistryWrites                       = $RegistryWrites
      RegistryAssociationInfo              = $RegistryAssociationInfo
      Protocols                            = [string[]]$RegistryAssociationInfo.Protocols
      FileExtensions                       = [string[]]$RegistryAssociationInfo.FileExtensions
      ProtocolEffects                      = [object[]]$RegistryAssociationInfo.ProtocolAssociations
      FileAssociationEffects               = [object[]]$RegistryAssociationInfo.FileExtensionAssociations
      ShortcutEffects                      = [object[]]$OperationEffectInfo.ShortcutEffects
      EnvironmentEffects                   = [object[]]$OperationEffectInfo.EnvironmentEffects
      ExecutionEffects                     = [object[]]$OperationEffectInfo.ExecutionEffects
      AppsAndFeaturesEffects               = [object[]]$AppsAndFeaturesEffectInfo.Effects
      MetadataRoots                        = @($MetadataResources | Select-Object -ExpandProperty Root -Unique)
      RawInstallerConfig                   = $InstallerConfig.RawValues
      KnownInstallerValues                 = $KnownInstallerValues
      JavaScriptCount                      = $JavaScriptResources.Count
      RequiresJavaScriptReview             = $JavaScriptResources.Count -gt 0
      JavaScriptResources                  = $JavaScriptResources
      JavaScriptAnalysisInstructions       = [string[]]$Script:QtInstallerFrameworkJavaScriptAnalysisInstructions
      ParserVersionInfo                    = [pscustomobject]@{
        Parser                = 'Dumplings.QtInstallerFramework'
        BinaryLayout          = $FormatInfo.FormatGeneration
        FormatProfileId       = $FormatInfo.FormatProfileId
        FrameworkVersion      = $FormatInfo.FrameworkVersion
        FrameworkVersionRange = $FormatInfo.FrameworkVersionRange
        TrailerRoute          = $FormatInfo.TrailerRoute
        MetadataRoute         = $FormatInfo.MetadataRoute
        PackageIndexRoute     = $FormatInfo.PackageIndexRoute
        PayloadRoute          = $FormatInfo.PayloadRoute
        ConfigRoute           = $FormatInfo.ConfigRoute
        InterfaceRoute        = $FormatInfo.InterfaceRoute
        VersionEvidenceRoute  = $FormatInfo.VersionEvidenceRoute
        CatalogVersion        = $FormatInfo.CatalogVersion
        CookieSearch          = 'Last 1 MiB'
        ScopeRule             = 'PackageManagerCorePrivate::registerPath'
        InterfaceRule         = 'PE subsystem plus DisableCommandLineInterface; executable-prefix markers are corroborating evidence'
        SourceReference       = 'Qt Installer Framework binarycontent.cpp, binaryformat.cpp, rcc.cpp, main.cpp, commandlineinterface.cpp, packagemanagercore.cpp, packagemanagercore_p.cpp'
      }
    }
  }
}

function Test-QtInstallerFrameworkCLI {
  <#
  .SYNOPSIS
    Test whether a Qt Installer Framework installer contains the modern command-line interface
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).InterfaceVariant -eq 'CLI'
  }
}

function Test-QtInstallerFrameworkSilentInstallation {
  <#
  .SYNOPSIS
    Test whether a Qt Installer Framework installer supports its command-line silent installation path
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).SupportsSilentInstallation
  }
}

function Test-QtInstallerFrameworkRequiresInstallLocation {
  <#
  .SYNOPSIS
    Test whether Qt IFW silent installation requires an explicit --root path
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).RequiresExplicitInstallLocation -eq $true
  }
}

function Test-QtInstallerFrameworkSupportsExistingInstallationOverride {
  <#
  .SYNOPSIS
    Test whether Qt IFW can install over an existing IFW installation in the target directory
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).SupportsExistingInstallationOverride
  }
}

function Read-UpgradeBehaviorFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the recommended WinGet upgrade behavior for a Qt IFW installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).RecommendedUpgradeBehavior
  }
}

function Read-ProductVersionFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the product version from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    $Info = Get-QtInstallerFrameworkInfo -Path $Path
    if ([string]::IsNullOrWhiteSpace($Info.DisplayVersion)) { throw 'The Qt Installer Framework installer does not expose a Version value' }
    return $Info.DisplayVersion
  }
}

function Read-ProductNameFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the package name from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    $Info = Get-QtInstallerFrameworkInfo -Path $Path
    if ([string]::IsNullOrWhiteSpace($Info.PackageName)) { throw 'The Qt Installer Framework installer does not expose a Name value' }
    return $Info.PackageName
  }
}

function Read-PublisherFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the publisher from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    $Info = Get-QtInstallerFrameworkInfo -Path $Path
    if ([string]::IsNullOrWhiteSpace($Info.Publisher)) { throw 'The Qt Installer Framework installer does not expose a Publisher value' }
    return $Info.Publisher
  }
}

function Read-ProductCodeFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the ProductUUID/uninstall key from a Qt Installer Framework installer when statically embedded
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    $Info = Get-QtInstallerFrameworkInfo -Path $Path
    if ([string]::IsNullOrWhiteSpace($Info.ProductCode)) { throw 'The Qt Installer Framework installer does not expose a deterministic ProductUUID value' }
    return $Info.ProductCode
  }
}

function Read-ScopeFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the default Apps and Features scope from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).DefaultScope
  }
}

function Read-SupportedScopesFromQtInstallerFramework {
  <#
  .SYNOPSIS
    Read the statically supported Apps and Features scopes from a Qt Installer Framework installer
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).SupportedScopes
  }
}

function Test-QtInstallerFrameworkDualScope {
  <#
  .SYNOPSIS
    Test whether a Qt Installer Framework installer exposes both user and machine ARP scope paths
  .PARAMETER Path
    The path to the Qt Installer Framework installer
  #>
  [OutputType([bool])]
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory, HelpMessage = 'The path to the Qt Installer Framework installer')]
    [string]$Path
  )

  process {
    (Get-QtInstallerFrameworkInfo -Path $Path).SupportsDualScope
  }
}

