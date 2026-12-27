# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.InstallAware'
  Version           = '1.0.0'
  Description       = 'Reads InstallAware setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/InstallAware.psm1')
  Exports           = @(
    'Expand-InstallAwareInstaller'
    'Get-InstallAwareInfo'
    'Read-FileExtensionsFromInstallAware'
    'Read-ProductCodeFromInstallAware'
    'Read-ProductNameFromInstallAware'
    'Read-ProductVersionFromInstallAware'
    'Read-ProtocolsFromInstallAware'
    'Read-PublisherFromInstallAware'
    'Read-ScopeFromInstallAware'
    'Test-InstallAware'
  )
  Runtime           = 'Runtime.ps1'
}
