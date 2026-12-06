# SPDX-License-Identifier: GPL-3.0-or-later

$script:NSISDefaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Defaults.psd1')
$script:NSISImportPath = @(Get-IndependentInstallerImportPath -LibraryRoot (Get-InstallerToolkitLibraryRoot) -ModuleName NSIS -RequireAll)
$script:LibraryRoot = Join-Path $PSScriptRoot 'Libraries'
$script:NSISTypeTable = $null

function Invoke-NSISInstallerCommand {
  <#
  .SYNOPSIS
    Call a native NSIS parser command without a registry or child process.
  .PARAMETER Command
    An NSIS parser export supported by the worker CLI.
  .PARAMETER Path
    Literal installer path in the caller's filesystem location.
  .PARAMETER Options
    Native parser options. Extraction defaults to Rename and rejects Prompt.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]
    [ValidateSet('Get-NSISProbe', 'Get-NSISFormatInfo', 'Get-NSISInfo', 'Get-NSISInstallerSwitchInfo', 'Expand-NSISInstaller', 'Test-ElectronBuilder', 'Get-ElectronBuilderNSISInfo')]
    [string]$Command,
    [Parameter(Mandatory)][string]$Path,
    [Collections.IDictionary]$Options = @{}
  )

  $script:NSISTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()
  Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName NSIS -Command $Command -Path $Path -Options $Options -ImportPath $script:NSISImportPath -TypeTable $script:NSISTypeTable
}

function New-NSISFamilyPlugin {
  <#
  .SYNOPSIS
    Create the opt-in NSIS family descriptor.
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

  if ($Services.Count) { throw 'The NSIS plugin takes no services.' }
  foreach ($Key in $Configuration.Keys) {
    if (-not $script:NSISDefaults.ContainsKey($Key)) {
      throw "Unknown NSIS configuration key '$Key'."
    }
  }
  $script:NSISTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()

  [pscustomobject]@{
    Id         = 'nsis'
    Aliases    = [string[]]@('nullsoft', 'NSIS/Nullsoft')
    Probe      = { param($Path, $Options) Invoke-NSISInstallerCommand -Command Get-NSISProbe -Path $Path }
    Operations = @{
      Inspect                = { param($Path, $Options, $Probe) Invoke-NSISInstallerCommand -Command Get-NSISInfo -Path $Path -Options $Options }
      Switches               = { param($Path, $Options, $Probe) Invoke-NSISInstallerCommand -Command Get-NSISInstallerSwitchInfo -Path $Path -Options $Options }
      Expand                 = { param($Path, $Options, $Probe) Invoke-NSISInstallerCommand -Command Expand-NSISInstaller -Path $Path -Options $Options }
      FormatInfo             = { param($Path, $Options, $Probe) Invoke-NSISInstallerCommand -Command Get-NSISFormatInfo -Path $Path -Options $Options }
      'Test-ElectronBuilder' = { param($Path, $Options, $Probe) Invoke-NSISInstallerCommand -Command Test-ElectronBuilder -Path $Path -Options $Options }
      ElectronBuilder        = { param($Path, $Options, $Probe) Invoke-NSISInstallerCommand -Command Get-ElectronBuilderNSISInfo -Path $Path -Options $Options }
    }
  }
}

Export-ModuleMember -Function New-NSISFamilyPlugin, Invoke-NSISInstallerCommand
