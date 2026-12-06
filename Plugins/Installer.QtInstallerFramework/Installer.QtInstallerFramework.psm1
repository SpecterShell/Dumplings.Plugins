# SPDX-License-Identifier: GPL-3.0-or-later

$script:QtInstallerFrameworkDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')
$script:QtInstallerFrameworkImportPath = @(Get-IndependentInstallerImportPath -LibraryRoot (Get-InstallerToolkitLibraryRoot) -ModuleName QtInstallerFramework -RequireAll)
$script:LibraryRoot = Join-Path $PSScriptRoot 'Libraries'
$script:QtInstallerFrameworkTypeTable = $null

function New-QtInstallerFrameworkFamilyPlugin {
  <#
  .SYNOPSIS
    Create the opt-in Qt Installer Framework family descriptor.
  .PARAMETER Configuration
    Optional configuration keys declared in Defaults.psd1.
  .PARAMETER Services
    Host services. This plugin does not require any.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Callbacks implement the positional family contract.')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only a descriptor.')]
  [OutputType([pscustomobject])]
  [CmdletBinding()]
  param(
    [Collections.IDictionary]$Configuration = @{},
    [Collections.IDictionary]$Services = @{}
  )

  if ($Services.Count) { throw 'The Qt Installer Framework plugin takes no services.' }
  foreach ($Key in $Configuration.Keys) {
    if (-not $script:QtInstallerFrameworkDefaults.ContainsKey($Key)) {
      throw "Unknown Qt Installer Framework configuration key '$Key'."
    }
  }
  $script:QtInstallerFrameworkTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()

  [pscustomobject]@{
    Id         = 'qt-installer-framework'
    Aliases    = [string[]]@('Qt Installer Framework', 'QtInstallerFramework', 'QtIFW')
    Probe      = {
      param($Path, $Options)
      Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName QtInstallerFramework -Command Get-QtInstallerFrameworkProbe -Path $Path -ImportPath $script:QtInstallerFrameworkImportPath -TypeTable $script:QtInstallerFrameworkTypeTable
    }
    Operations = @{
      FormatInfo = { param($Path, $Options, $Probe) $Probe.Context }
      Inspect    = {
        param($Path, $Options, $Probe)
        Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName QtInstallerFramework -Command Get-QtInstallerFrameworkInfo -Path $Path -Options $Options -ImportPath $script:QtInstallerFrameworkImportPath -TypeTable $script:QtInstallerFrameworkTypeTable
      }
      Expand     = {
        param($Path, $Options, $Probe)
        Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName QtInstallerFramework -Command Expand-QtInstallerFramework -Path $Path -Options $Options -ImportPath $script:QtInstallerFrameworkImportPath -TypeTable $script:QtInstallerFrameworkTypeTable
      }
    }
  }
}

Export-ModuleMember -Function New-QtInstallerFrameworkFamilyPlugin
