# SPDX-License-Identifier: GPL-3.0-or-later

$script:SetupFactoryImportPath = @(Get-IndependentInstallerImportPath -LibraryRoot (Get-InstallerToolkitLibraryRoot) -ModuleName SetupFactory -RequireAll)
$script:LibraryRoot = Join-Path $PSScriptRoot 'Libraries'
$script:SetupFactoryTypeTable = $null

function New-SetupFactoryFamilyPlugin {
  <#
  .SYNOPSIS
    Create the opt-in, in-process Setup Factory family descriptor.
  .PARAMETER Configuration
    Per-plugin configuration. This plugin does not accept settings.
  .PARAMETER Services
    Host services. This plugin does not require any.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Callbacks implement the positional family contract.')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only a descriptor.')]
  [OutputType([pscustomobject])]
  [CmdletBinding()]
  param(
    [Collections.IDictionary]$Configuration,
    [Collections.IDictionary]$Services
  )

  if ($Services.Count) { throw 'The Setup Factory plugin takes no services.' }
  $AllowedKeys = @('MaximumEntries', 'MaximumFileBytes', 'MaximumExpandedBytes', 'MaximumScriptStringBytes', 'Maximum31LauncherBytes')
  foreach ($Key in $Configuration.Keys) {
    if ($Key -cnotin $AllowedKeys) { throw "Unknown Setup Factory configuration key '$Key'." }
  }
  $script:SetupFactoryTypeTable ??= [Management.Automation.Runspaces.TypeTable]::LoadDefaultTypeFiles()

  [pscustomobject]@{
    Id           = 'setup-factory'
    Aliases      = [string[]]@('Setup Factory', 'SetupFactory')
    InvokeAction = {
      param([string]$Action, [hashtable]$Argument, [Management.Automation.Host.PSHost]$PromptHost)
      $Options = @{}
      $Command = switch ($Action) {
        'Probe' { 'Get-SetupFactoryProbe' }
        'GetInfo' { 'Get-SetupFactoryInfo' }
        'Expand' {
          foreach ($Key in 'Name', 'DestinationPath', 'CollisionAction') {
            if (![string]::IsNullOrWhiteSpace($Argument[$Key])) { $Options[$Key] = $Argument[$Key] }
          }
          if ($Argument['MaximumExpandedBytes'] -gt 0) { $Options.MaximumExpandedBytes = $Argument['MaximumExpandedBytes'] }
          if ($Argument['RawEntries']) { $Options.RawEntries = $true }
          'Expand-SetupFactoryInstaller'
        }
        default { throw "Unsupported Setup Factory action '$Action'." }
      }
      $Result = Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName SetupFactory -Command $Command -Path $Argument['Path'] -Options $Options -ImportPath $script:SetupFactoryImportPath -TypeTable $script:SetupFactoryTypeTable -PromptHost $PromptHost
      if ($Action -eq 'Expand') { foreach ($File in $Result) { $File.FullName } } else { $Result }
    }
    Probe        = {
      param($Path, $Options)
      Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName SetupFactory -Command Get-SetupFactoryProbe -Path $Path -ImportPath $script:SetupFactoryImportPath -TypeTable $script:SetupFactoryTypeTable
    }
    Operations   = @{
      Inspect = {
        param($Path, $Options, $Probe)
        Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName SetupFactory -Command Get-SetupFactoryInfo -Path $Path -Options $Options -ImportPath $script:SetupFactoryImportPath -TypeTable $script:SetupFactoryTypeTable
      }
      Expand  = {
        param($Path, $Options, $Probe)
        Invoke-IndependentInstallerCommand -LibraryRoot $script:LibraryRoot -ModuleName SetupFactory -Command Expand-SetupFactoryInstaller -Path $Path -Options $Options -ImportPath $script:SetupFactoryImportPath -TypeTable $script:SetupFactoryTypeTable
      }
    }
  }
}

Export-ModuleMember -Function New-SetupFactoryFamilyPlugin
