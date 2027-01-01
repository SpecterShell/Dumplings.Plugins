# SPDX-License-Identifier: Apache-2.0
param ([string]$ManifestPath)

. (Join-Path $PSScriptRoot '../../Invoke-IndependentInstallerCommand.ps1')
$familyRoot = Split-Path -Parent $ManifestPath
$storePluginsRoot = Split-Path -Parent $familyRoot
$toolkitRoot = Join-Path $PSScriptRoot '../..'
$data = (Import-PowerShellDataFile -LiteralPath $ManifestPath -ErrorAction Stop).PrivateData
$script:familyId = $data.DumplingsInstallerPlugin.Id
$script:parser = $data.NativeParser
$script:defaultTypeTable = $null
$script:library = Join-Path $familyRoot 'Libraries'
$defaultsPath = Join-Path $familyRoot 'Defaults.psd1'
$script:allowedConfigKeys = if (Test-Path -LiteralPath $defaultsPath -PathType Leaf) {
  [string[]]@((Import-PowerShellDataFile -LiteralPath $defaultsPath -ErrorAction Stop).Keys)
} else {
  [string[]]@()
}
$script:imports = [string[]]@(foreach ($relative in $parser.Imports) {
    $resolvedPath = if ($relative -is [string] -and $relative.Contains(':')) {
      $owner, $subPath = $relative.Split(':', 2)
      if ($owner -ceq 'Toolkit' -or $owner -ceq 'Installer.Toolkit') {
        Join-Path $toolkitRoot $subPath
      } else {
        Join-Path $storePluginsRoot (Join-Path $owner $subPath)
      }
    } else {
      Join-Path $familyRoot $relative
    }
    $item = Get-Item -LiteralPath $resolvedPath -ErrorAction Stop
    if ($item -isnot [IO.FileInfo]) { throw "Expected a module file for '$relative'." }
    $item.FullName
  })
$script:requiredContractImports = [Collections.Generic.List[string]]::new()
foreach ($existingImport in $script:imports) {
  $script:requiredContractImports.Add($existingImport)
}
foreach ($contractRelative in @('Libraries/Infrastructure/InstallerEvidence.psm1', 'Libraries/Infrastructure/InstallerInspectionContract.psm1')) {
  $contractPath = [IO.Path]::GetFullPath((Join-Path $toolkitRoot $contractRelative))
  if ([IO.File]::Exists($contractPath) -and ($script:requiredContractImports -notcontains $contractPath)) {
    $script:requiredContractImports.Add($contractPath)
  }
}
$script:imports = [string[]]@($script:requiredContractImports.ToArray())

function Invoke-NativeFamilyCommand {
  param ([string]$Operation, [string]$Path, [IO.Stream]$Stream, [Collections.IDictionary]$Options = @{})
  if ($script:parser['ShareDefaultTypeTable']) {
    $script:defaultTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()
  }
  $arguments = @{
    LibraryRoot = $script:library; ModuleName = $script:parser.Module; Options = $Options
    ImportPath = $script:imports; TypeTable = $script:defaultTypeTable
  }
  if ($Operation -ceq 'Partial') {
    $arguments.Command = $script:parser.Partial.Command
    $arguments.Stream = $Stream
  } else {
    $arguments.Command = $script:parser[$Operation]
    $arguments.Path = $Path
  }
  Invoke-IndependentInstallerCommand @arguments
}

function New-NativeInstallerFamilyPlugin {
  <#
  .SYNOPSIS
    Create a family descriptor backed by the structural probe and native operations in this module's manifest.
  .PARAMETER Configuration
    Optional configuration keys declared in the plugin's Defaults.psd1.
  .PARAMETER Services
    These standalone families own their parser dependencies and require no host services.
  .OUTPUTS
    A family registry descriptor. Creating it does not load native parser assemblies.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns callbacks without changing external state.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param ([Collections.IDictionary]$Configuration = @{}, [Collections.IDictionary]$Services = @{})
  if ($Services.Count) { throw "Family '$script:familyId' accepts no services." }
  if ($Configuration.Count) {
    if (-not $script:allowedConfigKeys.Count) {
      throw "Family '$script:familyId' accepts no configuration."
    }
    foreach ($Key in $Configuration.Keys) {
      if ($Key -cnotin $script:allowedConfigKeys) {
        throw "Unknown configuration key '$Key' for family '$script:familyId'."
      }
    }
  }
  $operations = @{ Inspect = { param($Path, $Options) Invoke-NativeFamilyCommand -Operation Inspect -Path $Path -Options $Options } }
  if ($script:parser['Expand']) {
    $operations.Expand = { param($Path, $Options) Invoke-NativeFamilyCommand -Operation Expand -Path $Path -Options $Options }
  }
  $descriptor = [ordered]@{
    Id         = $script:familyId
    Aliases    = $script:parser.Aliases
    Probe      = {
      param($Path)
      $matched = Invoke-NativeFamilyCommand -Operation Probe -Path $Path
      if ($matched -isnot [bool]) { throw "Family '$script:familyId' did not return a Boolean from its probe." }
      if ($matched) { @{ Applicability = 'match'; Role = 'outer' } } else { @{ Applicability = 'mismatch' } }
    }
    Operations = $operations
  }
  if ($script:parser['Partial']) {
    $descriptor.PartialInspection = @{
      Fields = [string[]]$script:parser.Partial.Fields
      Invoke = { param($Stream, $Options) Invoke-NativeFamilyCommand -Operation Partial -Stream $Stream -Options $Options }
    }
  }
  [pscustomobject]$descriptor
}
