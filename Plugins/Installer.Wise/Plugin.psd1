# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.Wise'
  Version           = '0.1.0'
  Description       = 'Reads Wise setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Content.Text', 'Data.Object', 'Installer.MSI', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/Wise.psm1')
  Exports           = @(
    'Expand-WiseInstaller'
    'Get-WiseEmbeddedMsiInfo'
    'Get-WiseInfo'
    'Get-WisePartialMsiInfo'
    'Read-FileExtensionsFromWise'
    'Read-ProductCodeFromWise'
    'Read-ProductNameFromWise'
    'Read-ProductVersionFromWise'
    'Read-ProtocolsFromWise'
    'Read-PublisherFromWise'
    'Read-ScopeFromWise'
    'Read-UpgradeCodeFromWise'
    'Test-WiseInstaller'
  )
  Runtime           = 'Runtime.ps1'
}
