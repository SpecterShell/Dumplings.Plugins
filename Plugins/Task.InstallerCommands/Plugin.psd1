# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Task.InstallerCommands'
  Version           = '0.1.0'
  Description       = 'Expose installer helpers used by task scripts.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @(
    'Data.Object', 'Installer.AKInstaller', 'Installer.Burn'
    'Installer.DotNetInstaller', 'Installer.InstallBuilder', 'Installer.MSI'
    'Installer.MSIX', 'Installer.PE', 'Installer.SevenZipSfx'
    'Installer.Squirrel', 'Installer.Toolkit'
  )
  Modules           = @()
  Initialize        = 'Initialize.ps1'
}
