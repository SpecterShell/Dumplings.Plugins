# Apply default function parameters
if ($DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $DumplingsDefaultParameterValues }
# Force stop on error
$ErrorActionPreference = 'Stop'
# Force stop on undefined variables or properties
Set-StrictMode -Version 3

$Script:DumplingsPluginConfiguration = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '../../Defaults.psd1')
$ManifestHeader = $Script:DumplingsPluginConfiguration.ManifestHeader

$Culture = $Script:DumplingsPluginConfiguration.Culture
$WinGetUserAgent = $Script:DumplingsPluginConfiguration.WinGetUserAgent
$WinGetBackupUserAgent = $Script:DumplingsPluginConfiguration.WinGetBackupUserAgent
$Script:WinGetSharedInstallerFiles = New-InstallerOrdinalDictionary
$Script:WinGetParserTelemetry = $null
# Expose the established cache variable as the same mutable dictionary while
# retaining a private reference that parent-module re-export cannot detach.
$WinGetInstallerFiles = $Script:WinGetSharedInstallerFiles

function Get-WinGetUpdateServiceCommand {
  param ([Collections.IDictionary]$Services, [string]$Capability, [string[]]$Name)

  if ($null -eq $Services -or $Services.get_Keys() -cnotcontains $Capability) { return }
  $Service = $Services[$Capability]
  if ($Service -isnot [Collections.IDictionary]) { throw "Update service '$Capability' must be a command map." }
  $Commands = @{}
  foreach ($CommandName in $Name) {
    $Command = $Service[$CommandName]
    if ($Command -isnot [scriptblock] -and $Command -isnot [Management.Automation.CommandInfo]) {
      throw "Update service '$Capability' must expose a callable '$CommandName'."
    }
    $Commands[$CommandName] = $Command
  }
  return $Commands
}

function New-WinGetManifestUpdateContext {
  <#
  .SYNOPSIS
    Own transient artifacts and cached evidence for one manifest update.
  .PARAMETER ManifestVersion
    Authoring schema selected for this operation from configuration or an explicit caller.
  .OUTPUTS
    An operation-local context. Never place this mutable object in shared storage.
  #>
  param ([ValidateNotNullOrWhiteSpace()][string]$ManifestVersion = (Get-WinGetAuthoringManifestVersion))
  $ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $ManifestVersion
  $Storage = Get-Variable DumplingsStorage -Scope Global -ValueOnly -ErrorAction SilentlyContinue
  $Performance = if ($Storage) { $Storage['__DumplingsPerformance'] } else { $null }
  if ($Performance -and $Performance.PSObject.Methods['RegisterStages']) {
    $Performance.RegisterStages([string[]]@('Download', 'Hash', 'Parsing', 'Manifest'))
  }
  return @{
    Files                          = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    Hashes                         = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    VerifiedHashes                 = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    FileEvidence                   = @{}
    AcquisitionPolicy              = 'Full'
    AnalysisMode                   = 'Full'
    PartialReader                  = $null
    PartialBinder                  = $null
    PartialObservations            = $null
    AnalysisEvidence               = [Collections.Generic.List[object]]::new()
    DeferredHashes                 = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
    Verifications                  = New-InstallerOrdinalDictionary
    VerificationConfig             = $null
    ResolvedVerificationConfig     = $null
    TaskRootPath                   = $null
    SidecarFetcher                 = $null
    VerificationCache              = New-InstallerVerificationCache
    ConsumedEnforcedVerifications  = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    HasProtection                  = $false
    NowUtc                         = [DateTimeOffset]::UtcNow
    Downloader                     = $null
    HeaderReader      = $null
    Parser            = $null
    SignatureTask     = $null
    ArchiveExtractions  = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    ParserResults     = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    OwnedFiles        = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    OwnedDirectories  = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    Performance       = $Performance
    ParserBreakdown   = $null
    ManifestVersion              = $ManifestVersion
    PackageVersion               = $null
    InstallerSchema              = Get-WinGetManifestSchema -ManifestType installer -ManifestVersion $ManifestVersion
    DeferArpLocaleReduction      = $false
    PendingArpReductions         = [Collections.Generic.List[object]]::new()
  }
}

function Close-WinGetManifestUpdateContext {
  <#
  .SYNOPSIS
    Remove only resources created by an update, including after a failure.
  .PARAMETER Context
    The operation-local owner; caller-supplied files are never registered here.
  #>
  param ([Parameter(Mandatory)]$Context)
  foreach ($OwnedFile in $Context.OwnedFiles) {
    if (Test-Path -LiteralPath $OwnedFile) { Remove-Item -LiteralPath $OwnedFile -Force -ErrorAction Continue }
  }
  foreach ($OwnedDirectory in $Context.OwnedDirectories) {
    if (Test-Path -LiteralPath $OwnedDirectory) { Remove-Item -LiteralPath $OwnedDirectory -Recurse -Force -ErrorAction Continue }
  }
  $Context.OwnedFiles.Clear()
  $Context.OwnedDirectories.Clear()
  $Context.ParserResults.Clear()
}

function Get-WinGetUpdateParserTelemetry {
  if ($Script:WinGetParserTelemetry) { return $Script:WinGetParserTelemetry }

  # Only this fixed table is sent to the host. Returned parser names and
  # declared installer types are looked up here, never registered as labels.
  [string[]]$Labels = @(
    '7z SFX', 'AKInstaller', 'Actual Installer', 'Advanced Installer', 'Astrum InstallWizard', 'Burn',
    'Chromium Setup', 'CreateInstall', 'Dell Update Package', 'DeployMaster', 'dotNetInstaller', 'Generic EXE (unresolved)', 'IExpress',
    'Inno Setup', 'InstallAware', 'InstallAnywhere', 'InstallBuilder', 'InstallForge', 'InstallMate',
    'InstallShield', 'InstallShield Advanced UI', 'InstallShield InstallScript', 'install4j', 'Kachina',
    'MicaSetup', 'MSIX/AppX', 'NSIS', 'Paquet Builder', 'QSetup', 'Qt Installer Framework', 'Setup Factory',
    'Squirrel/Velopack', 'TigerSetup', 'Unknown', 'Windows Installer', 'Windows Installer Patch', 'WinRAR GUI SFX',
    'Wise', 'Zero Install', 'ZIP/archive'
  )
  [Array]::Sort($Labels, [StringComparer]::Ordinal)
  $Returned = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
  for ($i = 0; $i -lt $Labels.Length; $i++) { $Returned.Add($Labels[$i], $i) }
  $Returned.Add('Inno', $Returned['Inno Setup'])
  $Returned.Add('Generic EXE', $Returned['Generic EXE (unresolved)'])
  $Script:WinGetParserTelemetry = @{
    Labels     = $Labels
    Returned   = $Returned
    Unresolved = $Returned['Generic EXE']
    Unknown    = $Returned['Unknown']
    Declared   = @{
      msi = $Returned['Windows Installer']; wix = $Returned['Windows Installer']; burn = $Returned['Burn']; nullsoft = $Returned['NSIS']
      inno = $Returned['Inno Setup']; msix = $Returned['MSIX/AppX']; appx = $Returned['MSIX/AppX']
    }
  }
  $null = $Returned.Remove('Unknown')
  $null = $Returned.Remove('Generic EXE (unresolved)')
  $Script:WinGetParserTelemetry
}

function Get-WinGetUpdateParserBucket ($Telemetry, $Result, $InstallerType, [bool]$Generic) {
  $Name = $null
  if ($Result -is [Collections.IDictionary]) { $Name = $Result['ParserName'] }
  elseif ($null -ne $Result) {
    # Read returned data without evaluating script or adapted properties.
    $Property = $Result.PSObject.Properties['ParserName']
    if ($Property -is [System.Management.Automation.PSNoteProperty]) { $Name = $Property.Value }
  }
  [int]$Bucket = 0
  if ($Name -is [string] -and $Telemetry.Returned.TryGetValue($Name, [ref]$Bucket)) { return $Bucket }
  if ($Generic) { return $Telemetry.Unresolved }
  if ($InstallerType -is [string] -and $Telemetry.Declared.ContainsKey($InstallerType)) { return $Telemetry.Declared[$InstallerType] }
  return $Telemetry.Unknown
}

function Invoke-WinGetUpdateParser {
  <#
  .SYNOPSIS
    Reuse parser evidence only for identical files and behavior-affecting arguments.
  .PARAMETER Context
    Cache and measurement owner for this update.
  .PARAMETER Arguments
    Complete parser arguments; logging callbacks are deliberately not key material.
  .PARAMETER Generic
    Select the generic EXE adapter instead of the manifest-declared adapter.
  .OUTPUTS
    Parser evidence. Failed calls are never cached.
  #>
  param ([Parameter(Mandatory)]$Context, [Parameter(Mandatory)][Collections.IDictionary]$Arguments, [switch]$Generic)
  $File = Get-Item -LiteralPath $Arguments.Path -ErrorAction Stop
  $KeyData = [ordered]@{ Path = $File.FullName; Length = $File.Length; Created = $File.CreationTimeUtc.Ticks; Modified = $File.LastWriteTimeUtc.Ticks; Generic = [bool]$Generic }
  foreach ($Key in @($Arguments.Keys | Sort-Object)) { if ($Key -notin @('Logger', 'Session')) { $KeyData[$Key] = $Arguments[$Key] } }
  $CacheKey = ConvertTo-Json -InputObject $KeyData -Depth 10 -Compress
  if ($Context.ParserResults.ContainsKey($CacheKey)) { return $Context.ParserResults[$CacheKey] }
  $Performance = $Context.Performance
  if ($Performance) {
    if ($Performance.PSObject.Methods['RegisterStage']) {
      $Performance.RegisterStage('Parsing')
    }
    $Breakdown = $null
    if ($Performance.PSObject.Methods['RegisterBreakdown']) {
      $Telemetry = Get-WinGetUpdateParserTelemetry
      if (!$Context.ParserBreakdown) {
        $Context.ParserBreakdown = $Performance.RegisterBreakdown('Parsing', 'Parsers', 'Parser', $Telemetry.Labels)
      }
      $Breakdown = $Context.ParserBreakdown
    }
    $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
  }
  $Result = $null
  try {
    $Result = if ($Context.Parser) {
      $Parse = $Generic ? $Context.Parser.ParseGeneric : $Context.Parser.ParseKnown
      & $Parse @Arguments
    } elseif ($Generic) { Get-WinGetGenericInstallerManifestInfo @Arguments }
    else { Get-WinGetKnownInstallerManifestInfo @Arguments }
    if ($Context.Parser -and $Result -is [array]) { throw 'The injected parser must return at most one evidence object.' }
    if ($null -ne $Result) { $Context.ParserResults[$CacheKey] = $Result }
    return $Result
  } finally {
    if ($Performance) {
      if ($Breakdown) {
        $Bucket = Get-WinGetUpdateParserBucket $Telemetry $Result $Arguments['InstallerType'] ([bool]$Generic)
        $Breakdown.Record($Bucket, $StartedAt)
      } else {
        # An older Core recorder can still collect the original aggregate.
        $Performance.Record('Parsing', $StartedAt)
      }
    }
  }
}

filter UniqueItems {
  [string]$($_.Split(',').Trim() | Select-Object -Unique)
}

filter ToLower {
  [string]$_.ToLower()
}

filter NoWhitespace {
  [string]$_ -replace '\s+', '-'
}

function Get-WinGetInstallerMetadataProperty {
  <#
  .SYNOPSIS
    Read the first available installer metadata property from parser outputs
  .PARAMETER InputObject
    The parser outputs, in priority order
  .PARAMETER Name
    The property names, in priority order
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parser outputs, in priority order')]
    [AllowEmptyCollection()]
    [psobject[]]$InputObject,

    [Parameter(Mandatory, HelpMessage = 'The property names, in priority order')]
    [string[]]$Name
  )

  foreach ($PropertyName in $Name) {
    for ($Index = 0; $Index -lt $InputObject.Count; $Index++) {
      $ParserOutput = $InputObject[$Index]
      if ($null -eq $ParserOutput) { continue }
      if ($ParserOutput -is [System.Collections.IDictionary]) {
        if ($ParserOutput.Contains($PropertyName)) {
          $Value = $ParserOutput[$PropertyName]
          if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value))) { continue }
          return [pscustomobject]@{ Found = $true; Value = $Value; SourceIndex = $Index }
        }
      } elseif ($ParserOutput.PSObject.Properties.Name -ccontains $PropertyName) {
        $Value = $ParserOutput.$PropertyName
        if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value))) { continue }
        return [pscustomobject]@{ Found = $true; Value = $Value; SourceIndex = $Index }
      }
    }
  }

  [pscustomobject]@{ Found = $false; Value = $null; SourceIndex = -1 }
}

function ConvertTo-WinGetInstallerManifestMetadata {
  <#
  .SYNOPSIS
    Normalize installer-family parser outputs for manifest updates
  .PARAMETER InputObject
    The parser outputs, in priority order
  .PARAMETER InstallerType
    The effective WinGet installer type
  .PARAMETER OldInstaller
    The existing installer entry, used when normalizing parser metadata for manifest updates
  #>
  [OutputType([System.Collections.IDictionary])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The parser outputs, in priority order')]
    [AllowEmptyCollection()]
    [psobject[]]$InputObject,

    [Parameter(Mandatory, HelpMessage = 'The effective WinGet installer type')]
    [string]$InstallerType,

    [Parameter(Mandatory, HelpMessage = 'The old installer entry')]
    [System.Collections.IDictionary]$OldInstaller
  )

  $Metadata = [ordered]@{}
  # Scope, elevation, associations, dependencies, and locale identity remain
  # author-controlled. Parser elevation evidence is useful for review, but one
  # artifact cannot safely rewrite scope-specific manifest behavior.
  # Publisher here is used only for an existing AppsAndFeaturesEntries.Publisher field.
  $PropertyMap = [ordered]@{
    ProductCode                  = @('AppsAndFeaturesProductCode', 'ProductCode')
    NativeProductCode            = @('ProductCode')
    UpgradeCode                  = @('UpgradeCode')
    DisplayName                  = @('DisplayName')
    DisplayVersion               = @('DisplayVersion')
    Publisher                    = @('Publisher')
    DefaultInstallLocation       = @('DefaultInstallLocation')
    AppsAndFeaturesInstallerType = @('AppsAndFeaturesInstallerType')
    WritesAppsAndFeaturesEntry   = @('WritesAppsAndFeaturesEntry')
    ArpProfile                   = @('ArpProfile')
    SignatureSha256              = @('SignatureSha256')
    PackageFamilyName            = @('PackageFamilyName')
    Platform                     = @('Platform')
    MinimumOSVersion             = @('MinimumOSVersion')
    Capabilities                 = @('Capabilities')
    RestrictedCapabilities       = @('RestrictedCapabilities')
  }

  $PropertySources = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($TargetProperty in $PropertyMap.Keys) {
    $Property = Get-WinGetInstallerMetadataProperty -InputObject $InputObject -Name $PropertyMap[$TargetProperty]
    if ($Property.Found) {
      $Metadata[$TargetProperty] = $Property.Value
      $PropertySources[$TargetProperty] = $Property.SourceIndex
    }
  }

  # Merge UnresolvedFields with source-index provenance instead of taking the
  # first non-null array (which allows an empty @() on a higher-priority object
  # to silently erase unresolved markers from a lower-priority object). A
  # higher-priority object that authoritatively provides a field resolves that
  # field, while lower-priority warnings remain active for fields they own or
  # that were not authoritatively resolved upstream.
  $ObjectUnresolved = [object[]]::new($InputObject.Count)
  $HasAnyUnresolvedProperty = $false
  for ($Index = 0; $Index -lt $InputObject.Count; $Index++) {
    $Set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $ParserOutput = $InputObject[$Index]
    if ($null -ne $ParserOutput) {
      $RawUnresolved = $null
      if ($ParserOutput -is [System.Collections.IDictionary] -and $ParserOutput.Contains('UnresolvedFields')) {
        $HasAnyUnresolvedProperty = $true
        $RawUnresolved = $ParserOutput['UnresolvedFields']
      } elseif ($ParserOutput.PSObject.Properties.Name -ccontains 'UnresolvedFields') {
        $HasAnyUnresolvedProperty = $true
        $RawUnresolved = $ParserOutput.UnresolvedFields
      }
      foreach ($Field in @($RawUnresolved)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$Field)) { $null = $Set.Add([string]$Field) }
      }
    }
    $ObjectUnresolved[$Index] = $Set
  }

  if ($HasAnyUnresolvedProperty) {
    $ArpOwnedProperties = @('ProductCode', 'UpgradeCode', 'DisplayName', 'DisplayVersion', 'Publisher', 'AppsAndFeaturesInstallerType')
    $MergedUnresolved = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    for ($Index = 0; $Index -lt $InputObject.Count; $Index++) {
      foreach ($Field in $ObjectUnresolved[$Index]) {
        if ($Field -ieq 'AppsAndFeaturesEntries') {
          $AuthoritativeArpUpstream = $false
          foreach ($ArpProperty in $ArpOwnedProperties) {
            if ($PropertySources.ContainsKey($ArpProperty)) {
              $OwnerIndex = $PropertySources[$ArpProperty]
              if ($OwnerIndex -lt $Index -and
                -not $ObjectUnresolved[$OwnerIndex].Contains('AppsAndFeaturesEntries') -and
                -not $ObjectUnresolved[$OwnerIndex].Contains($ArpProperty)) {
                $AuthoritativeArpUpstream = $true
                break
              }
            }
          }
          if (-not $AuthoritativeArpUpstream) {
            $null = $MergedUnresolved.Add('AppsAndFeaturesEntries')
          } else {
            # Upstream authoritative evidence (e.g. a selected nested MSI) resolved
            # its own ARP fields, so keep the parent container open for those
            # fields while marking any ARP field not resolved upstream as unresolved.
            foreach ($ArpProperty in $ArpOwnedProperties) {
              $ResolvedUpstream = $PropertySources.ContainsKey($ArpProperty) -and
                $PropertySources[$ArpProperty] -lt $Index -and
                -not $ObjectUnresolved[$PropertySources[$ArpProperty]].Contains('AppsAndFeaturesEntries') -and
                -not $ObjectUnresolved[$PropertySources[$ArpProperty]].Contains($ArpProperty)
              if (-not $ResolvedUpstream) {
                $null = $MergedUnresolved.Add($ArpProperty)
              }
            }
          }
          continue
        }

        $MappedProperty = if ($PropertyMap.Contains($Field)) {
          $Field
        } elseif ($Field -ieq 'InstallationMetadata.DefaultInstallLocation') {
          'DefaultInstallLocation'
        } elseif ($Field -ieq 'AppsAndFeaturesEntries.InstallerType') {
          'AppsAndFeaturesInstallerType'
        } elseif ($Field.StartsWith('AppsAndFeaturesEntries.', [System.StringComparison]::OrdinalIgnoreCase)) {
          $Leaf = $Field.Substring('AppsAndFeaturesEntries.'.Length)
          $PropertyMap.Contains($Leaf) ? $Leaf : $null
        } else {
          $null
        }

        if ($MappedProperty) {
          $ResolvedUpstream = $PropertySources.ContainsKey($MappedProperty) -and
            $PropertySources[$MappedProperty] -lt $Index -and
            -not $ObjectUnresolved[$PropertySources[$MappedProperty]].Contains($MappedProperty) -and
            -not $ObjectUnresolved[$PropertySources[$MappedProperty]].Contains($Field)
          if (-not $ResolvedUpstream) {
            $null = $MergedUnresolved.Add($Field)
          }
        } else {
          $null = $MergedUnresolved.Add($Field)
        }
      }
    }
    $Metadata['UnresolvedFields'] = [string[]]@($MergedUnresolved)
  }

  $Metadata
}

function Complete-WinGetUpdateInstallerType {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Types = [ordered]@{
    msi      = 'Windows Installer package (.msi)'
    wix      = 'WiX Toolset MSI package'
    burn     = 'WiX Burn bootstrapper bundle'
    nullsoft = 'NSIS (Nullsoft Scriptable Install System) installer'
    inno     = 'Inno Setup installer'
    msix     = 'MSIX / MSIXBundle modern package'
    appx     = 'AppX / AppXBundle package'
  }
  foreach ($Key in $Types.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Types[$Key])
    }
  }
}

function Complete-WinGetUpdateArchitecture {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Archs = [ordered]@{
    x64     = '64-bit x86-64 / AMD64'
    x86     = '32-bit x86 / i386'
    arm64   = '64-bit ARM64 / AArch64'
    arm     = '32-bit ARM'
    neutral = 'Architecture-neutral package'
  }
  foreach ($Key in $Archs.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Archs[$Key])
    }
  }
}

function Complete-WinGetUpdateScope {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Scopes = [ordered]@{
    user    = 'Per-user installation (HKCU / %LOCALAPPDATA%)'
    machine = 'Machine-wide installation (HKLM / %ProgramFiles%)'
  }
  foreach ($Key in $Scopes.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Scopes[$Key])
    }
  }
}

function Complete-WinGetUpdateLocale {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Locales = [ordered]@{
    'en-US' = 'English (United States)'
    'zh-CN' = 'Chinese (Simplified, China)'
    'zh-TW' = 'Chinese (Traditional, Taiwan)'
    'ja-JP' = 'Japanese (Japan)'
    'ko-KR' = 'Korean (South Korea)'
    'de-DE' = 'German (Germany)'
    'fr-FR' = 'French (France)'
    'es-ES' = 'Spanish (Spain)'
    'pt-BR' = 'Portuguese (Brazil)'
    'ru-RU' = 'Russian (Russia)'
  }
  foreach ($Key in $Locales.Keys) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Locales[$Key])
    }
  }
}

function Complete-WinGetUpdateManifestVersion {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Versions = @('1.28.0', '1.12.0', '1.10.0', '1.9.0', '1.7.0', '1.6.0', '1.5.0', '1.4.0', '1.2.0', '1.1.0', '1.0.0')
  foreach ($Ver in $Versions) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Ver -like "$Prefix*") {
      $Tip = if ($Ver -ceq '1.28.0') { "WinGet manifest schema $Ver (latest)" } else { "WinGet manifest schema $Ver" }
      [System.Management.Automation.CompletionResult]::new($Ver, $Ver, [System.Management.Automation.CompletionResultType]::ParameterValue, $Tip)
    }
  }
}

