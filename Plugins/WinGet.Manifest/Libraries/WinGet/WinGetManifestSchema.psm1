# Force stop on error
$ErrorActionPreference = 'Stop'
# Force stop on undefined variables or properties
Set-StrictMode -Version 3

# These schema floors mirror ManifestSchemaValidation.cpp in winget-cli.
$Script:WinGetManifestSchemaVersions = @(
  '1.28.0'
  '1.12.0'
  '1.10.0'
  '1.9.0'
  '1.7.0'
  '1.6.0'
  '1.5.0'
  '1.4.0'
  '1.2.0'
  '1.1.0'
  '1.0.0'
)
$Script:WinGetManifestSchemaVersionObjects = @($Script:WinGetManifestSchemaVersions | ForEach-Object { [version]$_ })
$Script:ManifestSchemaRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Assets', 'Schemas', 'WinGetManifest'
$Script:ManifestSchemaCache = @{}
$Script:ManifestConfigurationPath = Join-Path $PSScriptRoot '../../Assets/Data/Configuration.psd1'
$Script:DefaultAuthoringManifestVersion = $null
$Script:DefaultAuthoringManifestStamp = [datetime]::MinValue
$Script:DefaultAuthoringManifestLength = -1L

Import-Module (Join-Path $PSScriptRoot 'WinGetManifestAssembly.psm1') -Scope Local -ErrorAction Stop

function Import-WinGetManifestFast {
  if (([System.Management.Automation.PSTypeName]'Dumplings.WinGet.WinGetManifestFast').Type) { return }
  $SourcePath = (Get-Item -LiteralPath (Join-Path $PSScriptRoot '../../Source/Managed/WinGetManifestFast.cs') -ErrorAction Stop).FullName
  Invoke-WinGetCachedTypeLoad -Name 'Dumplings.WinGetManifestFast' -SourcePath $SourcePath -TypeName 'Dumplings.WinGet.WinGetManifestFast' -MutexName 'Local\Dumplings-WinGetManifestFast-Loader'
}

function Complete-WinGetManifestVersion {
  param([string]$WordToComplete)

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  foreach ($Ver in $Script:WinGetManifestSchemaVersions) {
    if ([string]::IsNullOrEmpty($Prefix) -or $Ver -like "$Prefix*") {
      $Tip = if ($Ver -ceq '1.28.0') { "WinGet manifest schema $Ver (latest)" } else { "WinGet manifest schema $Ver" }
      [System.Management.Automation.CompletionResult]::new($Ver, $Ver, [System.Management.Automation.CompletionResultType]::ParameterValue, $Tip)
    }
  }
}

function Complete-WinGetManifestType {
  param(
    [string]$WordToComplete,
    [switch]$ExcludePreview
  )

  $Prefix = if ($null -eq $WordToComplete) { '' } else { $WordToComplete.Trim("'", '"') }
  $Types = [ordered]@{
    version       = 'Multi-file package version manifest (<id>.yaml)'
    installer     = 'Multi-file installer manifest (<id>.installer.yaml)'
    defaultLocale = 'Multi-file default locale manifest (<id>.locale.<default>.yaml)'
    locale        = 'Multi-file additional locale manifest (<id>.locale.<tag>.yaml)'
    singleton     = 'Single-file combined manifest'
    preview       = 'Legacy 0.1.0 preview manifest'
  }
  foreach ($Key in $Types.Keys) {
    if ($ExcludePreview -and $Key -ceq 'preview') { continue }
    if ([string]::IsNullOrEmpty($Prefix) -or $Key -like "$Prefix*") {
      [System.Management.Automation.CompletionResult]::new($Key, $Key, [System.Management.Automation.CompletionResultType]::ParameterValue, $Types[$Key])
    }
  }
}

