# SPDX-License-Identifier: MIT

. (Join-Path $PSScriptRoot 'TestBootstrap.ps1')

$Script:DumplingsInstallerPlugins = Join-Path $Script:DumplingsPluginRoot 'Plugins'
$Script:DumplingsInstallerToolkit = Join-Path $Script:DumplingsInstallerPlugins 'Installer.Toolkit'
if (!(Test-Path -LiteralPath $Script:DumplingsInstallerToolkit -PathType Container)) {
  throw "Cannot locate Installer.Toolkit at '$Script:DumplingsInstallerToolkit'. Run these tests from the plugin checkout that owns them."
}

function Get-DumplingsParserToolkitModulePath ([string]$Name) {
  $Directory = $Name -eq 'FileSystem' ? 'ParserSupport' : 'Infrastructure'
  Join-Path $Script:DumplingsInstallerToolkit "Libraries/$Directory/$Name.psm1"
}

function Get-DumplingsInProcessTestModule ([string]$Family, [string]$Name = $Family) {
  $SinglePrefix = (Join-Path $Script:DumplingsInstallerPlugins "Installer.$Family") + [IO.Path]::DirectorySeparatorChar
  $InProcessPrefix = (Join-Path $Script:DumplingsInstallerPlugins "Installer.$Family.InProcess") + [IO.Path]::DirectorySeparatorChar
  Get-Module -Name $Name -All | Where-Object {
    $_.Path -and (
      $_.Path.StartsWith($SinglePrefix, [StringComparison]::OrdinalIgnoreCase) -or
      $_.Path.StartsWith($InProcessPrefix, [StringComparison]::OrdinalIgnoreCase)
    )
  } | Select-Object -First 1
}