function Get-WinGetKnownInstallerManifestInfo {
  <#
  .SYNOPSIS
    Validate and parse a manifest-declared WinGet installer family
  .PARAMETER Path
    The installer path
  .PARAMETER InstallerType
    The manifest-declared effective installer type
  .PARAMETER Architecture
    The target architecture from the effective WinGet installer entry
  .PARAMETER Scope
    The target scope from the effective WinGet installer entry
  .PARAMETER CommandLine
    Virtual NSIS command line assembled from authored silent and custom switches
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer path')]
    [string]$Path,

    [Parameter(Mandatory, HelpMessage = 'The manifest-declared effective installer type')]
    [ValidateSet('msi', 'wix', 'burn', 'nullsoft', 'inno', 'msix', 'appx')]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestUpdate' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetUpdateInstallerType -WordToComplete $w } $wordToComplete }
      })]
    [string]$InstallerType,

    [Parameter(HelpMessage = 'The target architecture from the effective WinGet installer entry')]
    [ValidateScript({ $_ -in @('x86', 'x64', 'arm', 'arm64', 'neutral') }, ErrorMessage = "Architecture '{0}' must be one of: x86, x64, arm, arm64, neutral.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestUpdate' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetUpdateArchitecture -WordToComplete $w } $wordToComplete }
      })]
    [string]$Architecture,

    [Parameter(HelpMessage = 'The target scope from the effective WinGet installer entry')]
    [ValidateScript({ $_ -in @('user', 'machine') }, ErrorMessage = "Scope '{0}' must be one of: user, machine.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestUpdate' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetUpdateScope -WordToComplete $w } $wordToComplete }
      })]
    [string]$Scope,

    [AllowEmptyString()]
    [Parameter(HelpMessage = 'The virtual NSIS command line used for static branch selection')]
    [string]$CommandLine
  )

  try {
    $DiagnosticsFor = {
      param($Info)
      $DiagnosticsProperty = $Info.PSObject.Properties['Diagnostics']
      return $null -eq $DiagnosticsProperty ? @() : @($DiagnosticsProperty.Value)
    }
    $InstallerTypeFor = {
      param($Info)
      $InstallerTypeProperty = $Info.PSObject.Properties['InstallerType']
      return $null -eq $InstallerTypeProperty ? $null : [string]$InstallerTypeProperty.Value
    }
    switch ($InstallerType) {
      { $_ -cin @('msi', 'wix') } {
        $Registry = if (Get-Command Get-EnabledInstallerFamilyRegistry -CommandType Function, Alias -ErrorAction Ignore) { Get-EnabledInstallerFamilyRegistry }
        if ($Registry -and $Registry.ByName.ContainsKey('msi')) {
          $Selected = Invoke-InstallerFamilyOperation -Registry $Registry -Path $Path -Family msi -Operation Inspect
          if ($Selected.Applicability -cne 'match' -or $Selected.DiagnosticKind) {
            throw "The selected MSI plugin could not inspect this installer: $($Selected.DiagnosticMessage)"
          }
          $Info = $Selected.Result
        } else { $Info = Invoke-UpdateFamilyCommand -Name 'Get-MsiInstallerInfo' -Arguments @{ Path = $Path } }
        return [pscustomobject]@{
          ParserName            = 'Windows Installer'
          DetectedInstallerType = (& $InstallerTypeFor $Info)
          InputObject           = @($Info)
          Diagnostics           = (& $DiagnosticsFor $Info)
        }
      }
      'burn' {
        $Info = Invoke-UpdateFamilyCommand -Name 'Get-BurnInfo' -Arguments @{ Path = $Path }
        return [pscustomobject]@{ ParserName = 'Burn'; DetectedInstallerType = (& $InstallerTypeFor $Info); InputObject = @($Info); Diagnostics = (& $DiagnosticsFor $Info) }
      }
      'nullsoft' {
        # Manifest authoring models a fresh installation. Treating every
        # unlisted target path as unknown needlessly explores upgrade-only
        # IfFileExists branches and can multiply a large install section into
        # many full execution states. Callers that need installed-state
        # simulation can still use Get-NSISInfo directly with an explicit
        # FileSystem and without FileSystemComplete.
        $Arguments = @{ Path = $Path; FileSystemComplete = $true }
        if ($Architecture -in @('x86', 'x64', 'arm64')) { $Arguments.Architecture = $Architecture }
        if ($Scope -in @('user', 'machine')) { $Arguments.Scope = $Scope }
        if ($PSBoundParameters.ContainsKey('CommandLine')) { $Arguments.CommandLine = $CommandLine }
        $Info = Invoke-UpdateFamilyCommand -Name 'Get-NSISInfo' -Arguments $Arguments
        return [pscustomobject]@{ ParserName = 'NSIS'; DetectedInstallerType = (& $InstallerTypeFor $Info); InputObject = @($Info); Diagnostics = (& $DiagnosticsFor $Info) }
      }
      'inno' {
        $Arguments = @{ Path = $Path }
        if ($Architecture -in @('x86', 'x64', 'arm64')) { $Arguments.Architecture = $Architecture }
        if ($Scope -in @('user', 'machine')) { $Arguments.Scope = $Scope }
        $Info = Invoke-UpdateFamilyCommand -Name 'Get-InnoInfo' -Arguments $Arguments
        return [pscustomobject]@{ ParserName = 'Inno Setup'; DetectedInstallerType = (& $InstallerTypeFor $Info); InputObject = @($Info); Diagnostics = (& $DiagnosticsFor $Info) }
      }
      { $_ -cin @('msix', 'appx') } {
        $Info = Invoke-UpdateFamilyCommand -Name 'Get-MSIXInfo' -Arguments @{ Path = $Path; InstallerTypeHint = $InstallerType }
        return [pscustomobject]@{ ParserName = 'MSIX/AppX'; DetectedInstallerType = (& $InstallerTypeFor $Info); InputObject = @($Info); Diagnostics = (& $DiagnosticsFor $Info) }
      }
    }
  } catch {
    throw "Failed to parse metadata from the manifest-declared '$InstallerType' installer: $($_.Exception.Message)"
  }
}

function Get-WinGetInstallerTypeGroup {
  <#
  .SYNOPSIS
    Normalize installer types into physical format groups used for compatibility checks.
  .PARAMETER InstallerType
    A WinGet installer type or an analyzer generic-EXE type label.
  #>
  [OutputType([string])]
  param ([AllowNull()][string]$InstallerType)

  if ([string]::IsNullOrWhiteSpace($InstallerType)) { return $null }
  $Normalized = $InstallerType.Trim().ToLowerInvariant()
  if ($Normalized.StartsWith('exe')) { return 'exe' }
  if ($Normalized -in @('msi', 'wix')) { return 'msi' }
  if ($Normalized -in @('msix', 'appx')) { return 'msix' }
  if ($Normalized -in @('nullsoft', 'nsis')) { return 'nullsoft' }
  if ($Normalized -eq 'inno setup') { return 'inno' }
  return $Normalized
}

function Test-WinGetInstallerTypeCompatibility {
  <#
  .SYNOPSIS
    Test whether two installer labels describe the same physical installer family.
  .PARAMETER DeclaredInstallerType
    The effective installer type authored in the manifest.
  .PARAMETER DetectedInstallerType
    The type returned by a parser or structural probe.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory)][string]$DeclaredInstallerType,
    [Parameter(Mandatory)][string]$DetectedInstallerType
  )

  return (Get-WinGetInstallerTypeGroup -InstallerType $DeclaredInstallerType) -ceq (Get-WinGetInstallerTypeGroup -InstallerType $DetectedInstallerType)
}

function Get-WinGetInstallerCandidateType {
  <#
  .SYNOPSIS
    Read the WinGet installer type represented by an analyzer family candidate.
  .PARAMETER Candidate
    A family candidate returned by Get-WinGetInstallerAnalysis.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)]$Candidate)

  $SuggestedProperty = $Candidate.PSObject.Properties['SuggestedManifestFields']
  $Suggested = $null -eq $SuggestedProperty ? $null : $SuggestedProperty.Value
  $TypeProperty = $null -eq $Suggested ? $null : $Suggested.PSObject.Properties['InstallerType']
  if ($null -ne $TypeProperty -and -not [string]::IsNullOrWhiteSpace([string]$TypeProperty.Value)) {
    return [string]$TypeProperty.Value
  }

  # Synthetic tests and older analyzer records may expose only the family name.
  $InstallerType = switch ([string]$Candidate.Family) {
    'MSI' { 'msi' }
    'Burn' { 'burn' }
    'NSIS/Nullsoft' { 'nullsoft' }
    'Inno Setup' { 'inno' }
    'MSIX/AppX' { 'msix' }
    default { $null }
  }
  return $InstallerType
}

function Get-WinGetDeclaredInstallerFormatEvidence {
  <#
  .SYNOPSIS
    Classify a failed declared-family parse as matched, mismatched, or indeterminate.
  .DESCRIPTION
    This function is called only after the declared parser fails. Container magic
    and high-confidence structural family candidates may prove a match or mismatch.
    Low- and medium-confidence text candidates remain routing hints and cannot turn
    a metadata extraction failure into a fatal manifest type mismatch.
  .PARAMETER InstallerType
    The effective installer type authored in the manifest.
  .PARAMETER Analysis
    Static installer analysis returned by Get-WinGetInstallerAnalysis.
  .OUTPUTS
    An object with Status (Matched, NotMatched, or Indeterminate), optional detected
    installer type, and concise structural evidence.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory)][string]$InstallerType,
    [AllowNull()]$Analysis
  )

  if ($null -eq $Analysis) {
    return [pscustomobject]@{ Status = 'Indeterminate'; DetectedInstallerType = $null; Evidence = 'Static format analysis was unavailable.' }
  }

  $DeclaredGroup = Get-WinGetInstallerTypeGroup -InstallerType $InstallerType
  $FileTypeProperty = $Analysis.PSObject.Properties['DetectedFileType']
  $FileType = if ($null -ne $FileTypeProperty -and $null -ne $FileTypeProperty.Value) { [string]$FileTypeProperty.Value.Type } else { $null }

  # Container signatures prove several families before installer-specific parsing.
  switch ([string]$FileType) {
    'MSI' {
      if ($DeclaredGroup -ceq 'msi') { return [pscustomobject]@{ Status = 'Matched'; DetectedInstallerType = 'msi'; Evidence = 'The CFB root storage CLSID identifies a Windows Installer package.' } }
      return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = 'msi'; Evidence = 'The CFB root storage CLSID identifies a Windows Installer package.' }
    }
    { $_ -cin @('MSP', 'MST') } {
      return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = $_.ToLowerInvariant(); Evidence = "The CFB root storage CLSID identifies a Windows Installer $_ file." }
    }
    'WindowsInstallerDatabase' {
      if ($DeclaredGroup -cne 'msi') {
        return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = 'Windows Installer database'; Evidence = 'The file is CFB structured storage rather than a PE installer.' }
      }
    }
    'MSIXAppX' {
      if ($DeclaredGroup -ceq 'msix') { return [pscustomobject]@{ Status = 'Matched'; DetectedInstallerType = 'msix/appx'; Evidence = 'The OPC archive contains AppX/MSIX package entries.' } }
      return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = 'msix/appx'; Evidence = 'The OPC archive contains AppX/MSIX package entries.' }
    }
    'PE' {
      if ($DeclaredGroup -cin @('msi', 'msix')) {
        return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = 'exe'; Evidence = 'The file is a PE executable rather than a CFB or AppX/MSIX package.' }
      }
    }
    'ZipArchive' {
      # A malformed AppX/MSIX package may still be a ZIP whose package entries
      # could not be read, so keep that case indeterminate rather than misclassifying it.
      if ($DeclaredGroup -notin @('msix')) {
        return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = 'zip'; Evidence = 'The file is a ZIP archive rather than the declared installer executable.' }
      }
    }
    'HTMLDocument' {
      return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = 'HTML document'; Evidence = 'Content detection identified an HTML response instead of an installer.' }
    }
    { $_ -cin @('Unknown', '') } { }
    default {
      if (-not [string]::IsNullOrWhiteSpace($FileType) -and $DeclaredGroup -cin @('msi', 'msix')) {
        return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = $FileType.ToLowerInvariant(); Evidence = "Content detection identified '$FileType'." }
      }
    }
  }

  # Analyzer results separate confirmed families from weak routing hints.
  $CandidatesProperty = $Analysis.PSObject.Properties['DetectedFamilies']
  $Candidates = $null -eq $CandidatesProperty ? @() : @($CandidatesProperty.Value)
  $HighConfidenceTypes = [System.Collections.Generic.List[string]]::new()
  $MatchingEvidence = [System.Collections.Generic.List[string]]::new()
  foreach ($Candidate in $Candidates) {
    $CandidateType = Get-WinGetInstallerCandidateType -Candidate $Candidate
    if ([string]::IsNullOrWhiteSpace($CandidateType)) { continue }
    if (Test-WinGetInstallerTypeCompatibility -DeclaredInstallerType $InstallerType -DetectedInstallerType $CandidateType) {
      $MarkersProperty = $Candidate.PSObject.Properties['MatchedMarkers']
      $Markers = $null -eq $MarkersProperty ? @() : @($MarkersProperty.Value)
      $MatchingEvidence.Add($(if ($Markers.Count) { "$($Candidate.Family): $($Markers -join ', ')" } else { [string]$Candidate.Family }))
    } else {
      $HighConfidenceTypes.Add($CandidateType)
    }
  }

  # Positive outer-family evidence wins over unrelated structures embedded in
  # the installer payload, which prevents nested CreateInstall/GEA data from
  # overriding a structurally valid NSIS or Inno wrapper.
  if ($MatchingEvidence.Count -gt 0) {
    return [pscustomobject]@{ Status = 'Matched'; DetectedInstallerType = $InstallerType; Evidence = "Structural evidence matches the declared family: $($MatchingEvidence -join '; ')." }
  }

  $DistinctAlternatives = @($HighConfidenceTypes | Sort-Object -Unique)
  if ($DistinctAlternatives.Count -eq 1) {
    return [pscustomobject]@{ Status = 'NotMatched'; DetectedInstallerType = $DistinctAlternatives[0]; Evidence = 'A different installer family has high-confidence structural evidence.' }
  }

  $Evidence = if ($DistinctAlternatives.Count -gt 1) {
    "Conflicting high-confidence alternatives were detected: $($DistinctAlternatives -join ', ')."
  } else {
    'No high-confidence structural evidence proved or disproved the declared family.'
  }
  return [pscustomobject]@{ Status = 'Indeterminate'; DetectedInstallerType = $null; Evidence = $Evidence }
}

