# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallMate'
  Version           = '1.0.0'
  Description       = 'Reads InstallMate setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallMate.psm1')
  Exports           = @(
    'Expand-InstallMateInstaller'
    'Get-InstallMateInfo'
    'Read-FileExtensionsFromInstallMate'
    'Read-ProductCodeFromInstallMate'
    'Read-ProductNameFromInstallMate'
    'Read-ProductVersionFromInstallMate'
    'Read-ProtocolsFromInstallMate'
    'Read-PublisherFromInstallMate'
    'Read-ScopeFromInstallMate'
    'Test-InstallMate'
  )
  Runtime           = 'Runtime.ps1'
}
