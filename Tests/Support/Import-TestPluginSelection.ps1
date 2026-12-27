#Requires -Version 7.6
# SPDX-License-Identifier: MIT

param(
  [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z][A-Za-z0-9.-]*\z')][string[]]$Plugin,
  [string]$WritePresetTo
)

$TestSelectionStore = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../..'))
$TestSelectionPreset = if ($WritePresetTo) {
  $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WritePresetTo)
} else {
  Join-Path ([IO.Path]::GetTempPath()) ('dumplings-test-' + [guid]::NewGuid() + '.yaml')
}
$TestSelectionRelativeStore = [IO.Path]::GetRelativePath((Split-Path $TestSelectionPreset -Parent), $TestSelectionStore)
if ([IO.Path]::IsPathRooted($TestSelectionRelativeStore)) { throw 'The test preset and plugin store must share a volume.' }
$ResolvedPlugins = [System.Collections.Generic.List[string]]::new()
$NeedsToolkit = $false
foreach ($Id in $Plugin) {
  if ($Id -eq 'WinGet.Analysis' -or ($Id -like 'Installer.*' -and $Id -notin @('Installer.Toolkit', 'Installer.PE'))) {
    $NeedsToolkit = $true
  }
}
if ($NeedsToolkit -and ($Plugin -cnotcontains 'Installer.Toolkit')) {
  $ResolvedPlugins.Add('Installer.Toolkit')
}
foreach ($Id in $Plugin) {
  if (-not $ResolvedPlugins.Contains($Id)) { $ResolvedPlugins.Add($Id) }
}

$TestSelectionYaml = @(
  '- id: test-store'
  '  name: core:plugin-store'
  '  config:'
  "    path: '$($TestSelectionRelativeStore.Replace("'", "''"))'"
  foreach ($TestSelectionId in $ResolvedPlugins) { "- id: $TestSelectionId"; "  name: $TestSelectionId" }
)
try {
  [IO.File]::WriteAllLines($TestSelectionPreset, [string[]]$TestSelectionYaml)
  if ($WritePresetTo) { $TestSelectionPreset; return }
  if (Get-Command -Name Reset-DumplingsTestPluginSelection -ErrorAction Ignore) {
    Reset-DumplingsTestPluginSelection
  } else {
    $PriorSelectionRuntime = Get-Variable -Name DumplingsTestSelectionRuntime -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    try {
      if ($null -ne $PriorSelectionRuntime) {
        $Global:DumplingsTestSelectionRuntime = $null
        $PriorSelectionRuntime.Dispose()
      }
    } finally {
      if (Get-Command -Name Set-DumplingsActivePluginLoader -ErrorAction Ignore) {
        $null = Set-DumplingsActivePluginLoader -Loader $null -SelectedIds $null
      }
    }
  }
  $TestSelectionResult = . (Join-Path $TestSelectionStore 'Utilities/Import-CheckoutPlugins.ps1') -PresetPath $TestSelectionPreset
  if ($TestSelectionResult -and $TestSelectionResult.PSObject.Properties['Runtime'] -and $null -ne $TestSelectionResult.Runtime) {
    $TrackedRuntime = $TestSelectionResult.Runtime
    $Global:DumplingsTestSelectionRuntime = $TrackedRuntime
    $TrackedRuntime.OnDispose({
        $Current = Get-Variable -Name DumplingsTestSelectionRuntime -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        if ([object]::ReferenceEquals($Current, $TrackedRuntime)) {
          $Global:DumplingsTestSelectionRuntime = $null
        }
      }.GetNewClosure())
  }
  if ($null -ne $TestSelectionResult) { $TestSelectionResult }
} finally {
  if (!$WritePresetTo) { [IO.File]::Delete($TestSelectionPreset) }
}
