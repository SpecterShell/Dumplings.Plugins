#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0
<#
.SYNOPSIS
  Import the commands selected by a trusted Core runner preset.
.PARAMETER PresetPath
  Composition file, defaulting to Preset.yaml in the current directory.
  This loader activates its configured instances but does not run task hooks.
.PARAMETER CorePath
  A checkout of Dumplings.Core. When omitted, use the enclosing Dumplings
  checkout or its conventional sibling.
.PARAMETER AllowLazy
  Defer importing modules of Activation = 'Lazy' plugins until demand-loaded.
  Defaults to $false so interactive checkout and test imports expose every
  selected plugin's commands immediately.
#>
[CmdletBinding()]
param (
  [string]$PresetPath = (Join-Path $PWD 'Preset.yaml'),
  [string]$CorePath,
  [bool]$AllowLazy = $false
)

$ErrorActionPreference = 'Stop'
$CorePath = & (Join-Path $PSScriptRoot 'Resolve-CoreCheckout.ps1') -Path $CorePath

Import-Module powershell-yaml -RequiredVersion 0.4.12 -Global -ErrorAction Stop
$Store = Import-Module (Join-Path $CorePath 'Libraries/PluginStore.psm1') -Global -PassThru -ErrorAction Stop
$Plan = & $Store.ExportedCommands['Get-DumplingsPluginLoadPlan'] -Path $PresetPath
$LoadResult = . (Join-Path $CorePath 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -AllowLazy:$AllowLazy -PassThru
$PreviousLoader = $null
$BoundLoader = $false
if ($LoadResult -and $LoadResult.LoadPlugin) {
  $PreviousLoader = & $Store.ExportedCommands['Set-DumplingsActivePluginLoader'] -Loader $LoadResult.LoadPlugin -SelectedIds $LoadResult.SelectedIds
  $BoundLoader = $true
}
if ($LoadResult -and $LoadResult.Runtime) {
  if ($BoundLoader) {
    $SetLoader = $Store.ExportedCommands['Set-DumplingsActivePluginLoader']
    $LoadResult.Runtime.OnDispose({
        $null = & $SetLoader `
          -Loader ($PreviousLoader ? $PreviousLoader.Loader : $null) `
          -SelectedIds ($PreviousLoader ? $PreviousLoader.SelectedIds : $null)
      }.GetNewClosure())
  }
  $LoadResult
}
