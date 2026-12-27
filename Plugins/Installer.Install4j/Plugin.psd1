# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.Install4j'
  Version           = '1.0.0'
  Description       = 'Reads install4j installer metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.Toolkit')
  Modules           = @('Libraries/Installers/Install4j.psm1')
  Exports           = @(
    'Expand-Install4jInstaller'
    'Get-Install4jFormatInfo'
    'Get-Install4jInfo'
    'Read-FileExtensionsFromInstall4j'
    'Read-ProductCodeFromInstall4j'
    'Read-ProductNameFromInstall4j'
    'Read-ProductVersionFromInstall4j'
    'Read-ProtocolsFromInstall4j'
    'Read-PublisherFromInstall4j'
    'Read-ScopeFromInstall4j'
    'Read-SupportedScopesFromInstall4j'
    'Test-Install4jDualScope'
    'Test-Install4jInstaller'
  )
  Runtime           = 'Runtime.ps1'
}
