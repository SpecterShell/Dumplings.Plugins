# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Installer.QSetup'
  Version           = '0.1.0'
  Description       = 'Reads QSetup setup metadata and payloads.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Activation        = 'Lazy'
  Dependencies      = @('Installer.PE', 'Installer.Toolkit')
  Modules           = @('Libraries/Installers/QSetup.psm1')
  Exports           = @(
    'Expand-QSetupInstaller'
    'Get-QSetupInfo'
    'Read-FileExtensionsFromQSetup'
    'Read-ProductCodeFromQSetup'
    'Read-ProductNameFromQSetup'
    'Read-ProductVersionFromQSetup'
    'Read-ProtocolsFromQSetup'
    'Read-PublisherFromQSetup'
    'Read-ScopeFromQSetup'
    'Test-QSetup'
  )
  Runtime           = 'Runtime.ps1'
}
