# SPDX-License-Identifier: Apache-2.0 AND MIT
@{
  Id                = 'Installer.CreateInstall'
  Version           = '1.0.0'
  Description       = 'Reads CreateInstall setup metadata and payloads.'
  License           = 'Apache-2.0 AND MIT'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/CreateInstall.psm1')
  Exports           = @(
    'Expand-CreateInstallInstaller'
    'Get-CreateInstallInfo'
    'Read-FileExtensionsFromCreateInstall'
    'Read-ProductCodeFromCreateInstall'
    'Read-ProductNameFromCreateInstall'
    'Read-ProductVersionFromCreateInstall'
    'Read-ProtocolsFromCreateInstall'
    'Read-PublisherFromCreateInstall'
    'Read-ScopeFromCreateInstall'
    'Test-CreateInstall'
  )
  Runtime           = 'Runtime.ps1'
  Defaults          = 'Defaults.psd1'
  ConfigSchema      = 'Config.schema.json'
}
