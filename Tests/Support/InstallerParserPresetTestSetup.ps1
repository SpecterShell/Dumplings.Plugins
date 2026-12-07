# SPDX-License-Identifier: Apache-2.0

function Enable-DumplingsTestInstallerPreset {
  if (!(Test-Path -LiteralPath (Join-Path $Script:DumplingsRepositoryRoot 'Core/Libraries/PluginStore.psm1') -PathType Leaf)) {
    return $false
  }
  $null = . (Join-Path $PSScriptRoot 'Import-TestPluginSelection.ps1') -Plugin Installer.Toolkit,
  Installer.MSI, Installer.InstallShield, Installer.Squirrel, Installer.AdvancedInstaller, Installer.Inno,
  Installer.NSIS, Installer.QtInstallerFramework, Installer.SetupFactory
  return $true
}