function Get-WinGetGenericInstallerManifestInfo {
  <#
  .SYNOPSIS
    Detect and parse the likely family of a generic EXE installer
  .PARAMETER Path
    The installer path
  .PARAMETER Architecture
    The architecture of the installer entry
  .PARAMETER InstallerLocale
    Optional installer locale used to match dotNetInstaller LCID filters
  .PARAMETER Analysis
    A previously computed installer analysis to reuse instead of re-analyzing the file
  .PARAMETER Logger
    Logger used for immediate progress messages. Parser diagnostics are returned to the caller.
  .PARAMETER CommandLine
    Virtual silent-install command, including authored custom switches. It is
    included in the operation cache key and passed to supported static parsers.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer path')]
    [string]$Path,

    [Parameter(HelpMessage = 'The architecture of the installer entry')]
    [ValidateScript({ $_ -in @('x86', 'x64', 'arm', 'arm64', 'neutral') }, ErrorMessage = "Architecture '{0}' must be one of: x86, x64, arm, arm64, neutral.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestUpdate' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetUpdateArchitecture -WordToComplete $w } $wordToComplete }
      })]
    [string]$Architecture,

    [AllowNull()][AllowEmptyString()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestUpdate' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetUpdateLocale -WordToComplete $w } $wordToComplete }
      })]
    [string]$InstallerLocale,

    [Parameter(HelpMessage = 'A previously computed installer analysis to reuse instead of re-analyzing the file')]
    $Analysis,

    [Parameter(Mandatory, HelpMessage = 'The scriptblock or method used for warnings')]
    $Logger,

    [AllowEmptyString()][string]$CommandLine = ''
  )

  $Diagnostics = [System.Collections.Generic.List[object]]::new()
  if (-not $Analysis) {
    try {
      $Analysis = Get-WinGetInstallerAnalysis -Path $Path -CommandLine $CommandLine `
        -SkipHash -SkipAuthenticode -SkipPortableEvidence -SkipPayloadAnalysis `
        -SkipHeuristicOnConfirmedContainer -SkipProjection
    } catch {
      $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetManifestUpdate.GenericExe.DetectionFailed' -Source 'WinGetManifestUpdate' -Message "Failed to detect the generic EXE installer family: $($_.Exception.Message)" -Kind Incomplete -Areas Detection, Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation))
      return [pscustomobject]@{ ParserName = 'Generic EXE'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
    }
  }
  $AnalysisDiagnosticProperty = $Analysis.PSObject.Properties['Diagnostics']
  if ($AnalysisDiagnosticProperty) {
    foreach ($Diagnostic in @($AnalysisDiagnosticProperty.Value)) { if ($Diagnostic) { $Diagnostics.Add($Diagnostic) } }
  }

  $SuccessfulParsers = @($Analysis.ParserResults | Where-Object { $_.Success -and $_.Result })
  $SuccessfulFamilies = @($SuccessfulParsers | ForEach-Object {
      $FamilyProperty = $_.Result.PSObject.Properties['Family']
      if ($null -ne $FamilyProperty -and -not [string]::IsNullOrWhiteSpace([string]$FamilyProperty.Value)) {
        [string]$FamilyProperty.Value
      } else {
        [string]$_.Name
      }
    } | Sort-Object -Unique)
  if ($SuccessfulFamilies.Count -gt 1) {
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetManifestUpdate.GenericExe.ConflictingFamilies' -Source 'WinGetManifestUpdate' -Message "Multiple generic EXE parsers produced conflicting installer families: $($SuccessfulFamilies -join ', '). Existing installer fields are preserved." -Kind Mismatch -Areas Detection, Metadata, Installability -AffectedFields InstallerType -Evidence $SuccessfulFamilies))
    return [pscustomobject]@{ ParserName = 'Generic EXE'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
  }
  $SuccessfulParser = $SuccessfulParsers | Select-Object -First 1
  if ($SuccessfulParser) {
    # Analyzer parser results are produced by the corresponding Get-*Info function.
    $Metadata = $SuccessfulParser.Result.PSObject.Properties.Name -contains 'Metadata' ? $SuccessfulParser.Result.Metadata : $null
    if ($SuccessfulParser.Name -ceq 'Advanced Installer') {
      if (-not $Metadata) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.MetadataUnavailable' -Source 'Advanced Installer' -Message 'Advanced Installer detection did not return parser metadata.' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation))
        return [pscustomobject]@{ ParserName = 'Advanced Installer'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
      }
      $SelectionProperty = $Metadata.PSObject.Properties['MsiPayloadSelection']
      $Selection = $null -eq $SelectionProperty ? $null : $SelectionProperty.Value
      if ($Selection -and $Selection.SourceKind -ceq 'Download') {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.OnlinePayloadSelected' -Source 'Advanced Installer' -Message "Advanced Installer selects the online MSI from MainAppURL '$($Selection.MainAppUrl)'; the embedded files do not represent the installer payload." -Kind Unsupported -Areas Extraction, Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence $Selection))
        return [pscustomobject]@{ ParserName = 'Advanced Installer'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
      }
      $PlatformSelectionProperty = $Metadata.PSObject.Properties['PlatformPayloadSelection']
      $PlatformSelection = $null -eq $PlatformSelectionProperty ? $null : $PlatformSelectionProperty.Value
      if ($PlatformSelection -and $PlatformSelection.LegacyMsiSelection) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'AdvancedInstaller.PlatformPayloadAmbiguous' -Source 'Advanced Installer' -Message 'Advanced Installer selects an MSIX/AppX package on supported Windows versions and an MSI on older systems. Existing installed-state fields are preserved until both nested packages are analyzed.' -Kind Ambiguous -Areas Metadata, Installability -AffectedFields ProductCode, PackageFamilyName, AppsAndFeaturesEntries -Evidence $PlatformSelection))
        return [pscustomobject]@{ ParserName = 'Advanced Installer'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
      }
      $MsiInfoArguments = @{ Installer = $Metadata }
      if ($Architecture -cin @('x86', 'x64', 'arm64')) { $MsiInfoArguments.Architecture = $Architecture }
      if (-not [string]::IsNullOrWhiteSpace($InstallerLocale)) { $MsiInfoArguments.Locale = $InstallerLocale }
      if (-not [string]::IsNullOrWhiteSpace($CommandLine)) { $MsiInfoArguments.CommandLine = $CommandLine }
      $MsiInfo = Invoke-UpdateFamilyCommand -Name 'Get-AdvancedInstallerMsiInfo' -Arguments $MsiInfoArguments
    } elseif ($SuccessfulParser.Name -ceq 'dotNetInstaller') {
      if (-not $Metadata) {
        $Diagnostics.Add((New-InstallerDiagnostic -Id 'DotNetInstaller.MetadataUnavailable' -Source 'dotNetInstaller' -Message 'dotNetInstaller detection did not return parser metadata.' -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation))
        return [pscustomobject]@{ ParserName = 'dotNetInstaller'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
      }
      $SelectionArguments = @{ Info = $Metadata }
      if ($Architecture) { $SelectionArguments.Architecture = $Architecture }
      if ($InstallerLocale) { $SelectionArguments.InstallerLocale = $InstallerLocale }
      $Selection = Invoke-UpdateFamilyCommand -Name 'Get-DotNetInstallerNestedMsiSelection' -Arguments $SelectionArguments
      if ($Selection.Status -ceq 'Selected') {
        $VisibilityProperty = $Selection.Selected.PSObject.Properties['WritesAppsAndFeaturesEntry']
        $Visibility = $null -eq $VisibilityProperty ? $null : $VisibilityProperty.Value
        if ($Visibility -eq $true) {
          $MsiInfo = $Selection.Selected
        } else {
          $MsiInfo = $null
          $VisibilityLabel = $Visibility -eq $false ? 'hidden' : 'unresolved'
          $Diagnostics.Add((New-InstallerDiagnostic -Id "DotNetInstaller.NestedMsi.ArpVisibility.$VisibilityLabel" -Source 'dotNetInstaller' -Message "The selected dotNetInstaller MSI has $VisibilityLabel Apps & Features visibility; existing ARP-owned fields are preserved." -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence $Selection))
        }
      } else {
        $MsiInfo = $null
        $Kind = $Selection.Status -ceq 'NoMatch' ? 'Mismatch' : 'Ambiguous'
        $Diagnostics.Add((New-InstallerDiagnostic -Id "DotNetInstaller.NestedMsi.$($Selection.Status)" -Source 'dotNetInstaller' -Message "dotNetInstaller nested MSI selection was $($Selection.Status.ToLowerInvariant()) for architecture '$Architecture' and locale '$InstallerLocale'; existing MSI-owned fields are preserved." -Kind $Kind -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation -Evidence $Selection))
      }
    } else {
      # InstallShield and Advanced Installer analyzer actions parse selected
      # nested MSI metadata before their temporary extraction trees are removed.
      $MsiInfo = $SuccessfulParser.Result.PSObject.Properties.Name -contains 'MsiInfo' ? $SuccessfulParser.Result.MsiInfo : $null
    }
    $ParserOutputs = @($MsiInfo, $Metadata, $SuccessfulParser.Result) | Where-Object { $null -ne $_ }
    foreach ($Source in $ParserOutputs) {
      $Property = $Source.PSObject.Properties['Diagnostics']
      if ($Property) { foreach ($Diagnostic in @($Property.Value)) { if ($Diagnostic) { $Diagnostics.Add($Diagnostic) } } }
    }
    $DetectedFamilyConfidence = 'high'
    $DetectedFamiliesProp = $Analysis.PSObject.Properties['DetectedFamilies']
    if ($null -ne $DetectedFamiliesProp) {
      $ParserFamilyProp = $SuccessfulParser.Result.PSObject.Properties['Family']
      $ParserFamilyName = if ($null -ne $ParserFamilyProp) { [string]$ParserFamilyProp.Value } else { [string]$SuccessfulParser.Name }
      $MatchedDetected = @($DetectedFamiliesProp.Value | Where-Object {
          $null -ne $_ -and (
            ($_.PSObject.Properties['ParserName'] -and [string]$_.ParserName -ceq [string]$SuccessfulParser.Name) -or
            ($_.PSObject.Properties['Family'] -and ([string]$_.Family -ceq $ParserFamilyName -or [string]$_.Family -ceq [string]$SuccessfulParser.Name))
          )
        } | Select-Object -First 1)
      if ($MatchedDetected.Count -gt 0 -and $MatchedDetected[0].PSObject.Properties['Confidence'] -and -not [string]::IsNullOrWhiteSpace([string]$MatchedDetected[0].Confidence)) {
        $DetectedFamilyConfidence = ([string]$MatchedDetected[0].Confidence).ToLowerInvariant()
      }
    }
    return [pscustomobject]@{
      ParserName       = $SuccessfulParser.Name
      InputObject      = @($ParserOutputs)
      FamilyConfidence = $DetectedFamilyConfidence
      SelectedMsiPath  = $null -eq $MsiInfo ? $null : ($MsiInfo.PSObject.Properties['SelectedMsiPath'] ? $MsiInfo.SelectedMsiPath : $MsiInfo.RelativePath)
      SelectionMethod  = $null -eq $MsiInfo ? $null : ($MsiInfo.PSObject.Properties['SelectionMethod'] ? $MsiInfo.SelectionMethod : 'ConfigurationFilter')
      Diagnostics      = @(Merge-InstallerDiagnostics -Diagnostic $Diagnostics.ToArray())
    }
  }

  # InstallShield routing covers both MSI-backed launchers and InstallScript-only
  # media. Parse the outer container once, then select the nested MSI metadata or
  # the focused InstallScript ARP/silent result according to the extracted variant.
  $DetectedProperty = $Analysis.PSObject.Properties['DetectedFamilies']
  $RoutingProperty = $Analysis.PSObject.Properties['RoutingHints']
  $InstallShieldEvidence = @(
    if ($null -ne $DetectedProperty) { @($DetectedProperty.Value) }
    if ($null -ne $RoutingProperty) { @($RoutingProperty.Value) }
  )
  $InstallShieldCandidate = $InstallShieldEvidence | Where-Object { $_.Family -ceq 'InstallShield' } | Select-Object -First 1
  if ($InstallShieldCandidate) {
    $TemporaryPath = New-TempFolder
    try {
      $Info = Invoke-UpdateFamilyCommand -Name 'Get-InstallShieldInfo' -Arguments @{ Path = $Path; DestinationPath = $TemporaryPath }
      if ($Info.Variant -ceq 'Advanced UI') {
        return [pscustomobject]@{
          ParserName      = 'InstallShield Advanced UI'
          InputObject     = @($Info.AdvancedUiInfo, $Info)
          SelectedMsiPath = $null
          SelectionMethod = 'AdvancedUiSuiteCatalog'
          Diagnostics     = @(Merge-InstallerDiagnostics -Diagnostic @($Diagnostics, $Info.Diagnostics))
        }
      }

      if ($Info.HasMsi) {
        $MsiInfo = Invoke-UpdateFamilyCommand -Name 'Get-InstallShieldMsiInfo' -Arguments @{ Installer = $Info }
        return [pscustomobject]@{
          ParserName      = 'InstallShield'
          InputObject     = @($MsiInfo, $Info)
          SelectedMsiPath = $MsiInfo.SelectedMsiPath
          SelectionMethod = $MsiInfo.SelectionMethod
          Diagnostics     = @(Merge-InstallerDiagnostics -Diagnostic @($Diagnostics, $Info.Diagnostics, $MsiInfo.Diagnostics))
        }
      }

      if ($Info.Variant -ceq 'InstallScript' -and $Info.InstallScriptInfo) {
        return [pscustomobject]@{
          ParserName      = 'InstallShield InstallScript'
          InputObject     = @($Info.InstallScriptInfo, $Info)
          SelectedMsiPath = $null
          SelectionMethod = 'InstallScriptMaintenanceStart'
          Diagnostics     = @(Merge-InstallerDiagnostics -Diagnostic @($Diagnostics, $Info.Diagnostics, $Info.InstallScriptInfo.Diagnostics))
        }
      }
      throw "The InstallShield '$($Info.Variant)' payload has neither a selected MSI nor supported InstallScript metadata"
    } catch {
      $Diagnostics.Add((New-InstallerDiagnostic -Id 'InstallShield.RoutingRejected' -Source 'InstallShield' -Message "InstallShield structural evidence was confirmed, but its metadata parser could not complete: $($_.Exception.Message)" -Kind Incomplete -Areas Detection, Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation))
      return [pscustomobject]@{ ParserName = 'InstallShield'; InputObject = @(); Diagnostics = $Diagnostics.ToArray() }
    } finally {
      Remove-Item -LiteralPath $TemporaryPath -Recurse -Force -ErrorAction SilentlyContinue -ProgressAction SilentlyContinue
    }
  }

  $Confirmed = $null -eq $DetectedProperty ? @() : @($DetectedProperty.Value)
  $RejectedProperty = $Analysis.PSObject.Properties['RejectedCandidates']
  $Rejected = $null -eq $RejectedProperty ? @() : @($RejectedProperty.Value)
  $StrongFailures = @($Rejected | Where-Object { $_.EvidenceKind -ceq 'Structural' -and $_.IsOuterContainer })
  if ($StrongFailures.Count -gt 0 -or $Confirmed.Count -gt 0) {
    $Names = @(@($Confirmed | ForEach-Object Family) + @($StrongFailures | ForEach-Object Family) | Where-Object { $_ } | Sort-Object -Unique)
    $Errors = @($StrongFailures | ForEach-Object { @($_.Diagnostics).Message } | Where-Object { $_ })
    $Detail = $(if ($Errors.Count) { " Parser errors: $($Errors -join '; ')" } else { '' })
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetManifestUpdate.GenericExe.ConfirmedFamilyIncomplete' -Source 'WinGetManifestUpdate' -Message "A confirmed generic EXE family did not produce usable installer metadata. Families: $($Names -join ',').$Detail" -Kind Incomplete -Areas Detection, Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, DefaultInstallLocation -Evidence $Names))
  } elseif ($Rejected.Count -gt 0) {
    $Details = @($Rejected | ForEach-Object { "$($_.Family): $(@($_.Diagnostics).Message -join '; ')" })
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetManifestUpdate.GenericExe.RoutingHintsRejected' -Source 'WinGetManifestUpdate' -Message "Generic EXE routing hints were rejected by their parsers: $($Details -join '; ')" -Kind Fallback -Areas Detection -Evidence $Rejected))
  } else {
    $HintNames = $null -eq $RoutingProperty ? @() : @($RoutingProperty.Value | Select-Object -ExpandProperty Family -Unique)
    $Detail = $HintNames.Count ? " Remaining routing hints: $($HintNames -join ',')." : ''
    $Diagnostics.Add((New-InstallerDiagnostic -Id 'WinGetManifestUpdate.GenericExe.NoParserMetadata' -Source 'WinGetManifestUpdate' -Message "No supported generic EXE parser produced installer metadata.$Detail" -Kind Fallback -Areas Detection))
  }
  return [pscustomobject]@{ ParserName = 'Generic EXE'; InputObject = @(); Diagnostics = @(Merge-InstallerDiagnostics -Diagnostic $Diagnostics.ToArray()) }
}

function Set-WinGetInstallerManifestMetadata {
  <#
  .SYNOPSIS
    Update installer entry fields from normalized parser metadata and the unified ARP projection pipeline.
  .PARAMETER Installer
    The installer entry to update
  .PARAMETER OldInstaller
    The previous installer entry
  .PARAMETER InstallerEntry
    Explicit task input that takes priority over parser metadata
  .PARAMETER Metadata
    Normalized parser metadata (used for non-ARP fields and Partial analysis narrow refresh)
  .PARAMETER ParserOutputs
    Ordered raw parser outputs or InstallerInspectionResult objects providing the canonical ArpProfile for full analysis
  .PARAMETER ParserName
    The parser name used in diagnostics
  .PARAMETER DiagnosticCollection
    Manifest-wide buffer that receives resolved diagnostics after each field update attempt.
  .PARAMETER ConfirmedFamily
    Indicates that structural evidence confirmed the parser family.
  .PARAMETER AvailableFields
    Optional qualified manifest paths (Partial analysis mode). Unrequested fields are retained without
    missing-value warnings. Omit this parameter for full-parser behavior.
  .PARAMETER PackageVersion
    Target manifest PackageVersion used for WinGetVersion DisplayVersion comparison.
  .PARAMETER LocalizationIdentity
    Optional normalized PackageName and Publisher sets from finalized localizations.
  .PARAMETER PendingArpReductions
    Optional list populated with deferred installers whose DisplayName/Publisher reduction completes after Update-WinGetLocaleManifest.
  #>
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][System.Collections.IDictionary]$OldInstaller,
    [Parameter(Mandatory)][System.Collections.IDictionary]$InstallerEntry,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Metadata,
    [AllowNull()][AllowEmptyCollection()][object[]]$ParserOutputs = @(),
    [Parameter(Mandatory)][string]$ParserName,
    [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$DiagnosticCollection,
    [switch]$ConfirmedFamily,
    [AllowEmptyCollection()][string[]]$AvailableFields,
    [AllowNull()][AllowEmptyString()][string]$PackageVersion,
    [AllowNull()]$LocalizationIdentity,
    [AllowNull()][System.Collections.Generic.List[object]]$PendingArpReductions,
    [ValidateSet('high', 'medium', 'low')][string]$FamilyConfidence = 'high'
  )

  $LimitFields = $PSBoundParameters.ContainsKey('AvailableFields')
  $ReportFailure = {
    param([string]$Field)
    $Message = "$ParserName did not return a value for existing installer field '$Field'"
    $Diagnostic = New-InstallerDiagnostic -Id "$($ParserName -replace '[^A-Za-z0-9]+', '.').Missing.$(($Field -replace '[^A-Za-z0-9]+', '.').Trim('.'))" -Source $ParserName -Message $Message -Kind Incomplete -Areas Metadata -AffectedFields $Field
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily:$ConfirmedFamily
  }
  $HasScalarValue = { param($Value) $null -ne $Value -and -not ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value)) }
  $UnresolvedFields = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($Field in @($Metadata['UnresolvedFields'])) {
    if (-not [string]::IsNullOrWhiteSpace($Field)) { $null = $UnresolvedFields.Add([string]$Field) }
  }

  $EffectiveInstallerType = [string]($Installer.Contains('NestedInstallerType') ? $Installer.NestedInstallerType : $Installer.InstallerType)

  # Non-ARP fields: package identity (MSIX/AppX), MinimumOSVersion, DefaultInstallLocation.
  $IsPackageInstaller = $EffectiveInstallerType -cin @('msix', 'appx')
  if ($IsPackageInstaller) {
    foreach ($Field in @('SignatureSha256', 'PackageFamilyName', 'MinimumOSVersion')) {
      if ($LimitFields -and $AvailableFields -cnotcontains $Field) { continue }
      if (-not $Installer.Contains($Field) -or $InstallerEntry.Contains($Field) -or $UnresolvedFields.Contains($Field)) { continue }
      if ($Metadata.Contains($Field) -and (& $HasScalarValue $Metadata[$Field])) {
        $Installer[$Field] = $Metadata[$Field]
      } else {
        & $ReportFailure $Field
      }
    }

    foreach ($Field in @('Platform', 'Capabilities', 'RestrictedCapabilities')) {
      if ($LimitFields -and $AvailableFields -cnotcontains $Field) { continue }
      if (-not $Installer.Contains($Field) -or $InstallerEntry.Contains($Field) -or $UnresolvedFields.Contains($Field)) { continue }
      if ($Metadata.Contains($Field)) {
        $Installer[$Field] = @($Metadata[$Field])
      } else {
        & $ReportFailure $Field
      }
    }
  } elseif ((!$LimitFields -or $AvailableFields -ccontains 'MinimumOSVersion') -and $Installer.Contains('MinimumOSVersion') -and -not $InstallerEntry.Contains('MinimumOSVersion') -and -not $UnresolvedFields.Contains('MinimumOSVersion') -and $Metadata.Contains('MinimumOSVersion') -and (& $HasScalarValue $Metadata.MinimumOSVersion)) {
    $Installer.MinimumOSVersion = $Metadata.MinimumOSVersion
  }

  $TaskOverridesDefaultInstallLocation = $InstallerEntry.Contains('InstallationMetadata') -and $InstallerEntry.InstallationMetadata -is [System.Collections.IDictionary] -and $InstallerEntry.InstallationMetadata.Contains('DefaultInstallLocation')
  if ((!$LimitFields -or $AvailableFields -ccontains 'InstallationMetadata.DefaultInstallLocation') -and $Installer.Contains('InstallationMetadata') -and $Installer.InstallationMetadata -is [System.Collections.IDictionary] -and $Installer.InstallationMetadata.Contains('DefaultInstallLocation') -and -not $TaskOverridesDefaultInstallLocation -and -not $UnresolvedFields.Contains('DefaultInstallLocation') -and -not $UnresolvedFields.Contains('InstallationMetadata.DefaultInstallLocation')) {
    if ($Metadata.Contains('DefaultInstallLocation') -and (& $HasScalarValue $Metadata.DefaultInstallLocation)) {
      $Installer.InstallationMetadata.DefaultInstallLocation = $Metadata.DefaultInstallLocation
    }
  }

  # Branch on Partial mode BEFORE validating the full ArpProfile contract so qualified
  # partial updates retain their existing narrow field-masked refresh guarantees.
  if ($LimitFields) {
    $NeedsAppsAndFeaturesMetadata = ($Installer.Contains('ProductCode') -and -not $InstallerEntry.Contains('ProductCode')) -or ([bool]$Installer['AppsAndFeaturesEntries'] -and -not $InstallerEntry.Contains('AppsAndFeaturesEntries'))
    if ($Metadata.Contains('WritesAppsAndFeaturesEntry') -and -not [bool]$Metadata.WritesAppsAndFeaturesEntry -and $NeedsAppsAndFeaturesMetadata) {
      $Message = "$ParserName reports that the outer installer does not write a visible Apps & Features entry; existing ARP metadata belongs to a nested payload or custom registration"
      $Diagnostic = New-InstallerDiagnostic -Id "$($ParserName -replace '[^A-Za-z0-9]+', '.').VisibleArpUnavailable" -Source $ParserName -Message $Message -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries
      Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily:$ConfirmedFamily
      return
    }
    if ($AvailableFields -ccontains 'ProductCode' -and $Installer.Contains('ProductCode') -and -not $InstallerEntry.Contains('ProductCode') -and -not $UnresolvedFields.Contains('ProductCode')) {
      if ($Metadata.Contains('ProductCode') -and (& $HasScalarValue $Metadata.ProductCode)) {
        $Installer.ProductCode = $Metadata.ProductCode
      } else {
        & $ReportFailure 'ProductCode'
      }
    }
    if ($InstallerEntry.Contains('AppsAndFeaturesEntries') -or $UnresolvedFields.Contains('AppsAndFeaturesEntries') -or -not $Installer.Contains('AppsAndFeaturesEntries') -or -not [bool]$Installer.AppsAndFeaturesEntries) { return }
    if (!@($AvailableFields.Where({ $_.StartsWith('AppsAndFeaturesEntries.', [StringComparison]::Ordinal) })).Count) { return }
    $UpgradeCode = ($UnresolvedFields.Contains('UpgradeCode') -or $UnresolvedFields.Contains('AppsAndFeaturesEntries.UpgradeCode')) ? $null : $Metadata['UpgradeCode']
    $MatchingEntries = @($Installer.AppsAndFeaturesEntries | Where-Object {
        $_ -is [System.Collections.IDictionary] -and (
          ($UpgradeCode -and $_['UpgradeCode'] -and $UpgradeCode -ieq [string]$_['UpgradeCode']) -or
          ($OldInstaller['ProductCode'] -and $_['ProductCode'] -and $OldInstaller.ProductCode -ceq $_.ProductCode) -or
          ($Installer.AppsAndFeaturesEntries.Count -eq 1)
        )
      })
    if ($MatchingEntries.Count -eq 0) { return }
    $AppsAndFeaturesMap = [ordered]@{ DisplayName = 'DisplayName'; DisplayVersion = 'DisplayVersion'; Publisher = 'Publisher'; ProductCode = 'ProductCode'; UpgradeCode = 'UpgradeCode' }
    foreach ($Entry in $MatchingEntries) {
      foreach ($Field in $AppsAndFeaturesMap.Keys) {
        if ($AvailableFields -cnotcontains "AppsAndFeaturesEntries.$Field" -or -not $Entry.Contains($Field)) { continue }
        $MetadataField = $AppsAndFeaturesMap[$Field]
        if ($UnresolvedFields.Contains($MetadataField) -or $UnresolvedFields.Contains("AppsAndFeaturesEntries.$Field")) { continue }
        if ($Metadata.Contains($MetadataField) -and (& $HasScalarValue $Metadata[$MetadataField])) { $Entry[$Field] = $Metadata[$MetadataField] } else { & $ReportFailure "AppsAndFeaturesEntries.$Field" }
      }
    }
    return
  }

  # Full analysis: use the unified, family-agnostic WinGet ARP projection pipeline.
  if (Test-WinGetArpExcludedInstallerType -InstallerType $EffectiveInstallerType) { return }
  # If the task explicitly overrides either ProductCode or AppsAndFeaturesEntries,
  # preserve the entire ARP pair from automatic rebuilding so the two halves cannot contradict each other.
  if ($InstallerEntry.Contains('ProductCode') -or $InstallerEntry.Contains('AppsAndFeaturesEntries')) { return }

  $LookupInputs = if (@($ParserOutputs).Count -gt 0) { @($ParserOutputs) } else { @($Metadata) }
  $ArpLookup = Get-WinGetArpProfileFromInspection -InputObject $LookupInputs -ParserName $ParserName
  $OldAffectedFields = Get-WinGetManifestUpdateAffectedField -Installer $OldInstaller -InstallerEntry $InstallerEntry
  if ($ArpLookup.Status -cne 'Valid') {
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($ArpLookup.Diagnostics) -Installer $Installer -InstallerEntry $InstallerEntry -ExtraAffectedFields $OldAffectedFields -ConfirmedFamily:$ConfirmedFamily
    return
  }

  $EffectiveConfidence = if ($FamilyConfidence -cne 'high') { $FamilyConfidence } elseif ($ArpLookup.PSObject.Properties['Confidence'] -and $ArpLookup.Confidence -cne 'high') { [string]$ArpLookup.Confidence } else { 'high' }
  $DeferLocale = ($null -eq $LocalizationIdentity) -and ($null -ne $PendingArpReductions)
  $Projection = Resolve-WinGetManifestArpProjection `
    -ArpProfile $ArpLookup.Profile `
    -EffectiveInstallerType $EffectiveInstallerType `
    -Mode Update `
    -PackageVersion $PackageVersion `
    -LocalizationIdentity $LocalizationIdentity `
    -DeferLocalizationReduction:$DeferLocale `
    -OldInstaller $OldInstaller `
    -UnresolvedFields $ArpLookup.UnresolvedFields `
    -ParserName $ParserName `
    -FamilyConfidence $EffectiveConfidence

  if ($Projection.Outcome -ceq 'Replace') {
    if (-not $InstallerEntry.Contains('ProductCode')) {
      if ($Projection.HasProductCode) {
        $Installer['ProductCode'] = $Projection.ProductCode
      } elseif ($Installer.Contains('ProductCode')) {
        $Installer.Remove('ProductCode')
      }
    }
    if (-not $InstallerEntry.Contains('AppsAndFeaturesEntries')) {
      if ($null -ne $Projection.AppsAndFeaturesEntries -and @($Projection.AppsAndFeaturesEntries).Count -gt 0) {
        $Installer['AppsAndFeaturesEntries'] = @($Projection.AppsAndFeaturesEntries)
        if ($Projection.NeedsDeferredReduction -and $null -ne $PendingArpReductions) {
          $PendingArpReductions.Add([pscustomobject]@{ Installer = $Installer })
        }
      } elseif ($Installer.Contains('AppsAndFeaturesEntries')) {
        $Installer.Remove('AppsAndFeaturesEntries')
      }
    }
  }

  if (@($Projection.Diagnostics).Count -gt 0) {
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Projection.Diagnostics) -Installer $Installer -InstallerEntry $InstallerEntry -ExtraAffectedFields $OldAffectedFields -ConfirmedFamily:$ConfirmedFamily
  }
}

