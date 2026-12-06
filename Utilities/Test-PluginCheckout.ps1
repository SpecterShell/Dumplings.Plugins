#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
<#
.SYNOPSIS
  Check host commands and explicit family loading without executing an installer.
.PARAMETER ParsersOnly
  Test the standalone toolkit without loading the composition.
.PARAMETER CorePath
  Optional Dumplings.Core checkout used for composition loading.
.PARAMETER PresetPath
  Composition file, defaulting to Preset.yaml in the current directory.
#>
[CmdletBinding()]
param([switch]$ParsersOnly, [string]$CorePath, [string]$PresetPath = (Join-Path $PWD 'Preset.yaml'))

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$composition = $null
try {
  if ($ParsersOnly) {
    $support = Join-Path $root 'Plugins/Installer.Toolkit/Libraries/Infrastructure'
    Import-Module (Join-Path $support 'FileSystem.psm1')
    Import-Module (Join-Path $support 'InstallerFamilyRegistry.psm1')
  } else {
    $composition = & (Join-Path $PSScriptRoot 'Import-CheckoutPlugins.ps1') -PresetPath $PresetPath -CorePath $CorePath
    if (Get-Module PackageModule -All) { throw 'The checkout loaded the retired aggregate module.' }
  }
  $before = @((Get-EnabledInstallerFamilyRegistry).Plugins.Id | Sort-Object -CaseSensitive)
  $services = @{ 'installer.msi' = { throw 'A negative probe must not request an MSI.' } }
  foreach ($name in 'Installer.NSIS', 'Installer.AdvancedInstaller') {
    $family = Import-InstallerFamilyPlugin -Path (Join-Path $root "Plugins/$name/$name.psd1") -Service $services
    $registry = New-InstallerFamilyRegistry -Plugin $family
    $result = Invoke-InstallerFamilyOperation -Registry $registry -Family $family.Id -Operation Inspect -Path (Join-Path $PSHOME 'pwsh.dll')
    if ($result.Applicability -cne 'mismatch' -or $result.DiagnosticKind) { throw "Unexpected negative probe result for $name." }
  }
  $after = @((Get-EnabledInstallerFamilyRegistry).Plugins.Id | Sort-Object -CaseSensitive)
  if (($before -join ',') -cne ($after -join ',')) { throw 'An explicit family import changed the composition registry.' }
  'Standalone host and family probes passed.'
} finally {
  if ($composition) {
    if ($composition.InstallerPresetEnabled) { Disable-InstallerParserPreset }
    elseif ($composition.Runtime) { $composition.Runtime.Dispose() }
  }
}
