# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.AKInstaller'
  Version           = '1.0.0'
  Description       = 'Reads AKInstaller setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.MSI', 'Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/AKInstaller.psm1')
  Exports           = @(
    'Expand-AKInstaller'
    'Get-AKInstallerInfo'
    'Read-FileExtensionsFromAKInstaller'
    'Read-ProductCodeFromAKInstaller'
    'Read-ProductNameFromAKInstaller'
    'Read-ProductVersionFromAKInstaller'
    'Read-ProtocolsFromAKInstaller'
    'Read-PublisherFromAKInstaller'
    'Read-ScopeFromAKInstaller'
    'Read-UpgradeCodeFromAKInstaller'
    'Test-AKInstaller'
  )
  Runtime           = 'Runtime.ps1'
}
