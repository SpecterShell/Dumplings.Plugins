# SPDX-License-Identifier: Apache-2.0

$data = (Import-PowerShellDataFile -LiteralPath ([IO.Path]::ChangeExtension($PSCommandPath, 'psd1'))).PrivateData
$script:parser = $data.NativeParser
$script:family = $data.DumplingsInstallerPlugin
$script:library = Join-Path $PSScriptRoot 'Libraries'
$script:imports = [string[]]@(
  foreach ($Entry in $parser.Imports) {
    if ($Entry -is [string] -and $Entry.Contains(':')) {
      $owner, $subPath = $Entry.Split(':', 2)
      Resolve-InstallerPluginModulePath -Owner $owner -RelativePath $subPath -PluginRoot $PSScriptRoot
    } else {
      Join-Path $PSScriptRoot $Entry
    }
  }
  $OptionalMsi = Resolve-InstallerPluginModulePath -Owner 'Installer.MSI' -RelativePath 'Libraries/Installers/MSI.psm1' -PluginRoot $PSScriptRoot -Optional
  if ($OptionalMsi) { $OptionalMsi }
)
$script:InstallShieldTypeTable = $null

function Invoke-InstallShieldPluginCommand {
  param ([string]$Operation, [string]$Path, [Collections.IDictionary]$Options = @{})
  $script:InstallShieldTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()
  Invoke-IndependentInstallerCommand -LibraryRoot $script:library -ModuleName $script:parser.Module `
    -Command $script:parser[$Operation] -Path $Path -Options $Options -ImportPath $script:imports -TypeTable $script:InstallShieldTypeTable
}

function New-InstallShieldFamilyPlugin {
  <#
  .SYNOPSIS
    Register InstallShield executable media and its native suite, script, and MSI views.
  .PARAMETER Configuration
    No configuration is required.
  .PARAMETER Services
    No host services are required. The plugin uses a private native MSI reader.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns callbacks without changing state.')]
  [CmdletBinding()]
  param ([Collections.IDictionary]$Configuration = @{}, [Collections.IDictionary]$Services = @{})

  if ($Services.Count) { throw 'InstallShield accepts no services.' }
  $AllowedKeys = (Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')).Keys
  foreach ($Key in $Configuration.Keys) {
    if ($Key -cnotin $AllowedKeys) { throw "Unknown InstallShield configuration key '$Key'." }
  }
  [pscustomobject]@{
    Id                = $script:family.Id
    Aliases           = $script:parser.Aliases
    Probe             = {
      param($Path)
      if (Invoke-InstallShieldPluginCommand -Operation Probe -Path $Path) { @{ Applicability = 'match'; Role = 'outer' } }
      else { @{ Applicability = 'mismatch' } }
    }
    PartialInspection = @{
      Fields = @('Msi')
      Invoke = {
        param([IO.Stream]$Stream, [Collections.IDictionary]$Options)
        $script:InstallShieldTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()
        Invoke-IndependentInstallerCommand -LibraryRoot $script:library -ModuleName InstallShieldContainer `
          -Command Get-InstallShieldPartialMsiInfo -Stream $Stream -Options $Options -ImportPath $script:imports -TypeTable $script:InstallShieldTypeTable
      }
    }
    Operations        = @{
      Inspect        = { param($Path, $Options) Invoke-InstallShieldPluginCommand -Operation Inspect -Path $Path -Options $Options }
      Expand         = { param($Path, $Options) Invoke-InstallShieldPluginCommand -Operation Expand -Path $Path -Options $Options }
      AdvancedUI     = { param($Path, $Options) Invoke-InstallShieldPluginCommand -Operation AdvancedUI -Path $Path -Options $Options }
      InstallScript  = { param($Path, $Options) Invoke-InstallShieldPluginCommand -Operation InstallScript -Path $Path -Options $Options }
      'Selected-Msi' = { param($Path, $Options) Invoke-InstallShieldPluginCommand -Operation Selected-Msi -Path $Path -Options $Options }
    }
  }
}

Export-ModuleMember -Function New-InstallShieldFamilyPlugin