function Get-WinGetAuthoringManifestVersion {
  <#
  .SYNOPSIS
    Resolve the exact WinGet manifest version for an authoring operation.
  .PARAMETER ManifestVersion
    Explicit version supplied by the caller or preset. When omitted, use the
    runner's WinGetManifestVersion preference, then the installed owner configuration.
    An invalid explicit or configured version does not fall back.
  .OUTPUTS
    An exact supported authoring version. Parsed manifests use schema floors separately.
  #>
  [OutputType([string])]
  param (
    [Alias('Version')]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestVersion -WordToComplete $w } $wordToComplete }
      })]
    $ManifestVersion
  )

  if (!$PSBoundParameters.ContainsKey('ManifestVersion')) {
    $Preference = Get-Variable -Name DumplingsPreference -Scope Global -ValueOnly -ErrorAction Ignore
    $ManifestVersion = if ($Preference -is [Collections.IDictionary] -and 'WinGetManifestVersion' -cin $Preference.get_Keys()) {
      $Preference['WinGetManifestVersion']
    } else {
      $Info = [IO.FileInfo]::new($Script:ManifestConfigurationPath)
      if ($null -eq $Script:DefaultAuthoringManifestVersion -or
        -not $Info.Exists -or
        $Info.LastWriteTimeUtc -ne $Script:DefaultAuthoringManifestStamp -or
        $Info.Length -ne $Script:DefaultAuthoringManifestLength) {
        $Script:DefaultAuthoringManifestVersion = (Import-PowerShellDataFile -LiteralPath $Script:ManifestConfigurationPath -ErrorAction Stop)['ManifestVersion']
        $Script:DefaultAuthoringManifestStamp = $Info.LastWriteTimeUtc
        $Script:DefaultAuthoringManifestLength = $Info.Length
      }
      $Script:DefaultAuthoringManifestVersion
    }
  }
  if ($ManifestVersion -isnot [string] -or $ManifestVersion -cnotin $Script:WinGetManifestSchemaVersions) {
    throw "The WinGet authoring manifest version must be one of: $($Script:WinGetManifestSchemaVersions -join ', ')."
  }
  return $ManifestVersion
}

function Resolve-WinGetManifestSchemaVersion {
  <#
  .SYNOPSIS
    Resolve a manifest version to the schema revision used by WinGet
  .PARAMETER ManifestVersion
    The version declared by the manifest
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestVersion -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestVersion
  )

  if ($ManifestVersion -notmatch '^(?<Major>\d+)\.(?<Minor>\d+)(?:\.(?<Patch>\d+))?') {
    throw [System.IO.InvalidDataException]::new("The manifest version '${ManifestVersion}' is invalid")
  }

  $Version = [version]::new(
    [int]$Matches.Major,
    [int]$Matches.Minor,
    ($Matches.Patch ? [int]$Matches.Patch : 0)
  )
  if ($Version.Major -gt 1) {
    throw [System.IO.InvalidDataException]::new("Unsupported manifest version: ${ManifestVersion}")
  }
  if ($Version -lt [version]'1.0.0') { return '0.1.0' }

  for ($Index = 0; $Index -lt $Script:WinGetManifestSchemaVersions.Count; $Index++) {
    if ($Version -ge $Script:WinGetManifestSchemaVersionObjects[$Index]) { return $Script:WinGetManifestSchemaVersions[$Index] }
  }

  throw [System.IO.InvalidDataException]::new("Unsupported manifest version: ${ManifestVersion}")
}