function Get-WinGetUpdatePartialSourceIdentity {
  param ([AllowNull()][string]$Url)
  if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
  $Normalized = $Url.Trim().Replace(' ', '%20')
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Normalized)))
}

function Get-WinGetUpdatePartialPriorObservation {
  param (
    [Parameter(Mandatory)]$Operation,
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [AllowNull()][string]$OriginalInstallerUrl,
    [int]$InstallerIndex = 0
  )
  $Pool = $Operation.PartialObservations
  if ($null -eq $Pool) { return $null }
  if ($Pool -is [Collections.IDictionary]) {
    foreach ($Key in @($OriginalInstallerUrl, $Installer['InstallerUrl'], $InstallerIndex, [string]$InstallerIndex)) {
      if ($null -ne $Key -and $Pool.Contains($Key)) { return $Pool[$Key] }
    }
    return $null
  }
  $Items = @($Pool)
  if ($Items.Count -eq 0) { return $null }
  if ($InstallerIndex -gt 0) {
    foreach ($Item in $Items) {
      if ($null -eq $Item) { continue }
      $ItemIndex = Get-WinGetArtifactObservationValue $Item 'InstallerIndex'
      if ($null -ne $ItemIndex -and [int]$ItemIndex -eq $InstallerIndex) { return $Item }
    }
  }
  $TargetDigest = Get-WinGetUpdatePartialSourceIdentity -Url ($Installer['InstallerUrl'] ?? $OriginalInstallerUrl)
  if ($TargetDigest) {
    foreach ($Item in $Items) {
      if ($null -eq $Item) { continue }
      $ItemSource = Get-WinGetArtifactObservationValue $Item 'SourceIdentity'
      if (!$ItemSource) {
        $Inner = Get-WinGetArtifactObservationValue $Item 'Result'
        if ($Inner) { $ItemSource = Get-WinGetArtifactObservationValue $Inner 'SourceIdentity' }
      }
      if ($ItemSource -is [string] -and $ItemSource -ceq $TargetDigest) { return $Item }
    }
  }
  if ($InstallerIndex -ge 1 -and $InstallerIndex -le $Items.Count) {
    $Candidate = $Items[$InstallerIndex - 1]
    if ($null -ne $Candidate -and $null -eq (Get-WinGetArtifactObservationValue $Candidate 'InstallerIndex')) {
      return $Candidate
    }
  }
  return $null
}

function Update-WinGetInstallerPartialMetadata {
  <#
  .SYNOPSIS
    Apply only qualified existing fields from a metadata-only service or verified binding.
  .PARAMETER Installer
    Effective installer dictionary being updated.
  .PARAMETER OldInstaller
    Previous authored values used to establish ownership of a sole ARP entry.
  .PARAMETER InstallerEntry
    Explicit task overrides, which always take priority.
  .PARAMETER Path
    Optional complete file already checked by the acquisition/hash path.
  .PARAMETER Operation
    Update-local service and evidence owner. Partial sources never enter Files or Hashes.
  .PARAMETER DiagnosticCollection
    Entry-local diagnostics for the existing logging boundary.
  .PARAMETER InstallerIndex
    One-based output position, or zero for a direct internal invocation.
  .PARAMETER ArtifactVerified
    Complete source bytes were checked against any declared SHA-256 before this call.
    Unbound remote metadata is retained as evidence and cannot change authored fields.
  .PARAMETER ObservedHash
    Whole-file SHA-256 computed for the verified acquired artifact, when available.
  .PARAMETER TransferEvidence
    Optional transfer/download observation for the acquired artifact.
  .PARAMETER OriginalInstallerUrl
    Unescaped original installer URL used as a cache lookup key.
  #>
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][Collections.IDictionary]$OldInstaller,
    [Parameter(Mandatory)][Collections.IDictionary]$InstallerEntry,
    [string]$Path,
    [Parameter(Mandatory)]$Operation,
    [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[object]]$DiagnosticCollection,
    [int]$InstallerIndex = 0,
    [int]$PriorObservationIndex = 0,
    [switch]$ArtifactVerified,
    [string]$ObservedHash,
    $TransferEvidence,
    [string]$OriginalInstallerUrl
  )
  $Allowed = switch -CaseSensitive ($Installer['InstallerType']) {
    { $_ -cin 'msi', 'wix' } { 'ProductCode'; 'UpgradeCode' }
    { $_ -cin 'msix', 'appx' } { 'SignatureSha256' }
  }
  $ObservationLookupIndex = if ($PriorObservationIndex -gt 0) { $PriorObservationIndex } else { $InstallerIndex }
  $PriorObservation = Get-WinGetUpdatePartialPriorObservation -Operation $Operation -Installer $Installer -OriginalInstallerUrl $OriginalInstallerUrl -InstallerIndex $ObservationLookupIndex
  $Binding = $null
  $Read = $null
  $ProjectedSource = $null
  $EffectiveVerified = $ArtifactVerified.IsPresent
  $WholeFileVerified = $false

  if ($null -ne $PriorObservation) {
    $BindArgs = @{
      Observation = $PriorObservation
      Installer   = $Installer
    }
    if ($Path) { $BindArgs.Path = $Path }
    $ExpectedForBind = if ($ObservedHash) { $ObservedHash } elseif ($Installer.Contains('InstallerSha256')) { [string]$Installer['InstallerSha256'] } else { $null }
    if ($ExpectedForBind) { $BindArgs.ExpectedSha256 = $ExpectedForBind }
    if ($null -ne $TransferEvidence) { $BindArgs.TransferEvidence = $TransferEvidence }
    $BoundObserved = if ($Operation.PartialBinder) {
      @(& $Operation.PartialBinder @BindArgs)
    } elseif (Get-Command Resolve-WinGetPartialArtifactBinding -CommandType Function, Alias -ErrorAction Ignore) {
      @(Invoke-UpdateFamilyCommand -Name 'Resolve-WinGetPartialArtifactBinding' -Arguments $BindArgs)
    } else {
      throw 'Binding prior partial observations requires a WinGet.Update.Partial service exposing BindArtifact or WinGet.Analysis.Partial.'
    }
    if ($BoundObserved.Count -ne 1 -or
      $BoundObserved[0].Status -cnotin 'Bound', 'Rejected' -or
      $BoundObserved[0].Bound -isnot [bool] -or
      $BoundObserved[0].EvidenceOnly -isnot [bool] -or
      $BoundObserved[0].WholeFileVerified -isnot [bool]) {
      throw 'The partial service returned an invalid artifact binding result.'
    }
    $Binding = $BoundObserved[0]
    $Read = Get-WinGetArtifactObservationValue $Binding 'Observation'
    $IsWrapperBound = [bool](Get-WinGetArtifactObservationValue $Binding 'IsWrapper')
    if ($Binding.Bound) {
      if ($Binding.Status -cne 'Bound' -or !$Binding.WholeFileVerified -or !$ArtifactVerified -or
        !$ObservedHash -or $Binding.ArtifactSha256 -ine $ObservedHash) {
        throw 'The partial service returned an inconsistent verified artifact binding.'
      }
      if ($IsWrapperBound -and (!$Binding.EvidenceOnly -or @($Binding.AvailableFields).Count -gt 0)) {
        throw 'Wrapper partial binding must never promote nested wrapper codes to outer wrapper identity.'
      }
    } elseif ($Binding.WholeFileVerified) {
      throw 'A rejected partial artifact binding cannot claim whole-file verification.'
    }
    $ProjectedSource = $Binding
    $EffectiveVerified = $ArtifactVerified.IsPresent -and $Binding.Bound -and $Binding.WholeFileVerified
    $WholeFileVerified = $Binding.WholeFileVerified
  } else {
    $Observed = @(& $Operation.PartialReader -Installer $Installer -Path $Path)
    if ($Observed.Count -ne 1 -or $Observed[0].Status -cnotin 'Complete', 'Incomplete' -or
      $Observed[0].EvidenceOnly -isnot [bool] -or $Observed[0].EvidenceOnly -cne $true -or
      $Observed[0].WholeFileVerified -isnot [bool] -or $Observed[0].WholeFileVerified -cne $false) {
      throw 'The partial service returned an invalid metadata-only result.'
    }
    $Read = $Observed[0]
    $ProjectedSource = $Read
  }

  $FieldsList = $ProjectedSource.AvailableFields
  $SourceMeta = $ProjectedSource.Metadata
  $SourceComplete = ($null -ne $Binding -and $Binding.Bound) -or ($null -eq $Binding -and $Read.Status -ceq 'Complete')
  if ($FieldsList -isnot [array] -or ($SourceComplete -and $SourceMeta -isnot [Collections.IDictionary]) -or
    (!$SourceComplete -and $null -eq $Binding -and ($null -ne $SourceMeta -or $FieldsList.Count))) {
    throw 'The partial service returned inconsistent field evidence.'
  }
  $Metadata = [ordered]@{}
  if ($SourceComplete) {
    foreach ($Field in $FieldsList) {
      if ($Field -cnotin $Allowed -or $SourceMeta.get_Keys() -cnotcontains $Field -or ($null -ne $SourceMeta[$Field] -and $SourceMeta[$Field] -isnot [string]) -or $Metadata.Contains($Field)) {
        throw 'The partial service returned an unqualified identity field.'
      }
      if ($Field -ceq 'SignatureSha256' -and $SourceMeta[$Field] -and $SourceMeta[$Field] -cnotmatch '^[0-9A-Fa-f]{64}$') { throw 'The partial service returned an invalid signature-part hash.' }
      $Metadata[$Field] = $SourceMeta[$Field]
    }
  }
  # Keep detached evidence in an explicit caller-owned sink, never in the
  # authored model, signature history or complete-artifact cache.
  $ObsSourceIdentity = $(if ($null -ne $Binding) { Get-WinGetArtifactObservationValue $Binding 'SourceIdentity' } else { Get-WinGetArtifactObservationValue $Read 'SourceIdentity' })
  $ObsMemberIdentity = $(if ($null -ne $Binding) { Get-WinGetArtifactObservationValue $Binding 'MemberIdentity' } else { Get-WinGetArtifactObservationValue $Read 'MemberIdentity' })
  $ObsTransport = $(if ($null -ne $Binding) { Get-WinGetArtifactObservationValue $Binding 'Transport' } else { Get-WinGetArtifactObservationValue $Read 'Transport' })
  $Observation = [pscustomobject]@{
    InstallerIndex    = $InstallerIndex
    Result            = $Read
    Binding           = $Binding
    SourceIdentity    = $ObsSourceIdentity
    MemberIdentity    = $ObsMemberIdentity
    Transport         = $ObsTransport
    ArtifactVerified  = $EffectiveVerified
    WholeFileVerified = $WholeFileVerified
    QualifiedFields   = [string[]]@()
  }
  $Operation.AnalysisEvidence.Add($Observation)
  if ($null -ne $Binding -and !$Binding.Bound) {
    $ReasonLabel = if ($Binding.Reason) { [string]$Binding.Reason } else { 'Rejected' }
    $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.Partial.BindingRejected' -Source 'Partial installer analysis' -Message "Partial artifact binding was rejected ($ReasonLabel): $($Binding.Diagnostic) Existing installer fields are retained." -Kind Risk -Areas Metadata, Security -AffectedFields ProductCode, AppsAndFeaturesEntries, SignatureSha256 -Evidence $Binding
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry
    return
  }
  if ($null -eq $Binding -and $Read.Status -cne 'Complete') {
    $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.Partial.Incomplete' -Source 'Partial installer analysis' -Message "Partial identity inspection was $($Read.Reason); existing installer fields are retained." -Kind Incomplete -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries, SignatureSha256 -Evidence $Read
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry
    return
  }
  if (!$EffectiveVerified) {
    $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.Partial.ArtifactUnbound' -Source 'Partial installer analysis' -Message 'Partial metadata is not bound to complete installer bytes or the declared hash; it is retained as evidence without changing identity fields.' -Kind Risk -Areas Metadata, Security -AffectedFields ProductCode, AppsAndFeaturesEntries, SignatureSha256 -Evidence $Read
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry
    return
  }

  $Qualified = [Collections.Generic.List[string]]::new()
  if ($FieldsList -ccontains 'SignatureSha256') { $Qualified.Add('SignatureSha256') }
  # An MSI property is not evidence of a custom ARP registration. Refresh only
  # an unambiguous MSI-owned entry, preserving display and publisher overrides.
  $Arp = $Installer['AppsAndFeaturesEntries']
  $SoleMsiArp = $null -ne $Arp -and $Arp.Count -eq 1 -and (!$Arp[0].Contains('InstallerType') -or $Arp[0]['InstallerType'] -cin 'msi', 'wix')
  $OwnsArpIdentity = $SoleMsiArp -and (!$Arp[0]['ProductCode'] -or ($OldInstaller['ProductCode'] -and $Arp[0]['ProductCode'] -ieq $OldInstaller['ProductCode']))
  $NativeProductReference = $OldInstaller['ProductCode'] -match '^\{[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$'
  if ($Installer['InstallerType'] -cin 'msi', 'wix' -and $NativeProductReference -and (!$Arp -or $OwnsArpIdentity) -and $FieldsList -ccontains 'ProductCode') {
    $Qualified.Add('ProductCode')
  }
  if ($Installer['InstallerType'] -cin 'msi', 'wix' -and $OwnsArpIdentity) {
    if ($FieldsList -ccontains 'UpgradeCode') { $Qualified.Add('AppsAndFeaturesEntries.UpgradeCode') }
    if ($FieldsList -ccontains 'ProductCode' -and $OldInstaller['ProductCode'] -and $Arp[0]['ProductCode'] -ieq $OldInstaller['ProductCode']) {
      $Qualified.Add('AppsAndFeaturesEntries.ProductCode')
    }
  }
  $HasTransforms = $Installer['InstallerSwitches'] -is [Collections.IDictionary] -and
  @($Installer.InstallerSwitches.Values | Where-Object { $_ -is [string] -and $_ -match '(?<![A-Za-z0-9_])TRANSFORMS\s*=' }).Count
  if ($Installer['InstallerType'] -cin 'msi', 'wix' -and $HasTransforms) {
    $Qualified.Clear()
    $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.Partial.TransformsNotApplied' -Source 'Partial installer analysis' -Message 'Base MSI identity does not qualify manifest transforms; existing identity fields are retained.' -Kind Unsupported -Areas Metadata -AffectedFields ProductCode, AppsAndFeaturesEntries -Evidence $ProjectedSource
    Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry
  }
  $Observation.QualifiedFields = $Qualified.ToArray()
  Set-WinGetInstallerManifestMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry $InstallerEntry -Metadata $Metadata -ParserName 'Partial installer analysis' -DiagnosticCollection $DiagnosticCollection -AvailableFields $Qualified.ToArray()
}

