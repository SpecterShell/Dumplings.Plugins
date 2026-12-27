# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.ZeroInstall'
  Version           = '0.1.0'
  Description       = 'Reads Zero Install setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/ZeroInstall.psm1')
  Exports           = @(
    'ConvertFrom-ZeroInstallFeed'
    'Expand-ZeroInstallImplementation'
    'Expand-ZeroInstallInstaller'
    'Get-ZeroInstallImplementationManifest'
    'Get-ZeroInstallInfo'
    'Read-FileExtensionsFromZeroInstall'
    'Read-ProductCodeFromZeroInstall'
    'Read-ProductNameFromZeroInstall'
    'Read-ProtocolsFromZeroInstall'
    'Read-PublisherFromZeroInstall'
    'Read-ScopeFromZeroInstall'
    'Test-ZeroInstallImplementationDigest'
    'Test-ZeroInstallInstaller'
  )
  Runtime           = 'Runtime.ps1'
}
