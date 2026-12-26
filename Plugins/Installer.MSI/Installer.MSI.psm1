# SPDX-License-Identifier: Apache-2.0

$Script:MsiParsers = (Import-PowerShellDataFile -LiteralPath ([IO.Path]::ChangeExtension($PSCommandPath, 'psd1'))).PrivateData
$Script:MsiOwner = $PSScriptRoot
$Script:MsiLibrary = Join-Path $Script:MsiOwner 'Libraries'
$Script:MsiDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')
$Script:MsiToolkitLibraryRoot = (Get-InstallerToolkitLibraryRoot).TrimEnd('\', '/')
$Script:MsiBaseImports = @{}
$Script:MsiOptionalImports = @{}
foreach ($Reader in 'Native', 'Managed') {
  $BaseList = [Collections.Generic.List[string]]::new()
  $OptList = [Collections.Generic.List[object]]::new()
  foreach ($Relative in $Script:MsiParsers["${Reader}Parser"].Imports) {
    if ($Relative.Contains(':')) {
      $OwnerId, $SubPath = $Relative.Split(':', 2)
      $Candidate = Resolve-InstallerPluginModulePath -Owner $OwnerId -RelativePath $SubPath -PluginRoot $Script:MsiOwner -Optional
      if ($Candidate) {
        $OptList.Add([pscustomobject]@{ Owner = $OwnerId; Path = $Candidate })
      }
    } elseif ($Relative.StartsWith('Libraries/Infrastructure/')) {
      $BaseList.Add((Join-Path $Script:MsiToolkitLibraryRoot $Relative.Substring('Libraries/'.Length)))
    } else {
      $BaseList.Add((Join-Path $Script:MsiOwner $Relative))
    }
  }
  $Script:MsiBaseImports[$Reader] = $BaseList.ToArray()
  $Script:MsiOptionalImports[$Reader] = $OptList.ToArray()
}

function Get-MsiActivePluginImports {
  param([Parameter(Mandatory)][string]$Reader)
  $Imports = [Collections.Generic.List[string]]::new()
  $Base = $Script:MsiBaseImports[$Reader]
  # Keep the reader's own main module last so optional enrichers load before it.
  for ($i = 0; $i -lt $Base.Count - 1; $i++) { $Imports.Add($Base[$i]) }
  foreach ($Opt in @($Script:MsiOptionalImports[$Reader])) {
    if ($Opt.Owner -ceq 'Installer.ChromiumSetup') {
      $PipelineHasEntries = @((Get-InstallerPipeline).GetDescriptors($null)).Count -gt 0
      $ChromiumSelected = if ($PipelineHasEntries) {
        $null -ne (Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise')
      } else {
        $null -ne (Get-InstallerMsiEnricher -Kind 'ChromiumEnterprise') -or
          $null -ne (Get-Command -Name Get-MsiChromiumEnterpriseInfoFromStaticTableInfo -ErrorAction Ignore)
      }
      if (-not $ChromiumSelected) { continue }
    }
    $Imports.Add($Opt.Path)
  }
  if ($Base.Count -gt 0) { $Imports.Add($Base[$Base.Count - 1]) }
  return $Imports.ToArray()
}
$Script:MsiPartialImports = [string[]]@(
  (Join-Path $Script:MsiToolkitLibraryRoot 'Infrastructure/Runtime.psm1')
)
$Script:MsiExpandImports = [string[]]@(
  (Join-Path $Script:MsiToolkitLibraryRoot 'Infrastructure/Runtime.psm1')
  (Join-Path $Script:MsiToolkitLibraryRoot 'Infrastructure/Binary.psm1')
  (Join-Path $Script:MsiToolkitLibraryRoot 'Infrastructure/FileSystem.psm1')
  (Join-Path $Script:MsiToolkitLibraryRoot 'Infrastructure/Cabinet.psm1')
)
$Script:MsiTypeTable = $null

function Invoke-MsiPluginCommand {
  param ([string]$Reader, [string]$Operation, [string]$Path, [IO.Stream]$Stream, [Collections.IDictionary]$Parameters = @{})
  $Script:MsiTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()
  if ($Operation -eq 'Partial') {
    # Partial discovery always uses the portable reader, independently of the
    # full-inspection backend. No native probe or installer file is acquired.
    return Invoke-IndependentInstallerCommand -LibraryRoot $Script:MsiLibrary -ModuleName MSIPartial -Command Get-MsiPartialInspection -Stream $Stream -Options $Parameters -ImportPath $Script:MsiPartialImports -TypeTable $Script:MsiTypeTable
  }
  if ($Operation -eq 'Expand') {
    # Extraction reads the database and local cabinet media without invoking Windows Installer.
    return Invoke-IndependentInstallerCommand -LibraryRoot $Script:MsiLibrary -ModuleName MSIExtraction -Command Expand-MsiManagedInstaller -Path $Path -Options $Parameters -ImportPath $Script:MsiExpandImports -TypeTable $Script:MsiTypeTable
  }
  $Parser = $Script:MsiParsers["${Reader}Parser"]
  $ActiveImports = Get-MsiActivePluginImports -Reader $Reader
  Invoke-IndependentInstallerCommand -LibraryRoot $Script:MsiLibrary -ModuleName $Parser.Module `
    -Command $Parser[$Operation] -Path $Path -Options $Parameters -ImportPath $ActiveImports -TypeTable $Script:MsiTypeTable
}

function New-MsiInProcessFamilyPlugin {
  <#
  .SYNOPSIS
    Create the MSI family descriptor with selectable Native or Managed full-inspection backend.
  .PARAMETER Configuration
    Optional configuration keys declared in Defaults.psd1 (Reader selects Native or Managed).
  .PARAMETER Services
    This plugin requires no host services.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns callbacks without changing external state.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param ([ValidateNotNull()][Collections.IDictionary]$Configuration = @{}, [ValidateNotNull()][Collections.IDictionary]$Services = @{})

  if ($Services.Count) { throw 'The MSI family plugin accepts no services.' }
  $Reader = $Script:MsiDefaults.Reader
  foreach ($Key in $Configuration.get_Keys()) {
    if (-not $Script:MsiDefaults.ContainsKey($Key)) { throw "Unknown MSI configuration key '$Key'." }
    if ($Key -ceq 'Reader') { $Reader = $Configuration[$Key] }
  }
  if ($Reader -isnot [string] -or $Reader -cnotin 'Native', 'Managed') { throw 'MSI Reader must be Native or Managed.' }

  $LegacyFamily = & (Join-Path $Script:MsiLibrary 'Installers/MsiHostFamily.ps1')
  $InvokeParser = Get-Command Invoke-MsiPluginCommand -CommandType Function
  [pscustomobject]@{
    Id                = $LegacyFamily.Id
    Aliases           = $LegacyFamily.Aliases
    PartialInspection = @{
      Fields = $LegacyFamily.PartialInspection.Fields
      Invoke = { param($Stream, $Options) & $InvokeParser -Operation Partial -Stream $Stream -Parameters $Options }.GetNewClosure()
    }
    Probe             = { param($Path) & $InvokeParser -Reader $Reader -Operation Probe -Path $Path }.GetNewClosure()
    Operations        = @{
      Expand  = {
        param($Path, $Options)
        & $InvokeParser -Operation Expand -Path $Path -Parameters $Options
      }.GetNewClosure()
      Inspect = {
        param($Path, $Options)
        $Arguments = @{} + $Options
        # The MSI parser accepts wildcard paths. Resolve sidecars in the caller's
        # location and escape the resolved names for its second path lookup.
        if ($Reader -ceq 'Native') {
          foreach ($Name in 'TransformPath', 'PatchPath') {
            if ($Arguments[$Name]) {
              $Sidecar = @(Convert-Path -Path $Arguments[$Name] -ErrorAction Stop)
              if ($Sidecar.Count -ne 1) { throw "Expected one MSI sidecar for $Name." }
              $Arguments[$Name] = [WildcardPattern]::Escape($Sidecar[0])
            }
          }
        }
        & $InvokeParser -Reader $Reader -Operation Inspect -Path $Path -Parameters @{ Options = $Arguments }
      }.GetNewClosure()
    }
  }
}

function New-MsiFamilyPlugin {
  <#
  .SYNOPSIS
    Alias factory for New-MsiInProcessFamilyPlugin.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns callbacks without changing external state.')]
  [CmdletBinding()]
  [OutputType([pscustomobject])]
  param ([ValidateNotNull()][Collections.IDictionary]$Configuration = @{}, [ValidateNotNull()][Collections.IDictionary]$Services = @{})
  New-MsiInProcessFamilyPlugin -Configuration $Configuration -Services $Services
}

Export-ModuleMember -Function New-MsiInProcessFamilyPlugin, New-MsiFamilyPlugin