function Remove-WinGetEmptyManifestValue {
  <#
  .SYNOPSIS
    Remove structurally empty dictionaries and arrays from an installer entry.
  .DESCRIPTION
    Parser normalization can remove the final field from a nested dictionary or
    the final item from an array, leaving values that serialize as invalid `{}`
    or `[]` collections. This helper recursively drops empty dictionary and
    array values, including null and emptied items nested inside arrays, while
    preserving every meaningful value without rewriting it.
  .PARAMETER Installer
    The mutable dictionary to normalize, such as an effective installer entry.
  #>
  [OutputType([void])]
  param (
    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$Installer
  )

  if (([System.Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) {
    [Dumplings.WinGet.WinGetManifestFast]::RemoveEmptyValues($Installer)
    return
  }

  foreach ($Key in @($Installer.Keys)) {
    $Value = $Installer[$Key]
    if ($Value -is [System.Collections.IDictionary]) {
      Remove-WinGetEmptyManifestValue -Installer $Value
      if ($Value.Count -eq 0) { $Installer.Remove($Key) }
    } elseif ($Value -is [System.Collections.IList]) {
      $Items = [System.Collections.Generic.List[object]]::new()
      foreach ($Item in @($Value)) {
        # Null items and dictionaries with no remaining fields have no schema-valid
        # manifest representation.
        if ($null -eq $Item) { continue }
        if ($Item -is [System.Collections.IDictionary]) {
          Remove-WinGetEmptyManifestValue -Installer $Item
          if ($Item.Count -eq 0) { continue }
        }
        $Items.Add($Item)
      }
      if ($Items.Count -eq 0) {
        $Installer.Remove($Key)
      } elseif ($Items.Count -ne $Value.Count) {
        $Installer[$Key] = $Items.ToArray()
      }
    }
  }
}

function Get-WinGetInstallerReleaseDate {
  <#
  .SYNOPSIS
    Resolve the installer release date from the Last-Modified response header
  .DESCRIPTION
    Best-effort evidence for installer entries without a task-provided
    ReleaseDate. Uses the headers of the fresh download response when
    available, otherwise issues a lightweight header request. Returns $null
    when the server does not provide a usable Last-Modified value.
  .PARAMETER Uri
    The installer URL
  .PARAMETER DownloadResult
    The native download result when the installer was downloaded in this run
  .PARAMETER HeaderReader
    Optional bound Get-WebResponseHeader command.
  .PARAMETER SkipFallback
    Do not use ambient HTTP when a downloader was explicitly bound without a header reader.
  .PARAMETER Logger
    The scriptblock or method used for diagnostics
  .OUTPUTS
    The release date in yyyy-MM-dd format, or $null when unavailable.
  #>
  [OutputType([string])]
  param (
    [Parameter(Mandatory, HelpMessage = 'The installer URL')]
    [uri]$Uri,
    [Parameter(HelpMessage = 'The native download result when the installer was downloaded in this run')]
    $DownloadResult,
    [Parameter(DontShow)]$HeaderReader,
    [Parameter(DontShow)][switch]$SkipFallback,
    [Parameter(DontShow, HelpMessage = 'The scriptblock or method for diagnostics')]
    [ValidateScript({ Get-Member -InputObject $_ -Name 'Invoke' -MemberType 'Method' })]
    $Logger = { param($Message, $Level) Write-Host $Message }
  )

  if ($Uri.Scheme -cnotin @('http', 'https')) { return $null }

  $HeaderInfo = $null
  if ($DownloadResult -and -not [string]::IsNullOrWhiteSpace([string]$DownloadResult.ResponseHeaders)) {
    $HeaderInfo = ConvertFrom-WinGetDownloadResponseHeader -Result $DownloadResult -Uri $Uri
  } else {
    if ($SkipFallback) { return $null }
    # Some servers reject HEAD, so fall back to a headers-only GET.
    foreach ($Method in @([System.Net.Http.HttpMethod]::Head, [System.Net.Http.HttpMethod]::Get)) {
      try {
        $HeaderInfo = if ($HeaderReader) { & $HeaderReader -Uri $Uri.AbsoluteUri -Method $Method -ConnectionTimeoutSeconds 30 }
        else { Get-WebResponseHeader -Uri $Uri.AbsoluteUri -Method $Method -ConnectionTimeoutSeconds 30 }
        break
      } catch {
        $HeaderInfo = $null
        $LastHeaderError = $_
      }
    }
    if (-not $HeaderInfo) {
      $Logger.Invoke("Failed to read the Last-Modified header from ${Uri}: $($LastHeaderError.Exception.Message)", 'Verbose')
      return $null
    }
  }

  $LastModified = [string]@($HeaderInfo.Headers['Last-Modified'])[0]
  if ([string]::IsNullOrWhiteSpace($LastModified)) { return $null }

  $Parsed = [System.DateTimeOffset]::MinValue
  if (-not [System.DateTimeOffset]::TryParse($LastModified, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$Parsed)) {
    $Logger.Invoke("The Last-Modified header from ${Uri} is not a valid HTTP date: ${LastModified}", 'Verbose')
    return $null
  }
  return $Parsed.ToUniversalTime().ToString('yyyy-MM-dd')
}

$Script:WinGetUpdateLazyFamilyOwners = @{
  'Get-NSISInfo'                          = 'Installer.NSIS'
  'Get-InnoInfo'                          = 'Installer.Inno'
  'Get-AdvancedInstallerMsiInfo'          = 'Installer.AdvancedInstaller'
  'Get-MsiInstallerInfo'                  = 'Installer.MSI'
  'Get-BurnInfo'                          = 'Installer.Burn'
  'Get-MSIXInfo'                          = 'Installer.MSIX'
  'Get-DotNetInstallerNestedMsiSelection' = 'Installer.DotNetInstaller'
  'Get-InstallShieldInfo'                 = 'Installer.InstallShield'
  'Get-InstallShieldMsiInfo'              = 'Installer.InstallShield'
}

function Invoke-UpdateFamilyCommand {
  param ([Parameter(Mandatory)][string]$Name, [Collections.IDictionary]$Arguments = @{} )
  $OwnerPluginId = $Script:WinGetUpdateLazyFamilyOwners[$Name]
  if ($OwnerPluginId -and
    (Get-Command -Name 'Test-DumplingsPluginLoaderActive' -CommandType Function, Alias -ErrorAction Ignore) -and
    (Test-DumplingsPluginLoaderActive)) {
    if (Get-Command -Name 'Test-DumplingsPluginSelected' -CommandType Function, Alias -ErrorAction Ignore) {
      if (-not (Test-DumplingsPluginSelected -Id $OwnerPluginId)) {
        throw "Cannot load plugin '$OwnerPluginId' outside the active selection."
      }
      $Cmd = Get-Command -Name $Name -ListImported -CommandType Alias, Function -ErrorAction Ignore | Select-Object -First 1
      if ($null -eq $Cmd) {
        Import-DumplingsPlugin -Id $OwnerPluginId
        $Cmd = Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Stop | Select-Object -First 1
      }
    } else {
      Import-DumplingsPlugin -Id $OwnerPluginId
      $Cmd = Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Stop | Select-Object -First 1
    }
    return (& $Cmd @Arguments)
  }
  $Cmd = Get-Command -Name $Name -CommandType Alias, Function -ErrorAction Stop | Select-Object -First 1
  & $Cmd @Arguments
}

function Get-WinGetManifestUpdateAffectedField {
  <#
  .SYNOPSIS
    Determine which parser-managed fields are relevant to one partial manifest update.
  .PARAMETER Installer
    Effective installer entry being refreshed.
  .PARAMETER InstallerEntry
    Task-provided overrides that take precedence over parser evidence.
  #>
  [OutputType([string[]])]
  param (
    [Parameter(Mandatory)][System.Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][System.Collections.IDictionary]$InstallerEntry
  )

  $Fields = [System.Collections.Generic.List[string]]::new()
  foreach ($Field in @('ProductCode', 'SignatureSha256', 'PackageFamilyName', 'MinimumOSVersion', 'Platform', 'Capabilities', 'RestrictedCapabilities', 'AppsAndFeaturesEntries')) {
    if ($Installer.Contains($Field) -and -not $InstallerEntry.Contains($Field)) { $Fields.Add($Field) }
  }
  if ($Installer.Contains('AppsAndFeaturesEntries') -and -not $InstallerEntry.Contains('AppsAndFeaturesEntries')) {
    foreach ($Field in @('DisplayName', 'DisplayVersion', 'Publisher', 'UpgradeCode', 'AppsAndFeaturesInstallerType')) { $Fields.Add($Field) }
  }
  if ($Installer.Contains('InstallationMetadata') -and $Installer.InstallationMetadata -is [System.Collections.IDictionary] -and
    $Installer.InstallationMetadata.Contains('DefaultInstallLocation')) {
    $OverridesLocation = $InstallerEntry.Contains('InstallationMetadata') -and $InstallerEntry.InstallationMetadata -is [System.Collections.IDictionary] -and
    $InstallerEntry.InstallationMetadata.Contains('DefaultInstallLocation')
    if (-not $OverridesLocation) {
      $Fields.Add('DefaultInstallLocation')
      $Fields.Add('InstallationMetadata.DefaultInstallLocation')
    }
  }
  return [string[]]@($Fields | Sort-Object -Unique)
}

function Add-WinGetManifestUpdateDiagnostic {
  <#
  .SYNOPSIS
    Resolve diagnostics for one installer entry and append them to its diagnostic buffer.
  .PARAMETER Collection
    Collection of resolved diagnostics for the installer entry.
  .PARAMETER Diagnostic
    Context-neutral or previously resolved diagnostics.
  .PARAMETER Installer
    Effective installer entry being refreshed.
  .PARAMETER InstallerEntry
    Task-provided overrides that take precedence over parser evidence.
  .PARAMETER ConfirmedFamily
    Indicates that the declared installer family was structurally confirmed.
  #>
  param (
    [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Collection,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Diagnostic,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][System.Collections.IDictionary]$InstallerEntry,
    [AllowEmptyCollection()][string[]]$ExtraAffectedFields = @(),
    [switch]$ConfirmedFamily
  )

  $AffectedFields = @(Get-WinGetManifestUpdateAffectedField -Installer $Installer -InstallerEntry $InstallerEntry)
  if (@($ExtraAffectedFields).Count -gt 0) {
    $AffectedFields = [string[]]@($AffectedFields + @($ExtraAffectedFields) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique)
  }
  foreach ($Item in @(Resolve-InstallerDiagnostics -Diagnostic $Diagnostic -Scenario ManifestUpdate -AffectedField $AffectedFields -ConfirmedFamily:$ConfirmedFamily)) {
    $Collection.Add($Item)
  }
}

function Get-WinGetArtifactObservationValue {
  param ($Observation, [string]$Name)
  if ($Observation -is [Collections.IDictionary]) { return $Observation[$Name] }
  if ($null -ne $Observation -and $Observation.PSObject.Properties[$Name]) {
    return $Observation.PSObject.Properties[$Name].Value
  }
}

function Resolve-WinGetZipExtractedMember {
  param (
    [Parameter(Mandatory)]$Operation,
    [Parameter(Mandatory)][string]$ArtifactKey,
    [Parameter(Mandatory)][string]$InstallerPath,
    [Parameter(Mandatory)][string[]]$RelativePaths,
    [switch]$AllowMissing,
    [long]$MaximumExpandedBytes = [long](Get-InstallerToolkitLimits).ArchiveMaximumExpandedBytes
  )

  $State = $null
  if (-not $Operation.ArchiveExtractions.TryGetValue($ArtifactKey, [ref]$State)) {
    $State = [pscustomobject]@{
      ExpandedBytes  = 0L
      ExtractedPaths = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
      MissingPaths   = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      OwnedRoots     = [Collections.Generic.List[string]]::new()
    }
    $Operation.ArchiveExtractions[$ArtifactKey] = $State
  }

  $NormalizedByRaw = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
  $ToExtract = [Collections.Generic.List[string]]::new()
  $SeenToExtract = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($RawPath in $RelativePaths) {
    $Normalized = ConvertTo-NormalizedArchiveRelativePath -RelativePath $RawPath
    $NormalizedByRaw[$RawPath] = $Normalized
    if (-not $State.ExtractedPaths.Contains($Normalized) -and -not $State.MissingPaths.Contains($Normalized)) {
      if ($SeenToExtract.Add($Normalized)) { $ToExtract.Add($Normalized) }
    }
  }

  if ($ToExtract.Count -gt 0) {
    $RemainingBudget = $MaximumExpandedBytes - $State.ExpandedBytes
    if ($RemainingBudget -le 0) {
      throw "The archive selection exceeds the $MaximumExpandedBytes-byte output limit."
    }
    $Extracted = Expand-TempArchive -Path $InstallerPath -ExactRelativePath $ToExtract.ToArray() `
      -CollisionAction Error -MaximumExpandedBytes $RemainingBudget -AllowMissing:$AllowMissing -PassThru
    if ($null -eq $Extracted -or -not $Extracted.PSObject.Properties['ExtractedPaths']) {
      throw 'Expand-TempArchive -PassThru did not return a structured extraction result.'
    }
    if ($Extracted.RootPath) {
      $null = $Operation.OwnedDirectories.Add($Extracted.RootPath)
      $State.OwnedRoots.Add($Extracted.RootPath)
    }
    $AddedBytes = if ($Extracted.PSObject.Properties['ExpandedBytes']) { [long]$Extracted.ExpandedBytes } else { 0L }
    $State.ExpandedBytes += $AddedBytes
    foreach ($Pair in $Extracted.ExtractedPaths.GetEnumerator()) {
      $NormKey = ConvertTo-NormalizedArchiveRelativePath -RelativePath ([string]$Pair.Key)
      $State.ExtractedPaths[$NormKey] = [string]$Pair.Value
    }
    if ($Extracted.PSObject.Properties['MissingPaths']) {
      foreach ($MissingKey in @($Extracted.MissingPaths)) {
        $NormMissing = ConvertTo-NormalizedArchiveRelativePath -RelativePath ([string]$MissingKey)
        $null = $State.MissingPaths.Add($NormMissing)
      }
    }
  }

  $ResolvedPaths = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
  $Missing = [Collections.Generic.List[string]]::new()
  foreach ($RawPath in $RelativePaths) {
    $Normalized = $NormalizedByRaw[$RawPath]
    if ($State.ExtractedPaths.Contains($Normalized)) {
      $ResolvedPaths[$RawPath] = $State.ExtractedPaths[$Normalized]
    } else {
      $Missing.Add($RawPath)
    }
  }
  if ($Missing.Count -gt 0 -and -not $AllowMissing) {
    throw "The archive does not contain the declared entry: $($Missing[0])"
  }
  return [pscustomobject]@{
    ExtractedPaths = $ResolvedPaths
    MissingPaths   = @($Missing)
  }
}

function Invoke-WinGetPortableZipSignatureRegistration {
  param (
    [Parameter(Mandatory)]$Operation,
    [Parameter(Mandatory)][string]$ArtifactKey,
    [Parameter(Mandatory)][Collections.IDictionary]$Installer,
    [Parameter(Mandatory)][string]$InstallerPath,
    [Parameter(Mandatory)][object[]]$DeclaredNested,
    [Parameter(Mandatory)]$Logger
  )

  $AliasCounts = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($NestedEntry in $DeclaredNested) {
    $RawAlias = if ($NestedEntry.Contains('PortableCommandAlias')) { [string]$NestedEntry['PortableCommandAlias'] } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($RawAlias)) {
      $NormAlias = $RawAlias.Trim().ToLowerInvariant()
      $AliasCounts[$NormAlias] = ($AliasCounts.ContainsKey($NormAlias) ? $AliasCounts[$NormAlias] : 0) + 1
    }
  }
  $DuplicateAliases = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Pair in $AliasCounts.GetEnumerator()) {
    if ($Pair.Value -gt 1) { $null = $DuplicateAliases.Add($Pair.Key) }
  }

  # Validate each declaration individually so one malformed entry does not discard
  # unrelated valid nested executables in the same archive.
  $EligibleEntries = [Collections.Generic.List[object]]::new()
  $EligibleNormalizedPaths = [Collections.Generic.List[string]]::new()
  $SeenNormalized = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($NestedEntry in $DeclaredNested) {
    $RawPath = if ($NestedEntry.Contains('RelativeFilePath')) { [string]$NestedEntry['RelativeFilePath'] } else { '' }
    if ([string]::IsNullOrWhiteSpace($RawPath)) { continue }
    $NormalizedPath = $null
    try {
      $NormalizedPath = ConvertTo-NormalizedArchiveRelativePath -RelativePath $RawPath
    } catch {
      $SafeDecl = Format-InstallerSignatureDisplayText -Value $RawPath -MaxLength 80
      $Logger.Invoke("Nested portable declaration '${SafeDecl}' is invalid ($($_.Exception.GetType().Name)); skipping entry.", 'Warning')
      continue
    }
    if (-not (Test-InstallerSignatureNestedFileEligible -RelativeFilePath $NormalizedPath)) { continue }
    $EligibleEntries.Add([pscustomobject]@{ Entry = $NestedEntry; NormalizedPath = $NormalizedPath })
    if ($SeenNormalized.Add($NormalizedPath)) { $EligibleNormalizedPaths.Add($NormalizedPath) }
  }
  if ($EligibleNormalizedPaths.Count -eq 0) { return }

  try {
    $PortableResult = Resolve-WinGetZipExtractedMember -Operation $Operation -ArtifactKey $ArtifactKey `
      -InstallerPath $InstallerPath -RelativePaths $EligibleNormalizedPaths.ToArray() -AllowMissing
    foreach ($MissingPath in @($PortableResult.MissingPaths)) {
      $SafeMissing = Format-InstallerSignatureDisplayText -Value $MissingPath -MaxLength 80
      $Logger.Invoke("Nested portable payload '${SafeMissing}' was not found in the archive; signer baseline unchanged.", 'Warning')
    }
    $ObservedIdentities = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($Item in $EligibleEntries) {
      if (-not $PortableResult.ExtractedPaths.Contains($Item.NormalizedPath)) { continue }
      $NestedId = Resolve-InstallerSignatureNestedIdentity -NestedFile $Item.Entry -DuplicateAliases $DuplicateAliases
      if (-not $ObservedIdentities.Add($NestedId)) { continue }
      Register-PackageTaskInstallerSignature -Task $Operation.SignatureTask -Installer $Installer `
        -Path $PortableResult.ExtractedPaths[$Item.NormalizedPath] -Role Nested -NestedIdentity $NestedId -Logger $Logger
    }
  } catch {
    $Logger.Invoke("Nested portable signature extraction skipped ($($_.Exception.GetType().Name)); signer baseline unchanged.", 'Warning')
  }
}

function Update-WinGetInstallerManifestInstallerMetadata {
  <#
  .SYNOPSIS
    Update the metadata of the installer entry
  .DESCRIPTION
    Update the metadata of the installer entry using the provided installer metadata
  .PARAMETER Installer
    The installer to update
  .PARAMETER OldInstaller
    The old installer for reference
  .PARAMETER InstallerEntry
    The installer entry to use for updating the installer
  .PARAMETER Installers
    The installers that have updated for reference (e.g., hashes)
  .PARAMETER SkipInstallerAnalysis
    Skip nested payload extraction, installer-family detection, and static metadata parsers
  .PARAMETER DiagnosticCollection
    Resolved diagnostics for this installer entry. Omit to render them through Logger.
  #>
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The installer to update')]
    [System.Collections.IDictionary]$Installer,
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The old installer for reference')]
    [System.Collections.IDictionary]$OldInstaller,
    [Parameter(Mandatory, HelpMessage = 'The installer entry to use for updating the installer')]
    [System.Collections.IDictionary]$InstallerEntry,
    [Parameter(HelpMessage = 'The hashtable of downloaded installer files, with installer URL as the key and installer path as the value')]
    [System.Collections.IDictionary]$InstallerFiles,
    [Parameter(HelpMessage = 'Skip nested payload extraction, installer-family detection, and static metadata parsers')]
    [switch]$SkipInstallerAnalysis,
    [Parameter(DontShow)]
    [System.Collections.Generic.List[object]]$DiagnosticCollection = [System.Collections.Generic.List[object]]::new(),
    [Parameter(DontShow)]$Operation,
    [Parameter(DontShow)][int]$InstallerIndex = 0,
    [Parameter(DontShow)][int]$PriorObservationIndex = 0,
    [Parameter(DontShow, HelpMessage = 'The scriptblock or method for logging')]
    [ValidateScript({ Get-Member -InputObject $_ -Name 'Invoke' -MemberType 'Method' })]
    $Logger = { param($Message, $Level) Write-Host $Message }
  )


  $OwnOperation = $null -eq $Operation
  if ($OwnOperation) { $Operation = New-WinGetManifestUpdateContext }
  try {
    $OwnDiagnosticCollection = -not $PSBoundParameters.ContainsKey('DiagnosticCollection')

    # Replace the whitespace in the installer URL with %20 to make it clickable
    # Keep the original URL for reference in downloading
    $OriginalInstallerUrl = $Installer.InstallerUrl
    $Installer.InstallerUrl = $Installer.InstallerUrl.Replace(' ', '%20')
    $CanonicalInstallerUrl = try { Get-InstallerVerificationUrlKey -Uri $OriginalInstallerUrl } catch { $Installer.InstallerUrl }

    $VerificationSpec = $null
    if ($Operation.Verifications -and $Operation.Verifications.Contains($CanonicalInstallerUrl)) {
      $VerificationSpec = $Operation.Verifications[$CanonicalInstallerUrl]
    } elseif ($null -ne $Operation.ResolvedVerificationConfig -and $Operation.ResolvedVerificationConfig.Required) {
      throw "Task requires InstallerVerification for '$CanonicalInstallerUrl', but no verification specification was registered for this installer."
    }

    $DeclaredHash = if ($InstallerEntry.Contains('InstallerSha256') -and $Installer.Contains('InstallerSha256')) {
      $Installer.InstallerSha256
    }
    $CachedPaths = @(
      if ($Operation.Files.ContainsKey($CanonicalInstallerUrl)) { $Operation.Files[$CanonicalInstallerUrl] }
      if ($Operation.Files.ContainsKey($OriginalInstallerUrl)) { $Operation.Files[$OriginalInstallerUrl] }
      if ($InstallerFiles) {
        if ($InstallerFiles.Contains($CanonicalInstallerUrl)) { $InstallerFiles[$CanonicalInstallerUrl] }
        if ($OriginalInstallerUrl -cne $CanonicalInstallerUrl -and $InstallerFiles.Contains($OriginalInstallerUrl)) { $InstallerFiles[$OriginalInstallerUrl] }
      }
      if ($Script:WinGetSharedInstallerFiles.Contains($CanonicalInstallerUrl)) { $Script:WinGetSharedInstallerFiles[$CanonicalInstallerUrl] }
      if ($OriginalInstallerUrl -cne $CanonicalInstallerUrl -and $Script:WinGetSharedInstallerFiles.Contains($OriginalInstallerUrl)) { $Script:WinGetSharedInstallerFiles[$OriginalInstallerUrl] }
    )
    $Artifact = $null
    foreach ($CachedPath in $CachedPaths) {
      if (!$CachedPath) { continue }
      $File = Get-Item -LiteralPath $CachedPath -ErrorAction SilentlyContinue
      if ($File -is [IO.FileInfo] -and (Test-InstallerTrackingCompleteArtifact -File $File -Observation $Operation.FileEvidence[$File.FullName])) {
        $Artifact = $File
        break
      }
    }

    # Full acquires complete local bytes when not already cached; CachedOnly never downloads.
    # An active installer verification obligation always requires complete local bytes.
    $MustAcquireForVerification = $null -ne $VerificationSpec
    $Acquire = $Operation.AcquisitionPolicy -ceq 'Full'
    $DownloadResult = $null
    if (!$Artifact -and $Acquire) {
      $Logger.Invoke("Downloading $($Installer.InstallerUrl)", 'Verbose')
      $InstallerPath = New-TempFile
      $null = $Operation.OwnedFiles.Add($InstallerPath)
      $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
      try {
        if ($Operation.Downloader) {
          $DownloadResult = & $Operation.Downloader -Uri $Installer.InstallerUrl -DestinationPath $InstallerPath
        } else {
          $DownloadResult = Invoke-WinGetInstallerDownload -Uri $Installer.InstallerUrl -DestinationPath $InstallerPath
        }
      } finally { if ($Operation.Performance) { $Operation.Performance.Record('Download', $StartedAt) } }
      if ($null -eq $DownloadResult -or $DownloadResult -is [array] -or
        (Get-WinGetArtifactObservationValue $DownloadResult 'DestinationPath') -cne [string]$InstallerPath) {
        throw 'The downloader must return one result for the updater-owned destination.'
      }
      $Artifact = Get-Item -LiteralPath $InstallerPath -ErrorAction SilentlyContinue
      if ($Artifact -isnot [IO.FileInfo] -or !(Test-InstallerTrackingCompleteArtifact -File $Artifact -Observation $DownloadResult)) {
        throw "Installer acquisition for '$($Installer.InstallerUrl)' did not produce a complete file."
      }
      $Operation.Files[$CanonicalInstallerUrl] = $Artifact.FullName
      $Operation.Files[$OriginalInstallerUrl] = $Artifact.FullName
    }
    if (!$Artifact) {
      if ($MustAcquireForVerification) {
        throw "Installer verification for '$CanonicalInstallerUrl' requires a complete cached installer file under AcquisitionPolicy '$($Operation.AcquisitionPolicy)'."
      }
      if (!$DeclaredHash) {
        throw "Installer acquisition policy '$($Operation.AcquisitionPolicy)' requires a complete cached file or a declared InstallerSha256 for '$($Installer.InstallerUrl)'."
      }
      # A later variant of the same URL can still acquire bytes in this update.
      if (!$Operation.DeferredHashes.ContainsKey($CanonicalInstallerUrl)) {
        $Operation.DeferredHashes[$CanonicalInstallerUrl] = [Collections.Generic.List[string]]::new()
      }
      $Operation.DeferredHashes[$CanonicalInstallerUrl].Add($DeclaredHash)
    }

    $ObservedHash = $null
    $TransferEvidence = $null
    if ($Artifact) {
      $Logger.Invoke('Processing installer data...', 'Verbose')
      $TransferEvidence = $DownloadResult ?? $Operation.FileEvidence[$Artifact.FullName]

      # Get installer SHA256
      $InstallerPath = $Artifact.FullName
      $ArtifactKey = "$($Artifact.FullName)|$($Artifact.Length)|$($Artifact.CreationTimeUtc.Ticks)|$($Artifact.LastWriteTimeUtc.Ticks)"
      $NeedFreshHash = (-not $Operation.Hashes.ContainsKey($ArtifactKey)) -or ($MustAcquireForVerification -and -not $Operation.VerifiedHashes.Contains($ArtifactKey))
      if ($NeedFreshHash) {
        $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
        try {
          $Evidence = $Operation.FileEvidence[$InstallerPath]
          $EvidenceHash = Get-WinGetArtifactObservationValue $Evidence 'Sha256'
          # For protected artifacts, always hash the file bytes directly in this operation rather than trusting an external stamp.
          $CanReuseExternalStamp = (-not $MustAcquireForVerification) -and ($EvidenceHash -match '^[a-fA-F0-9]{64}$') -and ((Get-WinGetArtifactObservationValue $Evidence 'Identity') -ceq $ArtifactKey)
          if ($CanReuseExternalStamp) {
            $Operation.Hashes[$ArtifactKey] = $EvidenceHash.ToUpperInvariant()
          } else {
            $Operation.Hashes[$ArtifactKey] = (Get-FileHash -LiteralPath $InstallerPath -Algorithm SHA256).Hash
            $null = $Operation.VerifiedHashes.Add($ArtifactKey)
          }
        } finally { if ($Operation.Performance) { $Operation.Performance.Record('Hash', $StartedAt) } }
      }
      $ObservedHash = $Operation.Hashes[$ArtifactKey]
      $ExpectedHashes = @(
        if ($DeclaredHash) { $DeclaredHash }
        if ($Operation.DeferredHashes.ContainsKey($CanonicalInstallerUrl)) { $Operation.DeferredHashes[$CanonicalInstallerUrl] }
      )
      foreach ($ExpectedHash in $ExpectedHashes) {
        if ($ExpectedHash -ine $ObservedHash) {
          throw "InstallerSha256 mismatch for '$($Installer.InstallerUrl)': task declared '$ExpectedHash', but the installer file has '$ObservedHash'."
        }
      }
      $null = $Operation.DeferredHashes.Remove($CanonicalInstallerUrl)
      $Installer.InstallerSha256 = $ObservedHash

      if ($null -ne $VerificationSpec) {
        $ExistingReceipt = $null
        if ($Operation.FileEvidence -is [Collections.IDictionary] -and $Operation.FileEvidence.Contains($InstallerPath) -and $Operation.FileEvidence[$InstallerPath] -is [Collections.IDictionary]) {
          $RecMap = $Operation.FileEvidence[$InstallerPath]['Verifications']
          if ($RecMap -is [Collections.IDictionary] -and $RecMap.Contains($VerificationSpec.PolicyDigest)) {
            $CandidateRec = $RecMap[$VerificationSpec.PolicyDigest]
            if (Test-InstallerVerificationReceiptValid -Receipt $CandidateRec -PolicyDigest $VerificationSpec.PolicyDigest -ContentSha256 $ObservedHash -NowUtc $Operation.NowUtc) {
              $ExistingReceipt = $CandidateRec
            }
          }
        }
        if ($null -eq $ExistingReceipt) {
          $Receipt = Invoke-InstallerArtifactVerification -Path $InstallerPath -Spec $VerificationSpec `
            -Cache $Operation.VerificationCache -SidecarFetcher $Operation.SidecarFetcher `
            -Logger $Logger -NowUtc $Operation.NowUtc
          if (-not [StringComparer]::Ordinal.Equals([string]$Receipt.ContentSha256, $ObservedHash)) {
            throw "Installer file '$InstallerPath' changed between SHA-256 calculation ('$ObservedHash') and verification ('$($Receipt.ContentSha256)')."
          }
          if ($Receipt.Verified -and $Receipt.Mode -ceq 'Enforce' -and $Operation.FileEvidence -is [Collections.IDictionary]) {
            $RecDict = New-InstallerOrdinalDictionary
            $RecDict[$VerificationSpec.PolicyDigest] = $Receipt
            Merge-InstallerFileEvidence -Destination $Operation.FileEvidence -Path $InstallerPath -Entry ([ordered]@{
                Identity      = $ArtifactKey
                Sha256        = $ObservedHash
                Verifications = $RecDict
              })
          }
        }
        if ($VerificationSpec.Mode -ceq 'Enforce') {
          $null = $Operation.ConsumedEnforcedVerifications.Add($CanonicalInstallerUrl)
        }
      }

      Register-PackageTaskInstallerSignature -Task $Operation.SignatureTask -Installer $Installer -Path $InstallerPath -Logger $Logger

      # Extract only declared nested files using exact literal paths and one shared per-artifact budget.
      # This extraction exists solely for static analysis and signature verification, and is omitted when the caller opts out.
      $EffectiveInstallerType = $Installer.Contains('NestedInstallerType') ? $Installer.NestedInstallerType : $Installer.InstallerType
      $EffectiveInstallerPath = $InstallerPath
      if (-not ($SkipInstallerAnalysis -or $Operation.AnalysisMode -ceq 'Partial') -and $Installer.InstallerType -ieq 'zip') {
        $DeclaredNested = @(
          if ($Installer.Contains('NestedInstallerFiles')) {
            foreach ($Item in @($Installer.NestedInstallerFiles)) {
              if ($Item -is [Collections.IDictionary]) { $Item }
            }
          }
        )
        if ($Installer.NestedInstallerType -ine 'portable') {
          if ($DeclaredNested.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$DeclaredNested[0]['RelativeFilePath'])) {
            throw "The zip installer with NestedInstallerType '$($Installer.NestedInstallerType)' is missing a declared NestedInstallerFiles entry."
          }
          if ($DeclaredNested.Count -gt 1 -and $Installer.NestedInstallerType -ine 'font') {
            throw "The zip installer with NestedInstallerType '$($Installer.NestedInstallerType)' declares $($DeclaredNested.Count) NestedInstallerFiles entries; only one primary nested installer is supported."
          }
          $NestedInstallerRelativePath = [string]$DeclaredNested[0]['RelativeFilePath']
          $ExtractedPrimary = Resolve-WinGetZipExtractedMember -Operation $Operation -ArtifactKey $ArtifactKey -InstallerPath $InstallerPath -RelativePaths @($NestedInstallerRelativePath)
          $EffectiveInstallerPath = $ExtractedPrimary.ExtractedPaths[$NestedInstallerRelativePath]
          if ($EffectiveInstallerPath -and $EffectiveInstallerPath -cne $InstallerPath) {
            Register-PackageTaskInstallerSignature -Task $Operation.SignatureTask -Installer $Installer -Path $EffectiveInstallerPath -Role Nested -Logger $Logger
          }
        } elseif ($DeclaredNested.Count -gt 0) {
          Invoke-WinGetPortableZipSignatureRegistration -Operation $Operation -ArtifactKey $ArtifactKey -Installer $Installer -InstallerPath $InstallerPath -DeclaredNested $DeclaredNested -Logger $Logger
        }
      }

      $KnownInstallerTypes = ($SkipInstallerAnalysis -or $Operation.AnalysisMode -ceq 'Partial') ? @() : @('msi', 'wix', 'burn', 'nullsoft', 'inno', 'msix', 'appx')
      if ($EffectiveInstallerType -cin $KnownInstallerTypes) {
        # The declared parser is authoritative when it succeeds. This avoids
        # broad generic-family candidates, including structures embedded inside
        # NSIS/Inno payloads, from overriding a valid outer installer family.
        $ParserInfo = $null
        try {
          $KnownParserArguments = @{
            Path          = $EffectiveInstallerPath
            InstallerType = $EffectiveInstallerType
            Architecture  = $Installer.Architecture
          }
          # Scope remains author-controlled and is forwarded only when present.
          # Avoid reading an absent dictionary key under strict mode.
          if ($Installer.Contains('Scope') -and $Installer.Scope -in @('user', 'machine')) {
            $KnownParserArguments.Scope = $Installer.Scope
          }
          if ($EffectiveInstallerType -ceq 'nullsoft' -and $Installer.Contains('InstallerSwitches') -and
            $Installer.InstallerSwitches -is [Collections.IDictionary]) {
            $Switches = $Installer.InstallerSwitches
            $HasSilentSwitch = $Switches.Contains('Silent') -and -not [string]::IsNullOrWhiteSpace([string]$Switches.Silent)
            $HasCustomSwitch = $Switches.Contains('Custom') -and -not [string]::IsNullOrWhiteSpace([string]$Switches.Custom)
            if ($HasSilentSwitch -or $HasCustomSwitch) {
              # Model the command WinGet uses for silent installation. NSIS /S
              # is implicit when the manifest only supplies a Custom switch.
              $SilentSwitch = $HasSilentSwitch ? [string]$Switches.Silent : '/S'
              $CustomSwitch = $HasCustomSwitch ? [string]$Switches.Custom : ''
              $KnownParserArguments.CommandLine = ('"' + $EffectiveInstallerPath + '" ' + $SilentSwitch + ' ' + $CustomSwitch).Trim()
            }
          }
          $ParserInfo = Invoke-WinGetUpdateParser -Context $Operation -Arguments $KnownParserArguments
        } catch {
          $ParserFailure = $_
          $Analysis = try {
            if ($Operation.Parser) { & $Operation.Parser.Analyze -Path $EffectiveInstallerPath }
            else { Get-WinGetInstallerAnalysis -Path $EffectiveInstallerPath }
          } catch { $null }
          $FormatEvidence = Get-WinGetDeclaredInstallerFormatEvidence -InstallerType $EffectiveInstallerType -Analysis $Analysis
          if ($FormatEvidence.Status -ceq 'NotMatched') {
            $Message = "The manifest-declared '$EffectiveInstallerType' installer was detected as '$($FormatEvidence.DetectedInstallerType)'. $($FormatEvidence.Evidence) Parser error: $($ParserFailure.Exception.Message)"
            $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.DeclaredFamilyMismatch' -Source 'WinGetManifestUpdate' -Message $Message -Kind Mismatch -Areas Detection -AffectedFields InstallerType -Evidence $FormatEvidence
            Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily
            $null = Write-InstallerDiagnostics -Diagnostic @($DiagnosticCollection | Where-Object Id -CEQ $Diagnostic.Id) -Scenario ManifestUpdate -Logger $Logger
            throw $Message
          }
          $AffectedFields = Get-WinGetManifestUpdateAffectedField -Installer $Installer -InstallerEntry $InstallerEntry
          $Diagnostic = New-InstallerDiagnostic -Id "$($EffectiveInstallerType).ParserIncomplete" -Source 'WinGetManifestUpdate' -Message "$($ParserFailure.Exception.Message) $($FormatEvidence.Evidence) Existing installer fields are preserved." -Kind Incomplete -Areas Detection, Metadata -AffectedFields $AffectedFields
          Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily:($FormatEvidence.Status -ceq 'Matched')
        }

        if ($ParserInfo) {
          $DetectedType = [string]$ParserInfo.DetectedInstallerType
          if (-not [string]::IsNullOrWhiteSpace($DetectedType)) {
            $Compatible = Test-WinGetInstallerTypeCompatibility -DeclaredInstallerType $EffectiveInstallerType -DetectedInstallerType $DetectedType
            $ExactPackageTypeRequired = $EffectiveInstallerType -cin @('msix', 'appx')
            if (-not $Compatible -or ($ExactPackageTypeRequired -and $DetectedType -cne $EffectiveInstallerType)) {
              $Message = "The manifest-declared '$EffectiveInstallerType' installer was detected as '$DetectedType'"
              $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.DeclaredFamilyMismatch' -Source $ParserInfo.ParserName -Message $Message -Kind Mismatch -Areas Detection -AffectedFields InstallerType -Evidence ([ordered]@{ Declared = $EffectiveInstallerType; Detected = $DetectedType })
              Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily
              $null = Write-InstallerDiagnostics -Diagnostic @($DiagnosticCollection | Where-Object Id -CEQ $Diagnostic.Id) -Scenario ManifestUpdate -Logger $Logger
              throw $Message
            }
            if ($DetectedType -cne $EffectiveInstallerType -and $EffectiveInstallerType -cin @('msi', 'wix')) {
              $Diagnostic = New-InstallerDiagnostic -Id 'WindowsInstaller.DeclaredBuilderRetained' -Source 'Windows Installer' -Message "The Windows Installer parser identified '$DetectedType' while the manifest declares '$EffectiveInstallerType'; the declared type is retained." -Kind Mismatch -Areas Metadata -AffectedFields InstallerType -Evidence ([ordered]@{ Declared = $EffectiveInstallerType; Detected = $DetectedType })
              Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily
            }
          }

          Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($ParserInfo.Diagnostics) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily

          # Apply each resolved value independently. Missing or explicitly
          # unresolved parser fields warn and retain their existing manifest
          # values instead of rolling back unrelated metadata updates.
          $InstallerBackup = $Installer | Copy-Object
          $PendingCountBefore = $Operation.PendingArpReductions.Count
          try {
            $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject $ParserInfo.InputObject -InstallerType $EffectiveInstallerType -OldInstaller $OldInstaller
            $SetMetadataArgs = @{
              Installer            = $Installer
              OldInstaller         = $OldInstaller
              InstallerEntry       = $InstallerEntry
              Metadata             = $Metadata
              ParserOutputs        = $ParserInfo.InputObject
              ParserName           = $ParserInfo.ParserName
              DiagnosticCollection = $DiagnosticCollection
              ConfirmedFamily      = $true
              PackageVersion       = $Operation.PackageVersion
            }
            if ($Operation.DeferArpLocaleReduction) { $SetMetadataArgs.PendingArpReductions = $Operation.PendingArpReductions }
            Set-WinGetInstallerManifestMetadata @SetMetadataArgs
          } catch {
            while ($Operation.PendingArpReductions.Count -gt $PendingCountBefore) {
              $Operation.PendingArpReductions.RemoveAt($Operation.PendingArpReductions.Count - 1)
            }
            foreach ($Key in @($Installer.Keys)) {
              if ($Key -ceq 'InstallerSha256') { continue }
              if ($InstallerBackup.Contains($Key)) { $Installer[$Key] = $InstallerBackup[$Key] } else { $Installer.Remove($Key) }
            }
            foreach ($Key in @($InstallerBackup.Keys)) {
              if ($Key -ceq 'InstallerSha256' -or $Installer.Contains($Key)) { continue }
              $Installer[$Key] = $InstallerBackup[$Key]
            }
            $AffectedFields = Get-WinGetManifestUpdateAffectedField -Installer $Installer -InstallerEntry $InstallerEntry
            $Diagnostic = New-InstallerDiagnostic -Id "$($ParserInfo.ParserName -replace '[^A-Za-z0-9]+', '.').MetadataApplicationFailed" -Source $ParserInfo.ParserName -Message "Failed to apply $($ParserInfo.ParserName) metadata: $($_.Exception.Message); existing fields are preserved." -Kind Incomplete -Areas Metadata -AffectedFields $AffectedFields
            Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry -ConfirmedFamily
          }
        }
      } elseif ($EffectiveInstallerType -ceq 'exe' -and -not $SkipInstallerAnalysis -and $Operation.AnalysisMode -cne 'Partial') {
        # Generic EXE families remain best effort because static detection can be
        # ambiguous and the manifest does not declare a known type.
        try {
          $ParserInfoArguments = @{
            Path         = $EffectiveInstallerPath
            Architecture = $Installer.Architecture
            Logger       = $Logger
          }
          if ($Installer.Contains('InstallerLocale')) { $ParserInfoArguments.InstallerLocale = $Installer.InstallerLocale }
          if ($Installer.Contains('InstallerSwitches') -and $Installer.InstallerSwitches -is [Collections.IDictionary]) {
            # Generic EXEs have no WinGet silent default. Preserve the authored
            # order: a Dell /passthrough tail must receive vendor switches intact.
            $Switches = $Installer.InstallerSwitches
            $SilentSwitch = $Switches.Contains('Silent') ? [string]$Switches.Silent : ''
            $CustomSwitch = $Switches.Contains('Custom') ? [string]$Switches.Custom : ''
            if ($SilentSwitch -or $CustomSwitch) { $ParserInfoArguments.CommandLine = ('"' + $EffectiveInstallerPath + '" ' + $SilentSwitch + ' ' + $CustomSwitch).Trim() }
          }
          $ParserInfo = Invoke-WinGetUpdateParser -Context $Operation -Arguments $ParserInfoArguments -Generic
          if ($ParserInfo) {
            Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($ParserInfo.Diagnostics) -Installer $Installer -InstallerEntry $InstallerEntry
            if (@($ParserInfo.InputObject).Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$ParserInfo.SelectedMsiPath)) {
              $Logger.Invoke("$($ParserInfo.ParserName) selected MSI '$($ParserInfo.SelectedMsiPath)' using '$($ParserInfo.SelectionMethod)'", 'Verbose')
            }
            if (@($ParserInfo.InputObject).Count -gt 0) {
              $InstallerBackup = $Installer | Copy-Object
              $PendingCountBefore = $Operation.PendingArpReductions.Count
              try {
                $Metadata = ConvertTo-WinGetInstallerManifestMetadata -InputObject $ParserInfo.InputObject -InstallerType $EffectiveInstallerType -OldInstaller $OldInstaller
                $GenericConfidence = if ($ParserInfo.PSObject.Properties['FamilyConfidence'] -and -not [string]::IsNullOrWhiteSpace([string]$ParserInfo.FamilyConfidence)) { [string]$ParserInfo.FamilyConfidence } else { 'high' }
                $SetMetadataArgs = @{
                  Installer            = $Installer
                  OldInstaller         = $OldInstaller
                  InstallerEntry       = $InstallerEntry
                  Metadata             = $Metadata
                  ParserOutputs        = $ParserInfo.InputObject
                  ParserName           = $ParserInfo.ParserName
                  DiagnosticCollection = $DiagnosticCollection
                  PackageVersion       = $Operation.PackageVersion
                  FamilyConfidence     = $GenericConfidence
                }
                if ($Operation.DeferArpLocaleReduction) { $SetMetadataArgs.PendingArpReductions = $Operation.PendingArpReductions }
                Set-WinGetInstallerManifestMetadata @SetMetadataArgs
              } catch {
                while ($Operation.PendingArpReductions.Count -gt $PendingCountBefore) {
                  $Operation.PendingArpReductions.RemoveAt($Operation.PendingArpReductions.Count - 1)
                }
                foreach ($Key in @($Installer.Keys)) {
                  if ($Key -ceq 'InstallerSha256') { continue }
                  if ($InstallerBackup.Contains($Key)) { $Installer[$Key] = $InstallerBackup[$Key] } else { $Installer.Remove($Key) }
                }
                foreach ($Key in @($InstallerBackup.Keys)) {
                  if ($Key -ceq 'InstallerSha256' -or $Installer.Contains($Key)) { continue }
                  $Installer[$Key] = $InstallerBackup[$Key]
                }
                throw
              }
            }
          }
        } catch {
          $AffectedFields = Get-WinGetManifestUpdateAffectedField -Installer $Installer -InstallerEntry $InstallerEntry
          $Diagnostic = New-InstallerDiagnostic -Id 'WinGetManifestUpdate.GenericExe.MetadataUpdateFailed' -Source 'WinGetManifestUpdate' -Message "Failed to update generic EXE metadata: $($_.Exception.Message)" -Kind Incomplete -Areas Metadata -AffectedFields $AffectedFields
          Add-WinGetManifestUpdateDiagnostic -Collection $DiagnosticCollection -Diagnostic @($Diagnostic) -Installer $Installer -InstallerEntry $InstallerEntry
        }
      }
    }

    if (!$SkipInstallerAnalysis -and $Operation.AnalysisMode -ceq 'Partial') {
      $PartialArguments = @{ Installer = $Installer; OldInstaller = $OldInstaller; InstallerEntry = $InstallerEntry; Operation = $Operation; DiagnosticCollection = $DiagnosticCollection; InstallerIndex = $InstallerIndex; OriginalInstallerUrl = $OriginalInstallerUrl }
      if ($PriorObservationIndex -gt 0) { $PartialArguments.PriorObservationIndex = $PriorObservationIndex }
      if ($Artifact) {
        $PartialArguments.Path = $Artifact.FullName
        $PartialArguments.ArtifactVerified = $true
        if ($ObservedHash) { $PartialArguments.ObservedHash = $ObservedHash }
        if ($null -ne $TransferEvidence) { $PartialArguments.TransferEvidence = $TransferEvidence }
      }
      Update-WinGetInstallerPartialMetadata @PartialArguments
    }

    # Fill the release date from the Last-Modified response header when neither
    # the existing installer entry nor the task provides one.
    if (-not $Installer.Contains('ReleaseDate') -and -not $InstallerEntry.Contains('ReleaseDate')) {
      $HeaderArguments = @{}
      if ($Operation.HeaderReader) { $HeaderArguments.HeaderReader = $Operation.HeaderReader }
      elseif ($Operation.Downloader -or $Operation.AnalysisMode -ceq 'Partial') { $HeaderArguments.SkipFallback = $true }
      $ReleaseDate = Get-WinGetInstallerReleaseDate -Uri $OriginalInstallerUrl -DownloadResult $DownloadResult -Logger $Logger @HeaderArguments
      if ($ReleaseDate) {
        $Installer.ReleaseDate = $ReleaseDate
        $Logger.Invoke("Using the Last-Modified response header as the release date: $ReleaseDate", 'Verbose')
      }
    }

    # A parser may remove the final field of a nested value, such as a redundant
    # AppsAndFeaturesEntries.InstallerType. Do not let structurally empty
    # dictionaries or arrays survive into YAML as `{}` or `[]` collections.
    Remove-WinGetEmptyManifestValue -Installer $Installer

    # Beautify entries
    if ($Installer.Contains('Commands')) { $Installer.Commands = @($Installer.Commands | NoWhitespace | UniqueItems | Sort-Object -Culture $Script:Culture) }
    if ($Installer.Contains('Protocols')) { $Installer.Protocols = @($Installer.Protocols | ToLower | NoWhitespace | UniqueItems | Sort-Object -Culture $Script:Culture) }
    if ($Installer.Contains('FileExtensions')) { $Installer.FileExtensions = @($Installer.FileExtensions | ToLower | NoWhitespace | UniqueItems | Sort-Object -Culture $Script:Culture) }

    if ($OwnDiagnosticCollection) {
      $null = Write-InstallerDiagnostics -Diagnostic $DiagnosticCollection.ToArray() -Scenario ManifestUpdate -Logger $Logger
    }

    return $Installer
  } finally { if ($OwnOperation) { Close-WinGetManifestUpdateContext $Operation } }
}

function New-WinGetInstallerEntryIndex {
  <#
  .SYNOPSIS
    Index literal selectors while preserving arbitrary Query evaluation order.
  .PARAMETER Entries
    Task-authored installer entries, in their original last-match-wins order.
  #>
  param ([Parameter(Mandatory)][Collections.IDictionary[]]$Entries)
  $Groups = [ordered]@{}
  $Fallback = [Collections.Generic.List[int]]::new()
  for ($Ordinal = 0; $Ordinal -lt $Entries.Count; $Ordinal++) {
    $Entry = $Entries[$Ordinal]
    $Keys = @('InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope').Where({ $Entry.Contains($_) })
    # Query scriptblocks can have observable effects; never cache their result or
    # skip one simply because a later literal entry matches the same installer.
    if ($Entry.Contains('Query') -or @($Keys.Where({ $Entry[$_] -isnot [string] })).Count) { $Fallback.Add($Ordinal); continue }
    $Mask = $Keys -join ','
    if (-not $Groups.Contains($Mask)) {
      $Groups[$Mask] = @{ Keys = $Keys; Values = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal) }
    }
    $Values = @($Keys.ForEach({ $Entry[$_] }))
    $Key = ConvertTo-Json -InputObject $Values -Compress
    if (-not $Groups[$Mask].Values.ContainsKey($Key)) { $Groups[$Mask].Values[$Key] = [Collections.Generic.List[int]]::new() }
    $Groups[$Mask].Values[$Key].Add($Ordinal)
  }
  return @{ Groups = $Groups; Fallback = $Fallback; Count = $Entries.Count }
}

function Get-WinGetInstallerEntryCandidate {
  <#
  .SYNOPSIS
    Return potential matching ordinals without changing selector semantics.
  .PARAMETER Index
    Operation-local literal selector index.
  .PARAMETER Installer
    Effective old installer. Non-string selectors use the original comparison path.
  #>
  param ([Parameter(Mandatory)]$Index, [Parameter(Mandatory)][Collections.IDictionary]$Installer)
  foreach ($Field in 'InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope') {
    if ($Installer.Contains($Field) -and $Installer[$Field] -isnot [string]) { return 0..($Index.Count - 1) }
  }
  $Candidates = [Collections.Generic.List[int]]::new($Index.Fallback)
  foreach ($Group in $Index.Groups.Values) {
    if (@($Group.Keys.Where({ -not $Installer.Contains($_) })).Count) { continue }
    $Values = @($Group.Keys.ForEach({ $Installer[$_] }))
    $Key = ConvertTo-Json -InputObject $Values -Compress
    if ($Group.Values.ContainsKey($Key)) { $Candidates.AddRange($Group.Values[$Key]) }
  }
  $Candidates | Sort-Object
}

function New-WinGetInstallerEntryLogger {
  <#
  .SYNOPSIS
    Attribute installer messages to their one-based position in the output manifest.
  .PARAMETER Logger
    Parent logger whose Invoke method accepts a message and level.
  .PARAMETER Index
    One-based position of the installer being processed.
  .PARAMETER Count
    Total number of output installer entries for this update or replacement.
  .OUTPUTS
    A scriptblock that preserves log levels and suppresses logger pipeline output.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Logger', Justification = 'Captured by the returned logging closure.')]
  param (
    [Parameter(Mandatory)]$Logger,
    [Parameter(Mandatory)][int]$Index,
    [Parameter(Mandatory)][int]$Count
  )

  # Capture the parent and position so later entries cannot change this context.
  $Prefix = "[Installer #${Index}/${Count}]"
  return { param($Message, $Level) $null = $Logger.Invoke("$Prefix $Message", $Level) }.GetNewClosure()
}

function Resolve-WinGetMatchingInstallerEntry {
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$OldInstaller,
    [Parameter(Mandatory)][Collections.IDictionary[]]$InstallerEntries,
    [Parameter(Mandatory)]$EntryIndex,
    [AllowNull()][Collections.Generic.HashSet[int]]$MatchedEntryOrdinals = $null
  )

  $MatchingInstallerEntry = $null
  foreach ($CandidateOrdinal in (Get-WinGetInstallerEntryCandidate -Index $EntryIndex -Installer $OldInstaller)) {
    $InstallerEntry = $InstallerEntries[$CandidateOrdinal]
    $Updatable = $true
    # Find matching installer entry
    if ($InstallerEntry.Contains('Query')) {
      if ($InstallerEntry.Query -is [scriptblock]) {
        # The installer entry will be chosen if the scriptblock passed with the installer entry returns something
        if (-not (Invoke-Command -ScriptBlock $InstallerEntry.Query -InputObject $OldInstaller)) {
          $Updatable = $false
        }
      } elseif ($InstallerEntry.Query -is [System.Collections.IDictionary]) {
        # The installer entry will be chosen if the installer contain all the keys present in the installer entry Query field, and their values are the same
        foreach ($Key in $InstallerEntry.Query.Keys) {
          if ($OldInstaller.Contains($Key) -and $OldInstaller.$Key -cne $InstallerEntry.Query.$Key) {
            # Skip this entry if the installer has this key, but with a different value
            $Updatable = $false
          } elseif (-not $OldInstaller.Contains($Key)) {
            # Skip this entry if the installer doesn't have this key
            $Updatable = $false
          }
        }
      } else {
        throw 'The installer entry Query field should be either a scriptblock or a dictionary'
      }
    } else {
      # The installer entry will be chosen if the installer contain all the keys present in the installer entry, and their values are the same
      foreach ($Key in @('InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope')) {
        if ($InstallerEntry.Contains($Key) -and $OldInstaller.Contains($Key) -and $OldInstaller.$Key -cne $InstallerEntry.$Key) {
          # Skip this entry if the installer has this key, but with a different value
          $Updatable = $false
        } elseif ($InstallerEntry.Contains($Key) -and -not $OldInstaller.Contains($Key)) {
          # Skip this entry if the installer doesn't have this key
          $Updatable = $false
        }
      }
    }
    # If the installer entry matches the installer, use the last matching entry for updating the installer
    if ($Updatable) {
      $MatchingInstallerEntry = $InstallerEntry
      if ($null -ne $MatchedEntryOrdinals) { $null = $MatchedEntryOrdinals.Add([int]$CandidateOrdinal) }
    }
  }
  return $MatchingInstallerEntry
}

function Update-WinGetInstallerManifestInstallers {
  <#
  .SYNOPSIS
    Update the installers of the manifest
  .DESCRIPTION
    Iterate over the installers of the old manifest and update them using the provided installer entries
  .PARAMETER OldInstallers
    The old installers to update
  .PARAMETER InstallerEntries
    The installer entries to use for updating the installers
  .PARAMETER SkipInstallerAnalysis
    Skip nested payload extraction, installer-family detection, and static metadata parsers
  .PARAMETER PruneUnmatchedInstallers
    When set, omit baseline installers that have no matching candidate entry instead of throwing,
    while still requiring at least one matched installer and requiring every candidate entry to match
    at least one baseline installer.
  #>
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The old installers to update')]
    [System.Collections.IDictionary[]]$OldInstallers,
    [Parameter(Mandatory, HelpMessage = 'The installer entries to use for updating the installers')]
    [System.Collections.IDictionary[]]$InstallerEntries,
    [Parameter(DontShow, HelpMessage = 'The hashtable of downloaded installer files, with installer URL as the key and installer path as the value')]
    [System.Collections.IDictionary]$InstallerFiles,
    [Parameter(HelpMessage = 'Skip nested payload extraction, installer-family detection, and static metadata parsers')]
    [switch]$SkipInstallerAnalysis,
    [Parameter(HelpMessage = 'Omit baseline installers with no matching candidate entry instead of throwing')]
    [switch]$PruneUnmatchedInstallers,
    [Parameter(DontShow)]$Operation,
    [Parameter(DontShow, HelpMessage = 'The scriptblock or method for logging')]
    [ValidateScript({ Get-Member -InputObject $_ -Name 'Invoke' -MemberType 'Method' })]
    $Logger = { param($Message, $Level) Write-Host $Message }
  )


  $OwnOperation = $null -eq $Operation
  if ($OwnOperation) { $Operation = New-WinGetManifestUpdateContext }
  try {
    $Installers = [Collections.Generic.List[Collections.IDictionary]]::new()
    $EntryIndex = New-WinGetInstallerEntryIndex -Entries $InstallerEntries
    $WorkItems = [Collections.Generic.List[object]]::new()
    if ($PruneUnmatchedInstallers) {
      $MatchedEntryOrdinals = [Collections.Generic.HashSet[int]]::new()
      $UnmatchedOld = [Collections.Generic.List[Collections.IDictionary]]::new()
      $BaselineOrdinal = 0
      foreach ($OldInstaller in $OldInstallers) {
        $BaselineOrdinal += 1
        $MatchingInstallerEntry = Resolve-WinGetMatchingInstallerEntry -OldInstaller $OldInstaller -InstallerEntries $InstallerEntries -EntryIndex $EntryIndex -MatchedEntryOrdinals $MatchedEntryOrdinals
        if ($null -eq $MatchingInstallerEntry) {
          $UnmatchedOld.Add($OldInstaller)
          continue
        }
        $WorkItems.Add([pscustomobject]@{
            OldInstaller           = $OldInstaller
            MatchingInstallerEntry = $MatchingInstallerEntry
            BaselineIndex          = $BaselineOrdinal
          })
      }
      if ($WorkItems.Count -eq 0) {
        throw 'No existing installers matched any candidate installer entry; refusing to produce an empty installer set.'
      }
      for ($EntryOrdinal = 0; $EntryOrdinal -lt $InstallerEntries.Count; $EntryOrdinal++) {
        if (-not $MatchedEntryOrdinals.Contains($EntryOrdinal)) {
          $UnmatchedEntry = $InstallerEntries[$EntryOrdinal]
          throw "Candidate installer entry #$($EntryOrdinal + 1) [$($UnmatchedEntry['InstallerLocale']), $($UnmatchedEntry['Architecture']), $($UnmatchedEntry['InstallerType']), $($UnmatchedEntry['NestedInstallerType']), $($UnmatchedEntry['Scope'])] did not match any existing installer in the baseline manifest."
        }
      }
      foreach ($DroppedInstaller in $UnmatchedOld) {
        $null = $Logger.Invoke("Removing unmatched old installer [$($DroppedInstaller['InstallerLocale']), $($DroppedInstaller['Architecture']), $($DroppedInstaller['InstallerType']), $($DroppedInstaller['NestedInstallerType']), $($DroppedInstaller['Scope'])] because no candidate installer entry matched it.", 'Warning')
      }
    } else {
      $BaselineOrdinal = 0
      foreach ($OldInstaller in $OldInstallers) {
        $BaselineOrdinal += 1
        $WorkItems.Add([pscustomobject]@{
            OldInstaller           = $OldInstaller
            MatchingInstallerEntry = $null
            BaselineIndex          = $BaselineOrdinal
          })
      }
    }

    $iteration = 0
    $TotalCount = $WorkItems.Count
    foreach ($WorkItem in $WorkItems) {
      $OldInstaller = $WorkItem.OldInstaller
      $iteration += 1
      $InstallerLogger = New-WinGetInstallerEntryLogger -Logger $Logger -Index $iteration -Count $TotalCount
      $InstallerLogger.Invoke("Updating installer #${iteration}/${TotalCount} [$($OldInstaller['InstallerLocale']), $($OldInstaller['Architecture']), $($OldInstaller['InstallerType']), $($OldInstaller['NestedInstallerType']), $($OldInstaller['Scope'])]", 'Verbose')

      $MatchingInstallerEntry = if ($PruneUnmatchedInstallers) {
        $WorkItem.MatchingInstallerEntry
      } else {
        Resolve-WinGetMatchingInstallerEntry -OldInstaller $OldInstaller -InstallerEntries $InstallerEntries -EntryIndex $EntryIndex
      }
      # If no matching installer entry is found, throw an error
      if (-not $MatchingInstallerEntry) {
        throw "No matching installer entry for [$($OldInstaller['InstallerLocale']), $($OldInstaller['Architecture']), $($OldInstaller['InstallerType']), $($OldInstaller['NestedInstallerType']), $($OldInstaller['Scope'])]"
      }

      # Deep copy the old installer
      $Installer = $OldInstaller | Copy-Object

      # Clean up volatile fields
      $Installer.Remove('InstallerSha256')
      if ($Installer.Contains('ReleaseDate')) { $Installer.Remove('ReleaseDate') }

      # Update the installer using the matching installer entry
      foreach ($Key in $MatchingInstallerEntry.Keys) {
        if ($Key -ceq 'Query') {
          # Skip the entries used for matching
          continue
        } elseif (-not $MatchingInstallerEntry.Contains('Query') -and $Key -cin @('InstallerLocale', 'Architecture', 'InstallerType', 'NestedInstallerType', 'Scope')) {
          # Skip the entries used for matching if Query is not present
          continue
        } elseif ($Key -cnotin $Operation.InstallerSchema.definitions.Installer.properties.Keys) {
          # Check if the key is a valid installer property
          throw "The installer entry has an invalid key: ${Key}"
        } else {
          try {
            if (-not (Test-YamlObject -InputObject $MatchingInstallerEntry.$Key -Schema $Operation.InstallerSchema.properties.Installers.items.properties.$Key)) {
              throw "The installer property '${Key}' does not satisfy the manifest schema"
            }
            $Installer.$Key = $MatchingInstallerEntry.$Key
          } catch {
            if ($Operation.HasProtection -and $Key -cin 'InstallerUrl', 'InstallerSha256') {
              throw "Protected installer entry #${iteration} has an invalid ${Key} that cannot be discarded: $($_.Exception.Message)"
            }
            $InstallerLogger.Invoke("The new value of the installer property `"${Key}`" is invalid and thus discarded: ${_}", 'Warning')
          }
        }
      }
      if ($Operation.HasProtection -and $MatchingInstallerEntry.Contains('InstallerUrl')) {
        $ExpectedRowUrl = Get-InstallerVerificationUrlKey -Uri ([string]$MatchingInstallerEntry['InstallerUrl'])
        $EffectiveRowUrl = Get-InstallerVerificationUrlKey -Uri ([string]$Installer['InstallerUrl'])
        if ($EffectiveRowUrl -cne $ExpectedRowUrl) {
          throw "Protected installer entry #${iteration} effective InstallerUrl '$EffectiveRowUrl' does not match candidate '$ExpectedRowUrl'."
        }
      }

      # Render deduplicated diagnostics per entry, even when parser evidence is cached.
      $Installer = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller $OldInstaller -InstallerEntry $MatchingInstallerEntry -Operation $Operation -InstallerFiles $InstallerFiles -SkipInstallerAnalysis:$SkipInstallerAnalysis -Logger $InstallerLogger -InstallerIndex $iteration -PriorObservationIndex $WorkItem.BaselineIndex

      # Add the updated installer to the new installers array
      $Installers.Add($Installer)
    }
    return $Installers
  } finally { if ($OwnOperation) { Close-WinGetManifestUpdateContext $Operation } }
}