function Get-WinGetManifestSchemaPath {
  <#
  .SYNOPSIS
    Get the vendored schema path used for a manifest type and version
  .PARAMETER ManifestVersion
    The manifest version whose schema floor should be selected. Omitting it uses
    the resolved authoring version.
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, Mandatory)]
    [ValidateScript({ $_ -in @('version', 'installer', 'defaultLocale', 'locale', 'singleton', 'preview') }, ErrorMessage = "ManifestType '{0}' must be one of: version, installer, defaultLocale, locale, singleton, preview.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestType -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestType,

    [Parameter(Position = 1)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestVersion -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestVersion = (Get-WinGetAuthoringManifestVersion)
  )

  $SchemaVersion = Resolve-WinGetManifestSchemaVersion -ManifestVersion $ManifestVersion
  if ($SchemaVersion -ceq '0.1.0') {
    if ($ManifestType -cne 'preview') { throw "Manifest type '${ManifestType}' is unavailable for preview manifests" }
    return Join-Path -Path $Script:ManifestSchemaRoot -ChildPath 'preview' -AdditionalChildPath 'manifest.0.1.0.json'
  }
  if ($ManifestType -ceq 'preview') { throw "Manifest type 'preview' is unavailable for manifest version ${ManifestVersion}" }

  if ($SchemaVersion -ceq '1.28.0') {
    return Join-Path -Path $Script:ManifestSchemaRoot -ChildPath 'latest' -AdditionalChildPath "manifest.${ManifestType}.latest.json"
  }

  return Join-Path -Path $Script:ManifestSchemaRoot -ChildPath "v${SchemaVersion}" -AdditionalChildPath "manifest.${ManifestType}.${SchemaVersion}.json"
}

function Get-WinGetManifestSchema {
  <#
  .SYNOPSIS
    Get the vendored WinGet manifest schema for a manifest type and version
  .PARAMETER ManifestType
    The manifest type
  .PARAMETER ManifestVersion
    The manifest version whose schema floor should be selected. Omitting it uses
    the resolved authoring version.
  .PARAMETER Raw
    Return the schema with JSON references intact
  #>
  [OutputType([hashtable])]
  param (
    [Parameter(Position = 0, Mandatory)]
    [ValidateScript({ $_ -in @('version', 'installer', 'defaultLocale', 'locale', 'singleton', 'preview') }, ErrorMessage = "ManifestType '{0}' must be one of: version, installer, defaultLocale, locale, singleton, preview.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestType -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestType,

    [Parameter(Position = 1)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestVersion -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestVersion = (Get-WinGetAuthoringManifestVersion),

    [switch]$Raw
  )

  Import-WinGetManifestFast
  $SchemaVersion = Resolve-WinGetManifestSchemaVersion -ManifestVersion $ManifestVersion
  $CacheKey = "${ManifestType}|${SchemaVersion}|$($Raw.IsPresent)"
  $Cached = $null
  if ([Dumplings.WinGet.WinGetManifestFast]::SchemaCache.TryGetValue($CacheKey, [ref]$Cached)) {
    return $Cached
  }

  $SchemaPath = Get-WinGetManifestSchemaPath -ManifestType $ManifestType -ManifestVersion $ManifestVersion
  if (-not [IO.File]::Exists($SchemaPath)) {
    throw "The vendored schema is missing: ${SchemaPath}"
  }

  $Schema = [IO.File]::ReadAllText($SchemaPath) | ConvertFrom-Json -AsHashtable
  if (-not $Raw) {
    # Expand into a detached object. The shared schema engine never mutates
    # cached source schemas, so raw and expanded callers cannot affect one another.
    $Schema = Expand-YamlSchema -InputObject $Schema -Path (Split-Path -Path $SchemaPath -Parent)
  }
  $null = [Dumplings.WinGet.WinGetManifestFast]::SchemaCache.TryAdd($CacheKey, $Schema)
  $Script:ManifestSchemaCache[$CacheKey] = $Schema
  return $Schema
}

function Get-WinGetManifestSchemaUrl {
  <#
  .SYNOPSIS
    Get the canonical schema URL for a WinGet manifest
  .PARAMETER ManifestVersion
    The version to include in the schema URL. Omitting it uses the resolved authoring version.
  #>
  [OutputType([string])]
  param (
    [Parameter(Position = 0, Mandatory)]
    [ValidateScript({ $_ -in @('version', 'installer', 'defaultLocale', 'locale', 'singleton') }, ErrorMessage = "ManifestType '{0}' must be one of: version, installer, defaultLocale, locale, singleton.")]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestType -WordToComplete $w -ExcludePreview } $wordToComplete }
      })]
    [string]$ManifestType,

    [Parameter(Position = 1)]
    [ArgumentCompleter({
        param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
        $Mod = Get-Module -Name 'WinGetManifestSchema' | Select-Object -First 1
        if ($Mod) { & $Mod { param($w) Complete-WinGetManifestVersion -WordToComplete $w } $wordToComplete }
      })]
    [string]$ManifestVersion = (Get-WinGetAuthoringManifestVersion)
  )

  return "https://aka.ms/winget-manifest.${ManifestType}.${ManifestVersion}.schema.json"
}

Export-ModuleMember -Function '*'
