# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'WinGet.Update'
  Version           = '0.1.0'
  Description       = 'Apply installer changes to WinGet manifest models.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @(
    'Installer.Burn', 'Installer.DotNetInstaller', 'Installer.InstallShield'
    'Installer.MSIX', 'Network.InstallerTracking', 'Network.Web'
    'WinGet.Analysis', 'WinGet.Download', 'WinGet.Manifest'
  )
  Modules           = @('Libraries/WinGet/WinGetManifestUpdate.psm1')
  Initialize        = 'Initialize.ps1'
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
