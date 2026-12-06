#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
param([string]$Path)

if ($Path) {
  $Root = (Get-Item -LiteralPath $Path -ErrorAction Stop).FullName
  if (!(Test-Path -LiteralPath (Join-Path $Root 'Libraries/PluginStore.psm1') -PathType Leaf)) { throw 'CorePath must contain Libraries/PluginStore.psm1.' }
  return $Root
}
foreach ($Relative in '../../../Core', '../../Dumplings/Core', '../../Dumplings.Core') {
  $Root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $Relative))
  if (Test-Path -LiteralPath (Join-Path $Root 'Libraries/PluginStore.psm1') -PathType Leaf) { return $Root }
}
throw 'Specify -CorePath to a Dumplings.Core checkout.'
