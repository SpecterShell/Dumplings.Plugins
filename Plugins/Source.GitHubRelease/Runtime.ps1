#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

$Definition = New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot 'Source.GitHubRelease.psm1')
$BaseApply = $Definition.Apply
$PluginRoot = $PSScriptRoot
$Definition.Apply = {
  param($Context, $Config)
  & $BaseApply $Context $Config
  $OwnerRoot = $PluginRoot

  $Context.On('providers:register', {
      param($EventContext)
      $Registry = $EventContext['Registry']
      if ($null -eq $Registry) { throw 'The GitHub release startup hook requires a provider registry.' }

      $Source = Import-PowerShellDataFile -LiteralPath (Join-Path $OwnerRoot 'Assets/Data/Source.psd1') -ErrorAction Stop
      if ($Source.ContractVersion -ne 1) { throw "Unsupported source plugin contract: $($Source.ContractVersion)" }
      $Network = $Source.Requires['github-api']
      $NetworkModule = Get-Module -Name $Network -All | Select-Object -First 1
      $ClientPath = if ($NetworkModule -and $NetworkModule.Path) {
        $NetworkModule.Path
      } else {
        throw "Required network module '$Network' is not loaded."
      }

      # Register a path rather than a module object owned by the coordinator's runspace.
      $Registry.Register('github-api', $Network, $ClientPath)
      Register-DumplingsSourceProvider -Registry $Registry -Id $Source.Provider -Requires $Source.Requires `
        -ScriptPath (Join-Path $OwnerRoot $Source.Reader) -ValidateOptionsPath (Join-Path $OwnerRoot $Source.Validator)
    }.GetNewClosure())
}.GetNewClosure()
$Definition
