# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallBuilder'
  Version           = '1.0.0'
  Description       = 'Reads InstallBuilder setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallBuilder.psm1')
  Exports           = @(
    'Expand-InstallBuilderInstaller'
    'Get-InstallBuilderInfo'
    'Read-FileExtensionsFromInstallBuilder'
    'Read-ProductCodeFromInstallBuilder'
    'Read-ProductNameFromInstallBuilder'
    'Read-ProductVersionFromInstallBuilder'
    'Read-ProtocolsFromInstallBuilder'
    'Read-PublisherFromInstallBuilder'
    'Read-ScopeFromInstallBuilder'
    'Test-InstallBuilder'
  )
  Runtime           = 'Runtime.ps1'
}