function Set-WinGetInstallerManifestInstallers {
  <#
  .SYNOPSIS
    Replace the installers of the manifest
  .DESCRIPTION
    Iterate over the installer entries and update the matching installers using the provided installer entries
  .PARAMETER OldInstallers
    The old installers to update
  .PARAMETER InstallerEntries
    The installer entries to use for updating the installers
  .PARAMETER SkipInstallerAnalysis
    Skip nested payload extraction, installer-family detection, and static metadata parsers
  #>
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The old installers to update')]
    [System.Collections.IDictionary[]]$OldInstallers,
    [Parameter(Mandatory, HelpMessage = 'The installer entries to use for updating the installers')]
    [System.Collections.IDictionary[]]$InstallerEntries,
    [Parameter(DontShow, HelpMessage = 'The hashtable of downloaded installer files, with installer URL as the key and installer path as the value')]
    [System.Collections.IDictionary]$InstallerFiles,
    [Parameter(HelpMessage = 'Skip nested payload extraction, installer-family detection, and static metadata parsers')]
    [switch]$SkipInstallerAnalysis,
    [Parameter(DontShow)]$Operation,
    [Parameter(DontShow, HelpMessage = 'The scriptblock or method for logging')]
    [ValidateScript({ Get-Member -InputObject $_ -Name 'Invoke' -MemberType 'Method' })]
    $Logger = { param($Message, $Level) Write-Host $Message }
  )


  $OwnOperation = $null -eq $Operation
  if ($OwnOperation) { $Operation = New-WinGetManifestUpdateContext }
  try {
    $iteration = 0
    $Installers = [Collections.Generic.List[Collections.IDictionary]]::new()
    foreach ($InstallerEntry in $InstallerEntries) {
      $iteration += 1
      $InstallerLogger = New-WinGetInstallerEntryLogger -Logger $Logger -Index $iteration -Count $InstallerEntries.Count
      $InstallerLogger.Invoke("Applying installer entry #${iteration}/$($InstallerEntries.Count)", 'Verbose')

      # Find matching installer
      $MatchingInstaller = $null
      foreach ($OldInstaller in $OldInstallers) {
        $Updatable = $true
        # If Query is present, select the installer based on the query. If not, select the first installer
        if ($InstallerEntry.Contains('Query')) {
          # The installer will be chosen if the scriptblock passed with the installer returns something
          if ($InstallerEntry.Query -is [scriptblock]) {
            if (-not (Invoke-Command -ScriptBlock $InstallerEntry.Query -InputObject $OldInstaller)) {
              $Updatable = $false
            }
          } elseif ($InstallerEntry.Query -is [System.Collections.IDictionary]) {
            # The installer will be chosen if the installer contain all the keys present in the installer entry Query field, and their values are the same
            foreach ($Key in $InstallerEntry.Query.Keys) {
              if ($OldInstaller.Contains($Key) -and $OldInstaller.$Key -cne $InstallerEntry.Query.$Key) {
                # Skip this entry if the installer has this key, but with a different value
                $Updatable = $false
              } elseif (-not $OldInstaller.Contains($Key)) {
                # Skip this entry if the installer doesn't have this key
                $Updatable = $false
              }
            }
          } else {
            throw 'The installer entry Query field should be either a scriptblock or a dictionary'
          }
        }
        # If the installer entry matches the installers, use the first matching installer for updating
        if ($Updatable) {
          $MatchingInstaller = $OldInstaller
          break
        }
      }
      # If no matching installer entry is found, throw an error
      if (-not $MatchingInstaller) {
        throw 'No matching installer for the installer entry'
      }

      # Deep copy the old installer
      $Installer = $MatchingInstaller | Copy-Object

      # Clean up volatile fields
      $Installer.Remove('InstallerSha256')
      if ($Installer.Contains('ReleaseDate')) { $Installer.Remove('ReleaseDate') }

      # Update the installer using the matching installer entry
      foreach ($Key in $InstallerEntry.Keys) {
        if ($Key -ceq 'Query') {
          # Skip the entries used for matching
          continue
        } elseif ($Key -cnotin $Operation.InstallerSchema.definitions.Installer.properties.Keys) {
          # Check if the key is a valid installer property
          throw "The installer entry has an invalid key: ${Key}"
        } else {
          try {
            if (-not (Test-YamlObject -InputObject $InstallerEntry.$Key -Schema $Operation.InstallerSchema.properties.Installers.items.properties.$Key)) {
              throw "The installer property '${Key}' does not satisfy the manifest schema"
            }
            $Installer.$Key = $InstallerEntry.$Key
          } catch {
            if ($Operation.HasProtection -and $Key -cin 'InstallerUrl', 'InstallerSha256') {
              throw "Protected installer entry #${iteration} has an invalid ${Key} that cannot be discarded: $($_.Exception.Message)"
            }
            $InstallerLogger.Invoke("The new value of the installer property `"${Key}`" is invalid and thus discarded: ${_}", 'Warning')
          }
        }
      }
      if ($Operation.HasProtection -and $InstallerEntry.Contains('InstallerUrl')) {
        $ExpectedRowUrl = Get-InstallerVerificationUrlKey -Uri ([string]$InstallerEntry['InstallerUrl'])
        $EffectiveRowUrl = Get-InstallerVerificationUrlKey -Uri ([string]$Installer['InstallerUrl'])
        if ($EffectiveRowUrl -cne $ExpectedRowUrl) {
          throw "Protected installer entry #${iteration} effective InstallerUrl '$EffectiveRowUrl' does not match candidate '$ExpectedRowUrl'."
        }
      }

      $Installer = Update-WinGetInstallerManifestInstallerMetadata -Installer $Installer -OldInstaller $MatchingInstaller -InstallerEntry $InstallerEntry -Operation $Operation -InstallerFiles $InstallerFiles -SkipInstallerAnalysis:$SkipInstallerAnalysis -Logger $InstallerLogger -InstallerIndex $iteration

      # Add the updated installer to the new installers array
      $Installers.Add($Installer)
    }
    return $Installers
  } finally { if ($OwnOperation) { Close-WinGetManifestUpdateContext $Operation } }
}

function Update-WinGetLocaleManifest {
  <#
  .SYNOPSIS
    Update the locale manifest
  .DESCRIPTION
    Update the locale manifest using the provided locale entries
  .PARAMETER PackageVersion
    The package version to use for updating the locale manifest
  #>
  param (
    [Parameter(Position = 0, Mandatory, HelpMessage = 'The old locale manifests to update')]
    [System.Collections.IDictionary[]]$OldLocaleManifests,
    [Parameter(HelpMessage = 'The locale entries to use for updating the locale manifests')]
    [System.Collections.IDictionary[]]$LocaleEntries = @(),
    [Parameter(Mandatory, HelpMessage = 'The package version to use for updating the locale manifest')]
    [string]$PackageVersion,
    [Parameter(HelpMessage = 'Optional release year derived from installer ReleaseDate values; when omitted Copyright is preserved')]
    [Nullable[int]]$ReleaseYear,
    [Parameter(HelpMessage = 'Preserve authored ReleaseNotes when updating an exact published version in place')]
    [switch]$PreserveReleaseNotes,
    [Parameter(DontShow, HelpMessage = 'The scriptblock or method for logging')]
    [ValidateScript({ Get-Member -InputObject $_ -Name 'Invoke' -MemberType 'Method' })]
    $Logger = { param($Message, $Level) Write-Host $Message }
  )

  $LocaleManifests = @()

  # Installer parser metadata is not authoritative for locale PackageName or Publisher.
  # Locale identity changes only when a task supplies an explicit locale entry.
  # Copy over all locale files from previous version that aren't the same
  foreach ($OldLocaleManifest in $OldLocaleManifests) {
    $LocaleManifest = $OldLocaleManifest | Copy-Object

    # A physical locale document carries its schema revision. The configured
    # authoring version is used only when the caller supplied no declaration.
    $SchemaArguments = @{ ManifestType = $LocaleManifest.ManifestType }
    if ($LocaleManifest.Contains('ManifestVersion') -and $LocaleManifest.ManifestVersion) { $SchemaArguments.ManifestVersion = [string]$LocaleManifest.ManifestVersion }
    $LocaleSchema = Get-WinGetManifestSchema @SchemaArguments

    # Clean up volatile fields unless explicitly preserving ReleaseNotes on an exact in-place update
    if (-not $PreserveReleaseNotes -and $LocaleManifest.Contains('ReleaseNotes')) { $LocaleManifest.Remove('ReleaseNotes') }
    # Update Copyright year only when a valid installer ReleaseDate year is available
    if ($null -ne $ReleaseYear -and $LocaleManifest.Contains('Copyright')) {
      $Match = [regex]::Matches($LocaleManifest.Copyright, '20\d{2}(?!-)')
      if ($Match.Count -gt 0) {
        $LatestYear = $Match.Value | Sort-Object -Bottom 1
        $TargetYearText = $ReleaseYear.ToString([Globalization.CultureInfo]::InvariantCulture)
        $Match.Where({ $_.Value -eq $LatestYear }).ForEach({ $LocaleManifest.Copyright = $LocaleManifest.Copyright.Remove($_.Index, $_.Length).Insert($_.Index, $TargetYearText) })
      }
    }

    # Apply inputs
    if ($LocaleEntries) {
      foreach ($LocaleEntry in $LocaleEntries) {
        if (-not $LocaleEntry.Contains('Key') -or -not $LocaleEntry.Contains('Value') -or [string]::IsNullOrWhiteSpace($LocaleEntry.Key)) {
          # Check if the locale entry contains the required properties
          throw 'The locale entry does not contain the required properties'
        } elseif ($LocaleEntry.Contains('Locale') -and $LocaleEntry.Locale -notmatch $LocaleSchema.properties.PackageLocale.pattern) {
          # Check if the locale property is a valid locale
          throw "The locale entry has an invalid locale `"$($LocaleEntry.Locale)`" contains an invalid locale"
        } elseif ($LocaleEntry.Contains('Locale') -and $LocaleEntry.Locale -notcontains $LocaleManifest.PackageLocale) {
          # If the locale entry contains a locale property, only match the locale manifests with these locales
          continue
        } elseif ($LocaleEntry.Key -cnotin $LocaleSchema.properties.Keys) {
          # Check if the key property is a valid locale property
          throw "The locale entry has an invalid key `"$($LocaleEntry.Key)`""
        } elseif ($null -ceq $LocaleEntry.Value) {
          # If the value is null, remove the key from the locale manifest
          $LocaleManifest.Remove($LocaleEntry.Key)
        } else {
          try {
            $IsScriptBlockEntry = $LocaleEntry.Value -is [scriptblock]
            $CandidateLocaleValue = $null
            if ($IsScriptBlockEntry) {
              $CandidateLocaleValue = $LocaleManifest[$LocaleEntry.Key] | ForEach-Object -Process $LocaleEntry.Value
            } else {
              $CandidateLocaleValue = $LocaleEntry.Value
            }
            $IsRequiredLocaleField = $LocaleSchema.Contains('required') -and @($LocaleSchema['required']) -ccontains $LocaleEntry.Key
            if ($null -ceq $CandidateLocaleValue) {
              if ($IsRequiredLocaleField) {
                $Logger.Invoke("The locale entry `"$($LocaleEntry.Key)`" has an invalid value and thus discarded (required property cannot be empty)", 'Warning')
              } else {
                $LocaleManifest.Remove($LocaleEntry.Key)
              }
            } else {
              $EntrySchema = $LocaleSchema.properties[$LocaleEntry.Key]
              $ValidationResult = Test-YamlObject -InputObject $CandidateLocaleValue -Schema $EntrySchema -PassThru -WarningAction Stop
              $IsEntryValid = if ($ValidationResult -is [bool]) {
                $ValidationResult
              } elseif ($null -ne $ValidationResult -and $null -ne $ValidationResult.PSObject.Properties['IsValid']) {
                [bool]$ValidationResult.IsValid
              } else {
                $false
              }
              if ($IsEntryValid) {
                $LocaleManifest[$LocaleEntry.Key] = $CandidateLocaleValue
              } else {
                $ReasonParts = [Collections.Generic.List[string]]::new()
                $RawDiagnostics = @(if ($ValidationResult -isnot [bool] -and $null -ne $ValidationResult -and $null -ne $ValidationResult.PSObject.Properties['Diagnostics']) {
                    $ValidationResult.Diagnostics | Where-Object { $null -ne $_ }
                  })
                foreach ($Diag in $RawDiagnostics) {
                  $DiagReason = [string]$Diag.Reason
                  $DiagObjPath = [string]$Diag.ObjectPath
                  if ($CandidateLocaleValue -is [string] -and $DiagObjPath -ceq '$' -and $DiagReason -ceq 'TooShort' -and $EntrySchema -is [Collections.IDictionary] -and $EntrySchema.Contains('minLength')) {
                    $MinLen = [int]$EntrySchema['minLength']
                    if ($CandidateLocaleValue.Length -eq 0) {
                      $ReasonParts.Add("value is empty; minimum length is $MinLen")
                    } else {
                      $ReasonParts.Add("length $($CandidateLocaleValue.Length) is shorter than minimum $MinLen")
                    }
                  } elseif ($CandidateLocaleValue -is [string] -and $DiagObjPath -ceq '$' -and $DiagReason -ceq 'TooLong' -and $EntrySchema -is [Collections.IDictionary] -and $EntrySchema.Contains('maxLength')) {
                    $MaxLen = [int]$EntrySchema['maxLength']
                    $ReasonParts.Add("length $($CandidateLocaleValue.Length) exceeds maximum $MaxLen")
                  } elseif (-not [string]::IsNullOrWhiteSpace([string]$Diag.Message)) {
                    $ReasonParts.Add([string]$Diag.Message)
                  }
                }
                $ReasonSuffix = if ($ReasonParts.Count -gt 0) { " ($($ReasonParts -join '; '))" } else { '' }
                $Logger.Invoke("The locale entry `"$($LocaleEntry.Key)`" has an invalid value and thus discarded$ReasonSuffix", 'Warning')
              }
            }
          } catch {
            $Logger.Invoke("The locale entry `"$($LocaleEntry.Key)`" has an invalid value and thus discarded: ${_}", 'Warning')
          }
        }
      }
    }

    if ($LocaleManifest.Contains('Tags')) { $LocaleManifest.Tags = @($LocaleManifest.Tags | ToLower | NoWhitespace | UniqueItems | Sort-Object -Culture $Script:Culture) }
    if ($LocaleManifest.Contains('Moniker')) {
      if ($LocaleManifest.ManifestType -ceq 'defaultLocale') {
        $LocaleManifest['Moniker'] = $LocaleManifest['Moniker'] | ToLower | NoWhitespace
      } else {
        $LocaleManifest.Remove('Moniker')
      }
    }

    $LocaleManifests += ConvertTo-SortedYamlObject -InputObject $LocaleManifest -Schema $LocaleSchema -Culture $Script:Culture
  }

  return $LocaleManifests
}

function Update-WinGetManifest {
  <#
  .SYNOPSIS
    Update a logical WinGet manifest from Dumplings installer and locale state.
  .DESCRIPTION
    Mutates a detached copy of the logical model. Installer parsing operates on
    effective authored entries; serialization later recomputes legal root-level
    defaults and installer overrides without persisting WinGet runtime defaults.
  .PARAMETER Manifest
    Logical manifest model returned by Read-WinGetManifest or
    ConvertFrom-WinGetManifestYaml.
  .PARAMETER NewPackageIdentifier
    Optional replacement package identifier.
  .PARAMETER PackageVersion
    Package version for the updated manifest.
  .PARAMETER ManifestVersion
    Output schema version. Defaults to the configured authoring version, resolved per call.
  .PARAMETER InstallerEntries
    Dumplings current-state installer entries.
  .PARAMETER LocaleEntries
    Dumplings locale update entries.
  .PARAMETER InstallerFiles
    Complete installer files keyed by installer URL. A caller that registers a
    partial file must flag it in InstallerFileEvidence; it is not reusable.
  .PARAMETER InstallerFileEvidence
    Trusted in-process tracking hashes keyed by absolute path and guarded by file
    identity. Mark partial files with IsComplete = false or IsPartial = true.
    Never populate this dictionary from an untrusted manifest or state.
  .PARAMETER InstallerAcquisitionPolicy
    Full (default) requires complete bytes, even when the task supplies InstallerSha256.
    CachedOnly does not acquire a new installer file and requires a complete
    cached file or a declared hash. If it uses the declaration alone, no hash
    verification, signature observation or installer parsing is performed.
  .PARAMETER InstallerAnalysisMode
    Full retains normal parsing. Partial requires an explicitly bound
    WinGet.Update.Partial service and refreshes only qualified existing identity
    fields from a complete hash-checked artifact. Unbound remote results are
    evidence-only. It never establishes a full family match or verifies whole-file integrity.
    CachedOnly can still use the explicitly supplied partial stream factory.
  .PARAMETER InstallerAnalysisEvidence
    Optional caller-owned list receiving detached partial evidence by installer index.
    These observations are not persisted in manifests or the complete-file cache.
  .PARAMETER PartialObservations
    Optional prior remote partial observations (from InstallerAnalysisEvidence or
    Read-WinGetPartialInstallerMetadata) to bind explicitly against acquired complete,
    SHA-256 verified artifacts. Unbound observations remain evidence-only; mismatched
    source, member, range, or hash observations are rejected without changing identity fields.
  .PARAMETER SignatureTask
    Optional PackageTask owning signer history and state persistence. Standalone
    calls report verification warnings without a historical baseline.
  .PARAMETER Services
    Optional runspace-local service map: WinGet.Download (Invoke-WinGetInstallerDownload),
    Network.Web (Get-WebResponseHeader), and WinGet.Update.Parser (ParseKnown,
    ParseGeneric and Analyze). Partial mode uses WinGet.Update.Partial (InspectPartial).
    Its callback accepts Installer and optional Path and returns detached evidence
    and qualified identity fields. An explicitly bound downloader must write the
    complete file to the supplied destination. Without a bound header reader it
    never falls back to ambient HTTP for missing Last-Modified evidence.
    Omit Services for legacy behavior.
  .PARAMETER ReplaceInstallers
    Replace instead of matching and updating existing installer entries.
  .PARAMETER SkipInstallerAnalysis
    Skip nested payload extraction, installer-family detection, and static metadata parsers.
  .PARAMETER Logger
    Dumplings logging callback.
  #>
  [OutputType([pscustomobject])]
  param (
    [Parameter(Position = 0, Mandatory)]$Manifest,
    [string]$NewPackageIdentifier,
    [Parameter(Mandatory)][string]$PackageVersion,
    [ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestUpdate' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetUpdateManifestVersion -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestVersion = (Get-WinGetAuthoringManifestVersion),
    [Parameter(Mandatory)][System.Collections.IDictionary[]]$InstallerEntries,
    [System.Collections.IDictionary[]]$LocaleEntries = @(),
    [System.Collections.IDictionary]$InstallerFiles = @{},
    [System.Collections.IDictionary]$InstallerFileEvidence = @{},
    [AllowNull()][System.Collections.IDictionary]$InstallerVerifications,
    [AllowNull()][System.Collections.IDictionary]$InstallerVerificationConfig,
    [AllowNull()][string]$TaskRootPath,
    [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow,
    $SignatureTask,
    [switch]$ReplaceInstallers,
    [switch]$PruneUnmatchedInstallers,
    [switch]$SkipInstallerAnalysis,
    [switch]$PreserveReleaseNotes,
    [ValidateScript({ Get-Member -InputObject $_ -Name 'Invoke' -MemberType Method })]
    $Logger = { param($Message, $Level) Write-Host $Message },
    [Collections.IDictionary]$Services,
    [ValidateScript({ $_ -in @('Full', 'CachedOnly') }, ErrorMessage = "InstallerAcquisitionPolicy '{0}' must be one of: Full, CachedOnly.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Policies = [ordered]@{
          Full       = 'Always acquire complete installer bytes even when InstallerSha256 is declared (default)'
          CachedOnly = 'Never download; require an existing complete cached file or declared hash'
        }
        foreach ($Key in $Policies.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Policies[$Key])
          }
        }
      })]
    [string]$InstallerAcquisitionPolicy = 'Full',
    [ValidateScript({ $_ -in @('Full', 'Partial') }, ErrorMessage = "InstallerAnalysisMode '{0}' must be one of: Full, Partial.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Prefix = if ($null -eq $wordToComplete) { '' } else { $wordToComplete.Trim("'", '"') }
        $Modes = [ordered]@{
          Full    = 'Run full static installer detection and metadata parsing'
          Partial = 'Use bound WinGet.Update.Partial service to refresh qualified identity fields only'
        }
        foreach ($Key in $Modes.Keys) {
          if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
            [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Modes[$Key])
          }
        }
      })]
    [string]$InstallerAnalysisMode = 'Full',
    [AllowEmptyCollection()][Collections.Generic.List[object]]$InstallerAnalysisEvidence,
    [AllowNull()]$PartialObservations
  )


  if ($ReplaceInstallers -and $PruneUnmatchedInstallers) {
    throw 'ReplaceInstallers and PruneUnmatchedInstallers cannot both be enabled.'
  }
  $ManifestVersion = Get-WinGetAuthoringManifestVersion -ManifestVersion $ManifestVersion
  $InstallerAnalysisMode = $InstallerAnalysisMode -ieq 'Partial' ? 'Partial' : 'Full'
  $Download = Get-WinGetUpdateServiceCommand $Services 'WinGet.Download' 'Invoke-WinGetInstallerDownload'
  $Headers = Get-WinGetUpdateServiceCommand $Services 'Network.Web' 'Get-WebResponseHeader'
  $Parser = Get-WinGetUpdateServiceCommand $Services 'WinGet.Update.Parser' @('ParseKnown', 'ParseGeneric', 'Analyze')
  $Partial = Get-WinGetUpdateServiceCommand $Services 'WinGet.Update.Partial' 'InspectPartial'
  $PartialBinder = $null
  if ($Partial -and $Services['WinGet.Update.Partial'].get_Keys() -ccontains 'BindArtifact') {
    $PartialBinder = (Get-WinGetUpdateServiceCommand $Services 'WinGet.Update.Partial' 'BindArtifact').BindArtifact
  }
  if ($InstallerAnalysisMode -ceq 'Partial' -and !$SkipInstallerAnalysis -and !$Partial) { throw 'Partial analysis requires an explicitly bound WinGet.Update.Partial service.' }
  $Operation = New-WinGetManifestUpdateContext -ManifestVersion $ManifestVersion
  $Operation.PackageVersion = $PackageVersion
  $Operation.DeferArpLocaleReduction = $true
  if ($Download) { $Operation.Downloader = $Download['Invoke-WinGetInstallerDownload'] }
  if ($Headers) { $Operation.HeaderReader = $Headers['Get-WebResponseHeader'] }
  if ($null -ne $Services -and $Services.get_Keys() -ccontains 'Network.InstallerTracking.SidecarFetcher') {
    $FetcherSvc = $Services['Network.InstallerTracking.SidecarFetcher']
    if ($FetcherSvc -is [Collections.IDictionary] -and $FetcherSvc.Contains('Fetch')) {
      $Operation.SidecarFetcher = $FetcherSvc['Fetch']
    } elseif ($FetcherSvc -is [scriptblock]) {
      $Operation.SidecarFetcher = $FetcherSvc
    }
  }
  $Operation.Parser = $Parser
  $Operation.FileEvidence = $InstallerFileEvidence
  $Operation.TaskRootPath = $TaskRootPath
  $Operation.NowUtc = $NowUtc
  $Operation.VerificationConfig = $InstallerVerificationConfig
  $Operation.ResolvedVerificationConfig = Resolve-InstallerVerificationConfig -Config $InstallerVerificationConfig -TaskRootPath $TaskRootPath
  if ($null -ne $InstallerVerifications) {
    foreach ($Pair in $InstallerVerifications.GetEnumerator()) {
      $VKey = Get-InstallerVerificationUrlKey -Uri ([string]$Pair.Key)
      $RawSpec = if ($Pair.Value -is [Collections.IDictionary] -and $Pair.Value.Contains('RawSpec')) { $Pair.Value['RawSpec'] } else { $Pair.Value }
      $ResolvedSpec = New-InstallerVerificationSpec -InstallerUrl $VKey -RawSpec $RawSpec -ResolvedConfig $Operation.ResolvedVerificationConfig
      if ($Operation.Verifications.Contains($VKey) -and $Operation.Verifications[$VKey].PolicyDigest -cne $ResolvedSpec.PolicyDigest) {
        throw "Conflicting installer verification registrations for '$VKey'."
      }
      $Operation.Verifications[$VKey] = $ResolvedSpec
    }
  }
  $Operation.HasProtection = ($null -ne $Operation.ResolvedVerificationConfig -and $Operation.ResolvedVerificationConfig.Required) -or ($Operation.Verifications.Count -gt 0)
  $Operation.AcquisitionPolicy = Resolve-InstallerAcquisitionPolicy -Policy $InstallerAcquisitionPolicy
  $Operation.AnalysisMode = $InstallerAnalysisMode
  if ($Partial) { $Operation.PartialReader = $Partial.InspectPartial }
  if ($PartialBinder) { $Operation.PartialBinder = $PartialBinder }
  if ($null -ne $PartialObservations) { $Operation.PartialObservations = $PartialObservations }
  if ($null -ne $InstallerAnalysisEvidence) { $Operation.AnalysisEvidence = $InstallerAnalysisEvidence }
  $Operation.SignatureTask = $SignatureTask
  $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
  try {
    $PackageIdentifier = [string]::IsNullOrWhiteSpace($NewPackageIdentifier) ? [string]$Manifest.PackageIdentifier : $NewPackageIdentifier
    $OldInstallers = [System.Collections.IDictionary[]]@($Manifest.Installers | ForEach-Object { Copy-Object -Value $_ })
    if ($ReplaceInstallers) {
      $UpdatedInstallers = @(Set-WinGetInstallerManifestInstallers -OldInstallers $OldInstallers -InstallerEntries $InstallerEntries -InstallerFiles $InstallerFiles -Operation $Operation -SkipInstallerAnalysis:$SkipInstallerAnalysis -Logger $Logger)
    } else {
      $UpdatedInstallers = @(Update-WinGetInstallerManifestInstallers -OldInstallers $OldInstallers -InstallerEntries $InstallerEntries -InstallerFiles $InstallerFiles -Operation $Operation -SkipInstallerAnalysis:$SkipInstallerAnalysis -PruneUnmatchedInstallers:$PruneUnmatchedInstallers -Logger $Logger)
    }
    foreach ($Pair in $Operation.Verifications.GetEnumerator()) {
      if ($Pair.Value.Mode -ceq 'Enforce' -and -not $Operation.ConsumedEnforcedVerifications.Contains([string]$Pair.Key)) {
        throw "Enforced installer verification registration for '$($Pair.Key)' was never verified during manifest update."
      }
    }

    # Locale update behavior is retained, but identity/document fields are added
    # only for that operation and removed again before storing logical locale data.
    $LocaleDocuments = [System.Collections.Generic.List[object]]::new()
    $DefaultLocaleDocument = [ordered]@{
      PackageIdentifier = $PackageIdentifier
      PackageVersion    = $PackageVersion
    }
    foreach ($Key in $Manifest.DefaultLocalization.Keys) {
      $DefaultLocaleDocument[$Key] = Copy-Object -Value $Manifest.DefaultLocalization[$Key]
    }
    $DefaultLocaleDocument['ManifestType'] = 'defaultLocale'
    $DefaultLocaleDocument['ManifestVersion'] = $Operation.ManifestVersion
    $LocaleDocuments.Add($DefaultLocaleDocument)
    foreach ($Localization in @($Manifest.Localizations)) {
      $LocaleDocument = [ordered]@{
        PackageIdentifier = $PackageIdentifier
        PackageVersion    = $PackageVersion
      }
      foreach ($Key in $Localization.Keys) { $LocaleDocument[$Key] = Copy-Object -Value $Localization[$Key] }
      $LocaleDocument['ManifestType'] = 'locale'
      $LocaleDocument['ManifestVersion'] = $Operation.ManifestVersion
      $LocaleDocuments.Add($LocaleDocument)
    }
    [Nullable[int]]$MaxReleaseYear = $null
    foreach ($UpdatedInstaller in @($UpdatedInstallers)) {
      if ($UpdatedInstaller -is [System.Collections.IDictionary] -and $UpdatedInstaller.Contains('ReleaseDate') -and $null -ne $UpdatedInstaller['ReleaseDate']) {
        $RawDate = $UpdatedInstaller['ReleaseDate']
        $CandidateYear = $null
        if ($RawDate -is [DateTime] -or $RawDate -is [DateTimeOffset]) {
          $CandidateYear = [int]$RawDate.Year
        } else {
          $ParsedDate = [DateTimeOffset]::MinValue
          if ([DateTimeOffset]::TryParse([string]$RawDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$ParsedDate)) {
            $CandidateYear = [int]$ParsedDate.Year
          }
        }
        if ($null -ne $CandidateYear -and ($null -eq $MaxReleaseYear -or $CandidateYear -gt $MaxReleaseYear)) {
          $MaxReleaseYear = $CandidateYear
        }
      }
    }
    $LocaleUpdateArgs = @{
      OldLocaleManifests   = [System.Collections.IDictionary[]]$LocaleDocuments.ToArray()
      LocaleEntries        = $LocaleEntries
      PackageVersion       = $PackageVersion
      PreserveReleaseNotes = $PreserveReleaseNotes
      Logger               = $Logger
    }
    if ($null -ne $MaxReleaseYear) { $LocaleUpdateArgs['ReleaseYear'] = $MaxReleaseYear }
    $UpdatedLocaleDocuments = @(Update-WinGetLocaleManifest @LocaleUpdateArgs)

    $DefaultLocalization = [ordered]@{}
    $Localizations = [System.Collections.Generic.List[object]]::new()
    foreach ($LocaleDocument in $UpdatedLocaleDocuments) {
      $Localization = [ordered]@{}
      foreach ($Key in $LocaleDocument.Keys) {
        if ($Key -cnotin @('PackageIdentifier', 'PackageVersion', 'ManifestType', 'ManifestVersion')) {
          $Localization[$Key] = Copy-Object -Value $LocaleDocument[$Key]
        }
      }
      if ([string]$LocaleDocument['ManifestType'] -ceq 'defaultLocale') {
        $DefaultLocalization = $Localization
      } else {
        $Localizations.Add($Localization)
      }
    }

    $LocalizationIdentity = Get-WinGetLocalizationIdentitySet -DefaultLocalization $DefaultLocalization -Localizations ([System.Collections.IDictionary[]]@($Localizations.ToArray()))
    Complete-WinGetPendingArpReduction -PendingItems $Operation.PendingArpReductions -LocalizationIdentity $LocalizationIdentity

    $UpdatedModel = New-WinGetManifestModel -PackageIdentifier $PackageIdentifier -PackageVersion $PackageVersion -Channel ([string]$Manifest.Channel) -Moniker ([string]$Manifest.Moniker) -ManifestVersion $Operation.ManifestVersion -InstallerDefaults ([ordered]@{}) -Installers ([System.Collections.IDictionary[]]$UpdatedInstallers) -DefaultLocalization $DefaultLocalization -Localizations ([System.Collections.IDictionary[]]$Localizations.ToArray()) -SourceFormat Memory
    # Return the same post-processed authored state that serialization emits so
    # task callers do not observe redundant locale or ARP fields temporarily.
    $UpdatedModel = Optimize-WinGetManifest -Manifest $UpdatedModel
    $Compacted = Get-WinGetManifestCompactedInstallerData -Manifest $UpdatedModel
    $UpdatedModel.InstallerDefaults = $Compacted.Defaults
    return $UpdatedModel
  } finally {
    Close-WinGetManifestUpdateContext $Operation
    if ($Operation.Performance) { $Operation.Performance.Record('Manifest', $StartedAt) }
  }
}

Export-ModuleMember -Function Update-WinGetManifest -Variable 'WinGetUserAgent', 'WinGetBackupUserAgent', 'WinGetInstallerFiles'
